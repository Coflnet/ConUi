import 'dart:async';
import 'dart:js_interop';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

class QrCamera {
  web.MediaStream? _stream;
  web.HTMLVideoElement? _video;
  Timer? _timer;
  bool _disposed = false;

  Future<Widget?> start(
    void Function(Int8List, int, int) onFrame,
    VoidCallback onError,
  ) async {
    if (!web.window.isSecureContext) {
      throw StateError('Camera access requires a secure context.');
    }
    final stream = await web.window.navigator.mediaDevices
        .getUserMedia(
          web.MediaStreamConstraints(
            video: web.MediaTrackConstraints(facingMode: 'environment'.toJS),
            audio: false.toJS,
          ),
        )
        .toDart;
    if (_disposed) {
      _stopTracks(stream);
      return null;
    }
    _stream = stream;
    for (final track in stream.getVideoTracks().toDart) {
      track.onended = ((web.Event _) => onError()).toJS;
    }
    return HtmlElementView.fromTagName(
      tagName: 'video',
      onElementCreated: (element) {
        if (_disposed) return;
        final video = _video = element as web.HTMLVideoElement;
        unawaited(_play(video, stream, onFrame, onError));
      },
    );
  }

  Future<void> _play(
    web.HTMLVideoElement video,
    web.MediaStream stream,
    void Function(Int8List, int, int) onFrame,
    VoidCallback onError,
  ) async {
    try {
      video
        ..muted = true
        ..playsInline = true
        ..srcObject = stream;
      video.style.cssText =
          'width:100%;height:100%;object-fit:contain;pointer-events:none';
      await video.play().toDart;
      if (_disposed) return;
      final canvas = web.HTMLCanvasElement();
      final context = canvas.getContext(
        '2d',
        web.CanvasRenderingContext2DSettings(willReadFrequently: true),
      ) as web.CanvasRenderingContext2D;
      _timer = Timer.periodic(const Duration(milliseconds: 250), (_) {
        if (video.readyState < 2) return;
        try {
          _readFrame(video, canvas, context, onFrame);
        } catch (_) {
          onError();
        }
      });
    } catch (_) {
      if (!_disposed) onError();
    }
  }

  void _readFrame(
    web.HTMLVideoElement video,
    web.HTMLCanvasElement canvas,
    web.CanvasRenderingContext2D context,
    void Function(Int8List, int, int) onFrame,
  ) {
    final scale = math.min(
      1,
      960 / math.max(video.videoWidth, video.videoHeight),
    );
    final width = (video.videoWidth * scale).round();
    final height = (video.videoHeight * scale).round();
    if (width == 0 || height == 0) return;
    if (canvas.width != width) canvas.width = width;
    if (canvas.height != height) canvas.height = height;
    context.drawImage(video, 0, 0, width, height);
    final rgba = context.getImageData(0, 0, width, height).data.toDart;
    final luminance = Int8List(width * height);
    for (var i = 0, p = 0; i < luminance.length; i++, p += 4) {
      luminance[i] = (rgba[p] + 2 * rgba[p + 1] + rgba[p + 2]) ~/ 4;
    }
    onFrame(luminance, width, height);
  }

  Future<void> dispose() async {
    _disposed = true;
    _timer?.cancel();
    if (_video case final video?) {
      video.pause();
      video.srcObject = null;
    }
    if (_stream case final stream?) _stopTracks(stream);
  }

  void _stopTracks(web.MediaStream stream) {
    for (final track in stream.getTracks().toDart) {
      track.onended = null;
      track.stop();
    }
  }
}
