import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:http/http.dart' as http;
import 'package:relationship_manager/services/oidc/auth_transport.dart';
import 'package:relationship_manager/services/oidc/oidc_flow.dart';
import 'package:relationship_manager/services/oidc/oidc_native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('crossingthestreams.io/flutter_appauth');
  late List<MethodCall> calls;
  var omitVerifier = false;
  setUp(() {
    calls = [];
    omitVerifier = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'authorize') {
        return {
          'authorizationCode': 'one-use',
          'codeVerifier': omitVerifier ? null : 'pkce',
          'nonce': 'nonce'
        };
      }
      if (call.method == 'token') {
        return {'accessToken': 'access', 'tokenType': 'Bearer'};
      }
      throw StateError('Unexpected SDK call ${call.method}');
    });
  });
  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));
  test('native split exchange preserves SDK PKCE nonce and exact redirect',
      () async {
    final client = MockClient((_) async => http.Response('{}', 200));
    final token = await authCompletion(() => beginOidcLogin(
        const OidcConfig('https://app.rfind.de/auth/realms/con', 'con-app'),
        'de',
        client));
    expect(token, 'access');
    expect(calls.map((x) => x.method), ['authorize', 'token']);
    expect((calls.first.arguments as Map)['additionalParameters'],
        {'ui_locales': 'de'});
    final request = calls.last.arguments as Map;
    expect(request['authorizationCode'], 'one-use');
    expect(request['codeVerifier'], 'pkce');
    expect(request['nonce'], 'nonce');
    expect(request['redirectUrl'], 'com.coflnet.con:/oauthredirect');
  });
  test('native account creation uses the SDK registration prompt with PKCE',
      () async {
    await authCompletion(() => beginOidcLogin(
        const OidcConfig('https://auth.coflnet.com/auth/realms/con', 'con-app',
            createAccount: true),
        'de',
        MockClient((_) async => http.Response('{}', 200))));
    final request = calls.first.arguments as Map;
    expect(request['promptValues'], ['create']);
    expect((calls.last.arguments as Map)['codeVerifier'], 'pkce');
  });
  test('native missing verifier cannot exchange or replay a code', () async {
    omitVerifier = true;
    await expectLater(
        authCompletion(() => beginOidcLogin(
            const OidcConfig('https://app.rfind.de/auth/realms/con', 'con-app'),
            'en',
            MockClient((_) async => http.Response('{}', 200)))),
        throwsFormatException);
    expect(calls.map((x) => x.method), ['authorize']);
  });

  for (final provider in ['', 'google', 'another-provider']) {
    test('native provider "$provider" keeps SDK PKCE and nonce', () async {
      final token = await authCompletion(() => beginOidcLogin(
          OidcConfig('https://auth.coflnet.com/auth/realms/con', 'con-app',
              createAccount: true, identityProvider: provider),
          'en',
          MockClient((_) async => http.Response('{}', 200))));
      expect(token, 'access');
      final request = calls.first.arguments as Map;
      expect(request['additionalParameters'],
          {'ui_locales': 'en', 'kc_idp_hint': provider});
      expect(request['promptValues'], provider.isEmpty ? ['create'] : null);
      final exchange = calls.last.arguments as Map;
      expect(exchange['codeVerifier'], 'pkce');
      expect(exchange['nonce'], 'nonce');
      expect(exchange['redirectUrl'], 'com.coflnet.con:/oauthredirect');
    });
  }

  group('ZITADEL', () {
    const issuer = 'https://auth.coflnet.com';
    const config = OidcConfig(issuer, 'native',
        identityProvider: 'google', zitadelScope: 'openid profile org');
    Future<http.Response> discovery(String tokenEndpoint) async =>
        http.Response(
            '{"issuer":"$issuer",'
            '"authorization_endpoint":"$issuer/oauth/v2/authorize",'
            '"token_endpoint":"$tokenEndpoint"}',
            200);

    test('the SDK gets checked endpoints and scopes but no Keycloak hint',
        () async {
      final client =
          MockClient((_) => discovery('$issuer/oauth/v2/token'));
      expect(
          await authCompletion(() => beginOidcLogin(config, 'de', client)),
          'access');
      for (final call in calls) {
        final request = call.arguments as Map;
        expect(request['clientId'], 'native');
        expect(request['discoveryUrl'], isNull);
        expect(request['scopes'], ['openid', 'profile', 'org']);
        expect(request['redirectUrl'], 'com.coflnet.con:/oauthredirect');
        expect(request['serviceConfiguration'], {
          'authorizationEndpoint': '$issuer/oauth/v2/authorize',
          'tokenEndpoint': '$issuer/oauth/v2/token',
          'endSessionEndpoint': null,
        });
      }
      expect((calls.first.arguments as Map)['additionalParameters'],
          {'ui_locales': 'de'});
      final exchange = calls.last.arguments as Map;
      expect(exchange['authorizationCode'], 'one-use');
      expect(exchange['codeVerifier'], 'pkce');
      expect(exchange['nonce'], 'nonce');
    });

    for (final provider in ['google', '']) {
      test('only Google adds the provider scope to authorize: "$provider"',
          () async {
        final client = MockClient((_) => discovery('$issuer/oauth/v2/token'));
        await authCompletion(() => beginOidcLogin(
            OidcConfig(issuer, 'native',
                identityProvider: provider,
                zitadelScope: 'openid org',
                googleProviderId: '105'),
            'de',
            client));
        expect((calls.first.arguments as Map)['scopes'], [
          'openid',
          'org',
          if (provider == 'google') 'urn:zitadel:iam:org:idp:id:105',
        ]);
        expect((calls.last.arguments as Map)['scopes'], ['openid', 'org']);
      });
    }

    test('a foreign endpoint never opens the browser', () async {
      final client = MockClient((_) => discovery('https://evil.example/token'));
      await expectLater(
          authCompletion(() => beginOidcLogin(config, 'de', client)),
          throwsFormatException);
      expect(calls, isEmpty);
    });

    test('discovery does not start the deadline before the human wait',
        () async {
      final client = MockClient((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return discovery('$issuer/oauth/v2/token');
      });
      await authCompletion(() async {
        await beginOidcLogin(config, 'de', client);
        expect(authRemaining(), greaterThan(const Duration(milliseconds: 7800)));
      });
    });
  });
}
