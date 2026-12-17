import 'dart:async';
import 'dart:typed_data';

import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

class QrCamera {
  // CameraX manages one camera instance. Wait for a previous scanner's release.
  static Future<void>? _closing;
  final _platform = CameraPlatform.instance;
  final _orientation = ValueNotifier(DeviceOrientation.portraitUp);
  Future<Widget?>? _startup;
  StreamSubscription<CameraImageData>? _frames;
  StreamSubscription<CameraErrorEvent>? _errors;
  StreamSubscription<DeviceOrientationChangedEvent>? _orientations;
  int? _id;
  bool _disposed = false;

  Future<Widget?> start(
    void Function(Int8List, int, int) onFrame,
    VoidCallback onError,
  ) => _startup = _start(onFrame, onError);

  Future<Widget?> _start(
    void Function(Int8List, int, int) onFrame,
    VoidCallback onError,
  ) async {
    if (defaultTargetPlatform != TargetPlatform.android) {
      throw UnsupportedError('Camera scanning requires Android or a browser.');
    }
    await _closing;
    if (_disposed) return null;
    final cameras = await _platform.availableCameras();
    if (_disposed) return null;
    final camera = cameras.firstWhere(
      (camera) => camera.lensDirection == CameraLensDirection.back,
      orElse: () => cameras.first,
    );
    _orientations = _platform.onDeviceOrientationChanged().listen(
      (event) => _orientation.value = event.orientation,
    );
    final id = _id = await _platform.createCamera(
      camera,
      ResolutionPreset.high,
    );
    if (_disposed) return null;
    final size = await _initialize(id);
    if (_disposed) return null;
    _errors = _platform.onCameraError(id).listen((_) => onError());
    final clock = Stopwatch()..start();
    _frames = _platform.onStreamedFrameAvailable(id).listen((frame) {
      if (_disposed || clock.elapsedMilliseconds < 250) return;
      clock.reset();
      onFrame(_luminance(frame), frame.width, frame.height);
    }, onError: (Object _) => onError());
    return _preview(id, size);
  }

  Future<CameraInitializedEvent> _initialize(int id) async {
    final initialized = Completer<CameraInitializedEvent>();
    final subscription = _platform
        .onCameraInitialized(id)
        .listen(initialized.complete);
    try {
      await _platform.initializeCamera(
        id,
        imageFormatGroup: ImageFormatGroup.yuv420,
      );
      return await initialized.future;
    } finally {
      await subscription.cancel();
    }
  }

  Widget _preview(int id, CameraInitializedEvent size) {
    return ValueListenableBuilder<DeviceOrientation>(
      valueListenable: _orientation,
      child: _platform.buildPreview(id),
      builder: (context, orientation, preview) {
        final turns = switch (orientation) {
          DeviceOrientation.landscapeRight => 1,
          DeviceOrientation.portraitDown => 2,
          DeviceOrientation.landscapeLeft => 3,
          DeviceOrientation.portraitUp => 0,
        };
        final ratio = size.previewWidth / size.previewHeight;
        final portrait = turns.isEven;
        return AspectRatio(
          aspectRatio: portrait ? 1 / ratio : ratio,
          child: RotatedBox(quarterTurns: turns, child: preview),
        );
      },
    );
  }

  Int8List _luminance(CameraImageData frame) {
    final plane = frame.planes.first;
    final width = frame.width;
    final height = frame.height;
    final stride = plane.bytesPerRow;
    if (stride == width) return Int8List.sublistView(plane.bytes);
    final bytes = Int8List(width * height);
    for (var y = 0; y < height; y++) {
      bytes.setRange(y * width, (y + 1) * width, plane.bytes, y * stride);
    }
    return bytes;
  }

  Future<void> dispose() => _closing = _dispose().catchError((Object _) {
    // The camera may have disconnected while releasing it.
  });

  Future<void> _dispose() async {
    _disposed = true;
    try {
      await _startup;
    } catch (_) {
      // Partial initialization still needs to release the camera below.
    }
    try {
      await _orientations?.cancel();
      _orientation.dispose();
      await _errors?.cancel();
      await _frames?.cancel();
    } finally {
      if (_id case final id?) await _platform.dispose(id);
    }
  }
}
