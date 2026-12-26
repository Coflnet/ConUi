import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:relationship_manager/services/oidc/oidc_flow.dart';
import 'package:relationship_manager/services/oidc/auth_transport.dart';

void main() {
  const issuer = 'https://app.rfind.de/auth/realms/con';
  late OidcWebFlow flow;
  late String url;
  String? stored;
  String? navigated;
  late DateTime now;
  late int requests;
  late http.Client client;
  setUp(() {
    url = 'https://con.coflnet.com/';
    stored = null;
    navigated = null;
    now = DateTime(2026, 10, 3);
    requests = 0;
    flow = OidcWebFlow(
        currentUrl: () => url,
        readSession: () => stored,
        writeSession: (value) => stored = value,
        clearSession: () => stored = null,
        navigate: (value) => navigated = value,
        replaceUrl: (value) => url = value,
        now: () => now);
    client = MockClient((request) async {
      requests++;
      expect(stored, isNull, reason: 'consume before token exchange');
      expect(url, 'https://con.coflnet.com/');
      return http.Response('{"access_token":"idp-token"}', 200);
    });
  });
  Future<String> callback() async {
    await flow.login(const OidcConfig(issuer, 'con-app'), 'de', client);
    final authorize = Uri.parse(navigated!);
    final session = jsonDecode(stored!);
    expect(authorize.queryParameters['code_challenge_method'], 'S256');
    expect(
        authorize.queryParameters['code_challenge'],
        base64UrlEncode(sha256.convert(utf8.encode(session['verifier'])).bytes)
            .replaceAll('=', ''));
    expect(session['verifier'].length, 43);
    expect(authorize.queryParameters['ui_locales'], 'de');
    expect(authorize.queryParameters.containsKey('kc_idp_hint'), isFalse);
    return 'https://con.coflnet.com/?code=one-use&state=${session['state']}&iss=${Uri.encodeComponent(issuer)}';
  }

  test('account creation requests registration through the PKCE flow',
      () async {
    await flow.login(
        const OidcConfig(issuer, 'con-app', createAccount: true), 'de', client);
    final authorize = Uri.parse(navigated!);
    expect(authorize.queryParameters['prompt'], 'create');
    expect(authorize.queryParameters['code_challenge_method'], 'S256');
    final session = jsonDecode(stored!);
    url =
        'https://con.coflnet.com/?code=registration&state=${session['state']}';
    expect(await flow.finish(client), 'idp-token');
  });

  for (final provider in ['', 'google', 'another-provider']) {
    test('provider "$provider" preserves PKCE and account creation intent',
        () async {
      await flow.login(
          OidcConfig(issuer, 'con-app',
              createAccount: true, identityProvider: provider),
          'en', client);
      final authorize = Uri.parse(navigated!);
      final session = jsonDecode(stored!);
      expect(authorize.queryParameters['kc_idp_hint'], provider);
      expect(authorize.queryParameters['prompt'],
          provider.isEmpty ? 'create' : null);
      expect(authorize.queryParameters['code_challenge_method'], 'S256');
      expect(authorize.queryParameters['code_challenge'],
          base64UrlEncode(sha256.convert(utf8.encode(session['verifier'])).bytes)
              .replaceAll('=', ''));
      expect(authorize.queryParameters['redirect_uri'],
          'https://con.coflnet.com/');
      url =
          'https://con.coflnet.com/?code=provider-login&state=${session['state']}';
      expect(await flow.finish(client), 'idp-token');
      expect(requests, 1);
    });
  }

  test('server configuration cannot select an identity provider', () {
    final config = OidcConfig.fromJson({
      'enabled': true,
      'issuer': issuer,
      'clientId': 'con-app',
      'identityProvider': 'untrusted-provider',
    });
    expect(config.identityProvider, isNull);
  });

  test(
      'PKCE callback exchanges once and clears callback data before the request',
      () async {
    final originalCallback = await callback();
    url = originalCallback;
    expect(await flow.finish(client), 'idp-token');
    expect(requests, 1);
    url = originalCallback;
    await expectLater(flow.finish(client), throwsFormatException);
    expect(requests, 1);
  });
  test('switching locale during the exchange preserves one callback and login', () async {
    url = '${await callback()}&lang=de';
    client = MockClient((_) async {
      expect(stored, isNull);
      expect(url, 'https://con.coflnet.com/?lang=de');
      requests++;
      // The startup overlay changes only lang on the current document.
      url = Uri.parse(url).replace(queryParameters: {'lang': 'en'}).toString();
      expect(await flow.finish(client), isNull);
      return http.Response('{"access_token":"idp-token"}', 200);
    });
    expect(await flow.finish(client), 'idp-token');
    expect(url, 'https://con.coflnet.com/?lang=en');
    expect(requests, 1);
  });
  test('wrong state consumes the session without exchanging', () async {
    url = (await callback()).replaceFirst('state=', 'state=wrong');
    await expectLater(flow.finish(client), throwsFormatException);
    expect(stored, isNull);
    expect(requests, 0);
  });
  test('expired transaction cannot be replayed', () async {
    url = await callback();
    now = now.add(const Duration(minutes: 11));
    await expectLater(flow.finish(client), throwsFormatException);
    expect(stored, isNull);
    expect(requests, 0);
  });
  test('wrong callback origin and issuer are refused', () async {
    url = (await callback())
        .replaceFirst('https://con.coflnet.com', 'https://other.example');
    await expectLater(flow.finish(client), throwsFormatException);
    url = (await callback()).replaceFirst(Uri.encodeComponent(issuer),
        Uri.encodeComponent('https://other.example'));
    await expectLater(flow.finish(client), throwsFormatException);
    expect(requests, 0);
  });
  test('denied login and failed token exchange clean up for a retry', () async {
    url =
        (await callback()).replaceFirst('code=one-use', 'error=access_denied');
    await expectLater(flow.finish(client), throwsFormatException);
    expect(stored, isNull);
    url = await callback();
    await expectLater(
        flow.finish(MockClient((_) async => http.Response('{}', 503))),
        throwsA(isA<OidcUnavailable>()));
    expect(stored, isNull);
    expect(url, 'https://con.coflnet.com/');
  });
  test('valid temporary-unavailable callback clears state without exchanging',
      () async {
    url = (await callback())
        .replaceFirst('code=one-use', 'error=temporarily_unavailable');
    await expectLater(flow.finish(client), throwsA(isA<OidcUnavailable>()));
    expect(stored, isNull);
    expect(requests, 0);
  });
  test('no callback leaves local startup and pending state untouched',
      () async {
    await flow.login(const OidcConfig(issuer, 'con-app'), 'en', client);
    final pending = stored;
    expect(await flow.finish(client), isNull);
    expect(stored, pending);
    expect(requests, 0);
  });
  test('insecure review flag permits only exact loopback hosts', () {
    for (final host in ['localhost', '127.0.0.1', '[::1]']) {
      final config = {
        'enabled': true,
        'issuer': 'http://$host:18780/realms/con',
        'clientId': 'con-app'
      };
      if (allowInsecureLocalOidc) {
        expect(OidcConfig.fromJson(config).allowInsecureConnections, isTrue);
      } else {
        expect(() => OidcConfig.fromJson(config), throwsFormatException);
      }
    }
    for (final host in ['localhost.example', '127.0.0.2', 'remote.example']) {
      expect(
          () => OidcConfig.fromJson({
                'enabled': true,
                'issuer': 'http://$host:18780/realms/con',
                'clientId': 'con-app'
              }),
          throwsFormatException);
    }
  });
  test(
      'config forbids remote HTTP, credentials, unexpected clients and altered issuer URLs',
      () {
    for (final value in [
      'http://remote.example/realms/con',
      'https://user:password@id.example/realms/con',
      '$issuer/',
      '$issuer?other=1'
    ]) {
      expect(
          () => OidcConfig.fromJson(
              {'enabled': true, 'issuer': value, 'clientId': 'con-app'}),
          throwsFormatException);
    }
    expect(
        () => OidcConfig.fromJson(
            {'enabled': true, 'issuer': issuer, 'clientId': 'other-app'}),
        throwsFormatException);
    if (!allowInsecureLocalOidc) {
      expect(
          () => OidcConfig.fromJson({
                'enabled': true,
                'issuer': 'http://127.0.0.1:18780/realms/con',
                'clientId': 'con-app'
              }),
          throwsFormatException);
    }
  });

  group('ZITADEL', () {
    const zitadel = 'https://auth.coflnet.com';
    const scope = 'openid profile email urn:zitadel:iam:org:id:101 '
        'urn:zitadel:iam:org:project:id:102:aud';
    const served = {
      'enabled': true,
      'issuer': zitadel,
      'clientId': 'browser',
      'nativeClientId': 'native',
      'scope': scope,
    };
    const config =
        OidcConfig(zitadel, 'browser', zitadelScope: scope, identityProvider: 'google');
    late Map<String, dynamic> discovery;
    late List<http.Request> sent;
    late http.Client idp;
    setUp(() {
      discovery = {
        'issuer': zitadel,
        'authorization_endpoint': '$zitadel/oauth/v2/authorize',
        'token_endpoint': '$zitadel/oauth/v2/token',
      };
      sent = [];
      idp = MockClient((request) async {
        sent.add(request);
        return http.Response(
            request.url.path == '/oauth/v2/token'
                ? '{"access_token":"zitadel-token"}'
                : jsonEncode(discovery),
            200);
      });
    });

    test('each platform gets its own client', () {
      expect(OidcConfig.fromJson(served, isWeb: true).clientId, 'browser');
      expect(OidcConfig.fromJson(served, isWeb: false).clientId, 'native');
      expect(OidcConfig.fromJson(served, isWeb: true).scope, scope);
    });

    test('incomplete configuration is refused', () {
      for (final change in [
        {'nativeClientId': null},
        {'nativeClientId': ''},
        {'scope': 'profile'},
        {'scope': 1},
        {'scope': null},
      ]) {
        expect(() => OidcConfig.fromJson({...served, ...change}, isWeb: false),
            throwsFormatException);
      }
    });

    test('Google adds the provider scope to authorize and the callback works',
        () async {
      final google = OidcConfig.fromJson(
          {...served, 'googleProviderId': '105'},
          isWeb: true);
      await flow.login(
          OidcConfig(google.issuer, google.clientId,
              identityProvider: 'google',
              zitadelScope: google.zitadelScope,
              googleProviderId: google.googleProviderId),
          'de',
          idp);
      final authorize = Uri.parse(navigated!);
      expect(authorize.queryParameters['scope'],
          '$scope urn:zitadel:iam:org:idp:id:105');
      url = 'https://con.coflnet.com/?code=one-use'
          '&state=${authorize.queryParameters['state']}';
      expect(await flow.finish(idp), 'zitadel-token');
    });

    for (final provider in [null, '', 'another-provider']) {
      test('provider "$provider" keeps the served scope', () async {
        await flow.login(
            OidcConfig(zitadel, 'browser',
                zitadelScope: scope,
                identityProvider: provider,
                googleProviderId: '105'),
            'de',
            idp);
        expect(Uri.parse(navigated!).queryParameters['scope'], scope);
      });
    }

    test('Keycloak never gets the provider scope', () {
      const keycloak = OidcConfig(issuer, 'con-app',
          identityProvider: 'google', googleProviderId: '105');
      expect(keycloak.authorizationScope, 'openid profile email');
    });

    test('a provider ID other than digits is refused', () {
      for (final id in ['', 'google', '105 offline_access', 105]) {
        expect(
            () => OidcConfig.fromJson({...served, 'googleProviderId': id},
                isWeb: true),
            throwsFormatException);
      }
    });

    test('login and exchange use the discovered endpoints and served scope',
        () async {
      await flow.login(config, 'de', idp);
      final authorize = Uri.parse(navigated!);
      expect('${authorize.origin}${authorize.path}',
          '$zitadel/oauth/v2/authorize');
      expect(authorize.queryParameters['scope'], scope);
      expect(authorize.queryParameters['client_id'], 'browser');
      expect(authorize.queryParameters.containsKey('kc_idp_hint'), isFalse);
      url = 'https://con.coflnet.com/?code=one-use'
          '&state=${authorize.queryParameters['state']}';
      expect(await flow.finish(idp), 'zitadel-token');
      expect(sent.last.url.toString(), '$zitadel/oauth/v2/token');
      expect(sent.last.bodyFields['client_id'], 'browser');
      expect(authorize.queryParameters['code_challenge_method'], 'S256');
      final verifier = sent.last.bodyFields['code_verifier']!;
      expect(
          authorize.queryParameters['code_challenge'],
          base64UrlEncode(sha256.convert(utf8.encode(verifier)).bytes)
              .replaceAll('=', ''));
    });

    for (final change in {
      'authorization_endpoint': 'https://evil.example/oauth/v2/authorize',
      'token_endpoint': 'https://auth.coflnet.com.evil.example/token',
      'issuer': '$zitadel/',
    }.entries) {
      test('discovery with a foreign ${change.key} never navigates', () async {
        discovery[change.key] = change.value;
        await expectLater(flow.login(config, 'de', idp), throwsFormatException);
        expect(navigated, isNull);
        expect(stored, isNull);
      });
    }

    test('endpoints need the issuer scheme, port and no credentials', () async {
      for (final value in [
        'http://auth.coflnet.com/token',
        'https://auth.coflnet.com:8443/token',
        'https://user@auth.coflnet.com/token',
        '/oauth/v2/token',
        null,
      ]) {
        discovery['token_endpoint'] = value;
        await expectLater(
            OidcEndpoints.resolve(config, idp), throwsFormatException);
      }
    });

    test('a changed token endpoint never receives the code', () async {
      await flow.login(config, 'de', idp);
      final state = Uri.parse(navigated!).queryParameters['state'];
      discovery['token_endpoint'] = 'https://evil.example/token';
      url = 'https://con.coflnet.com/?code=one-use&state=$state';
      await expectLater(flow.finish(idp), throwsFormatException);
      expect(sent.every((request) => request.method == 'GET'), isTrue);
    });
  });

  test('Keycloak keeps its paths without a discovery request', () async {
    await flow.login(const OidcConfig(issuer, 'con-app'), 'de', client);
    expect(requests, 0);
    expect(navigated, startsWith('$issuer/protocol/openid-connect/auth?'));
    expect(Uri.parse(navigated!).queryParameters['scope'],
        'openid profile email');
    expect(jsonDecode(stored!).containsKey('scope'), isFalse);
  });
}
