import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/gen/app_localizations.dart';
import '../widgets/support_report.dart';
import 'qr_display.dart';
import 'sharing_models.dart';
import 'sharing_service.dart';

class InviteDialog extends StatefulWidget {
  final SharingService service;
  final Uri link;
  final ShareGrant? grant;

  const InviteDialog({
    super.key,
    required this.service,
    required this.link,
    this.grant,
  });

  @override
  State<InviteDialog> createState() => _InviteDialogState();
}

class _InviteDialogState extends State<InviteDialog> {
  late final _qr = QrDisplay(widget.link.toString());
  late String? _bound = widget.grant?.data['expectedEmail'];
  late final _email = TextEditingController(text: _bound);
  bool _busy = false;
  bool _manualCopy = false;
  String? _message;
  String? _error;

  @override
  void dispose() {
    _email.dispose();
    super.dispose();
  }

  Future<void> _copy() async {
    final l10n = AppLocalizations.of(context);
    try {
      await Clipboard.setData(ClipboardData(text: widget.link.toString()));
      if (mounted) setState(() => _message = l10n.sharingCopyDone);
    } catch (_) {
      if (mounted) setState(() => _manualCopy = true);
    }
  }

  Future<void> _share(BuildContext button) async {
    final box = button.findRenderObject() as RenderBox;
    try {
      await SharePlus.instance.share(
        ShareParams(
          uri: widget.link,
          mailToFallbackEnabled: false,
          sharePositionOrigin: box.localToGlobal(Offset.zero) & box.size,
        ),
      );
    } catch (_) {
      if (mounted) await _copy();
    }
  }

  Future<void> _send() async {
    if (_busy) return;
    final l10n = AppLocalizations.of(context);
    final email = _email.text.trim();
    if (!RegExp(r'^[^@\s,;<>]+@[^@\s,;<>]+\.[^@\s,;<>]+$').hasMatch(email)) {
      setState(() => _error = l10n.sharingEmailInvalid);
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _error = _message = null;
      _busy = true;
    });
    try {
      final smtp = widget.service.emailAvailable;
      final delivered = await widget.service.inviteByEmail(widget.link, email);
      if (!mounted) return;
      _bound = email;
      if (smtp) {
        _message = delivered
            ? l10n.sharingEmailSent
            : l10n.sharingEmailUnavailable;
      } else {
        _message = l10n.sharingEmailBound;
        final draft = Uri(
          scheme: 'mailto',
          path: email,
          query:
              'subject=${Uri.encodeComponent(l10n.sharingEmailSubject)}'
              '&body=${Uri.encodeComponent(widget.link.toString())}',
        );
        await launchUrl(draft, mode: LaunchMode.externalApplication);
      }
    } catch (error) {
      _error = switch (error) {
        SharingFailure(code: 'share_already_exists') => l10n.sharingEmailExists,
        SharingFailure(code: 'share_not_found') => l10n.qrInviteExpired,
        SharingFailure(code: 'invalid_share_request') =>
          l10n.sharingEmailInvalid,
        _ => l10n.sharingEmailUnavailable,
      };
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      scrollable: true,
      title: Text(
        widget.grant == null ? l10n.sharingRekey : l10n.sharingInvite,
      ),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _qr,
            const SizedBox(height: 12),
            Text(l10n.qrPersonHint, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 8,
              children: [
                Builder(
                  builder: (button) => FilledButton.icon(
                    onPressed: () => _share(button),
                    icon: const Icon(Icons.share_outlined),
                    label: Text(l10n.sharingShareLink),
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: _copy,
                  icon: const Icon(Icons.copy),
                  label: Text(l10n.sharingCopyLink),
                ),
              ],
            ),
            if (_manualCopy) SelectableText(widget.link.toString()),
            if (widget.grant != null) ...[
              const SizedBox(height: 20),
              TextField(
                controller: _email,
                readOnly: _bound != null || _busy,
                keyboardType: TextInputType.emailAddress,
                autocorrect: false,
                onSubmitted: (_) => _send(),
                decoration: InputDecoration(
                  labelText: l10n.sharingEmail,
                  errorText: _error,
                  errorMaxLines: 3,
                  helperText: l10n.sharingEmailHint,
                  helperMaxLines: 3,
                ),
              ),
              if (_busy) const LinearProgressIndicator(),
              TextButton.icon(
                onPressed: _busy ? null : _send,
                icon: const Icon(Icons.email_outlined),
                label: Text(
                  widget.service.emailAvailable
                      ? l10n.sharingEmailInvite
                      : l10n.sharingEmailDraft,
                ),
              ),
              if (_error == l10n.sharingEmailUnavailable)
                supportReportButton(
                  context,
                  l10n.sharingEmailInvite,
                  'share_email_unavailable',
                ),
            ],
            if (_message != null)
              Semantics(liveRegion: true, child: Text(_message!)),
            if (widget.grant?.premiumNotice == true)
              Text(l10n.sharingPremiumNote),
            if (widget.grant != null)
              TextButton.icon(
                onPressed: _busy ? null : () => Navigator.pop(context, true),
                icon: const Icon(Icons.devices),
                label: Text(l10n.qrAdd),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.commonClose),
        ),
      ],
    );
  }
}
