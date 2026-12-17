import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:relationship_manager/widgets/support_report.dart';

import '../support/localized_app.dart';

const _launcher = MethodChannel('plugins.flutter.io/url_launcher');

Future<void> _openReport(
  WidgetTester tester, {
  Locale locale = const Locale('en'),
}) async {
  await tester.pumpWidget(
    wrapLocalized(
      Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showSupportReport(
              context,
              operation: 'Teilen & synchronisieren',
              reason: 'HTTP 503',
            ),
            child: const Text('Report'),
          ),
        ),
      ),
      locale: locale,
    ),
  );
  await tester.tap(find.text('Report'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'reviewing the report opens a localized prefilled email on request',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      Uri? email;
      messenger.setMockMethodCallHandler(_launcher, (call) async {
        expect(call.method, 'launch');
        email = Uri.parse((call.arguments as Map)['url'] as String);
        return true;
      });

      await _openReport(tester, locale: const Locale('de'));
      expect(find.text('Technischen Support kontaktieren'), findsOneWidget);
      expect(email, isNull);
      await tester.tap(find.text('E-Mail-Entwurf öffnen'));
      await tester.pumpAndSettle();

      expect(email!.scheme, 'mailto');
      expect(email!.path, 'support@coflnet.com');
      expect(email!.queryParameters['subject'], 'Fehlerbericht zu Con');
      final body = email!.queryParameters['body']!.replaceAll('\r\n', '\n');
      expect(body, contains('Aktion\nTeilen & synchronisieren'));
      expect(body, contains('Fehler\nHTTP 503'));
      expect(
        body,
        contains(RegExp(r'Zeitpunkt \(UTC\)\n\d{4}-\d{2}-\d{2}T[^\n]+Z')),
      );
      expect(email!.query, isNot(contains('+')));
    },
  );

  testWidgets(
    'an unavailable email app leaves the report visible and copyable',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_launcher, (_) async => false);
      var clipboardUnavailable = true;
      String? copied;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method != 'Clipboard.setData') return null;
        if (clipboardUnavailable) throw PlatformException(code: 'denied');
        copied = (call.arguments as Map)['text'] as String;
        return null;
      });

      await _openReport(tester);
      await tester.tap(find.text('Open email draft'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Couldn’t open an email app.'),
        findsOneWidget,
      );
      expect(find.byType(SelectableText), findsOneWidget);
      await tester.tap(find.text('Copy report'));
      await tester.pumpAndSettle();
      expect(
        find.text('Select the report text to copy it manually.'),
        findsOneWidget,
      );
      clipboardUnavailable = false;
      await tester.tap(find.text('Copy report'));
      await tester.pumpAndSettle();
      expect(copied, startsWith('support@coflnet.com\nCon problem report'));
      expect(copied, contains('HTTP 503'));
      expect(find.text('Report copied.'), findsOneWidget);
    },
  );
}
