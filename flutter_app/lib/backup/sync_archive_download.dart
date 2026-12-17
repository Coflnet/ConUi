import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as path;

import '../services/auth_service.dart';
import 'backup_destination.dart';
import 'backup_export.dart';

class ArchiveKeyChanged implements Exception {}

/// Return the receipt only after the whole ZIP has arrived, verified, and
/// reached the browser download or the user's chosen destination.
Future<String> downloadSyncArchive(
  AuthService auth,
  String language,
  String? keyId,
  BackupDestinationProvider destination,
) async {
  final filename = 'con-sync-${DateTime.now().millisecondsSinceEpoch}.zip';
  final userId = auth.userId!;
  final target = await destination.prepareTarget(filename);
  if (target == null) throw StateError('Save cancelled');
  try {
    if (auth.userId != userId) throw StateError('Account changed');
    final response = await auth.downloadSyncArchive(language);
    if (response.statusCode != 200) {
      await response.stream.drain<void>();
      throw StateError('Cloud archive unavailable');
    }
    await for (final bytes in response.stream) {
      target.output.writeBytes(bytes);
    }
    await target.finish();
    final input = await target.openForVerification();
    final String receipt;
    try {
      receipt = _verifyArchive(input, userId, keyId);
    } finally {
      await input.close();
    }
    if (auth.userId != userId) throw StateError('Account changed');
    final location = await target.commit();
    if (location.isPrivateAppStorage) await _saveMobile(location.description);
    return receipt;
  } catch (_) {
    await target.abort();
    rethrow;
  }
}

String _verifyArchive(InputStream input, String userId, String? keyId) {
  final zip = ZipDecoder().decodeStream(input, verify: true);
  final manifest = jsonDecode(
    utf8.decode(zip.findFile('sync-archive.json')!.content),
  );
  final receipt = utf8.decode(zip.findFile('receipt.txt')!.content).trim();
  if (manifest['version'] != 1 ||
      manifest['userId'] != userId ||
      !RegExp(r'^[a-f0-9]{64}$').hasMatch(receipt) ||
      (zip.findFile('README.txt')?.content.isEmpty ?? true)) {
    throw const FormatException('Cloud archive does not match this account');
  }
  if (manifest['keyId'] != keyId) throw ArchiveKeyChanged();
  for (final blob in manifest['blobFiles']) {
    // ZIP verification is lazy. Opening each stored stream checks its CRC
    // without materializing the entire archive on native platforms.
    final stream = zip.findFile(blob['path'])?.rawContent?.getStream();
    if (stream == null || stream.length != blob['size']) {
      throw const FormatException('Incomplete cloud archive');
    }
  }
  return receipt;
}

Future<void> _saveMobile(String file) async {
  final export = createBackupExportOffer();
  try {
    final saved = await export.saveAs(
      sourceFilePath: file,
      suggestedFileName: path.basename(file),
    );
    if (saved == null || saved.isEmpty) throw StateError('Save cancelled');
  } finally {
    await export.deleteTemporaryCopy(file);
  }
}
