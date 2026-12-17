import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:collection/collection.dart';

import '../models/event.dart';
import '../services/encryption_service.dart';
import '../services/sync_key_store.dart';
import '../services/wav.dart';
import 'backup_entity.dart';
import 'backup_exceptions.dart';
import 'backup_format.dart';
import 'backup_manifest.dart';
import 'backup_progress.dart';
import 'backup_restore_result.dart';
import 'backup_source.dart';

typedef _Blob = ({String type, String id});

const _tables = {
  'person': 'persons',
  'connection': 'connections',
  'place': 'places',
  'object': 'objects',
  'event_month': 'events',
};
const _recordingType = 'recording_chunk_v1';
const _chunkBytes = 1024 * 1024;
const _envelopeBytes = 35;

/// Resolves current sync records to the archived objects or pack slices.
/// The old key is needed only for reading this archive.
class SyncArchive {
  static const _manifestPath = 'sync-archive.json';
  static final _packReference = RegExp(r'^pack:v1:([a-f0-9]{32}):(\d+):(\d+)$');
  static final _blobPath = RegExp(r'^blobs/\d+$');

  final SyncKeyStore _keyStore;
  final String? _keyId;
  final String? _wrappedKey;
  final bool _legacy;
  final DateTime _createdAt;
  final String _namespace;
  final Map<_Blob, Map<String, dynamic>> _objects;
  final Map<(_Blob, int), String> _checksums;
  final Map<String, ({String path, int size})> _files;

  SyncArchive._(Map<String, dynamic> metadata)
    : _keyStore = SyncKeyStore(
        metadata['userId'] as String,
        (metadata['salt'] ?? metadata['userId']) as String,
      ),
      _keyId = metadata['keyId'],
      _wrappedKey = metadata['wrappedKey'],
      _legacy = metadata['legacy'] as bool,
      _createdAt = DateTime.parse(metadata['createdAt'] as String),
      _namespace = metadata['namespaceId'] as String,
      _objects = {
        for (final item
            in (metadata['objects'] as List).cast<Map<String, dynamic>>())
          _identity(item): item,
      },
      _checksums = {
        for (final item
            in (metadata['entries'] as List).cast<Map<String, dynamic>>())
          if (item['checksum'] is String &&
              (item['checksum'] as String).isNotEmpty)
            (_identity(item), item['version'] as int):
                item['checksum'] as String,
      },
      _files = {
        for (final item
            in (metadata['blobFiles'] as List).cast<Map<String, dynamic>>())
          item['s3Key'] as String: (
            path: item['path'] as String,
            size: item['size'] as int,
          ),
      };

  static _Blob _identity(Map<String, dynamic> item) =>
      (type: item['blobType'] as String, id: item['blobId'] as String);

  /// Returns null for a regular device backup. Only the manifest is read
  /// during inspection. Encrypted payloads stay in the selected file.
  static SyncArchive? inspect(InputStream input) {
    final archive = _open(input);
    final entry = archive.findFile(_manifestPath);
    if (entry == null) return null;
    final bytes = _storedBytes(
      entry,
      limit: BackupSafetyLimits.maxDataJsonBytes,
    );
    try {
      final metadata = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final version = metadata['version'] as int;
      if (version != 1) throw UnsupportedBackupVersionException(version);
      return SyncArchive._(metadata);
    } on TypeError {
      throw BackupFormatException('Invalid cloud archive manifest.');
    } on FormatException {
      throw BackupFormatException('Invalid cloud archive manifest.');
    }
  }

  static Archive _open(InputStream input) {
    final Archive archive;
    try {
      input.reset();
      archive = ZipDecoder().decodeStream(input);
    } catch (error) {
      throw BackupArchiveCorruptException(error);
    }
    if (archive.length > BackupSafetyLimits.maxEntryCount) {
      throw BackupTooLargeException('Too many files in the backup.');
    }
    return archive;
  }

  static Uint8List _storedBytes(
    ArchiveFile entry, {
    required int limit,
    int offset = 0,
    int? length,
  }) {
    if (entry.size > limit) {
      throw BackupTooLargeException('A cloud archive entry is too large.');
    }
    final stream = entry.rawContent?.getStream(decompress: false);
    final count = length ?? entry.size;
    if (!entry.isFile ||
        entry.isSymbolicLink ||
        entry.compression != CompressionType.none ||
        stream == null ||
        stream.totalLength != entry.size ||
        offset < 0 ||
        count <= 0 ||
        offset > entry.size - count) {
      throw BackupFormatException('Invalid cloud archive entry.');
    }
    return stream.subset(position: offset, length: count).toUint8List();
  }

  /// Tries the old fingerprint-specific slot, which may survive a reset.
  /// This key is used only for the selected file.
  Future<EncryptionService?> readDeviceKey() async {
    final id = _keyId;
    if (id == null) return null;
    try {
      return await _keyStore.read(id);
    } catch (_) {
      return null;
    }
  }

  Future<SyncArchiveSnapshot> unlockWithCredential(
    InputStream input,
    String credential,
  ) async {
    if (credential.isEmpty) throw const BackupPasswordException();
    final keyId = _keyId;
    try {
      final raw = EncryptionService()
        ..importKey(credential.trim(), _keyStore.salt);
      if (keyId == raw.keyId || (keyId == null && _legacy)) {
        return await unlock(input, raw);
      }
    } on FormatException {
      // The input can also be the old password.
    } on BackupPasswordException {
      // An unregistered legacy archive verifies keys against its records.
    }

    final wrapped = _wrappedKey;
    if (wrapped != null && keyId != null && wrapped.startsWith('con:v1:')) {
      EncryptionService? recovered;
      try {
        final wrapper = await _keyStore.passwordWrapper(credential, keyId);
        recovered = _keyStore.decode(await wrapper.decryptJson(wrapped));
      } catch (_) {
        // Legacy accounts may also use their original sync password.
      }
      if (recovered != null && recovered.keyId == keyId) {
        return unlock(input, recovered);
      }
    }
    if (_legacy) {
      final key = EncryptionService();
      await key.initializeWithPassword(credential, _keyStore.salt);
      if (keyId == null || key.keyId == keyId) return unlock(input, key);
    }
    throw const BackupPasswordException();
  }

  Future<SyncArchiveSnapshot> unlock(
    InputStream input,
    EncryptionService key,
  ) async {
    final archive = _open(input);
    final records = <(String, String), BackupEntityRecord>{};
    try {
      for (final MapEntry(key: blob, value: object) in _objects.entries) {
        final table = _tables[blob.type];
        if (table == null || object['isDeleted'] == true) continue;
        final data = await _decrypt(archive, key, blob, object);
        final isMonth = blob.type == 'event_month';
        if (data[isMonth ? 'monthKey' : 'id'] != blob.id) {
          throw BackupFormatException('Cloud archive record ID mismatch.');
        }
        final entities = isMonth
            ? (data['events'] as List).cast<Map<String, dynamic>>()
            : [data];
        for (final entity in entities) {
          _addRecord(records, table, entity);
        }
      }
      final active = records.values
          .where((record) => !record.isDeleted)
          .toList();
      final recordings = <String, AttachedFile>{};
      for (final record in active) {
        if (record.table != 'events') continue;
        for (final file in Event.fromJson(
          record.data,
        ).files.where((file) => file.isRecording)) {
          recordings.putIfAbsent(file.id, () => file);
        }
      }
      if (recordings.values.fold<int>(0, (total, file) => total + file.size) >
          BackupSafetyLimits.maxTotalRecordingBytes) {
        throw BackupTooLargeException('Too much audio in the cloud archive.');
      }
      return SyncArchiveSnapshot._(this, key, active, recordings);
    } on TypeError {
      throw BackupFormatException('Invalid cloud archive record.');
    } on FormatException {
      throw BackupFormatException('Invalid cloud archive record.');
    }
  }

  static void _addRecord(
    Map<(String, String), BackupEntityRecord> records,
    String table,
    Map<String, dynamic> data,
  ) {
    final record = BackupEntityRecord(
      table: table,
      id: data['id'] as String,
      data: data,
      createdAt: DateTime.parse(data['createdAt'] as String),
      updatedAt: DateTime.parse(data['updatedAt'] as String),
      isDeleted: data['isDeleted'] as bool? ?? false,
    );
    final id = (table, record.id);
    final existing = records[id];
    if (existing == null || record.updatedAt.isAfter(existing.updatedAt)) {
      records[id] = record;
    }
  }

  Future<Map<String, dynamic>> _decrypt(
    Archive archive,
    EncryptionService key,
    _Blob blob,
    Map<String, dynamic> object,
  ) async {
    final payload = _payload(archive, object);
    final checksum = _checksums[(blob, object['version'] as int)];
    try {
      final plain = await key.decryptString(utf8.decode(payload));
      if ((checksum != null && checksum != key.calculateChecksum(plain)) ||
          (_keyId == null && checksum == null)) {
        throw const FormatException('Cloud archive record checksum mismatch');
      }
      return jsonDecode(plain) as Map<String, dynamic>;
    } catch (_) {
      if (_keyId == null) throw const BackupPasswordException();
      throw BackupFormatException(
        'Cloud archive record could not be decrypted.',
      );
    }
  }

  Uint8List _payload(
    Archive archive,
    Map<String, dynamic> object, {
    int? expectedSize,
  }) {
    final reference = object['s3Key'] as String;
    final logicalSize = object['size'] as int;
    final pack = _packReference.firstMatch(reference);
    final physicalKey = pack == null
        ? reference
        : '$_namespace/.packs/v1/${pack[1]}';
    final file = _files[physicalKey];
    if (file == null || !_blobPath.hasMatch(file.path)) {
      throw BackupFormatException('Missing cloud archive payload.');
    }
    final entry = archive.findFile(file.path);
    final size = pack == null ? file.size : int.parse(pack[3]!);
    final limit = pack != null
        ? 4 * 1024 * 1024
        : expectedSize ?? BackupSafetyLimits.maxDataJsonBytes;
    if (entry == null ||
        entry.size != file.size ||
        size != logicalSize ||
        (expectedSize != null && size != expectedSize)) {
      throw BackupFormatException('Cloud archive payload size mismatch.');
    }
    return _storedBytes(
      entry,
      limit: limit,
      offset: pack == null ? 0 : int.parse(pack[2]!),
      length: size,
    );
  }
}

class SyncArchiveSnapshot {
  final SyncArchive _source;
  final EncryptionService _key;
  final List<BackupEntityRecord> _entities;
  final Map<String, AttachedFile> _recordings;

  const SyncArchiveSnapshot._(
    this._source,
    this._key,
    this._entities,
    this._recordings,
  );

  BackupManifest get manifest {
    final counts = <String, int>{};
    for (final record in _entities) {
      counts.update(record.table, (count) => count + 1, ifAbsent: () => 1);
    }
    return BackupManifest(
      formatVersion: currentBackupFormatVersion,
      createdAt: _source._createdAt,
      appVersion: 'unknown',
      databaseSchemaVersion: 0,
      counts: counts,
      recordings: [
        for (final file in _recordings.values)
          BackupRecordingEntry(
            id: file.id,
            sizeBytes: file.size,
            sha256Hex: file.sha256 ?? '',
          ),
      ],
      missingAudio: const [],
    );
  }

  Future<RestoreResult> apply(
    InputStream input,
    BackupDataSink sink, {
    BackupProgressCallback? onProgress,
    BackupCancelCheck? isCancelled,
  }) async {
    final archive = SyncArchive._open(input);
    final results = <RecordingRestoreResult>[];
    for (final file in _recordings.values) {
      if (isCancelled?.call() == true) throw const BackupCancelledException();
      onProgress?.call(
        BackupProgress(
          phase: BackupPhase.restoringRecordings,
          current: results.length,
          total: _recordings.length,
        ),
      );
      results.add(
        RecordingRestoreResult(
          id: file.id,
          outcome: await _restoreRecording(archive, sink, file, isCancelled),
        ),
      );
    }
    onProgress?.call(const BackupProgress(phase: BackupPhase.restoringData));
    final entities = await mergeBackupEntities(
      _entities,
      sink,
      isCancelled: isCancelled,
    );
    return RestoreResult(
      manifest: manifest,
      entities: entities,
      recordings: results,
    );
  }

  Future<RecordingOutcome> _restoreRecording(
    Archive archive,
    BackupDataSink sink,
    AttachedFile file,
    BackupCancelCheck? isCancelled,
  ) async {
    if (!isSafeRecordingId(file.id)) return RecordingOutcome.invalidId;
    final checksum = file.sha256;
    final dataLength = file.size - wavHeaderLength;
    if (checksum == null ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(checksum) ||
        dataLength <= 0 ||
        file.size > BackupSafetyLimits.maxRecordingBytes ||
        dataLength % WavFormat.standard.blockAlign != 0) {
      return RecordingOutcome.checksumMismatch;
    }
    final local = await sink.existingRecordingChecksum(file.id);
    if (local == checksum) return RecordingOutcome.alreadyPresent;
    if (local != null) return RecordingOutcome.conflictKept;

    try {
      final verified = await hashWavStream(
        _recordingChunks(archive, file, isCancelled),
        dataLength: dataLength,
      );
      if (verified.sizeBytes != file.size || verified.sha256Hex != checksum) {
        return RecordingOutcome.checksumMismatch;
      }
    } on BackupFormatException {
      return RecordingOutcome.checksumMismatch;
    }
    await sink.storeVerifiedRecordingStream(
      file.id,
      _recordingChunks(archive, file, null),
      sha256Hex: checksum,
    );
    return RecordingOutcome.restored;
  }

  Stream<List<int>> _recordingChunks(
    Archive archive,
    AttachedFile file,
    BackupCancelCheck? isCancelled,
  ) async* {
    final expectedHeader = WavHeader.build(
      dataLength: file.size - wavHeaderLength,
    );
    for (var offset = 0; offset < file.size; offset += _chunkBytes) {
      if (isCancelled?.call() == true) throw const BackupCancelledException();
      final size = (file.size - offset).clamp(0, _chunkBytes);
      final blob = (
        type: _recordingType,
        id: '${file.id}_${file.sha256}_${offset ~/ _chunkBytes}',
      );
      final object = _source._objects[blob];
      if (object == null || object['isDeleted'] == true) {
        throw BackupFormatException('Missing cloud archive recording chunk.');
      }
      final encrypted = _source._payload(
        archive,
        object,
        expectedSize: size + _envelopeBytes,
      );
      if (utf8.decode(encrypted.sublist(0, 7), allowMalformed: true) !=
          'con:v1:') {
        throw BackupFormatException(
          'Invalid cloud archive recording envelope.',
        );
      }
      final Uint8List plain;
      try {
        plain = await _key.decryptBytes(encrypted);
      } catch (_) {
        throw BackupFormatException(
          'Cloud archive recording could not be decrypted.',
        );
      }
      if (plain.length != size ||
          (offset == 0 &&
              !const ListEquality<int>().equals(
                plain.sublist(0, wavHeaderLength),
                expectedHeader,
              ))) {
        throw BackupFormatException('Invalid cloud archive WAV chunk.');
      }
      yield plain;
    }
  }
}
