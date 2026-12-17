import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:relationship_manager/backup/backup_exceptions.dart';
import 'package:relationship_manager/backup/backup_service.dart';
import 'package:relationship_manager/models/models.dart';
import 'package:relationship_manager/services/database_service.dart';
import 'package:relationship_manager/services/encryption_service.dart';
import 'package:relationship_manager/services/recording_file_store_native.dart';
import 'package:relationship_manager/services/sync_key_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/test_database.dart';
import 'fakes.dart';

const _account = SyncKeyStore('archive-user', 'archive-salt');
const _password = 'old recovery password';
const _chunkBytes = 1024 * 1024;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DatabaseService db;
  late NativeRecordingFileStore recordings;
  late BackupService service;
  late EncryptionService oldKey;
  late PickedBackupFile picked;
  late Uint8List recording;
  late Directory temp;

  setUpAll(() async {
    oldKey = EncryptionService()..generateKey();
    recording = buildTestWav(_chunkBytes + 100);
    final wrapped = await (await _account.passwordWrapper(
      _password,
      oldKey.keyId,
    )).encryptJson(_account.backup(oldKey));
    picked = await _archive(oldKey, recording, wrappedKey: wrapped);
  });

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({
      'user_id': _account.userId,
      'auth_token': 'test-token',
      'encryption_salt': _account.salt,
    });
    temp = Directory.systemTemp.createTempSync('con-sync-archive');
    addTearDown(() => temp.deleteSync(recursive: true));
    db = createTestDatabaseService();
    await db.initialize();
    recordings = NativeRecordingFileStore(baseDirectory: temp);
    service = BackupService(databaseService: db, recordingStore: recordings);
  });

  test(
    'wrong password leaves the database, pending changes and audio untouched',
    () async {
      final prepared = await service.prepareRestore(picked);
      expect(prepared.isCloudArchive, isTrue);
      expect(prepared.requiresPassword, isTrue);
      await expectLater(
        prepared.unlock('wrong password'),
        throwsA(isA<BackupPasswordException>()),
      );
      expect(await db.getEvents(), isEmpty);
      expect(await db.getPendingChanges(), isEmpty);
      expect(await recordings.listIds(), isEmpty);
    },
  );

  test(
    'restores a packed record, story and multi-chunk WAV with the old password',
    () async {
      final newKey = EncryptionService()..generateKey();
      await _account.save(newKey);
      await _account.activate(newKey.keyId);
      await db.saveLocalRecording(
        LocalRecordingState(
          id: 'recording',
          state: RecordingLifecycleState.complete,
          sizeBytes: recording.length,
          sha256: sha256Of(recording),
        ),
      );
      final path = '${temp.path}/cloud.zip';
      final input = picked.open();
      File(path).writeAsBytesSync(input.toUint8List());
      await input.close();
      final prepared = await service.prepareRestore(
        PickedBackupFile(() => InputFileStream(path)),
      );
      final unlocked = await prepared.unlock(_password);
      expect(service.previewRestore(unlocked).manifest.counts, {
        'persons': 1,
        'events': 1,
      });

      final result = await service.applyRestore(unlocked);
      expect(result.addedCount, 2);
      expect(result.recordingsRestoredCount, 1);
      expect(await recordings.readBytes('recording'), recording);
      expect((await db.getLocalRecording('recording'))?.eventId, 'story');
      expect((await db.getPerson('person'))?.name, 'Original person');
      expect((await db.getEvents()).single.title, 'Archived story');
      expect(
        (await db.getPendingChanges()).map((change) => change.entityType),
        unorderedEquals(['person', 'event']),
      );
      expect((await SyncKeyStore.exportKey())?['keyId'], newKey.keyId);
      expect(await _account.read(oldKey.keyId), isNull);
    },
  );

  test('pasted recovery key preserves a newer local row', () async {
    await db.savePerson(
      Person(id: 'person', name: 'Local edit'),
      recordPendingChange: false,
    );
    final prepared = await service.prepareRestore(picked);
    final unlocked = await prepared.unlock(oldKey.exportKey());
    final restored = await service.applyRestore(unlocked);
    expect(restored.skippedCount, 1);
    expect((await db.getPerson('person'))?.name, 'Local edit');
    expect((await db.getPendingChanges()).map((change) => change.entityType), [
      'event',
    ]);
  });

  test('finds the fingerprint-specific old key on the device', () async {
    await _account.save(oldKey);
    final unlocked = await service.prepareRestore(picked);
    expect(unlocked.isCloudArchive, isTrue);
    expect(unlocked.requiresPassword, isFalse);
    expect(service.previewRestore(unlocked).manifest.counts['events'], 1);
  });

  test('verifies a legacy password before importing any record', () async {
    final key = EncryptionService();
    await key.initializeWithPassword(_password, _account.salt);
    final legacyArchive = await _archive(key, recording, legacy: true);
    final prepared = await service.prepareRestore(legacyArchive);
    await expectLater(
      prepared.unlock('wrong password'),
      throwsA(isA<BackupPasswordException>()),
    );
    expect(await db.getEvents(), isEmpty);
    expect(await recordings.listIds(), isEmpty);
    final unlocked = await prepared.unlock(_password);
    expect((await service.applyRestore(unlocked)).addedCount, 2);
  });
}

Future<PickedBackupFile> _archive(
  EncryptionService key,
  Uint8List wav, {
  String? wrappedKey,
  bool legacy = false,
}) async {
  final date = DateTime.utc(2024);
  final person = Person(
    id: 'person',
    name: 'Original person',
    createdAt: date,
    updatedAt: date,
  );
  final hash = sha256Of(wav);
  final story = Event(
    id: 'story',
    title: 'Archived story',
    dateTime: date,
    createdAt: date,
    updatedAt: date,
    files: [
      AttachedFile.fromJson(
        recordingFileJson('recording', size: wav.length, sha256Hex: hash),
      ),
    ],
  );
  final zip = Archive();
  final entries = <Map<String, dynamic>>[];
  final files = <Map<String, dynamic>>[];

  void addBlob(
    String type,
    String id,
    String checksum,
    List<int> encrypted, {
    bool pack = false,
  }) {
    final path = 'blobs/${files.length}';
    const packId = 'c55efb797b1a4c5b88fec7bd8e57fe6f';
    final physicalKey = pack
        ? 'old-namespace/.packs/v1/$packId'
        : 'old-namespace/$id';
    final bytes = pack ? [1, 2, 3, ...encrypted, 4, 5] : encrypted;
    final s3Key = pack ? 'pack:v1:$packId:3:${encrypted.length}' : physicalKey;
    zip.addFile(ArchiveFile.noCompress(path, bytes.length, bytes));
    files.add({'path': path, 's3Key': physicalKey, 'size': bytes.length});
    entries.add({
      'blobType': type,
      'blobId': id,
      'checksum': checksum,
      'size': encrypted.length,
      's3Key': s3Key,
      'version': entries.length + 1,
    });
  }

  final personJson = jsonEncode(person.toJson());
  addBlob(
    'person',
    person.id,
    key.calculateChecksum(personJson),
    utf8.encode(await key.encryptString(personJson)),
    pack: true,
  );
  final monthJson = jsonEncode(
    MonthlyEvents(monthKey: story.monthKey, events: [story]).toJson(),
  );
  addBlob(
    'event_month',
    story.monthKey,
    key.calculateChecksum(monthJson),
    utf8.encode(await key.encryptString(monthJson)),
  );
  for (var offset = 0; offset < wav.length; offset += _chunkBytes) {
    final length = (wav.length - offset).clamp(0, _chunkBytes);
    final encrypted = await key.encryptBytes(
      Uint8List.sublistView(wav, offset, offset + length),
    );
    addBlob(
      'recording_chunk_v1',
      'recording_${hash}_${offset ~/ _chunkBytes}',
      hash,
      encrypted,
    );
  }

  final manifest = utf8.encode(
    jsonEncode({
      'version': 1,
      'createdAt': date.toIso8601String(),
      'userId': _account.userId,
      'namespaceId': 'old-namespace',
      'salt': _account.salt,
      'keyId': legacy ? null : key.keyId,
      'wrappedKey': wrappedKey,
      'legacy': legacy,
      'entries': entries,
      'objects': entries,
      'blobFiles': files,
    }),
  );
  zip.addFile(
    ArchiveFile.noCompress('sync-archive.json', manifest.length, manifest),
  );
  final bytes = ZipEncoder().encode(zip);
  return PickedBackupFile(() => InputMemoryStream(bytes));
}
