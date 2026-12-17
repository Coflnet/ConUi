import 'dart:async';

import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart' as fp;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/database_service.dart';
import '../services/recording_file_store.dart';
import '../services/sync_key_store.dart';
import 'backup_destination.dart';
import 'backup_encryption.dart';
import 'backup_exceptions.dart';
import 'backup_format.dart';
import 'backup_manifest.dart';
import 'backup_progress.dart';
import 'backup_restore_result.dart';
import 'backup_restorer.dart';
import 'backup_writer.dart';
import 'database_backup_adapter.dart';
import 'sync_archive_restore.dart';

/// What one recording's file (WAV in a story's attachments) looks like to
/// the "this backup will include" preview, before anything is written.
class BackupPlan {
  final Map<String, int> counts;
  final int recordingCount;
  final int recordingBytes;
  final int missingAudioCount;
  final String? syncKeyId;
  bool get includesSyncKey => syncKeyId != null;

  const BackupPlan({
    required this.counts,
    required this.recordingCount,
    required this.recordingBytes,
    required this.missingAudioCount,
    this.syncKeyId,
  });
}

sealed class BackupCreateOutcome {
  const BackupCreateOutcome();
}

class BackupCreateSuccess extends BackupCreateOutcome {
  final BackupManifest manifest;
  final BackupSaveLocation location;
  const BackupCreateSuccess({required this.manifest, required this.location});
}

class BackupCreateCancelled extends BackupCreateOutcome {
  const BackupCreateCancelled();
}

class BackupCreateFailed extends BackupCreateOutcome {
  final String message;
  const BackupCreateFailed(this.message);
}

/// A backup file the user picked, kept re-openable via [open] rather than
/// as a single already-opened [InputStream]. [InputStream] is a stateful,
/// position-advancing reader (see InputMemoryStream/InputFileStream in
/// package:archive); a restore always reads the archive twice - once to
/// preview it, once to apply it - and each read must start from the very
/// beginning, which a single shared stream instance can't do once it's
/// partially consumed. [open] is cheap to call more than once: on native
/// it's a fresh file handle at the file's start; on web it's a fresh view
/// over bytes already held in memory.
class PickedBackupFile {
  final InputStream Function() open;
  final BackupEncryption? _encryption;
  final SyncArchive? _archive;
  final SyncArchiveSnapshot? _snapshot;

  const PickedBackupFile(this.open)
    : _encryption = null, _archive = null, _snapshot = null;
  PickedBackupFile._unlocked(this.open, this._encryption)
    : _archive = null, _snapshot = null;
  PickedBackupFile._cloud(this.open, this._archive, this._snapshot)
    : _encryption = null;

  bool get isCloudArchive => _archive != null;

  bool get requiresPassword {
    if (isCloudArchive) return _snapshot == null;
    if (_encryption != null) return false;
    final input = open();
    try {
      return BackupEncryption.matches(input);
    } finally {
      input.closeSync();
    }
  }

  Future<PickedBackupFile> unlock(String password) async {
    final input = open();
    try {
      final archive = _archive;
      if (archive != null) {
        final snapshot = await archive.unlockWithCredential(input, password);
        return PickedBackupFile._cloud(open, archive, snapshot);
      }
      final encryption = await BackupEncryption.unlock(password, input);
      return PickedBackupFile._unlocked(open, encryption);
    } finally {
      await input.close();
    }
  }
}

/// Top-level orchestration for the backup/restore feature: wires the pure
/// [BackupWriter]/[BackupRestorer] to the real database and recording
/// store (via [DatabaseBackupAdapter]) and to a platform-appropriate save
/// destination / file picker. This is what the settings screen (and the
/// backup/restore flow widgets under lib/backup/) call - none of them talk
/// to BackupWriter/BackupRestorer/DatabaseBackupAdapter directly.
class BackupService {
  final DatabaseService databaseService;
  final RecordingFileStore recordingStore;

  /// Overridable so tests can supply a destination backed by a temp
  /// directory instead of a real file_picker/path_provider platform
  /// channel - production code never passes this and gets the real
  /// platform-appropriate provider (see backup_destination.dart).
  final BackupDestinationProvider Function() _destinationProviderFactory;

  BackupService({
    required this.databaseService,
    RecordingFileStore? recordingStore,
    BackupDestinationProvider Function()? destinationProviderFactory,
  })  : recordingStore = recordingStore ?? createRecordingFileStore(),
        _destinationProviderFactory =
            destinationProviderFactory ?? createBackupDestinationProvider;

  /// Above this (very roughly estimated) total recording size, creating a
  /// backup on web is worth warning about first - see backup_writer.dart's
  /// doc comment and the final report for why web can't avoid building the
  /// whole archive in memory. Chosen so a typical phone/laptop browser tab
  /// (which can usually hold at least a low number of GB before the tab is
  /// at risk) still has comfortable headroom over the backup's peak memory
  /// (roughly: archive size + one recording's bytes transiently).
  static const int webSizeWarnThresholdBytes = 300 * 1024 * 1024; // 300 MB

  static const String _lastBackupAtPrefKey = 'backup_last_success_at';

  DatabaseBackupAdapter get _adapter =>
      DatabaseBackupAdapter(databaseService: databaseService, recordingStore: recordingStore);

  // ---------------- Create backup ----------------

  /// What a backup would contain right now, without writing anything -
  /// drives the "this backup will include..." confirmation before the user
  /// commits to creating one.
  Future<BackupPlan> planBackup() async {
    final adapter = _adapter;
    final counts = <String, int>{};
    final referencedIds = <String>{};

    for (final table in backupEntityTables) {
      var count = 0;
      await for (final record in adapter.readTable(table)) {
        count++;
        if (table == 'events') {
          final files = record.data['files'];
          if (files is List) {
            for (final f in files) {
              if (f is Map && f['kind'] == 'recording' && f['id'] is String) {
                referencedIds.add(f['id'] as String);
              }
            }
          }
        }
      }
      counts[table] = count;
    }

    final deviceIds = (await recordingStore.listIds()).toSet();
    var recordingBytes = 0;
    for (final id in deviceIds) {
      recordingBytes += await recordingStore.size(id);
    }
    final missingAudioCount = referencedIds.difference(deviceIds).length;

    return BackupPlan(
      counts: counts,
      recordingCount: deviceIds.length,
      recordingBytes: recordingBytes,
      missingAudioCount: missingAudioCount,
      syncKeyId: (await SyncKeyStore.exportKey())?['keyId'],
    );
  }

  /// Creates a backup end to end: picks/prepares a destination, streams the
  /// archive, verifies it by reading it back, and only then commits it
  /// (renames into place on native, triggers a download on web). Returns
  /// [BackupCreateCancelled] if the user cancelled a desktop save dialog or
  /// [isCancelled] reported a cancellation mid-write - either way, no
  /// partial file is left behind.
  Future<BackupCreateOutcome> createBackup({
    String? password,
    BackupPlan? plan,
    BackupProgressCallback? onProgress,
    BackupCancelCheck? isCancelled,
  }) async {
    final target = await _destinationProviderFactory().prepareTarget(
        _suggestedFileName(DateTime.now(), encrypted: password != null));
    if (target == null) return const BackupCreateCancelled();

    try {
      final syncKey = await SyncKeyStore.exportKey();
      if (plan != null && plan.syncKeyId != syncKey?['keyId']) {
        throw StateError('Sync key changed since backup preview');
      }
      final encryption = password == null ? null : await BackupEncryption.create(password);
      final output = encryption?.wrapOutput(target.output) ?? target.output;
      final result = await BackupWriter().write(
        source: _adapter,
        output: output,
        syncKey: syncKey,
        isCancelled: isCancelled,
        onProgress: onProgress,
      );

      if (encryption != null) await output.close();
      await target.finish();
      onProgress?.call(const BackupProgress(phase: BackupPhase.verifying));
      final verifyInput = await target.openForVerification();
      final problems = await _withVerifiedInput(
        verifyInput,
        encryption,
        BackupRestorer().verify,
        isCancelled: isCancelled,
      );
      if (problems.isNotEmpty) {
        await target.abort();
        return BackupCreateFailed(
            'The backup did not verify correctly and was discarded:\n${problems.join('\n')}');
      }

      final location = await target.commit();
      await _recordLastBackupAt(result.manifest.createdAt);
      return BackupCreateSuccess(manifest: result.manifest, location: location);
    } on BackupCancelledException {
      await target.abort();
      return const BackupCreateCancelled();
    } catch (e) {
      await target.abort();
      return BackupCreateFailed(e.toString());
    }
  }

  String _suggestedFileName(DateTime now, {required bool encrypted}) {
    String two(int v) => v.toString().padLeft(2, '0');
    final extension = encrypted ? BackupEncryption.extension : 'zip';
    return 'relationship-manager-backup-${now.year}-${two(now.month)}-${two(now.day)}-'
        '${two(now.hour)}${two(now.minute)}.$extension';
  }

  // ---------------- Restore ----------------

  /// Lets the user pick a backup file. Returns null if they cancelled.
  /// Reads the WHOLE file into memory on web (file_picker's only option
  /// there for local files); streams from disk on native.
  ///
  /// On Android/iOS, file_picker copies the picked document into this app's
  /// own cache directory first (SAF/`UIDocumentPickerViewController` results
  /// often aren't a plain filesystem path the Dart side can open directly),
  /// and [path] below is that COPY, not the original - streaming from it is
  /// still memory-safe (it's a real file either way), but the copy itself
  /// is this app's responsibility to clean up; see [clearPickedFileCache],
  /// which RestoreScreen calls once it's done with a restore attempt.
  ///
  /// Returns a re-openable [PickedBackupFile] rather than a single
  /// [InputStream]: an [InputStream] is a stateful, position-advancing
  /// reader, and both [previewRestore] and [applyRestore] need to read the
  /// archive from the very start independently (a restore always previews
  /// before applying) - reusing one partially-read stream for the second
  /// read corrupted it (see the final report for how this was caught).
  Future<PickedBackupFile?> pickBackupFile() async {
    // Platform pickers may not know the MIME type for .conbackup.
    final file = await fp.FilePicker.pickFile();
    if (file == null) return null;
    if (kIsWeb) {
      final bytes = await file.readAsBytes();
      return PickedBackupFile(() => InputMemoryStream(bytes));
    }
    final path = file.path;
    if (path == null) {
      throw StateError('The picked file had no path available.');
    }
    return PickedBackupFile(() => InputFileStream(path));
  }

  /// Deletes whatever cache copy file_picker made of a file picked via
  /// [pickBackupFile] (see its doc comment) - harmless to call even if
  /// nothing needs clearing (no file was ever picked, or this platform
  /// doesn't make a cache copy in the first place). Best-effort: a failure
  /// here (e.g. the platform channel rejects it) must never stop
  /// RestoreScreen from finishing/closing over what is, at worst, a stray
  /// temp file - so this swallows rather than propagates.
  Future<void> clearPickedFileCache() async {
    try {
      await fp.FilePicker.clearTemporaryFiles();
    } catch (_) {
      // Best-effort - see doc comment above.
    }
  }

  /// Detects a cloud ZIP and tries the original key when this device has it.
  Future<PickedBackupFile> prepareRestore(PickedBackupFile picked) async {
    if (picked.requiresPassword || picked.isCloudArchive || picked._encryption != null) {
      return picked;
    }
    final input = picked.open();
    try {
      final archive = SyncArchive.inspect(input);
      if (archive == null) return picked;
      final key = await archive.readDeviceKey();
      final snapshot = key == null ? null : await archive.unlock(input, key);
      return PickedBackupFile._cloud(picked.open, archive, snapshot);
    } finally {
      await input.close();
    }
  }

  /// Parses and validates [picked] far enough to show the user what it
  /// contains, without writing anything. Throws a [BackupRestoreException]
  /// subtype if the archive is unreadable/unsupported/corrupt.
  BackupPreview previewRestore(PickedBackupFile picked) {
    if (picked.isCloudArchive) {
      final snapshot = picked._snapshot;
      if (snapshot == null) throw const BackupPasswordException();
      return BackupPreview(manifest: snapshot.manifest);
    }
    final input = picked.open();
    try {
      return BackupRestorer().preview(picked._encryption?.wrapInput(input) ?? input);
    } finally {
      input.closeSync();
    }
  }

  /// Merges [picked]'s contents into local storage - see
  /// BackupDataSink.applyEntityRestore's doc comment for the atomicity and
  /// ordering guarantees.
  Future<RestoreResult> applyRestore(
    PickedBackupFile picked, {
    BackupProgressCallback? onProgress,
    BackupCancelCheck? isCancelled,
  }) {
    if (picked.isCloudArchive) {
      final snapshot = picked._snapshot;
      if (snapshot == null) throw const BackupPasswordException();
      return _withVerifiedInput(
        picked.open(), null,
        (input) => snapshot.apply(input, _adapter,
            onProgress: onProgress, isCancelled: isCancelled),
      );
    }
    if (picked._encryption != null) {
      onProgress?.call(const BackupProgress(phase: BackupPhase.verifying));
    }
    return _withVerifiedInput(
      picked.open(),
      picked._encryption,
      (input) => BackupRestorer().apply(input, _adapter,
          importSyncKey: SyncKeyStore.importKey,
          onProgress: onProgress,
          isCancelled: isCancelled),
      isCancelled: isCancelled,
    );
  }

  Future<T> _withVerifiedInput<T>(
    InputStream input,
    BackupEncryption? encryption,
    FutureOr<T> Function(InputStream) action, {
    BackupCancelCheck? isCancelled,
  }) async {
    try {
      if (encryption != null) {
        await encryption.verify(input, isCancelled: isCancelled);
      }
      return await action(encryption?.wrapInput(input) ?? input);
    } finally {
      await input.close();
    }
  }

  // ---------------- Status for the settings screen ----------------

  Future<DateTime?> getLastBackupAt() async {
    final prefs = await SharedPreferences.getInstance();
    final iso = prefs.getString(_lastBackupAtPrefKey);
    return iso == null ? null : DateTime.tryParse(iso);
  }

  Future<void> _recordLastBackupAt(DateTime when) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_lastBackupAtPrefKey, when.toIso8601String());
  }

  /// Total bytes every recording currently takes up on this device.
  Future<int> recordingsSpaceBytes() async {
    final ids = await recordingStore.listIds();
    var total = 0;
    for (final id in ids) {
      total += await recordingStore.size(id);
    }
    return total;
  }

  /// How many recordings on this device were created after [since] (the
  /// last successful backup, normally) - drives the "N recordings were
  /// made since your last backup" reminder.
  Future<int> recordingsCreatedAfter(DateTime since) async {
    final ids = await recordingStore.listIds();
    var count = 0;
    for (final id in ids) {
      final row = await databaseService.getLocalRecording(id);
      if (row != null && row.createdAt.isAfter(since)) count++;
    }
    return count;
  }
}
