import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import '../services/recording_file_store.dart';

Future<PlaybackSource> openSharedAudio(Stream<List<int>> data) async {
  final parts = <JSAny>[];
  await for (final part in data) {
    parts.add(Uint8List.fromList(part).toJS);
  }
  final blob = web.Blob(parts.toJS, web.BlobPropertyBag(type: 'audio/wav'));
  final url = web.URL.createObjectURL(blob);
  return PlaybackSource.objectUrl(url, () => web.URL.revokeObjectURL(url));
}
