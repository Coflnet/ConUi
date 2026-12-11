import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../l10n/gen/app_localizations.dart';
import '../models/event.dart';
import '../services/recording_file_store.dart';
import '../widgets/recording_player.dart';
import 'shared_audio_native.dart'
    if (dart.library.js_interop) 'shared_audio_web.dart' as playback;
import 'sharing_models.dart';
import 'sharing_service.dart';

class SharedFileView extends StatefulWidget {
  final SharingService service;
  final SharedEntry entry;
  final AttachedFile file;
  const SharedFileView(
      {super.key,
      required this.service,
      required this.entry,
      required this.file});

  @override
  State<SharedFileView> createState() => _SharedFileViewState();
}

class _SharedFileViewState extends State<SharedFileView> {
  _SharedPlayback? _source;
  Future<Uint8List>? _image;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    if (_source != null) {
      return RecordingPlayer(file: widget.file, store: _source!);
    }
    if (_image != null) {
      return FutureBuilder<Uint8List>(
          future: _image,
          builder: (context, snapshot) {
            if (snapshot.hasError) return Text(l10n.sharingFailed);
            if (!snapshot.hasData) return const LinearProgressIndicator();
            return Image.memory(snapshot.data!,
                semanticLabel: widget.file.fileName);
          });
    }
    return ListTile(
        leading: Icon(widget.file.isRecording
            ? Icons.play_circle_outline
            : Icons.image_outlined),
        title: Text(widget.file.fileName),
        onTap: () => setState(() {
              final data =
                  widget.service.downloadFile(widget.entry, widget.file);
              if (widget.file.isRecording) {
                _source = _SharedPlayback(data);
              } else {
                _image = data
                    .fold(BytesBuilder(copy: false),
                        (buffer, bytes) => buffer..add(bytes))
                    .then((buffer) => buffer.takeBytes());
              }
            }));
  }
}

// RecordingPlayer needs only a playback source. Shared audio has no entry in
// the local recording store and must stay outside the recording recovery flow.
class _SharedPlayback implements RecordingFileStore {
  final Stream<List<int>> data;
  const _SharedPlayback(this.data);

  @override
  Future<PlaybackSource> openPlaybackSource(String id) =>
      playback.openSharedAudio(data);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
