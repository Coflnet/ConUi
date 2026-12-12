import 'dart:io';

import 'package:archive/archive.dart';
import 'package:file_selector/file_selector.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'backup_destination.dart';

BackupDestinationProvider createBackupDestinationProvider() =>
    _NativeBackupDestinationProvider();

bool get _isDesktop => Platform.isLinux || Platform.isMacOS || Platform.isWindows;

/// Desktop users choose a path without creating or truncating the file.
/// Mobile backups are staged in the app's documents directory and offered
/// to the system save/share dialog by [BackupExportOffer] after verification.
///
/// Either way, writing goes to `<final path>.tmp` first and is only
/// renamed into place in [_NativeBackupWriteTarget.commit], after
/// BackupRestorer.verify() has passed - so a half-written or failed backup
/// never looks like a finished one, and a crash mid-write leaves at most a
/// stray `.tmp` file next to it.
class _NativeBackupDestinationProvider implements BackupDestinationProvider {
  @override
  Future<BackupWriteTarget?> prepareTarget(String suggestedFileName) async {
    final String finalPath;
    final bool isPrivateAppStorage;
    if (_isDesktop) {
      final suffix = p.extension(suggestedFileName);
      final chosen = await getSaveLocation(
        suggestedName: suggestedFileName,
        acceptedTypeGroups: [
          XTypeGroup(label: 'Con backup', extensions: [suffix.substring(1)]),
        ],
      );
      if (chosen == null) return null;
      final path = chosen.path;
      finalPath = path.toLowerCase().endsWith(suffix) ? path : '$path$suffix';
      isPrivateAppStorage = false;
    } else {
      final docs = await getApplicationDocumentsDirectory();
      final backupsDir = Directory(p.join(docs.path, 'backups'));
      if (!await backupsDir.exists()) {
        await backupsDir.create(recursive: true);
      } else {
        // This app-private copy is only ever meant to be temporary - see
        // isPrivateAppStorage's doc comment - so anything already sitting
        // here is a leftover from a previous run whose export the user
        // never finished (or that this same cleanup missed after a crash).
        // Starting a NEW backup makes those stale, so clear them out now
        // rather than letting them accumulate and fill up the device.
        await _deleteExistingBackupFiles(backupsDir);
      }
      finalPath = p.join(backupsDir.path, suggestedFileName);
      isPrivateAppStorage = true;
    }

    final tempPath = '$finalPath.tmp';
    final tempFile = File(tempPath);
    if (await tempFile.exists()) {
      // Stray leftover from a previous crashed/interrupted run.
      await tempFile.delete();
    }

    return _NativeBackupWriteTarget(
      output: OutputFileStream(tempPath),
      tempPath: tempPath,
      finalPath: finalPath,
      isPrivateAppStorage: isPrivateAppStorage,
    );
  }
}

/// Deletes every file already in [backupsDir] - see the "temporary only"
/// contract on [BackupSaveLocation.isPrivateAppStorage]. Best-effort: a
/// file that can't be deleted (e.g. still open) is left for next time
/// rather than failing the new backup over it.
Future<void> _deleteExistingBackupFiles(Directory backupsDir) async {
  await for (final entity in backupsDir.list()) {
    if (entity is! File) continue;
    try {
      await entity.delete();
    } catch (_) {
      // Best-effort cleanup - see doc comment above.
    }
  }
}

class _NativeBackupWriteTarget implements BackupWriteTarget {
  @override
  final OutputStream output;
  final String tempPath;
  final String finalPath;
  final bool isPrivateAppStorage;
  bool _finished = false;

  _NativeBackupWriteTarget(
      {required this.output,
      required this.tempPath,
      required this.finalPath,
      required this.isPrivateAppStorage});

  @override
  Future<void> finish() async {
    await output.close();
    _finished = true;
  }

  @override
  Future<InputStream> openForVerification() async {
    return InputFileStream(tempPath);
  }

  @override
  Future<BackupSaveLocation> commit() async {
    if (!_finished) await finish();
    final finalFile = File(finalPath);
    if (await finalFile.exists()) {
      await finalFile.delete();
    }
    await File(tempPath).rename(finalPath);
    return BackupSaveLocation(
        description: finalPath, isFilePath: true, isPrivateAppStorage: isPrivateAppStorage);
  }

  @override
  Future<void> abort() async {
    if (!_finished) {
      try {
        await output.close();
      } catch (_) {
        // Already closed/broken - fine, we're cleaning up either way.
      }
    }
    final tempFile = File(tempPath);
    if (await tempFile.exists()) {
      await tempFile.delete();
    }
  }
}
