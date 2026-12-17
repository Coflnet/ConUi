import 'dart:async';
import 'dart:typed_data';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:zxing2/qrcode.dart';

import '../l10n/gen/app_localizations.dart';
import 'qr_scanner_android.dart'
    if (dart.library.js_interop) 'qr_scanner_web.dart';

Future<String?> scanQr(BuildContext context) =>
    Navigator.of(context)
        .push<String>(MaterialPageRoute(builder: (_) => const _QrScanner()));

class _QrScanner extends StatefulWidget {
  const _QrScanner();

  @override
  State<_QrScanner> createState() => _QrScannerState();
}

class _QrScannerState extends State<_QrScanner> {
  final _reader = QRCodeReader();
  QrCamera? _camera;
  Widget? _preview;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  Future<void> _open() async {
    if (_camera != null) return;
    final camera = _camera = QrCamera();
    if (_failed) setState(() => _failed = false);
    try {
      final preview = await camera.start(_readFrame, () => _fail(camera));
      if (mounted && _camera == camera) setState(() => _preview = preview);
    } catch (_) {
      _fail(camera);
    }
  }

  void _fail(QrCamera camera) {
    if (!mounted || _camera != camera) return;
    _stop();
    setState(() {
      _preview = null;
      _failed = true;
    });
  }

  void _stop() {
    final camera = _camera;
    _camera = null;
    if (camera != null) unawaited(camera.dispose());
  }

  void _readFrame(Int8List bytes, int width, int height) {
    if (!mounted || _camera == null) return;
    final bitmap = BinaryBitmap(
      HybridBinarizer(_Luminance(width, height, bytes)),
    );
    String text;
    try {
      text = _reader.decode(bitmap).text;
    } on ReaderException {
      return;
    } on FormatException {
      return;
    }
    if (text.isNotEmpty) Navigator.of(context).pop(text);
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return PopScope<String>(
      onPopInvokedWithResult: (popped, _) {
        if (popped) _stop();
      },
      child: Scaffold(
        appBar: AppBar(title: Text(l10n.qrScan)),
        body: SafeArea(child: _body(l10n)),
      ),
    );
  }

  Widget _body(AppLocalizations l10n) => Padding(
    padding: const EdgeInsets.all(16),
    child: Column(
      children: [
        Expanded(child: Center(child: _cameraView(l10n))),
        const SizedBox(height: 12),
        if (!_failed) Text(l10n.qrAim, textAlign: TextAlign.center),
        const SizedBox(height: 12),
        OutlinedButton(
          onPressed: () => Navigator.of(context).pop(''),
          child: Text(l10n.qrPaste, textAlign: TextAlign.center),
        ),
      ],
    ),
  );

  Widget _cameraView(AppLocalizations l10n) {
    if (!_failed) return _preview ?? const CircularProgressIndicator();
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(l10n.qrCameraError, textAlign: TextAlign.center),
          const SizedBox(height: 12),
          FilledButton(onPressed: _open, child: Text(l10n.commonRetry)),
        ],
      ),
    );
  }
}

class _Luminance extends LuminanceSource {
  final Int8List bytes;
  _Luminance(super.width, super.height, this.bytes);

  @override
  Int8List getMatrix() => bytes;

  @override
  Int8List getRow(int y, Int8List? row) =>
      Int8List.sublistView(bytes, y * width, (y + 1) * width);
}
