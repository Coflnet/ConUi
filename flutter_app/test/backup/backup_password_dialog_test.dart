import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:relationship_manager/backup/backup_exceptions.dart';
import 'package:relationship_manager/backup/backup_password_dialog.dart';

import '../support/localized_app.dart';

void main() {
  Future<void> openDialog(
    WidgetTester tester,
    Future<String> Function(String) submit, {
    required bool confirm,
  }) async {
    await tester.pumpWidget(
      wrapLocalized(
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showBackupPasswordDialog<String>(
                context,
                confirm: confirm,
                submit: submit,
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  testWidgets('a new backup password must be long enough and confirmed', (
    tester,
  ) async {
    final submitted = <String>[];
    await openDialog(tester, (password) async {
      submitted.add(password);
      return password;
    }, confirm: true);

    final fields = find.byType(TextFormField);
    await tester.enterText(fields.first, 'short');
    await tester.enterText(fields.last, 'short');
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Use at least 10 characters.'), findsOneWidget);
    expect(submitted, isEmpty);

    await tester.enterText(fields.first, 'a backup password');
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('The passwords must match.'), findsOneWidget);
    expect(submitted, isEmpty);

    await tester.enterText(fields.last, 'a backup password');
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(submitted, ['a backup password']);
    expect(fields, findsNothing);
  });

  testWidgets('a wrong restore password keeps the file selected for retry', (
    tester,
  ) async {
    final submitted = <String>[];
    await openDialog(tester, (password) async {
      submitted.add(password);
        if (password != 'a backup password') {
        throw const BackupPasswordException();
        }
      return password;
    }, confirm: false);

    final field = find.byType(TextFormField);
    final unlock = find.widgetWithText(FilledButton, 'Unlock backup');
    await tester.enterText(field, 'wrong');
    await tester.tap(unlock);
    await tester.pumpAndSettle();
    expect(find.textContaining('Try again'), findsOneWidget);
    expect(field, findsOneWidget);
    await tester.enterText(field, 'a backup password');
    await tester.tap(unlock);
    await tester.pumpAndSettle();
    expect(submitted, ['wrong', 'a backup password']);
    expect(field, findsNothing);
  });
}
