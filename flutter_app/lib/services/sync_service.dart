import 'dart:convert';
import 'dart:typed_data';
import 'package:uuid/uuid.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:http/http.dart' as http;
import '../models/models.dart';
import 'auth_service.dart';
import 'database_service.dart';
import 'encryption_service.dart';
import 'sync_key_store.dart';
import 'recording_file_store.dart';
import 'wav.dart';
import '../backup/database_backup_adapter.dart';
import '../backup/backup_destination.dart';
import '../backup/sync_archive_download.dart';
import '../backup/backup_format.dart';

enum SyncPhase { preparing, downloading, uploading, finishing }

class SyncService extends ChangeNotifier {
  final DatabaseService _db;
  final AuthService _auth;
  EncryptionService _encryption = EncryptionService();
  final RecordingFileStore _recordings;

  // v1: immutable SHA-qualified IDs, fixed 1 MiB plaintext chunks, each
  // independently authenticated by EncryptionService's v1 AEAD envelope.
  // The encrypted story attachment authenticates total WAV size and SHA.
  static const _recordingBlobType = 'recording_chunk_v1';
  static const _recordingChunkBytes = 1024 * 1024;

  /// Injectable so tests can intercept the direct-to-storage blob PUT/GET
  /// calls (these go straight to a presigned S3-style URL, not through
  /// AuthService, so they need their own client to mock). Defaults to a
  /// plain client, so production behaviour is unchanged.
  final http.Client _http;

  bool _isSyncing = false;
  SyncPhase _phase = SyncPhase.preparing;
  int _completedItems = 0;
  int _totalItems = 0;
  int _completedRecordingChunks = 0;
  int _totalRecordingChunks = 0;
  final Stopwatch _phaseWatch = Stopwatch();
  final Stopwatch _recordingWatch = Stopwatch();

  SyncPhase get phase => _phase;
  int get completedItems => _completedItems;
  int get totalItems => _totalItems;
  int get completedRecordingChunks => _completedRecordingChunks;
  int get totalRecordingChunks => _totalRecordingChunks;

  /// Estimate for the active recording, or otherwise the current phase only.
  Duration? get estimatedRemaining {
    final recording = _totalRecordingChunks > 0;
    final completed = recording ? _completedRecordingChunks : _completedItems;
    final total = recording ? _totalRecordingChunks : _totalItems;
    if (!_isSyncing || completed == 0 || completed >= total) return null;
    final elapsed =
        (recording ? _recordingWatch : _phaseWatch).elapsedMicroseconds;
    return Duration(
        microseconds: (elapsed * (total - completed) / completed).round());
  }

  void _setPhase(SyncPhase phase, [int total = 0]) {
    _phase = phase;
    _completedItems = 0;
    _totalItems = total;
    _completedRecordingChunks = _totalRecordingChunks = 0;
    _phaseWatch
      ..reset()
      ..start();
    _safeNotifyListeners();
  }

  void _completeItem() {
    _completedItems++;
    _safeNotifyListeners();
  }

  void _setRecordingProgress(int completed, int total) {
    if (total == 0) _recordingWatch.stop();
    if (completed == 0 && total > 0) {
      _recordingWatch
        ..reset()
        ..start();
    }
    _completedRecordingChunks = completed;
    _totalRecordingChunks = total;
    _safeNotifyListeners();
  }

  static const _metadataTypes = {'person', 'place', 'object', 'connection'};
  int _batchEntries = 0;
  int _batchBytes = 0;
  bool _canUploadPacks = false;
  String? _batchUserId;

  void _readBatching(dynamic batching) {
    _batchUserId = _auth.userId;
    _batchEntries = _batchBytes = 0;
    _canUploadPacks = false;
    if (batching is! Map || batching['version'] != 1) return;
    final entries = batching['maxEntries'];
    final bytes = batching['maxPayloadBytes'];
    if (entries is! int || bytes is! int || entries <= 0 || bytes <= 0) return;
    _batchEntries = entries.clamp(1, 128);
    _batchBytes = bytes.clamp(1, 4194304);
    _canUploadPacks = batching['canUploadPacks'] == true;
  }

  bool get _hasBatching => _batchUserId == _auth.userId && _batchEntries > 0;

  bool _unsupportedBatch(http.Response response) {
    _checkSyncSession();
    return const [404, 405, 501].contains(response.statusCode);
  }

  int _encryptionRevision = 0;
  int _syncRevision = 0;
  String? _lastError;
  DateTime? _lastSyncTime;

  SyncKeyStore? _keyStore;
  String? _registeredId;
  String? _wrappedKey;
  String? _exportReceipt;
  final BackupDestinationProvider? _archiveDestination;
  bool _legacy = false;
  bool _verifyingLegacy = false;
  bool get hasPasswordBackup => _wrappedKey != null;
  bool get hasOriginalPassword => _legacy;
  bool get needsAccountConfirmation => _lastError == 'different_sync_account';
  String? get accountId => _auth.userId;
  String? _encryptionUserId;
  String? _encryptionSalt;
  bool _needsEncryptionPassword = false;
  bool get needsEncryptionPassword => _needsEncryptionPassword;
  bool get isUnlocked => !_verifyingLegacy && _keyMatchesAccount;
  EncryptionService? get accountEncryption => isUnlocked ? _encryption : null;
  Future<void> Function()? syncSharedRecords;

  SyncService(this._db, this._auth,
      {http.Client? httpClient, RecordingFileStore? recordingFileStore,
      this._archiveDestination})
      : _http = httpClient ?? http.Client(),
        _recordings = recordingFileStore ?? createRecordingFileStore() {
    _auth.addListener(_authChanged);
  }

  bool get isSyncing => _isSyncing;

  /// True whenever sync can't run because the user isn't signed in (e.g.
  /// they chose "Continue without account"). syncOnOpen/syncOnClose already
  /// no-op in that case; this just gives the UI something to show instead
  /// of silence.
  bool get needsSignIn => !_auth.isAuthenticated;
  bool get sessionExpired => _lastError == 'key_lookup_http_401' ||
      _lastError == 'key_registration_http_401' || _lastError == 'sync_http_401';
  String? get lastError => _lastError;
  DateTime? get lastSyncTime => _lastSyncTime;

  // Safe notify that avoids calling during build
  void _safeNotifyListeners() {
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (hasListeners) notifyListeners();
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  String get _currentEncryptionSalt =>
      _auth.encryptionSalt ?? _auth.userId ?? 'default-salt';

  bool get _keyMatchesAccount =>
      _auth.isAuthenticated &&
      _encryption.isInitialized &&
      _encryptionUserId == _auth.userId &&
      _encryptionSalt == _currentEncryptionSalt;

  // Account changes must also remove the shared file viewer's in-memory key.
  void _authChanged() {
    if (_keyStore != null && !_sameAccount(_keyStore!) ||
        _encryptionUserId != null && !_keyMatchesAccount) {
      _keyStore = null;
      _registeredId = _wrappedKey = null;
      _lastError = null;
      _legacy = false;
      lockEncryption();
    }
  }

  @override
  void dispose() {
    _auth.removeListener(_authChanged);
    super.dispose();
  }

  bool _sameAccount(SyncKeyStore store) => _auth.isAuthenticated &&
      _auth.userId == store.userId && _currentEncryptionSalt == store.salt;

  void _checkAccount(SyncKeyStore store, int revision) {
    if (!_sameAccount(store) || _encryptionRevision != revision) {
      throw StateError('Account or encryption changed during unlock');
    }
  }

  void _useKey(EncryptionService encryption, SyncKeyStore store) {
    _encryption = encryption;
    _encryptionUserId = store.userId;
    _encryptionSalt = store.salt;
    if (!_verifyingLegacy) EncryptionService.instance = encryption;
    _needsEncryptionPassword = false;
    _safeNotifyListeners();
  }

  // Check server state before creating anything. A missing key on this
  // device does not imply a new account. Errors must never trigger enrollment.
  Future<bool> prepareEncryption({String? confirmedAccount}) async {
    if (isUnlocked) return true;
    final userId = _auth.userId;
    if (!_auth.isAuthenticated || userId == null || _isSyncing || _verifyingLegacy) {
      return false;
    }
    final store = _keyStore = SyncKeyStore(userId, _currentEncryptionSalt);
    final revision = ++_encryptionRevision;
    _isSyncing = true;
    _lastError = null;
    _needsEncryptionPassword = false;
    _registeredId = _wrappedKey = _exportReceipt = null;
    _legacy = false;
    _setPhase(SyncPhase.preparing);
    try {
      final bound = await store.bindLocalData(confirmed: confirmedAccount == userId);
      _checkAccount(store, revision);
      if (!bound) {
        _lastError = 'different_sync_account';
        return false;
      }
      final response = await _auth.readWithRetry('/api/sync/key');
      _checkAccount(store, revision);
      if (response.statusCode != 200) {
        _lastError = 'key_lookup_http_${response.statusCode}';
        return false;
      }
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      EncryptionService? key;
      switch (data['mode']) {
        case 'empty':
          key = EncryptionService()..generateKey();
          await _register(store, revision, key, legacy: false);
        case 'legacy':
          _legacy = true;
        case 'local':
          final id = data['keyId'] as String;
          if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(id)) {
            throw const FormatException('Invalid sync key ID');
          }
          _registeredId = id;
          _legacy = data['legacy'] == true;
          _wrappedKey = data['wrappedKey'] as String?;
          try {
            key = await store.read(id);
          } catch (_) {
            // A damaged local copy can still be recovered from a backup.
            key = null;
          }
          _checkAccount(store, revision);
          if (data['resetPending'] == true) {
            await _resetRequest(store, revision, id);
          }
          if (key == null) {
            final previous = await store.activeId();
            if (previous != null && previous != id) _lastError = 'sync_key_conflict';
          }
        default:
          throw const FormatException('Unknown sync key mode');
      }
      _checkAccount(store, revision);
      if (key == null) {
        _needsEncryptionPassword = true;
        return false;
      }
      await _activate(store, revision, key);
      return true;
    } catch (_) {
      if (_sameAccount(store)) _lastError ??= 'key_unavailable';
      return false;
    } finally {
      _isSyncing = false;
      _safeNotifyListeners();
    }
  }

  Future<void> _register(SyncKeyStore store, int revision, EncryptionService key,
      {required bool legacy}) async {
    // Persist before the atomic claim, including when its response is lost.
    await store.save(key);
    _checkAccount(store, revision);
    final response = await _auth.authenticatedPost('/api/sync/key', {
      'keyId': key.keyId, 'legacy': legacy,
    }).timeout(const Duration(seconds: 15));
    _checkAccount(store, revision);
    if (response.statusCode != 200) {
      _lastError = 'key_registration_http_${response.statusCode}';
      throw StateError('Key registration failed');
    }
    _registeredId = key.keyId;
  }

  Future<void> _activate(SyncKeyStore store, int revision, EncryptionService key) async {
    final id = key.keyId;
    if (await store.needsUpload(id)) {
      _checkAccount(store, revision);
      await _db.queueNewSync();
      await store.finishReset(id);
    }
    _checkAccount(store, revision);
    await store.activate(id);
    _checkAccount(store, revision);
    _useKey(key, store);
  }

  Future<void> saveCloudArchive(String language) async {
    final store = _keyStore;
    if (store == null || _isSyncing || !_sameAccount(store) ||
        (_registeredId == null && !_legacy)) {
      throw StateError('Check the sync account first');
    }
    final revision = _encryptionRevision;
    _exportReceipt = null;
    _lastError = null;
    _isSyncing = true;
    try {
      final receipt = await downloadSyncArchive(_auth, language, _registeredId,
          _archiveDestination ?? createBackupDestinationProvider());
      _checkAccount(store, revision);
      _exportReceipt = receipt;
    } on ArchiveKeyChanged {
      _checkAccount(store, revision);
      lockEncryption();
      _lastError = 'sync_key_conflict';
      rethrow;
    } finally {
      _isSyncing = false;
      _safeNotifyListeners();
    }
  }

  String _takeReceipt() {
    final receipt = _exportReceipt;
    if (receipt == null) throw StateError('Save the encrypted cloud archive first');
    _exportReceipt = null;
    return receipt;
  }

  Future<void> startNewSync() async {
    final store = _keyStore;
    if (store == null || _isSyncing || !_sameAccount(store) || isUnlocked ||
        !_needsEncryptionPassword) {
      throw StateError('Sync account changed');
    }
    final receipt = _takeReceipt();
    final revision = ++_encryptionRevision;
    _isSyncing = true;
    _lastError = null;
    _setPhase(SyncPhase.preparing);
    try {
      final key = EncryptionService()..generateKey();
      await store.save(key);
      await store.markReset(key.keyId);
      await _resetRequest(store, revision, key.keyId, receipt: receipt);
      _registeredId = key.keyId;
      _wrappedKey = null;
      _legacy = false;
      await _activate(store, revision, key);
    } finally {
      _isSyncing = false;
      _safeNotifyListeners();
    }
    await forceFullSync();
  }

  Future<void> _resetRequest(SyncKeyStore store, int revision, String id,
      {String? receipt}) async {
    _checkAccount(store, revision);
    final response = await _auth.authenticatedPost('/api/sync/key/reset', {
      'expectedKeyId': _registeredId, 'keyId': id, 'exportReceipt': receipt,
    });
    _checkAccount(store, revision);
    _checkKeyConflict(response);
    if (response.statusCode != 200) throw StateError('Sync reset failed');
  }

  Future<void> setPasswordBackup(String? password) async {
    final store = _keyStore;
    if (!isUnlocked || store == null || _registeredId != _encryption.keyId) {
      throw StateError('Unlock sync first');
    }
    final revision = _encryptionRevision;
    if (hasPasswordBackup) _takeReceipt();
    final wrapped = password == null ? null :
        await (await store.passwordWrapper(password, _registeredId!)).encryptJson(store.backup(_encryption));
    _checkAccount(store, revision);
    final response = await _auth.authenticatedPost('/api/sync/key/backup', {
      'keyId': _registeredId, 'wrappedKey': wrapped,
      if (_wrappedKey == null) 'requireEmpty': true else 'expectedWrappedKey': _wrappedKey,
    }).timeout(const Duration(seconds: 15));
    _checkAccount(store, revision);
    _checkKeyConflict(response);
    if (response.statusCode != 200) throw StateError('Key backup failed');
    _wrappedKey = wrapped;
    _safeNotifyListeners();
  }

  Future<void> recoverAndSync(String password, {bool useOriginal = false}) async {
    final store = _keyStore;
    if (store == null || _isSyncing || !_sameAccount(store) || isUnlocked) {
      throw StateError('Sync account changed');
    }
    final revision = ++_encryptionRevision;
    _lastError = null;
    final wrapped = _wrappedKey;
    final id = _registeredId;
    EncryptionService key;
    if (wrapped != null && !useOriginal) {
      if (!wrapped.startsWith('con:v1:')) throw const FormatException('Invalid key backup');
      final wrapper = await store.passwordWrapper(password, id!);
      key = store.decode(await wrapper.decryptJson(wrapped));
    } else if (_legacy) {
      key = EncryptionService();
      await key.initializeWithPassword(password, store.salt);
    } else {
      throw StateError('Restore a backup containing the key');
    }
    _checkAccount(store, revision);
    if (id != null) {
      if (key.keyId != id) throw const FormatException('Incorrect key');
      await store.save(key);
      await _activate(store, revision, key);
      await forceFullSync();
      return;
    }

    // Existing password-derived accounts must decrypt their remote data
    // before retaining the derived key or enabling any uploads or sharing.
    _verifyingLegacy = true;
    _useKey(key, store);
    try {
      await syncOnOpen(forceFull: true);
      _checkAccount(store, revision);
      if (_lastError != null) throw StateError('Could not verify key');
      await _register(store, revision, key, legacy: true);
      await store.activate(key.keyId);
      _checkAccount(store, revision);
    } catch (_) {
      lockEncryption();
      rethrow;
    } finally {
      _verifyingLegacy = false;
    }
    _useKey(key, store);
    await syncSharedRecords?.call();
    _checkAccount(store, revision);
    await syncOnClose();
  }

  @visibleForTesting
  Future<void> initializeEncryption(String password) async {
    final store = SyncKeyStore(_auth.userId!, _currentEncryptionSalt);
    lockEncryption();
    final revision = _encryptionRevision;
    final key = EncryptionService();
    await key.initializeWithPassword(password, store.salt);
    _checkAccount(store, revision);
    _useKey(key, store);
  }

  void lockEncryption() {
    _exportReceipt = null;
    _encryptionUserId = _encryptionSalt = null;
    EncryptionService.instance = null;
    _encryptionRevision++;
    _encryption = EncryptionService();
    _needsEncryptionPassword = _auth.isAuthenticated;
    _safeNotifyListeners();
  }

  // Never negotiate uploads while locked or using a different identity.
  bool _requireEncryptionOrSkip() {
    if (_keyMatchesAccount) {
      _needsEncryptionPassword = false;
      return true;
    }
    // Once a different identity is observed, switching back also needs unlock.
    _encryptionUserId = _encryptionSalt = null;
    EncryptionService.instance = null;
    _needsEncryptionPassword = true;
    _safeNotifyListeners();
    return false;
  }

  void _checkSyncSession() {
    if (!_keyMatchesAccount || _syncRevision != _encryptionRevision) {
      if (!_keyMatchesAccount) _requireEncryptionOrSkip();
      throw StateError('Account or encryption changed during sync');
    }
  }

  Future<http.Response> _syncPost(String path, Map<String, dynamic> body) {
    _checkSyncSession();
    return _auth.authenticatedPost(path, body, syncKeyId: _registeredId);
  }

  Future<http.Response> _syncGet(String path) {
    _checkSyncSession();
    return _auth.authenticatedGet(path, syncKeyId: _registeredId);
  }

  void _checkKeyConflict(http.Response response) {
    if (response.statusCode != 409) return;
    final error = jsonDecode(response.body);
    if (error is! Map) return;
    if (error['slug'] == 'sync_sharing_key_required') {
      _lastError = 'sync_sharing_key_required';
      throw StateError(_lastError!);
    }
    if (error['slug'] != 'sync_key_conflict') return;
    lockEncryption();
    _lastError = 'sync_key_conflict';
    throw StateError(_lastError!);
  }

  void _checkResponse(http.Response response, String operation) {
    _checkSyncSession();
    _checkKeyConflict(response);
    if (response.statusCode != 200) {
      if (response.statusCode == 401) _lastError = 'sync_http_401';
      if (response.statusCode == 503) {
        try {
          final error = jsonDecode(response.body);
          if (error is Map && error['slug'] == 'storage_unavailable') {
            throw StateError('storage_unavailable');
          }
        } on FormatException {
          // Non-JSON storage responses retain the generic status below.
        }
      }
      throw StateError('Sync $operation failed (${response.statusCode})');
    }
  }

  // Sync on app open
  Future<void> syncOnOpen({bool forceFull = false}) async {
    if (!_auth.isAuthenticated || _isSyncing) return;
    if (!_requireEncryptionOrSkip()) return;

    _isSyncing = true;
    _syncRevision = _encryptionRevision;
    _lastError = null;
    _setPhase(SyncPhase.preparing);

    try {
      // Get local sync index
      final localIndex = forceFull
          ? SyncIndex(lastSyncTimestamp: 0)
          : await _db.getSyncIndex() ?? SyncIndex();

      // Fetch remote updates
      final response = await _syncPost('/api/sync/updates', {
        'lastSyncVersion': localIndex.lastSyncTimestamp,
      });

      _checkResponse(response, 'updates');
      final data = jsonDecode(response.body);
      _readBatching(data['batching']);
      final updates = (data['entries'] as List).map((e) => _SyncEntry.fromJson(e));
      final entries = updates.where((e) => e.blobType != _recordingBlobType).toList();
      if (_verifyingLegacy && entries.isNotEmpty && entries.first.isDeleted) {
        // Verify a live blob before applying any unauthenticated deletions.
        final live = entries.indexWhere((e) => !e.isDeleted);
        if (live > 0) entries.insert(0, entries.removeAt(live));
      }
      if (_verifyingLegacy && !entries.any((e) => !e.isDeleted)) {
        // An interrupted recording upload may only have committed audio.
        final chunk = updates.where((e) => !e.isDeleted).firstOrNull;
        if (chunk != null) {
          final url = await _syncGet('/api/sync/download/$_recordingBlobType/${chunk.blobId}');
          _checkResponse(url, 'recording download URL');
          final blob = await _http.get(Uri.parse(jsonDecode(url.body)['downloadUrl']));
          _checkResponse(blob, 'recording download');
          await _encryption.decryptBytes(blob.bodyBytes);
        } else {
          final sharing = await _syncGet('/api/sharing');
          _checkResponse(sharing, 'sharing');
          final state = jsonDecode(sharing.body);
          final sample = state['preferences'] ?? (state['keys'] as Map).values.first;
          await _encryption.decryptJson(sample);
        }
        _checkSyncSession();
      }
      _setPhase(SyncPhase.downloading, entries.length);

      final prefetched = <_SyncEntry, ({String? data, String? downloadUrl})>{};

      // Download and apply each updated blob
      for (var i = 0; i < entries.length; i++) {
        final entry = entries[i];
        if (_hasBatching &&
            _metadataTypes.contains(entry.blobType) &&
            !entry.isDeleted &&
            !prefetched.containsKey(entry)) {
          prefetched.addAll(await _prefetchMetadata(entries.sublist(
              i, (i + _batchEntries).clamp(0, entries.length))));
        }
        final payload = prefetched.remove(entry);
        await _downloadAndApplyBlob(entry,
            encryptedData: payload?.data, downloadUrl: payload?.downloadUrl);
        _checkSyncSession();
        _completeItem();
      }

      _setPhase(SyncPhase.finishing);

      // Update local sync index
      localIndex.lastSyncTimestamp = data['latestVersion'];
      localIndex.updatedAt = DateTime.now();
      _checkSyncSession();
      await _db.saveSyncIndex(localIndex);
      _checkSyncSession();

      if (!_verifyingLegacy) await syncSharedRecords?.call();
      _lastSyncTime = DateTime.now();
    } catch (e) {
      _lastError ??= e.toString();
      debugPrint('Sync on open error: $e');
    } finally {
      _phaseWatch.stop();
      _isSyncing = false;
      _safeNotifyListeners();
    }
  }

  // Sync on app close - upload pending changes
  Future<void> syncOnClose() async {
    if (!_auth.isAuthenticated || _isSyncing || _verifyingLegacy) return;
    if (!_requireEncryptionOrSkip()) return;

    _isSyncing = true;
    _syncRevision = _encryptionRevision;
    _lastError = null;
    _setPhase(SyncPhase.preparing);

    try {
      final pendingChanges = await _db.getPendingChanges();
      if (pendingChanges.isEmpty) return;

      // Capture the newest snapshot and every row ID before network awaits.
      // Downloaded remote data may already have replaced the current DB row.
      final metadata = <(String, String), PendingChange>{};
      final metadataIds = <(String, String), List<String>>{};
      for (final change in pendingChanges) {
        if (!_metadataTypes.contains(change.entityType)) continue;
        final key = (change.entityType, change.entityId);
        metadata[key] = change;
        (metadataIds[key] ??= []).add(change.id);
      }
      final eventChanges =
          pendingChanges.where((c) => c.entityType == 'event').toList();

      // Group events by month and upload month blobs
      final eventMonths = eventChanges.map((c) {
        final event = Event.fromJson(c.data);
        return event.monthKey;
      }).toSet();

      _setPhase(SyncPhase.uploading, metadata.length + eventMonths.length + 1);

      final syncedIds = <String>[];
      await _uploadMetadata(metadata, metadataIds, syncedIds);
      _checkSyncSession();

      for (final monthKey in eventMonths) {
        if (await _uploadEventMonthBlob(monthKey)) {
          syncedIds.addAll(eventChanges.where((c) {
            final event = Event.fromJson(c.data);
            return event.monthKey == monthKey;
          }).map((c) => c.id));
          _completeItem();
        }
      }

      // Upload sync index
      _checkSyncSession();
      if (!await _uploadSyncIndex()) return;
      _completeItem();
      _setPhase(SyncPhase.finishing);

      // Mark changes as synced
      _checkSyncSession();
      await _db.markChangesSynced(syncedIds);
      _checkSyncSession();
      await _db.clearSyncedChanges();
      _checkSyncSession();

      if (_lastError == null) _lastSyncTime = DateTime.now();
    } catch (e) {
      _lastError ??= e.toString();
      debugPrint('Sync on close error: $e');
    } finally {
      _phaseWatch.stop();
      _isSyncing = false;
      _safeNotifyListeners();
    }
  }

  Future<void> _uploadMetadata(Map<(String, String), PendingChange> changes,
      Map<(String, String), List<String>> ids, List<String> syncedIds) async {
    final batch = <Map<String, dynamic>>[];
    var batchBytes = 0;

    void acknowledge(Map<String, dynamic> entry) {
      syncedIds.addAll(ids[(entry['blobType'], entry['blobId'])]!);
      _completeItem();
    }

    Future<void> flush() async {
      if (batch.isEmpty) return;
      if (_hasBatching && _canUploadPacks) {
        final response =
            await _syncPost('/api/sync/upload/batch', {'entries': batch});
        if (_unsupportedBatch(response)) {
          _canUploadPacks = false;
        } else {
          // An uncertain or partial commit must retain every pending row.
          _checkResponse(response, 'batch upload');
          for (final entry in batch) {
            acknowledge(entry);
          }
          batch.clear();
          batchBytes = 0;
          return;
        }
      }
      for (final entry in batch) {
        if (await _uploadMetadataBlob(entry)) acknowledge(entry);
      }
      batch.clear();
      batchBytes = 0;
    }

    for (final change in changes.values) {
      final plain = jsonEncode(change.data);
      final encrypted = await _encryption.encryptString(plain);
      _checkSyncSession();
      final entry = <String, dynamic>{
        'blobType': change.entityType,
        'blobId': change.entityId,
        'checksum': _encryption.calculateChecksum(plain),
        'isDeleted': change.data['isDeleted'] == true,
        'data': encrypted,
      };
      final size = utf8.encode(encrypted).length;
      if (!_hasBatching || !_canUploadPacks || size > _batchBytes) {
        await flush();
        if (await _uploadMetadataBlob(entry)) acknowledge(entry);
        continue;
      }
      if (batch.length == _batchEntries || batchBytes + size > _batchBytes) {
        await flush();
      }
      batch.add(entry);
      batchBytes += size;
    }
    await flush();
  }

  Future<bool> _uploadMetadataBlob(Map<String, dynamic> entry) async {
    try {
      final metadata = Map<String, dynamic>.from(entry)..remove('data');
      await _uploadBlob(metadata, utf8.encode(entry['data'] as String));
      return true;
    } catch (e) {
      _lastError ??= e.toString();
      return false;
    }
  }

  Future<void> _uploadBlob(Map<String, dynamic> metadata, List<int> encrypted) async {
    final upload = await _syncPost('/api/sync/upload', {
      'blobType': metadata['blobType'],
      'blobId': metadata['blobId'],
      'checksum': metadata['checksum'],
      'expectedVersion': 0,
    });
    _checkResponse(upload, 'upload URL');
    final target = jsonDecode(upload.body);
    final url = Uri.parse(target['uploadUrl']);
    // Replaying the same bytes to the same signed PUT is idempotent.
    // A commit whose response was lost must instead be reconciled on resume.
    for (var attempt = 0; ; attempt++) {
      _checkSyncSession();
      try {
        final put = await _http.put(url,
            headers: {'Content-Type': 'application/octet-stream'}, body: encrypted);
        _checkResponse(put, 'blob upload');
        break;
      } on http.ClientException {
        if (attempt == 2) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 250 << attempt));
      }
    }
    final commit = await _syncPost('/api/sync/commit', {
      ...metadata,
      's3Key': target['s3Key'],
      'size': encrypted.length,
    });
    _checkResponse(commit, 'commit');
  }

  Future<bool> _uploadJson(String type, String id, Map<String, dynamic> data) async {
    final plain = jsonEncode(data);
    return _uploadMetadataBlob({
      'blobType': type,
      'blobId': id,
      'checksum': _encryption.calculateChecksum(plain),
      'isDeleted': false,
      'data': await _encryption.encryptString(plain),
    });
  }

  Future<Map<_SyncEntry, ({String? data, String? downloadUrl})>>
      _prefetchMetadata(List<_SyncEntry> entries) async {
    final result = <_SyncEntry, ({String? data, String? downloadUrl})>{};
    if (!_hasBatching) return result;
    final batch = entries
        .where((entry) =>
            _metadataTypes.contains(entry.blobType) && !entry.isDeleted)
        .toList();
    final response = await _syncPost('/api/sync/download/batch', {
      'entries': batch
          .map((entry) => {
                'blobType': entry.blobType,
                'blobId': entry.blobId,
              })
          .toList(),
    });
    if (_unsupportedBatch(response)) {
      _batchEntries = 0;
      return result;
    }
    _checkResponse(response, 'batch download');
    final downloaded = jsonDecode(response.body)['entries'] as List;
    for (final entry in batch) {
      final payload = downloaded.singleWhere((item) =>
          item['blobType'] == entry.blobType && item['blobId'] == entry.blobId);
      if (payload['isDeleted'] == true) {
        entry.isDeleted = true;
      } else if (payload['data'] is String) {
        result[entry] = (data: payload['data'] as String, downloadUrl: null);
      } else {
        result[entry] =
            (data: null, downloadUrl: payload['downloadUrl'] as String);
      }
    }
    return result;
  }

  Future<bool> _uploadEventMonthBlob(String monthKey) async {
    try {
      final events =
          await _db.getEvents(monthKey: monthKey, includeDeleted: true);
      final recordings = events
          .expand((event) => event.files)
          .where((file) => file.isRecording)
          .toList();
      final committedChunks = <String, Map<String, dynamic>>{};
      if (recordings.isNotEmpty) {
        final response = await _syncGet('/api/sync/all');
        _checkResponse(response, 'recording metadata');
        for (final entry in jsonDecode(response.body) as List) {
          if (entry['blobType'] == _recordingBlobType) {
            committedChunks[entry['blobId'] as String] =
                Map<String, dynamic>.from(entry as Map);
          }
        }
      }
      for (final file in recordings) {
        await _uploadRecording(file, committedChunks);
      }
      final monthlyEvents = MonthlyEvents(monthKey: monthKey, events: events);

      return await _uploadJson('event_month', monthKey, monthlyEvents.toJson());
    } catch (e) {
      _lastError ??= e.toString();
      return false;
    }
  }

  Future<bool> _uploadSyncIndex() async {
    final index = await _db.getSyncIndex() ?? SyncIndex();
    return _uploadJson('index', 'main', index.toJson());
  }

  void _validateRecordingMetadata(AttachedFile file) {
    if (!isSafeRecordingId(file.id) ||
        file.size <= wavHeaderLength ||
        file.size > BackupSafetyLimits.maxRecordingBytes ||
        file.size % WavFormat.standard.blockAlign != 0 ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(file.sha256 ?? '')) {
      throw FormatException('Invalid recording metadata: ${file.id}');
    }
  }

  String _recordingChunkId(AttachedFile file, int index) =>
      '${file.id}_${file.sha256}_$index';

  // Coalesce small source chunks without ever reading a whole recording.
  Stream<Uint8List> _recordingChunks(String id) async* {
    var buffer = Uint8List(_recordingChunkBytes);
    var used = 0;
    await for (final source in _recordings.openReadStream(id)) {
      var offset = 0;
      while (offset < source.length) {
        final count = (source.length - offset).clamp(0, buffer.length - used);
        buffer.setRange(used, used + count, source, offset);
        used += count;
        offset += count;
        if (used == buffer.length) {
          yield buffer;
          buffer = Uint8List(_recordingChunkBytes);
          used = 0;
        }
      }
    }
    if (used > 0) yield Uint8List.sublistView(buffer, 0, used);
  }

  void _validateWavHeader(AttachedFile file, List<int> bytes) {
    final expected = WavHeader.build(dataLength: file.size - wavHeaderLength);
    if (bytes.length < wavHeaderLength ||
        !listEquals(bytes.sublist(0, wavHeaderLength), expected)) {
      throw FormatException('Invalid WAV header: ${file.id}');
    }
  }

  Future<void> _verifyLocalRecording(AttachedFile file) async {
    _validateRecordingMetadata(file);
    if (!await _recordings.exists(file.id)) {
      throw StateError('Recording is missing on this device: ${file.id}');
    }
    final info = await hashWavStream(_recordings.openReadStream(file.id),
        dataLength: file.size - wavHeaderLength);
    if (info.sizeBytes != file.size || info.sha256Hex != file.sha256) {
      throw StateError('Recording size/checksum conflict: ${file.id}');
    }
    _validateWavHeader(file, await _recordingChunks(file.id).first);
  }

  Future<void> _uploadRecording(AttachedFile file,
      Map<String, Map<String, dynamic>> committedChunks) async {
    await _verifyLocalRecording(file);
    _setRecordingProgress(0, (file.size / _recordingChunkBytes).ceil());
    try {
      var index = 0;
      await for (final chunk in _recordingChunks(file.id)) {
        final blobId = _recordingChunkId(file, index++);
        final committed = committedChunks[blobId];
        // IDs authenticate the full WAV SHA; committed size checks the exact
        // v1 envelope length. Reuse current-user chunks when only story text changes.
        if (committed != null &&
            committed['isDeleted'] != true &&
            committed['size'] == chunk.length + 35) {
          _setRecordingProgress(index, _totalRecordingChunks);
          continue;
        }
        final encrypted = await _encryption.encryptBytes(chunk);
        await _uploadBlob({
          'blobType': _recordingBlobType,
          'blobId': blobId,
          'checksum': file.sha256,
          'isDeleted': false,
        }, encrypted);
        _setRecordingProgress(index, _totalRecordingChunks);
      }
    } finally {
      _setRecordingProgress(0, 0);
    }
  }

  Future<void> _downloadRecording(AttachedFile file) async {
    _checkSyncSession();
    _validateRecordingMetadata(file);
    if (await _recordings.exists(file.id)) {
      await _verifyLocalRecording(file);
      return;
    }
    final stagingId = const Uuid().v4();
    _checkSyncSession();
    await _recordings.beginRecording(stagingId);
    try {
      _setRecordingProgress(0, (file.size / _recordingChunkBytes).ceil());
      for (var index = 0; index * _recordingChunkBytes < file.size; index++) {
        final response = await _syncGet(
            '/api/sync/download/$_recordingBlobType/${_recordingChunkId(file, index)}');
        _checkResponse(response, 'recording download URL');
        final download = await _http.send(http.Request(
            'GET', Uri.parse(jsonDecode(response.body)['downloadUrl'])));
        _checkSyncSession();
        if (download.statusCode != 200) {
          throw StateError(
              'Recording download failed (${download.statusCode})');
        }
        final expectedSize = (file.size - index * _recordingChunkBytes)
            .clamp(0, _recordingChunkBytes);
        final encrypted = BytesBuilder(copy: false);
        await for (final bytes in download.stream) {
          // v1 envelope adds seven prefix bytes, a 12-byte nonce and 16-byte tag.
          if (encrypted.length + bytes.length > expectedSize + 35) {
            throw const FormatException('Oversized encrypted recording chunk');
          }
          encrypted.add(bytes);
        }
        _checkSyncSession();
        final payload = encrypted.takeBytes();
        if (payload.length != expectedSize + 35 ||
            utf8.decode(payload.sublist(0, 7), allowMalformed: true) !=
                'con:v1:') {
          throw const FormatException('Invalid authenticated recording chunk');
        }
        final plain = await _encryption.decryptBytes(payload);
        _checkSyncSession();
        if (plain.length != expectedSize) {
          throw const FormatException('Invalid recording chunk length');
        }
        if (index == 0) _validateWavHeader(file, plain);
        await _recordings.appendChunk(stagingId,
            index == 0 ? Uint8List.sublistView(plain, wavHeaderLength) : plain);
        _setRecordingProgress(index + 1, _totalRecordingChunks);
      }
      _checkSyncSession();
      final result = await _recordings.finalizeRecording(stagingId);
      if (result.sizeBytes != file.size || result.sha256Hex != file.sha256) {
        throw StateError('Recording checksum mismatch: ${file.id}');
      }
      // The staging ID is a new transient import, never a user's original.
      // Original bytes are written only after all chunks/header/hash verify.
      // Another tab/restore may have saved this ID while the network awaited.
      if (await _recordings.exists(file.id)) {
        await _verifyLocalRecording(file);
        return;
      }
      final adapter = DatabaseBackupAdapter(
          databaseService: _db, recordingStore: _recordings);
      _checkSyncSession();
      try {
        await adapter.storeVerifiedRecordingStream(
            file.id, _recordings.openReadStream(stagingId),
            sha256Hex: result.sha256Hex);
      } catch (_) {
        await _recordings.delete(file.id); // incomplete new import only
        rethrow;
      }
    } finally {
      _setRecordingProgress(0, 0);
      await _recordings.delete(stagingId);
    }
  }

  Future<void> _downloadAndApplyBlob(_SyncEntry entry,
      {String? encryptedData, String? downloadUrl}) async {
    _checkSyncSession();
    // Audio is fetched only through its authenticated story metadata, so
    // orphan chunks from an interrupted upload do not become local recordings.
    if (entry.blobType == _recordingBlobType) return;
    if (entry.isDeleted) {
      switch (entry.blobType) {
        case 'person':
          final person = await _db.getPerson(entry.blobId);
          if (person != null) {
            _checkSyncSession();
            await _db.savePerson(person.copyWith(isDeleted: true),
                recordPendingChange: false);
          }
          break;
        case 'place':
          final place = await _db.getPlace(entry.blobId);
          if (place != null) {
            _checkSyncSession();
            await _db.savePlace(place.copyWith(isDeleted: true),
                recordPendingChange: false);
          }
          break;
        case 'object':
          final object = await _db.getObject(entry.blobId);
          if (object != null) {
            _checkSyncSession();
            await _db.saveObject(object.copyWith(isDeleted: true),
                recordPendingChange: false);
          }
          break;
        case 'connection':
          final connection = await _db.getConnection(entry.blobId);
          if (connection != null) {
            _checkSyncSession();
            await _db.saveConnection(connection.copyWith(isDeleted: true),
                recordPendingChange: false);
          }
          break;
        case 'event_month':
          final events = await _db.getEvents(monthKey: entry.blobId);
          _checkSyncSession();
          await _db.bulkSaveEvents(
              events.map((event) => event.copyWith(isDeleted: true)).toList());
          break;
        case 'index':
          break; // A deleted remote index does not delete this device's cursor.
        default:
          throw UnsupportedError(
              'Unsupported sync blob type: ${entry.blobType}');
      }
      return;
    }
    if (encryptedData == null) {
      if (downloadUrl == null) {
        final response = await _syncGet(
            '/api/sync/download/${entry.blobType}/${entry.blobId}');
        _checkResponse(response, 'download');
        downloadUrl = jsonDecode(response.body)['downloadUrl'] as String;
      }
      final blobResponse = await _http.get(Uri.parse(downloadUrl));
      _checkResponse(blobResponse, 'blob download');
      encryptedData = blobResponse.body;
    }
    // Same guarantee as above: encryption is always initialized here.
    final jsonData = await _encryption.decryptString(encryptedData);
    _checkSyncSession();

    final parsedData = jsonDecode(jsonData);

    switch (entry.blobType) {
      // recordPendingChange: false on every case below - this data just
      // came FROM the backend, so re-queuing it as a pending change would
      // upload it straight back next sync (see DatabaseService.savePerson's
      // doc comment).
      case 'person':
        final person = Person.fromJson(parsedData);
        await _db.savePerson(person, recordPendingChange: false);
        break;
      case 'place':
        final place = Place.fromJson(parsedData);
        await _db.savePlace(place, recordPendingChange: false);
        break;
      case 'object':
        final object = EventObject.fromJson(parsedData);
        await _db.saveObject(object, recordPendingChange: false);
        break;
      case 'connection':
        final connection = Connection.fromJson(parsedData);
        await _db.saveConnection(connection, recordPendingChange: false);
        break;
      case 'event_month':
        final monthlyEvents = MonthlyEvents.fromJson(parsedData);
        for (final event in monthlyEvents.events) {
          for (final file in event.files.where((file) => file.isRecording)) {
            await _downloadRecording(file);
          }
        }
        _checkSyncSession();
        await _db.bulkSaveEvents(monthlyEvents.events);
        for (final event in monthlyEvents.events) {
          for (final file in event.files.where((file) => file.isRecording)) {
            final recording = await _db.getLocalRecording(file.id);
            if (recording != null) {
              _checkSyncSession();
              await _db
                  .saveLocalRecording(recording.copyWith(eventId: event.id));
            }
          }
        }
        break;
      case 'index':
        final index = SyncIndex.fromJson(parsedData);
        // A remote device's cursor cannot acknowledge this device's downloads.
        index.lastSyncTimestamp =
            (await _db.getSyncIndex())?.lastSyncTimestamp ?? 0;
        _checkSyncSession();
        await _db.saveSyncIndex(index);
        break;
      default:
        throw UnsupportedError('Unsupported sync blob type: ${entry.blobType}');
    }
  }

  // Force full sync
  Future<void> forceFullSync() async {
    if (!_auth.isAuthenticated || _isSyncing) return;
    if (!_requireEncryptionOrSkip()) return;

    final revision = _encryptionRevision;
    // Request all updates without changing the persisted cursor until success.
    await syncOnOpen(forceFull: true);
    if (_lastError == null &&
        _keyMatchesAccount &&
        revision == _encryptionRevision) {
      await syncOnClose();
    }
  }

}

// Internal sync entry class
class _SyncEntry {
  final String blobType;
  final String blobId;
  final String s3Key;
  final int version;
  bool isDeleted;

  _SyncEntry({
    required this.blobType,
    required this.blobId,
    required this.s3Key,
    required this.version,
    required this.isDeleted,
  });

  factory _SyncEntry.fromJson(Map<String, dynamic> json) => _SyncEntry(
        blobType: json['blobType'],
        blobId: json['blobId'],
        s3Key: json['s3Key'],
        version: json['version'],
        isDeleted: json['isDeleted'] ?? false,
      );
}
