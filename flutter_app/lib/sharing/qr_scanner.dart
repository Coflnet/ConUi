import 'dart:async';
import 'dart:typed_data';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:zxing2/qrcode.dart';

import '../l10n/gen/app_localizations.dart';
import 'qr_payload.dart';
import 'qr_scanner_android.dart'
    if (dart.library.js_interop) 'qr_scanner_web.dart';

Future<QrPayload?> scanQr(
  BuildContext context,
  String origin, {
  required bool pairing,
}) => Navigator.of(context).push<QrPayload>(
  MaterialPageRoute(builder: (_) => _QrScanner(origin, pairing)),
);

class _QrScanner extends StatefulWidget {
  final String origin;
  final bool pairing;
  const _QrScanner(this.origin, this.pairing);

  @override
  State<_QrScanner> createState() => _QrScannerState();
}

class _QrScannerState extends State<_QrScanner> {
  final _reader = QRCodeReader();
  QrCamera? _camera;
  Widget? _preview;
  bool _failed = false;
  final _text = TextEditingController();
  bool _invalid = false;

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
    if (_text.text.isEmpty && text.isNotEmpty) _submit(text);
  }

  void _submit(String text) {
    final code = QrPayload.parse(text, widget.origin);
    if (code == null) {
      if (!_invalid) setState(() => _invalid = true);
      return;
    }
    Navigator.of(context).pop(code);
  }

  @override
  void dispose() {
    _stop();
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return PopScope<QrPayload>(
      onPopInvokedWithResult: (popped, _) {
        if (popped) _stop();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.pairing ? l10n.qrScan : l10n.qrAccept),
        ),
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
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: TextField(
            controller: _text,
            autocorrect: false,
            enableSuggestions: false,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.go,
            onSubmitted: _submit,
            onChanged: (_) {
              if (_invalid) setState(() => _invalid = false);
            },
            decoration: InputDecoration(
              labelText: widget.pairing ? l10n.qrPaste : l10n.sharingPaste,
              errorText: _invalid ? l10n.qrUnknown : null,
              errorMaxLines: 4,
              suffixIcon: IconButton(
                tooltip: widget.pairing
                    ? l10n.commonSave
                    : l10n.sharingContinue,
                icon: const Icon(Icons.arrow_forward),
                onPressed: () => _submit(_text.text),
              ),
            ),
          ),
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
