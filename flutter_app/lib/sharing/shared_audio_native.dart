import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../services/recording_file_store.dart';

Future<PlaybackSource> openSharedAudio(Stream<List<int>> data) async {
  final directory =
      await (await getTemporaryDirectory()).createTemp('con-shared-audio');
  final file = File('${directory.path}/recording.wav');
  try {
    await data.pipe(file.openWrite());
    return PlaybackSource.file(file.path, onRelease: () {
      directory
          .delete(recursive: true)
          .then<void>((_) {}, onError: (Object _) {});
    });
  } catch (_) {
    await directory.delete(recursive: true);
    rethrow;
  }
}
