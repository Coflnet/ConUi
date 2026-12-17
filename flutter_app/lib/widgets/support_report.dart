import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/gen/app_localizations.dart';

const _supportAddress = 'support@coflnet.com';

Widget supportReportButton(
  BuildContext context,
  String operation,
  String reason,
) => TextButton.icon(
  onPressed: () =>
      showSupportReport(context, operation: operation, reason: reason),
  icon: const Icon(Icons.mail_outline),
  label: Text(AppLocalizations.of(context).supportReportTitle),
);

/// Opens a report the user can review and send. Use fixed, safe descriptions
/// for [operation] and [reason]. Keep exception messages and user data out.
Future<void> showSupportReport(
  BuildContext context, {
  required String operation,
  required String reason,
}) {
  final l10n = AppLocalizations.of(context);
  final platform = defaultTargetPlatform.name;
  final subject = l10n.supportReportSubject;
  final body = l10n.supportReportBody(
    operation,
    reason,
    kIsWeb ? 'Web ($platform)' : platform,
    DateTime.now().toUtc().toIso8601String(),
  );
  final mail = Uri(
    scheme: 'mailto',
    path: _supportAddress,
    query:
        'subject=${Uri.encodeComponent(subject)}'
        '&body=${Uri.encodeComponent(body.replaceAll('\n', '\r\n'))}',
  );
  final draft = '$_supportAddress\n$subject\n\n$body';
  String? feedback;
  return showDialog<void>(
    context: context,
    builder: (_) => StatefulBuilder(
      builder: (context, update) => AlertDialog(
        title: Text(l10n.supportReportTitle),
        scrollable: true,
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(l10n.supportReportInstructions),
            const SizedBox(height: 12),
            SelectableText(draft),
            if (feedback != null) ...[
              const SizedBox(height: 12),
              Semantics(liveRegion: true, child: Text(feedback!)),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.commonClose),
          ),
          TextButton(
            onPressed: () async {
              String message;
              try {
                await Clipboard.setData(ClipboardData(text: draft));
                message = l10n.supportReportCopied;
              } catch (_) {
                message = l10n.supportReportSelect;
              }
              if (context.mounted) update(() => feedback = message);
            },
            child: Text(l10n.supportReportCopy),
          ),
          FilledButton(
            onPressed: () async {
              var opened = false;
              try {
                opened = await launchUrl(
                  mail,
                  mode: LaunchMode.externalApplication,
                );
              } catch (_) {
                // The copy option stays available if launching fails.
              }
              if (context.mounted) {
                update(
                  () =>
                      feedback = opened ? null : l10n.supportReportLaunchFailed,
                );
              }
            },
            child: Text(l10n.supportReportOpenEmail),
          ),
        ],
      ),
    ),
  );
}
