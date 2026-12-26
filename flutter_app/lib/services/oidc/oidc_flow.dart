import 'dart:convert';
import 'auth_transport.dart';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;

const allowInsecureLocalOidc =
    bool.fromEnvironment('ALLOW_INSECURE_LOCAL_OIDC');

class OidcConfig {
  final String issuer;
  final String clientId;
  final bool createAccount;
  final String? identityProvider;

  /// Sent by the server only for ZITADEL; null means Keycloak.
  final String? zitadelScope;

  /// ZITADEL only and optional; older servers do not send it.
  final String? googleProviderId;
  const OidcConfig(this.issuer, this.clientId,
      {this.createAccount = false,
      this.identityProvider,
      this.zitadelScope,
      this.googleProviderId});
  bool get isZitadel => zitadelScope != null;
  String get scope => zitadelScope ?? 'openid profile email';

  /// For the authorize request only: ZITADEL then redirects to Google itself.
  String get authorizationScope {
    final googleId = googleProviderId;
    if (!isZitadel || identityProvider != 'google' || googleId == null) {
      return scope;
    }
    return '$scope urn:zitadel:iam:org:idp:id:$googleId';
  }

  /// Keycloak's identity provider hint; ZITADEL shows its own choice.
  String? get keycloakProviderHint => isZitadel ? null : identityProvider;
  bool get allowInsecureConnections =>
      allowInsecureLocalOidc &&
      Uri.parse(issuer).scheme == 'http' &&
      ['127.0.0.1', 'localhost', '::1'].contains(Uri.parse(issuer).host);

  factory OidcConfig.fromJson(Map<String, dynamic> json,
      {bool isWeb = kIsWeb}) {
    final scope = json['scope'];
    final clientId =
        json[scope == null || isWeb ? 'clientId' : 'nativeClientId'];
    final issuer = Uri.parse(json['issuer'] as String);
    if (json['enabled'] != true ||
        !(issuer.scheme == 'https' ||
            (allowInsecureLocalOidc &&
                issuer.scheme == 'http' &&
                ['127.0.0.1', 'localhost', '::1'].contains(issuer.host))) ||
        issuer.host.isEmpty ||
        issuer.userInfo.isNotEmpty ||
        issuer.hasQuery ||
        issuer.hasFragment ||
        issuer.toString().endsWith('/') ||
        !_validClient(clientId, scope) ||
        !_validProviderId(json['googleProviderId'])) {
      throw const FormatException('Sign-in configuration unavailable');
    }
    return OidcConfig(issuer.toString(), clientId as String,
        zitadelScope: scope as String?,
        googleProviderId: json['googleProviderId'] as String?);
  }

  static bool _validClient(Object? clientId, Object? scope) {
    if (scope == null) return clientId == 'con-app';
    return scope is String &&
        scope.split(' ').contains('openid') &&
        clientId is String &&
        clientId.isNotEmpty;
  }

  // Digits only, so the value cannot add further scopes.
  static bool _validProviderId(Object? id) =>
      id == null || id is String && RegExp(r'^[0-9]+$').hasMatch(id);
}

class OidcEndpoints {
  final Uri authorization;
  final Uri token;
  const OidcEndpoints(this.authorization, this.token);

  static Future<OidcEndpoints> resolve(
      OidcConfig config, http.Client client) async {
    if (config.isZitadel) return _discover(config.issuer, client);
    final base = '${config.issuer}/protocol/openid-connect';
    return OidcEndpoints(Uri.parse('$base/auth'), Uri.parse('$base/token'));
  }

  static Future<OidcEndpoints> _discover(
      String issuer, http.Client client) async {
    final response = await authRequest(
        Uri.parse('$issuer/.well-known/openid-configuration'),
        client: client);
    if (response.statusCode != 200) {
      throw const FormatException('Sign-in discovery failed');
    }
    final document = jsonDecode(response.body) as Map<String, dynamic>;
    if (document['issuer'] != issuer) {
      throw const FormatException('Sign-in issuer mismatch');
    }
    return OidcEndpoints(
        _onIssuerOrigin(document['authorization_endpoint'], issuer),
        _onIssuerOrigin(document['token_endpoint'], issuer));
  }

  static Uri _onIssuerOrigin(Object? value, String issuer) {
    final endpoint = value is String ? Uri.tryParse(value) : null;
    final expected = Uri.parse(issuer);
    if (endpoint == null ||
        endpoint.scheme != expected.scheme ||
        endpoint.host != expected.host ||
        endpoint.port != expected.port ||
        endpoint.userInfo.isNotEmpty ||
        endpoint.hasFragment) {
      throw const FormatException('Sign-in endpoint outside the issuer');
    }
    return endpoint;
  }
}

/// Per-tab PKCE transaction. Consume before any network request, including a
/// rejected callback, so replay and parallel callbacks cannot reuse a code.
class OidcWebFlow {
  final String Function() currentUrl;
  final String? Function() readSession;
  final void Function(String) writeSession;
  final void Function() clearSession;
  final void Function(String) navigate;
  final void Function(String) replaceUrl;
  final DateTime Function() now;
  OidcWebFlow(
      {required this.currentUrl,
      required this.readSession,
      required this.writeSession,
      required this.clearSession,
      required this.navigate,
      required this.replaceUrl,
      DateTime Function()? now})
      : now = now ?? DateTime.now;

  String _random() =>
      base64UrlEncode(List.generate(32, (_) => Random.secure().nextInt(256)))
          .replaceAll('=', '');

  Future<String?> login(
      OidcConfig config, String locale, http.Client client) async {
    final endpoints = await OidcEndpoints.resolve(config, client);
    final verifier = _random(), state = _random();
    final redirect = '${Uri.parse(currentUrl()).origin}/';
    writeSession(jsonEncode({
      'issuer': config.issuer,
      'clientId': config.clientId,
      if (config.isZitadel) 'scope': config.scope,
      'verifier': verifier,
      'state': state,
      'redirect': redirect,
      'created': now().millisecondsSinceEpoch
    }));
    navigate(endpoints.authorization.replace(queryParameters: {
      'client_id': config.clientId,
      'redirect_uri': redirect,
      'response_type': 'code',
      'scope': config.authorizationScope,
      'ui_locales': locale,
      'kc_idp_hint': ?config.keycloakProviderHint,
      if (config.createAccount && (config.identityProvider ?? '').isEmpty)
        'prompt': 'create',
      'state': state,
      'code_challenge_method': 'S256',
      'code_challenge':
          base64UrlEncode(sha256.convert(utf8.encode(verifier)).bytes)
              .replaceAll('=', ''),
    }).toString());
    return null; // Navigation resumes through finish() after the callback.
  }

  Future<String?> finish(http.Client client) async {
    final callback = Uri.parse(currentUrl());
    if (!callback.queryParameters.containsKey('code') &&
        !callback.queryParameters.containsKey('error')) {
      return null;
    }
    final stored = readSession();
    clearSession();
    final language = callback.queryParameters['lang'];
    final localeQuery =
        language == 'de' || language == 'en' ? '?lang=$language' : '';
    replaceUrl('${callback.origin}/$localeQuery');
    if (stored == null) {
      throw const FormatException('Sign-in session missing');
    }
    final session = jsonDecode(stored) as Map<String, dynamic>;
    final age = now().millisecondsSinceEpoch - (session['created'] as int);
    if (age < 0 ||
        age > const Duration(minutes: 10).inMilliseconds ||
        callback.queryParameters['state'] != session['state'] ||
        session['state'] is! String ||
        (session['state'] as String).isEmpty ||
        '${callback.origin}${callback.path}' != session['redirect'] ||
        (callback.queryParameters['iss'] != null &&
            callback.queryParameters['iss'] != session['issuer']) ||
        (!callback.queryParameters.containsKey('error') &&
            (callback.queryParameters['code'] ?? '').isEmpty)) {
      throw const FormatException('Sign-in verification failed');
    }
    if (['temporarily_unavailable', 'server_error']
        .contains(callback.queryParameters['error'])) {
      throw OidcUnavailable();
    }
    if (callback.queryParameters.containsKey('error')) {
      throw const FormatException('Sign-in denied');
    }
    final config = OidcConfig.fromJson({...session, 'enabled': true}, isWeb: true);
    final endpoints = await OidcEndpoints.resolve(config, client);
    final response = await authRequest(endpoints.token,
        body: {
          'client_id': config.clientId,
          'redirect_uri': session['redirect'],
          'grant_type': 'authorization_code',
          'code': callback.queryParameters['code']!,
          'code_verifier': session['verifier'],
        },
        client: client);
    if (response.statusCode != 200) {
      throw const FormatException('Sign-in exchange failed');
    }
    final accessToken =
        (jsonDecode(response.body) as Map<String, dynamic>)['access_token'];
    if (accessToken is! String || accessToken.isEmpty) {
      throw const FormatException('Missing access token');
    }
    return accessToken;
  }
}
