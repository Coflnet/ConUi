import 'dart:convert';
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:relationship_manager/models/models.dart';
import 'package:relationship_manager/services/auth_service.dart';
import '../support/test_database.dart';

String _token(String userId) =>
    'header.${base64UrlEncode(utf8.encode(jsonEncode({
          'sub': userId
        })))}.signature';
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  http.Client backend(
          {bool rejectMe = false,
          bool enabled = true,
          String? meBody,
          Map<String, Object>? config}) =>
      MockClient((request) async {
        switch (request.url.path) {
          case '/api/auth/config':
            return http.Response(
                jsonEncode(config ??
                    {
                      'enabled': enabled,
                      'issuer': 'https://app.rfind.de/auth/realms/con',
                      'clientId': 'con-app'
                    }),
                200);
          case '/api/auth/oidc':
            expect(jsonDecode(request.body)['accessToken'], 'access');
            return http.Response(jsonEncode({'authToken': _token('u1')}), 200);
          case '/api/auth/me':
            expect(request.headers['Authorization'], 'Bearer ${_token('u1')}');
            return http.Response(
                meBody ?? '{"id":"u1","encryptionKeySalt":"server-salt"}',
                rejectMe ? 503 : 200);
          default:
            throw StateError('Unexpected request ${request.url.path}');
        }
      });
  test(
      'native sign-in verifies account/salt while keeping local stories and pending edits',
      () async {
    final db = createTestDatabaseService();
    await db.initialize();
    final story = Event(title: 'Local story', dateTime: DateTime(2020));
    await db.saveEvent(story);
    final auth = AuthService(
        httpClient: backend(),
        beginSignIn: (config, locale, _) async {
          expect(config.clientId, 'con-app');
          expect(config.identityProvider, isNull);
          expect(locale, 'de');
          return 'access';
        });
    await auth.initialize();
    await auth.continueWithoutAccount();
    expect(await auth.signIn(), isTrue);
    expect(auth.userId, 'u1');
    expect(auth.encryptionSalt, 'server-salt');
    expect(auth.continuedWithoutAccount, isFalse);
    expect((await db.getEvent(story.id))!.title, 'Local story');
    expect(await db.getPendingChanges(), hasLength(1));
  });
  test('account creation uses registration and keeps existing local data',
      () async {
    final db = createTestDatabaseService();
    await db.initialize();
    final story = Event(title: 'Guest story', dateTime: DateTime(2020));
    await db.saveEvent(story);
    final auth = AuthService(
        httpClient: backend(),
        beginSignIn: (config, locale, _) async {
          expect(config.createAccount, isTrue);
          return 'access';
        });
    await auth.continueWithoutAccount();
    expect(await auth.signIn(createAccount: true), isTrue);
    expect((await db.getEvent(story.id))!.title, 'Guest story');
    expect(await db.getPendingChanges(), hasLength(1));
  });
  for (final provider in ['', 'google', 'another-provider']) {
    test('sign-in forwards trusted provider "$provider" and creation intent',
        () async {
      final auth = AuthService(
          httpClient: backend(),
          beginSignIn: (config, locale, _) async {
            expect(config.identityProvider, provider);
            expect(config.createAccount, isTrue);
            expect(config.clientId, 'con-app');
            expect(locale, 'en');
            return 'access';
          });
      expect(
          await auth.signIn(
              locale: 'en', createAccount: true, identityProvider: provider),
          isTrue);
      expect(auth.isAuthenticated, isTrue);
    });
  }

  test('ZITADEL sign-in passes the native client and served scope on', () async {
    final auth = AuthService(
        httpClient: backend(config: {
          'enabled': true,
          'issuer': 'https://auth.coflnet.com',
          'clientId': 'browser',
          'nativeClientId': 'native',
          'scope': 'openid org'
        }),
        beginSignIn: (config, _, __) async {
          expect(config.issuer, 'https://auth.coflnet.com');
          expect(config.clientId, 'native');
          expect(config.scope, 'openid org');
          return 'access';
        });
    expect(await auth.signIn(), isTrue);
  });

  for (final sent in ['105', null]) {
    test('Google sign-in with provider ID $sent sets the authorize scope',
        () async {
      final auth = AuthService(
          httpClient: backend(config: {
            'enabled': true,
            'issuer': 'https://auth.coflnet.com',
            'clientId': 'browser',
            'nativeClientId': 'native',
            'scope': 'openid org',
            'googleProviderId': ?sent,
          }),
          beginSignIn: (config, _, __) async {
            expect(
                config.authorizationScope,
                sent == null
                    ? 'openid org'
                    : 'openid org urn:zitadel:iam:org:idp:id:105');
            return 'access';
          });
      expect(await auth.signIn(identityProvider: 'google'), isTrue);
    });
  }

  test('web callback completes during initialize even in remembered local mode',
      () async {
    SharedPreferences.setMockInitialValues({'continued_without_account': true});
    final auth =
        AuthService(httpClient: backend(), finishSignIn: (_) async => 'access');
    await auth.initialize();
    expect(auth.isAuthenticated, isTrue);
    expect(auth.encryptionSalt, 'server-salt');
    expect(auth.continuedWithoutAccount, isFalse);
  });
  test('verified account profile is displayed and cleared on logout', () async {
    final auth = AuthService(
        httpClient: backend(meBody:
            '{"id":"u1","encryptionKeySalt":"server-salt","name":" Ada Example ","email":" ada@example.test "}'),
        beginSignIn: (_, __, ___) async => 'access');
    expect(await auth.signIn(), isTrue);
    expect(auth.userName, 'Ada Example');
    expect(auth.userEmail, 'ada@example.test');
    await auth.logout();
    expect(auth.userName, isNull);
    expect(auth.userEmail, isNull);
  });
  test('restored sessions refresh profile without replacing the session', () async {
    SharedPreferences.setMockInitialValues({
      'auth_token': _token('u1'), 'user_id': 'u1',
      'encryption_salt': 'server-salt',
    });
    var unavailable = false;
    final auth = AuthService(httpClient: MockClient((request) async {
      expect(request.url.path, '/api/auth/me');
      expect(request.headers['Authorization'], 'Bearer ${_token('u1')}');
      return http.Response(unavailable ? '{}' :
          '{"id":"u1","encryptionKeySalt":"server-salt","name":"Ada Example","email":"ada@example.test"}',
          unavailable ? 503 : 200);
    }));
    await auth.initialize();
    await auth.refreshUserInfo();
    expect(auth.userName, 'Ada Example');
    expect(auth.userEmail, 'ada@example.test');
    unavailable = true;
    await auth.refreshUserInfo();
    expect(auth.userEmail, 'ada@example.test');
    expect(auth.token, _token('u1'));
    expect(auth.encryptionSalt, 'server-salt');
  });
  for (final change in ['logout', 'account']) {
    test('late profile response cannot cross $change', () async {
      SharedPreferences.setMockInitialValues({
        'auth_token': _token('u1'), 'user_id': 'u1',
        'encryption_salt': 'server-salt',
      });
      final response = Completer<http.Response>();
      final auth = AuthService(httpClient: MockClient((_) => response.future));
      await auth.initialize();
      final refresh = auth.refreshUserInfo();
      if (change == 'logout') {
        await auth.logout();
      } else {
        SharedPreferences.setMockInitialValues({
          'auth_token': _token('u2'), 'user_id': 'u2',
          'encryption_salt': 'other-salt',
        });
        await auth.initialize();
      }
      response.complete(http.Response(
          '{"id":"u1","encryptionKeySalt":"server-salt","name":"Old user","email":"old@example.test"}', 200));
      await refresh;
      expect(auth.userName, isNull);
      expect(auth.userEmail, isNull);
      expect(auth.userId, change == 'logout' ? null : 'u2');
    });
  }
  test(
      'failed account verification does not adopt token or replace previous identity salt',
      () async {
    final db = createTestDatabaseService();
    await db.initialize();
    final draft = Event(title: 'Unsent local draft', dateTime: DateTime(2020));
    await db.saveEvent(draft);
    SharedPreferences.setMockInitialValues({
      'auth_token': _token('old'),
      'user_id': 'old',
      'encryption_salt': 'old-salt'
    });
    final auth = AuthService(
        httpClient: backend(rejectMe: true),
        beginSignIn: (_, __, ___) async => 'access');
    await auth.initialize();
    expect(await auth.signIn(), isFalse);
    expect(auth.signInUnavailable, isTrue);
    expect(auth.signInFailed, isFalse);
    expect(auth.userId, 'old');
    expect(auth.encryptionSalt, 'old-salt');
    expect(auth.token, _token('old'));
    expect((await db.getEvent(draft.id))!.title, 'Unsent local draft');
    expect(await db.getPendingChanges(), hasLength(1));
  });
  for (final body in [
    '{}',
    '{"id":"u1"}',
    '{"id":"other","encryptionKeySalt":"salt"}',
    'not-json'
  ]) {
    test(
        'malformed or mismatched account response preserves previous identity: $body',
        () async {
      SharedPreferences.setMockInitialValues({
        'auth_token': _token('old'),
        'user_id': 'old',
        'encryption_salt': 'old-salt'
      });
      final auth = AuthService(
          httpClient: backend(meBody: body),
          beginSignIn: (_, __, ___) async => 'access');
      await auth.initialize();
      expect(await auth.signIn(), isFalse);
      expect(auth.signInFailed, isTrue);
      expect(auth.token, _token('old'));
      expect(auth.userId, 'old');
      expect(auth.encryptionSalt, 'old-salt');
      final preferences = await SharedPreferences.getInstance();
      expect(preferences.getString('encryption_salt'), 'old-salt');
    });
  }
  test('unavailable config keeps local mode and never opens identity browser',
      () async {
    final auth = AuthService(
        httpClient: backend(enabled: false),
        beginSignIn: (_, __, ___) async => throw StateError('must not launch'));
    await auth.initialize();
    await auth.continueWithoutAccount();
    expect(await auth.signIn(), isFalse);
    expect(auth.signInUnavailable, isTrue);
    expect(auth.continuedWithoutAccount, isTrue);
    expect(auth.isAuthenticated, isFalse);
  });
  test('callback rejection remains visible until local action clears the error',
      () async {
    SharedPreferences.setMockInitialValues({'continued_without_account': true});
    final auth = AuthService(
        finishSignIn: (_) async =>
            throw const FormatException('Invalid state'));
    await auth.initialize();
    expect(auth.signInFailed, isTrue);
    expect(auth.isAuthenticated, isFalse);
    await auth.continueWithoutAccount();
    expect(auth.signInFailed, isFalse);
    expect(auth.continuedWithoutAccount, isTrue);
  });
}
