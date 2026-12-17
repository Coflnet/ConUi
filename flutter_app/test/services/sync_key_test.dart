import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:relationship_manager/models/models.dart';
import 'package:relationship_manager/services/database_service.dart';
import 'package:relationship_manager/services/auth_service.dart';
import 'package:relationship_manager/services/encryption_service.dart';
import 'package:relationship_manager/services/sync_key_store.dart';
import 'package:relationship_manager/services/sync_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../backup/fake_destination.dart';
import '../support/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AuthService auth;
  late SyncService sync;
  late List<http.Request> writes;
  String? id;
  String? wrapped;
  var legacy = false;
  var offline = false;
  var truncated = false;
  final receipt = 'f' * 64;
  var invalidReceipt = false;
  var loseResetResponse = false;
  var sharing = false;
  late TempDirBackupDestinationProvider destination;

  Future<SyncService> device([DatabaseService? database]) async {
    final db = database ?? createTestDatabaseService();
    await db.initialize();
    return SyncService(
      db,
      auth,
      archiveDestination: destination,
      httpClient: MockClient((_) async => http.Response('', 200)),
    );
  }

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('sync-archive');
    addTearDown(() => dir.delete(recursive: true));
    destination = TempDirBackupDestinationProvider(dir);
    sharing = invalidReceipt = truncated = loseResetResponse = false;
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({
      'user_id': 'owner',
      'encryption_salt': 'salt',
      'auth_token': 'token',
    });
    writes = [];
    id = wrapped = null;
    legacy = offline = false;
    auth = AuthService(
      httpClient: MockClient((r) async {
        if (r.method == 'POST') writes.add(r);
        if (offline) return http.Response('', 503);
        switch (r.url.path) {
          case '/api/sync/key':
            if (r.method == 'GET') {
              return http.Response(
                jsonEncode({
                  'mode': id != null
                      ? 'local'
                      : legacy
                      ? 'legacy'
                      : 'empty',
                  'keyId': id,
                  'wrappedKey': wrapped,
                  'legacy': legacy,
                }),
                200,
              );
            }
            final body = jsonDecode(r.body);
            expect(body.keys, unorderedEquals(['keyId', 'legacy']));
            if (id != null && id != body['keyId']) {
              return http.Response('', 409);
            }
            id = body['keyId'];
            return http.Response('', 200);
          case '/api/sync/key/export':
            expect(r.headers['Authorization'], 'Bearer token');
            final zip = Archive()
              ..add(ArchiveFile.string('README.txt', 'Synthetic archive'))
              ..add(
                ArchiveFile.string(
                  'sync-archive.json',
                  jsonEncode({
                    'version': 1,
                    'userId': 'owner',
                    'keyId': id,
                    'wrappedKey': wrapped,
                    'blobFiles': [],
                  }),
                ),
              )
              ..add(ArchiveFile.string(
                'receipt.txt',
                invalidReceipt ? 'invalid' : receipt,
              ));
            final bytes = ZipEncoder().encode(zip);
            return http.Response.bytes(
              truncated ? bytes.sublist(0, 100) : bytes,
              200,
            );
          case '/api/sync/key/reset':
            if (sharing) {
              return http.Response('{"slug":"sync_sharing_key_required"}', 409);
            }
            final body = jsonDecode(r.body);
            expect(body['expectedKeyId'], id);
            expect(body['exportReceipt'], receipt);
            expect(body['keyId'], isNot(id));
            id = body['keyId'];
            wrapped = null;
            if (loseResetResponse) {
              throw http.ClientException('Lost reset response');
            }
            return http.Response('', 200);
          case '/api/sync/upload':
            expect(r.headers['X-Con-Sync-Key'], id);
            return http.Response(
              '{"uploadUrl":"https://storage.test/blob","s3Key":"key"}',
              200,
            );
          case '/api/sync/commit':
            expect(r.headers['X-Con-Sync-Key'], id);
            return http.Response('', 200);
          case '/api/sync/key/backup':
            final body = jsonDecode(r.body);
            if (wrapped == null) {
              expect(body['requireEmpty'], isTrue);
            } else {
              expect(body['expectedWrappedKey'], wrapped);
            }
            expect(body['keyId'], id);
            wrapped = body['wrappedKey'];
            return http.Response('', 200);
          case '/api/sync/updates':
            if (r.headers['X-Con-Sync-Key'] != id) {
              return http.Response('{"slug":"sync_key_conflict"}', 409);
            }
            expect(r.headers['X-Con-Sync-Key'], id);
            return http.Response('{"entries":[],"latestVersion":0}', 200);
          default:
            throw StateError('Unexpected endpoint ${r.url.path}');
        }
      }),
    );
    await auth.initialize();
    sync = await device();
  });

  test(
    'new account uses a persistent local key and a fingerprint only',
    () async {
      expect(await sync.prepareEncryption(), isTrue);
      final key = sync.accountEncryption!;
      final encrypted = await key.encryptString('Story');
      final backup = (await SyncKeyStore.exportKey())!;
      expect(backup['key'], key.exportKey());
      expect(base64.decode(backup['key']), hasLength(32));
      expect(id, key.keyId);
      expect(writes.single.body, isNot(contains(backup['key'])));
      expect(wrapped, isNull);
      final reopened = await device();
      expect(await reopened.prepareEncryption(), isTrue);
      expect(
        await reopened.accountEncryption!.decryptString(encrypted),
        'Story',
      );
      expect(writes, hasLength(1));

      FlutterSecureStorage.setMockInitialValues({});
      final second = await device();
      expect(await second.prepareEncryption(), isFalse);
      expect(second.hasOriginalPassword || second.hasPasswordBackup, isFalse);
      await second.syncOnClose();
      expect(writes, hasLength(1));
      await SyncKeyStore.importKey(backup);
      expect(await second.prepareEncryption(), isTrue);
      expect(await second.accountEncryption!.decryptString(encrypted), 'Story');
      expect(writes, hasLength(1));
    },
  );

  test('a reset elsewhere locks a live session and reports the changed key after restart', () async {
    await sync.prepareEncryption();
    id = 'a' * 64;
    await sync.forceFullSync();
    expect(sync.isUnlocked, isFalse);
    expect(sync.lastError, 'sync_key_conflict');
    final restarted = await device();
    expect(await restarted.prepareEncryption(), isFalse);
    expect(restarted.lastError, 'sync_key_conflict');
    expect(restarted.needsEncryptionPassword, isTrue);
  });

  test('reset preserves the old key when sharing needs it', () async {
    id = 'a' * 64;
    sharing = true;
    expect(await sync.prepareEncryption(), isFalse);
    await sync.saveCloudArchive('en');
    await expectLater(sync.startNewSync(), throwsStateError);
    expect(sync.lastError, 'sync_sharing_key_required');
    expect(sync.isUnlocked, isFalse);
    expect(id, 'a' * 64);
  });

  test(
    'reset stays blocked after cancelled, failed or truncated exports',
    () async {
      id = 'a' * 64;
      expect(await sync.prepareEncryption(), isFalse);
      await expectLater(sync.startNewSync(), throwsStateError);
      destination.cancelNextPrepare = true;
      await expectLater(sync.saveCloudArchive('en'), throwsStateError);
      await expectLater(sync.startNewSync(), throwsStateError);
      offline = true;
      await expectLater(sync.saveCloudArchive('de'), throwsStateError);
      offline = false;
      invalidReceipt = true;
      await expectLater(sync.saveCloudArchive('en'), throwsFormatException);
      await expectLater(sync.startNewSync(), throwsStateError);
      invalidReceipt = false;
      truncated = true;
      await expectLater(sync.saveCloudArchive('de'), throwsA(anything));
      await expectLater(sync.startNewSync(), throwsStateError);
      expect(writes, isEmpty);
      expect(destination.dir.listSync(), isEmpty);
    },
  );

  for (final lostResponse in [false, true]) {
    test(
      'reset requeues synced stories and metadata even after restart (lost response: $lostResponse)',
      () async {
        id = 'a' * 64;
        final db = createTestDatabaseService();
        final client = await device(db);
        final story = Event(title: 'Saved story', dateTime: DateTime(1952));
        await db.saveEvent(story, recordPendingChange: false);
        await db.savePerson(
          Person(name: 'Fictional'),
          recordPendingChange: false,
        );
        await db.saveSyncIndex(SyncIndex(lastSyncTimestamp: 42));
        expect(await client.prepareEncryption(), isFalse);
        await client.saveCloudArchive('en');
        expect(destination.dir.listSync(), hasLength(1));
        loseResetResponse = lostResponse;
        if (lostResponse) {
          await expectLater(
            client.startNewSync(),
            throwsA(isA<http.ClientException>()),
          );
          final reopened = await device(db);
          expect(await reopened.prepareEncryption(), isTrue);
          await reopened.forceFullSync();
        } else {
          await client.startNewSync();
          expect(client.lastError, isNull);
          expect(client.isUnlocked, isTrue);
        }
        expect((await db.getEvent(story.id))!.title, story.title);
        expect(await db.getPendingChanges(), isEmpty);
        expect((await SyncKeyStore.exportKey())!['keyId'], id);
        expect(
          writes.where((r) => r.url.path.endsWith('/reset')),
          hasLength(1),
        );
        expect(
          writes
              .where((r) => r.url.path.endsWith('/commit'))
              .map((r) => jsonDecode(r.body)['blobType']),
          ['person', 'event_month', 'index'],
        );
      },
    );
  }

  test('password recovery is opt-in, authenticated and removable', () async {
    const password = 'optional key recovery';
    await sync.prepareEncryption();
    final key = sync.accountEncryption!.exportKey();
    await sync.setPasswordBackup(password);
    expect(wrapped, startsWith('con:v1:'));
    expect(writes.last.body, isNot(contains(password)));
    expect(writes.last.body, isNot(contains(key)));
    FlutterSecureStorage.setMockInitialValues({});
    final second = await device();
    expect(await second.prepareEncryption(), isFalse);
    expect(second.hasPasswordBackup, isTrue);
    await expectLater(
      second.recoverAndSync('wrong password'),
      throwsA(anything),
    );
    expect(second.isUnlocked, isFalse);
    expect(await SyncKeyStore.exportKey(), isNull);
    expect(writes, hasLength(2));
    await second.recoverAndSync(password);
    expect(second.accountEncryption!.exportKey(), key);
    await expectLater(second.setPasswordBackup(null), throwsStateError);
    await expectLater(
      second.setPasswordBackup('replacement'),
      throwsStateError,
    );
    await second.saveCloudArchive('en');
    await second.setPasswordBackup(null);
    expect(wrapped, isNull);
    expect(second.hasPasswordBackup, isFalse);
    expect((await SyncKeyStore.exportKey())!['key'], key);
  });

  test(
    'another account must explicitly accept the existing local data',
    () async {
      await const SyncKeyStore(
        'previous',
        'salt',
      ).bindLocalData(confirmed: false);
      expect(await sync.prepareEncryption(), isFalse);
      expect(sync.needsAccountConfirmation, isTrue);
      expect(
        await sync.prepareEncryption(confirmedAccount: 'previous'),
        isFalse,
      );
      await sync.syncOnClose();
      expect(writes, isEmpty);
      expect(await sync.prepareEncryption(confirmedAccount: 'owner'), isTrue);
      expect((await device()).prepareEncryption(), completion(isTrue));
    },
  );

  test('damaged key still allows local backup and password recovery', () async {
    await sync.prepareEncryption();
    await sync.setPasswordBackup('a backup password');
    final values = await const FlutterSecureStorage().readAll();
    final entry = values.keys.singleWhere((k) => k.endsWith('.$id'));
    await const FlutterSecureStorage().write(key: entry, value: 'broken');
    expect(await SyncKeyStore.exportKey(), isNull);
    final second = await device();
    expect(await second.prepareEncryption(), isFalse);
    expect(second.needsEncryptionPassword && second.hasPasswordBackup, isTrue);
    await second.recoverAndSync('a backup password');
    expect(second.accountEncryption!.keyId, id);
    expect((await SyncKeyStore.exportKey())!['keyId'], id);
  });

  test(
    'an interrupted legacy upload can verify its one committed audio chunk',
    () async {
      final key = EncryptionService();
      await key.initializeWithPassword('original', 'salt');
      final chunk = await key.encryptBytes([1, 2, 3]);
      var registered = false;
      final legacyAuth = AuthService(
        httpClient: MockClient((r) async {
          switch (r.url.path) {
            case '/api/sync/key':
              if (r.method == 'GET') {
                return http.Response('{"mode":"legacy"}', 200);
              }
              expect(jsonDecode(r.body), {'keyId': key.keyId, 'legacy': true});
              registered = true;
              return http.Response('', 200);
            case '/api/sync/updates':
              return http.Response(
                '{"entries":[{"blobType":"recording_chunk_v1","blobId":"audio","s3Key":"s","version":1}],"latestVersion":1}',
                200,
              );
            case '/api/sync/download/recording_chunk_v1/audio':
              return http.Response(
                '{"downloadUrl":"https://storage.test/audio"}',
                200,
              );
            default:
              throw StateError('Unexpected endpoint');
          }
        }),
      );
      await legacyAuth.initialize();
      final db = createTestDatabaseService();
      await db.initialize();
      final client = SyncService(
        db,
        legacyAuth,
        httpClient: MockClient((_) async => http.Response.bytes(chunk, 200)),
      );
      expect(await client.prepareEncryption(), isFalse);
      await client.recoverAndSync('original');
      expect(registered && client.isUnlocked, isTrue);
    },
  );

  test(
    'outages, another device winning enrollment, and logout fail closed',
    () async {
      offline = true;
      expect(await sync.prepareEncryption(), isFalse);
      expect(writes, isEmpty);
      offline = false;
      final other = await device();
      final results = await Future.wait([
        sync.prepareEncryption(),
        other.prepareEncryption(),
      ]);
      expect(results, unorderedEquals([true, false]));
      expect((await SyncKeyStore.exportKey())!['keyId'], id);
      final restarted = await device();
      expect(await restarted.prepareEncryption(), isTrue);
      await auth.logout();
      expect(restarted.isUnlocked, isFalse);
      expect(EncryptionService.instance, isNull);
      expect(await SyncKeyStore.exportKey(), isNull);
    },
  );

  test(
    'another account or malformed restore never replaces the live key',
    () async {
      await sync.prepareEncryption();
      final backup = (await SyncKeyStore.exportKey())!;
      await expectLater(
        SyncKeyStore.importKey({...backup, 'key': 'AAAA'}),
        throwsFormatException,
      );
      final different = EncryptionService()..generateKey();
      await expectLater(
        SyncKeyStore.importKey(
          const SyncKeyStore('owner', 'salt').backup(different),
        ),
        throwsStateError,
      );
      expect(await SyncKeyStore.exportKey(), backup);
      expect(await const SyncKeyStore('other', 'salt').read(id!), isNull);
      expect(await const SyncKeyStore('owner', 'changed').read(id!), isNull);
    },
  );

  test(
    'migrated accounts keep their original password and old data readable',
    () async {
      final original = EncryptionService();
      await original.initializeWithPassword('password', 'salt');
      legacy = true;
      id = original.keyId;
      expect(await sync.prepareEncryption(), isFalse);
      expect(sync.hasOriginalPassword, isTrue);
      await sync.recoverAndSync('password');
      final restarted = await device();
      expect(await restarted.prepareEncryption(), isTrue);
      expect(
        await restarted.accountEncryption!.decryptString(
          'VjLFGz5Hhk89Gu2VuBBCGbelmnBDxkDPHSSWMst0+3g=',
        ),
        'Grüße aus Berlin',
      );
    },
  );
}
