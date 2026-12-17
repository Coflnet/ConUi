import 'dart:async';

// Keep the same Material theme and navigator as the rest of the app.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../l10n/gen/app_localizations.dart';
import '../services/auth_service.dart';
import '../services/sync_service.dart';
import '../widgets/support_report.dart';
import '../widgets/sync_prompt.dart';
import 'pairing.dart';
import 'qr_display.dart';
import 'qr_payload.dart';

Future<void> open(BuildContext context, PairingCode? code) => Navigator.push(
  context,
  MaterialPageRoute<void>(builder: (_) => _PairingScreen(code)),
);

class _PairingScreen extends StatefulWidget {
  final PairingCode? code;
  const _PairingScreen(this.code);

  @override
  State<_PairingScreen> createState() => _PairingScreenState();
}

enum _Step { starting, scanning, comparing, sending, done, failed }

class _PairingScreenState extends State<_PairingScreen> {
  Pairing? _session;
  Timer? _expiry;
  _Step _step = _Step.starting;
  PairingError? _error;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void dispose() {
    _expiry?.cancel();
    unawaited(_session?.close());
    super.dispose();
  }

  void _fail(Object error) {
    if (!mounted) return;
    _expiry?.cancel();
    unawaited(_session?.close());
    setState(() {
      _error = error is PairingError ? error : PairingError.failed;
      _step = _Step.failed;
    });
  }

  Future<void> _start() async {
    try {
      final session = await Pairing.start(
        context.read<AuthService>(),
        widget.code,
      );
      if (!mounted) return await session.close();
      _session = session;
      if (session.sending) {
        setState(() => _step = _Step.scanning);
        _expiry = Timer(
          const Duration(minutes: 5),
          () => _fail(PairingError.expired),
        );
        await session.waitForClaim();
      }
      if (!mounted || _error != null) return;
      setState(() => _step = _Step.comparing);
      if (session.sending) return;
      await session.receive();
      if (mounted) setState(() => _step = _Step.done);
    } catch (error) {
      if (_error == null) _fail(error);
    }
  }

  Future<void> _send() async {
    setState(() => _step = _Step.sending);
    _expiry?.cancel();
    try {
      await _session!.send(context.read<SyncService>());
      if (mounted) setState(() => _step = _Step.done);
    } catch (error) {
      _fail(error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(l10n.qrAdd)),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 16,
              children: [
                Text(l10n.qrOwnOnly),
                ..._content(l10n),
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(
                    _step == _Step.done || _step == _Step.failed
                        ? l10n.commonClose
                        : l10n.commonCancel,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _content(AppLocalizations l10n) {
    final session = _session;
    switch (_step) {
      case _Step.starting:
      case _Step.sending:
        return [const LinearProgressIndicator()];
      case _Step.failed:
        return [
          Text(switch (_error) {
            PairingError.expired => l10n.qrExpired,
            PairingError.wrongAccount => l10n.qrWrongAccount,
            _ => l10n.qrFailed,
          }, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          if (_error == PairingError.failed)
            supportReportButton(context, l10n.qrAdd, 'pairing_failed'),
        ];
      case _Step.scanning:
        final text = session!.code.encode();
        return [
          Text(l10n.qrInstructions),
          QrDisplay(text),
          SelectableText(text),
          OutlinedButton.icon(
            icon: const Icon(Icons.copy),
            label: Text(l10n.qrCopy),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: text));
              if (mounted) {
                ScaffoldMessenger.of(context)
                    .showSnackBar(SnackBar(content: Text(l10n.qrCopied)));
              }
            },
          ),
        ];
      case _Step.comparing:
        return [
          Text(
            session!.channel.number,
            style: Theme.of(context).textTheme.displaySmall,
          ),
          Text(session.sending ? l10n.qrCompare : l10n.qrWait),
          if (session.sending)
            FilledButton(onPressed: _send, child: Text(l10n.qrSend)),
        ];
      case _Step.done:
        return [
          const Icon(Icons.check_circle_outline, size: 48),
          Text(session!.sending ? l10n.qrSent : l10n.qrReady),
          if (!session.sending)
            FilledButton(
              onPressed: () async {
                if (await syncWithPrompts(context) && mounted) {
                  Navigator.pop(context);
                }
              },
              child: Text(l10n.homeSyncNow),
            ),
        ];
    }
  }
}
