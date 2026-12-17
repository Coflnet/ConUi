import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:relationship_manager/services/auth_service.dart';
import 'package:relationship_manager/services/sync_service.dart';
import 'package:relationship_manager/sharing/invite_link.dart';
import 'package:relationship_manager/sharing/qr_display.dart';
import 'package:relationship_manager/sharing/sharing_screen.dart';
import 'package:relationship_manager/sharing/sharing_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/localized_app.dart';
import '../support/test_database.dart';

const _shares =
    '{"outgoing":[],"incoming":[],"pendingCount":0,"keys":{},"preferencesRevision":0}';

Future<void> openSharing(
  WidgetTester tester,
  MockClient client, {
  String language = 'en',
  InviteLink? invite,
}) async {
  SharedPreferences.setMockInitialValues({
    'auth_token': 'private-token',
    'user_id': 'private-user',
  });
  FlutterSecureStorage.setMockInitialValues({});
  final db = createTestDatabaseService();
  final auth = AuthService(httpClient: client);
  await tester.runAsync(auth.initialize);
  final sync = SyncService(db, auth);
  final service = SharingService(auth, db, sync);
  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: auth),
        ChangeNotifierProvider.value(value: sync),
        ChangeNotifierProvider.value(value: service),
      ],
      child: wrapLocalized(
        SharingScreen(invite: invite),
        locale: Locale(language),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a transient sharing read recovers once without prompting', (
    tester,
  ) async {
    var reads = 0;
    await openSharing(
      tester,
      MockClient((r) async {
        if (r.url.path == '/api/sync/key') {
          return http.Response('{"mode":"legacy"}', 200);
        }
        expect(r.method, 'GET');
        if (++reads == 1) throw http.ClientException('private-network-error');
        return http.Response(_shares, 200);
      }),
    );
    expect(reads, 2);
    expect(find.text('Contact technical support'), findsNothing);
    expect(find.text('Invite someone'), findsOneWidget);
    expect(find.text('Accept invitation'), findsOneWidget);
    expect(find.text('Scan QR code'), findsNothing);
    await tester.tap(find.text('Add device'));
    await tester.pumpAndSettle();
    expect(find.text('Show pairing code'), findsOneWidget);
    expect(find.text('Scan QR code'), findsOneWidget);
    expect(reads, 2);
  });

  testWidgets('opening your own invitation offers device pairing', (
    tester,
  ) async {
    const inviteId = 'c5383a31-7052-4ed8-bc15-133fd93ad137';
    await openSharing(
      tester,
      MockClient((r) async {
        expect(r.method, 'GET');
        expect(r.url.path, '/api/sharing/invites/$inviteId');
        return http.Response('{"slug":"share_own_invite"}', 404);
      }),
      invite: const InviteLink(inviteId, null),
    );
    expect(find.textContaining('This is your own invitation'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Scan QR code'), findsOneWidget);
    expect(find.text('Request access'), findsNothing);
  });

  testWidgets(
    'a rejected session opens sign-in instead of guessing connectivity',
    (tester) async {
      var calls = 0;
      await openSharing(
        tester,
        MockClient((r) async {
          calls++;
          return http.Response('', 401);
        }),
        language: 'de',
      );
      expect(calls, 1);
      expect(
        find.textContaining('Deine Sitzung ist abgelaufen'),
        findsOneWidget,
      );
      expect(find.text('Mit E-Mail anmelden'), findsOneWidget);
      await tester.tap(find.text('Abbrechen'));
      await tester.pumpAndSettle();
      expect(find.text('Technischen Support kontaktieren'), findsOneWidget);
      expect(find.textContaining('Der Abgleich konnte nicht'), findsNothing);
    },
  );

  testWidgets(
    'persistent failure offers a sanitized report and retry clears the error',
    (tester) async {
      var reads = 0;
      await openSharing(
        tester,
        MockClient((r) async {
          if (r.url.path == '/api/sync/key') {
            return http.Response('{"mode":"legacy"}', 200);
          }
          if (++reads <= 2) {
            return http.Response('<html>private-details</html>', 503);
          }
          return http.Response(_shares, 200);
        }),
      );
      expect(reads, 2);
      await tester.tap(find.text('Contact technical support'));
      await tester.pumpAndSettle();
      final report = tester
          .widget<SelectableText>(find.byType(SelectableText))
          .data!;
      expect(report, contains('support@coflnet.com'));
      expect(report, contains('share_http_503'));
      expect(report, isNot(contains('private')));
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(reads, 3);
      expect(find.text('Contact technical support'), findsNothing);
    },
  );

  testWidgets('key retry resumes inviting without uploading unrelated data', (
    tester,
  ) async {
    var offline = true;
    final writes = <String>[];
    final invited = (await tester.runAsync(() async => Completer<void>()))!;
    await openSharing(
      tester,
      MockClient((r) async {
        if (r.method == 'POST') writes.add(r.url.path);
        switch (r.url.path) {
          case '/api/sync/key':
            if (offline) return http.Response('private-error', 503);
            return http.Response('{"mode":"empty"}', 200);
          case '/api/sharing':
            return http.Response(_shares, 200);
          case '/api/sharing/invites':
            invited.complete();
            return http.Response('{"id":"test-invite","status":"invited"}', 200);
          default:
            throw StateError('Unexpected request');
        }
      }),
    );
    // The resumed invitation encrypts its keys on real worker isolates.
    await tester.runAsync(() async {
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Invite someone'),
          )
          .onPressed!();
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('couldn’t check your sync key'), findsOneWidget);
    expect(find.text('Contact technical support'), findsOneWidget);
    expect(writes, isEmpty);
    offline = false;
    await tester.tap(find.text('Retry'));
    await tester.pump();
    await tester.runAsync(() async {
      await invited.future.timeout(const Duration(seconds: 10));
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(find.text('Email address (optional)'), findsOneWidget);
    expect(find.text('Share link'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Add device'), findsOneWidget);
    final link = Uri.parse(
      tester.widget<QrDisplay>(find.byType(QrDisplay)).text,
    );
    expect(link.pathSegments.first, 'invite');
    expect(link.fragment, hasLength(43));
    expect(writes, ['/api/sync/key', '/api/sharing/invites']);
  });
}
