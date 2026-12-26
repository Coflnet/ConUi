import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:http/http.dart' as http;
import 'auth_transport.dart';
import 'oidc_flow.dart';

Future<String?> beginOidcLogin(
    OidcConfig config, String locale, http.Client client) async {
  const appAuth = FlutterAppAuth();
  const redirect = 'com.coflnet.con:/oauthredirect';
  // Own deadline: the shared one must not start before the human wait.
  final service =
      await authCompletion(() => _zitadelService(config, client));
  final discoveryUrl = service == null
      ? '${config.issuer}/.well-known/openid-configuration'
      : null;
  final scopes = config.scope.split(' ');
  final authorization = await appAuth.authorize(AuthorizationRequest(
    config.clientId,
    redirect,
    discoveryUrl: discoveryUrl,
    serviceConfiguration: service,
    allowInsecureConnections: config.allowInsecureConnections,
    scopes: config.authorizationScope.split(' '),
    additionalParameters: {
      'ui_locales': locale,
      'kc_idp_hint': ?config.keycloakProviderHint,
    },
    promptValues: config.createAccount && (config.identityProvider ?? '').isEmpty
        ? ['create']
        : null,
  )); // Human authorization has no machine-request deadline.
  if ((authorization.authorizationCode ?? '').isEmpty ||
      (authorization.codeVerifier ?? '').isEmpty ||
      (authorization.nonce ?? '').isEmpty) {
    throw const FormatException('Incomplete authorization');
  }
  final remaining = authRemaining();
  final result = await appAuth
      .token(TokenRequest(
        config.clientId,
        redirect,
        discoveryUrl: discoveryUrl,
        serviceConfiguration: service,
        allowInsecureConnections: config.allowInsecureConnections,
        authorizationCode: authorization.authorizationCode,
        codeVerifier: authorization.codeVerifier,
        nonce: authorization.nonce,
        scopes: scopes,
      ))
      .timeout(remaining, onTimeout: () => throw OidcUnavailable());
  return result.accessToken;
}

/// Checked ZITADEL endpoints; null leaves Keycloak discovery to the SDK.
Future<AuthorizationServiceConfiguration?> _zitadelService(
    OidcConfig config, http.Client client) async {
  if (!config.isZitadel) return null;
  final endpoints = await OidcEndpoints.resolve(config, client);
  return AuthorizationServiceConfiguration(
      authorizationEndpoint: endpoints.authorization.toString(),
      tokenEndpoint: endpoints.token.toString());
}

Future<String?> completeOidcLogin(http.Client client) async => null;
