using Microsoft.IdentityModel.JsonWebTokens;
using Microsoft.IdentityModel.Protocols;
using Microsoft.IdentityModel.Protocols.OpenIdConnect;
using Microsoft.IdentityModel.Tokens;
using System.Net;
using System.Net.Http.Headers;
using System.Security.Claims;
using System.Text.Json;

namespace RelationshipManager.Api.Auth;

public sealed record OidcIdentity(string ProviderId, string? Name, string? Email, string? AlternateProviderId = null);

public sealed class OidcTokenVerifier
{
    private readonly OidcSettings _settings;
    private readonly IHttpClientFactory _clients;
    private readonly ConfigurationManager<OpenIdConnectConfiguration>? _configuration;
    private readonly JsonWebTokenHandler _handler = new() { MapInboundClaims = false };

    public OidcTokenVerifier(OidcSettings settings, IHttpClientFactory clients)
    {
        _settings = settings;
        _clients = clients;
        if (settings.Enabled)
        {
            _configuration = new ConfigurationManager<OpenIdConnectConfiguration>(
                settings.Issuer + "/.well-known/openid-configuration",
                new OpenIdConnectConfigurationRetriever(),
                new HttpDocumentRetriever(clients.CreateClient("oidc")) { RequireHttps = settings.RequireHttps });
        }
    }

    public async Task<OidcIdentity> VerifyAsync(string accessToken, CancellationToken cancellationToken)
    {
        if (_configuration == null) throw new InvalidOperationException("OIDC is not configured.");
        var configuration = await _configuration.GetConfigurationAsync(cancellationToken)
            .WaitAsync(TimeSpan.FromSeconds(8), cancellationToken);
        if (configuration.Issuer != _settings.Issuer)
            throw new InvalidOperationException("OIDC discovery issuer does not match server configuration.");
        if (_settings.IsZitadel && configuration.JwksUri?.StartsWith(_settings.Issuer + "/", StringComparison.Ordinal) != true)
            throw new InvalidOperationException("OIDC signing keys are not on the issuer's origin.");
        var result = await _handler.ValidateTokenAsync(accessToken, new TokenValidationParameters
        {
            RequireSignedTokens = true,
            RequireExpirationTime = true,
            ValidateIssuerSigningKey = true,
            IssuerSigningKeys = configuration.SigningKeys,
            ValidAlgorithms = new[] { SecurityAlgorithms.RsaSha256 },
            ValidateIssuer = true,
            ValidIssuer = _settings.Issuer,
            IssuerValidator = (issuer, _, _) => _settings.AcceptsIssuer(issuer) ? issuer
                : throw new SecurityTokenInvalidIssuerException("Untrusted or expired issuer transition."),
            ValidateAudience = true,
            ValidAudience = _settings.Audience,
            IgnoreTrailingSlashWhenValidatingAudience = false,
            ValidateLifetime = true,
            // ZITADEL sets nbf to the issue time, so a slightly slow API clock would reject fresh tokens.
            ClockSkew = _settings.IsZitadel ? TimeSpan.FromMinutes(1) : TimeSpan.Zero
        });
        if (!result.IsValid)
        {
            if (result.Exception is SecurityTokenSignatureKeyNotFoundException)
                _configuration.RequestRefresh();
            throw new SecurityTokenException("OIDC access token verification failed.");
        }
        var claims = result.ClaimsIdentity;
        var clientIds = claims.FindAll(_settings.IsZitadel ? "client_id" : "azp").ToArray();
        var subjects = claims.FindAll("sub").ToArray();
        if (clientIds.Length != 1 || !_settings.AcceptsClient(clientIds[0].Value)
            || subjects.Length != 1 || string.IsNullOrWhiteSpace(subjects[0].Value))
            throw new SecurityTokenException("OIDC subject or authorized party is invalid.");

        // Namespace by both issuer and subject. Never link identities by email.
        var providerId = "oidc:" + JsonSerializer.Serialize(new[] { _settings.AccountNamespaceIssuer, subjects[0].Value });
        if (_settings.IsZitadel)
        {
            RequireZitadelAccessToken(claims);
            return await GetZitadelIdentityAsync(providerId, subjects[0].Value, accessToken, cancellationToken);
        }
        var email = claims.FindFirst("email_verified")?.Value == "true" ? claims.FindFirst("email")?.Value : null;
        var alternate = _settings.AccountNamespaceIssuer != _settings.Issuer
            ? "oidc:" + JsonSerializer.Serialize(new[] { _settings.Issuer, subjects[0].Value }) : null;
        return new OidcIdentity(providerId, claims.FindFirst("name")?.Value, email, alternate);
    }

    private void RequireZitadelAccessToken(ClaimsIdentity claims)
    {
        var owners = claims.FindAll("urn:zitadel:iam:user:resourceowner:id").ToArray();
        // ZITADEL ID tokens can share the project audience, but only access tokens carry a jti.
        var tokenIds = claims.FindAll("jti").ToArray();
        if (owners.Length != 1 || owners[0].Value != _settings.OrganizationId
            || tokenIds.Length != 1 || string.IsNullOrWhiteSpace(tokenIds[0].Value))
            throw new SecurityTokenException("ZITADEL access token or organization is invalid.");
    }

    private async Task<OidcIdentity> GetZitadelIdentityAsync(string providerId, string subject, string accessToken, CancellationToken cancellationToken)
    {
        using var client = _clients.CreateClient("oidc");
        using var request = new HttpRequestMessage(HttpMethod.Get, _settings.Issuer + "/oidc/v1/userinfo");
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", accessToken);
        using var response = await client.SendAsync(request, cancellationToken);
        if (response.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden)
            throw new SecurityTokenException("ZITADEL rejected the access token.");
        response.EnsureSuccessStatusCode();
        using var profile = await JsonDocument.ParseAsync(await response.Content.ReadAsStreamAsync(cancellationToken),
            new JsonDocumentOptions { AllowDuplicateProperties = false }, cancellationToken);
        var claims = profile.RootElement;
        if (claims.ValueKind != JsonValueKind.Object || StringClaim(claims, "sub") != subject)
            throw new SecurityTokenException("ZITADEL UserInfo subject does not match the access token.");
        var verified = claims.TryGetProperty("email_verified", out var flag) && flag.ValueKind == JsonValueKind.True;
        return new OidcIdentity(providerId, StringClaim(claims, "name"), verified ? StringClaim(claims, "email") : null);
    }

    private static string? StringClaim(JsonElement claims, string name) =>
        claims.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
}
