using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.Extensions.Configuration;
using Microsoft.IdentityModel.JsonWebTokens;
using Microsoft.IdentityModel.Tokens;
using RelationshipManager.Api.Auth;
using RelationshipManager.Api.Models;

namespace RelationshipManager.Api.Tests;

public class ZitadelLoginTests
{
    private const string Issuer = OidcSettings.ZitadelIssuer;
    private const string Organization = "101";
    private const string Project = "102";
    private const string BrowserClient = "103";
    private const string NativeClient = "104";
    private const string Subject = "zitadel-user";
    private const string OwnerClaim = "urn:zitadel:iam:user:resourceowner:id";

    private sealed class ZitadelHandler(RSA rsa) : HttpMessageHandler
    {
        public string JwksUri { get; set; } = Issuer + "/oauth/v2/keys";
        public string Profile { get; set; } =
            $$"""{"sub":"{{Subject}}","name":"Anna","email":"anna@example.test","email_verified":true}""";
        public HttpStatusCode ProfileStatus { get; set; } = HttpStatusCode.OK;
        public bool ProfileTimesOut { get; set; }
        public string? ProfileToken { get; private set; }
        public int ProfileRequests { get; private set; }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var url = request.RequestUri!.AbsoluteUri;
            if (url == Issuer + "/.well-known/openid-configuration")
                return Json(JsonSerializer.Serialize(new { issuer = Issuer, jwks_uri = JwksUri }));
            if (url == JwksUri) return Json(JsonSerializer.Serialize(new { keys = new[] { PublicKey() } }));
            if (url != Issuer + "/oidc/v1/userinfo") throw new InvalidOperationException("Unexpected request URL.");
            ProfileRequests++;
            ProfileToken = request.Headers.Authorization?.Parameter;
            if (ProfileTimesOut) throw new TaskCanceledException("timeout");
            return Json(Profile, ProfileStatus);
        }

        private object PublicKey()
        {
            var key = rsa.ExportParameters(false);
            return new { kty = "RSA", kid = "test-key", use = "sig", alg = "RS256",
                n = Base64UrlEncoder.Encode(key.Modulus!), e = Base64UrlEncoder.Encode(key.Exponent!) };
        }

        private static Task<HttpResponseMessage> Json(string body, HttpStatusCode status = HttpStatusCode.OK) =>
            Task.FromResult(new HttpResponseMessage(status) { Content = new StringContent(body, Encoding.UTF8, "application/json") });
    }

    private static Dictionary<string, string?> Settings() => new()
    {
        ["Oidc:Issuer"] = Issuer,
        ["Oidc:ClientId"] = BrowserClient,
        ["Oidc:NativeClientId"] = NativeClient,
        ["Oidc:Audience"] = Project,
        ["Oidc:OrganizationId"] = Organization
    };

    private static TestWebApplicationFactory CreateFactory(ZitadelHandler handler)
    {
        var factory = new TestWebApplicationFactory { OidcHttpHandler = handler, Environment = "Production" };
        foreach (var (key, value) in Settings()) factory.ConfigOverrides[key] = value;
        return factory;
    }

    private static string MintToken(RSA rsa, string? changedClaim = null, object? value = null, int expiresInMinutes = 5)
    {
        var claims = new Dictionary<string, object>
        {
            ["iss"] = Issuer, ["sub"] = Subject, ["aud"] = new[] { BrowserClient, NativeClient, Project },
            ["client_id"] = BrowserClient, ["jti"] = "token-id", [OwnerClaim] = Organization
        };
        if (changedClaim != null) claims.Remove(changedClaim);
        if (changedClaim != null && value != null) claims[changedClaim] = value;
        return new JsonWebTokenHandler().CreateToken(new SecurityTokenDescriptor
        {
            Claims = claims,
            NotBefore = DateTime.UtcNow.AddMinutes(-20),
            Expires = DateTime.UtcNow.AddMinutes(expiresInMinutes),
            SigningCredentials = new SigningCredentials(new RsaSecurityKey(rsa) { KeyId = "test-key" }, SecurityAlgorithms.RsaSha256)
        });
    }

    private static string Provider(string issuer) => "oidc:" + JsonSerializer.Serialize(new[] { issuer, Subject });

    private static Task<HttpResponseMessage> Login(HttpClient client, string token) =>
        client.PostAsJsonAsync("/api/auth/oidc", new { accessToken = token });

    [Test]
    public async Task Config_ServesBothClientsAndTheRequiredScopes()
    {
        using var rsa = RSA.Create(2048);
        await using var factory = CreateFactory(new ZitadelHandler(rsa));
        using var client = await factory.StartAsync();
        var config = await client.GetFromJsonAsync<JsonElement>("/api/auth/config");
        Assert.That(config.GetProperty("enabled").GetBoolean(), Is.True);
        Assert.That(config.GetProperty("issuer").GetString(), Is.EqualTo(Issuer));
        Assert.That(config.GetProperty("clientId").GetString(), Is.EqualTo(BrowserClient));
        Assert.That(config.GetProperty("nativeClientId").GetString(), Is.EqualTo(NativeClient));
        Assert.That(config.GetProperty("scope").GetString(), Is.EqualTo(
            "openid profile email urn:zitadel:iam:org:id:101 urn:zitadel:iam:org:project:id:102:aud"));
    }

    [TestCase(BrowserClient)]
    [TestCase(NativeClient)]
    public async Task ValidToken_CreatesASeparateUser_WithTheUserInfoProfile(string clientId)
    {
        using var rsa = RSA.Create(2048);
        var handler = new ZitadelHandler(rsa);
        await using var factory = CreateFactory(handler);
        // The Keycloak account has the same email and subject text, and must stay untouched.
        var keycloakUser = new User { Id = Guid.NewGuid(), AuthProviderId = Provider(OidcSettings.OldIssuer),
            Email = "anna@example.test", EncryptionKeySalt = "old-salt" };
        await factory.UserStore.UpsertAsync(keycloakUser);
        using var client = await factory.StartAsync();
        var token = MintToken(rsa, "client_id", clientId);
        var response = await Login(client, token);
        Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.OK), await response.Content.ReadAsStringAsync());
        Assert.That(handler.ProfileToken, Is.EqualTo(token));
        var session = (await response.Content.ReadFromJsonAsync<TokenContainer>())!.AuthToken;
        Assert.That(new JsonWebToken(session).GetClaim(AuthService.VerifiedEmailClaim).Value, Is.EqualTo("anna@example.test"));
        client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", session);
        var user = (await client.GetFromJsonAsync<User>("/api/auth/me"))!;
        Assert.That(user.AuthProviderId, Is.EqualTo(Provider(Issuer)));
        Assert.That(user.Name, Is.EqualTo("Anna"));
        Assert.That(user.Email, Is.EqualTo("anna@example.test"));
        Assert.That(user.Id, Is.Not.EqualTo(keycloakUser.Id));
        Assert.That(keycloakUser.EncryptionKeySalt, Is.EqualTo("old-salt"));
        Assert.That(keycloakUser.LastSeenAt, Is.EqualTo(default(DateTime)));
    }

    [TestCase("client_id", "999")]
    [TestCase("client_id", null)]
    [TestCase(OwnerClaim, "999")]
    [TestCase(OwnerClaim, null)]
    [TestCase("aud", BrowserClient)]
    [TestCase("jti", null)]
    [TestCase("jti", " ")]
    [TestCase("sub", null)]
    [TestCase("iss", OidcSettings.NewIssuer)]
    [TestCase("iss", Issuer + "/")]
    public async Task InvalidClaims_AreRejected_BeforeUserInfo(string claim, string? value)
    {
        using var rsa = RSA.Create(2048);
        await AssertRejected(rsa, new ZitadelHandler(rsa), MintToken(rsa, claim, value), 0);
    }

    [TestCase(true)]
    [TestCase(false)]
    public async Task ExpiredOrForeignSignature_IsRejected(bool expired)
    {
        using var rsa = RSA.Create(2048);
        using var other = RSA.Create(2048);
        var token = expired ? MintToken(rsa, expiresInMinutes: -2) : MintToken(other);
        await AssertRejected(rsa, new ZitadelHandler(rsa), token, 0);
    }

    [TestCase("""{"sub":"someone-else","email":"anna@example.test","email_verified":true}""", HttpStatusCode.OK)]
    [TestCase("""{"email":"anna@example.test","email_verified":true}""", HttpStatusCode.OK)]
    [TestCase("[]", HttpStatusCode.OK)]
    [TestCase("{}", HttpStatusCode.Unauthorized)]
    public async Task UserInfoForAnotherSubject_IsRejected(string profile, HttpStatusCode status)
    {
        using var rsa = RSA.Create(2048);
        await AssertRejected(rsa, new ZitadelHandler(rsa) { Profile = profile, ProfileStatus = status }, MintToken(rsa), 1);
    }

    private static async Task AssertRejected(RSA rsa, ZitadelHandler handler, string token, int profileRequests)
    {
        await using var factory = CreateFactory(handler);
        using var client = await factory.StartAsync();
        var response = await Login(client, token);
        Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.Unauthorized), await response.Content.ReadAsStringAsync());
        Assert.That(handler.ProfileRequests, Is.EqualTo(profileRequests));
        Assert.That(await factory.UserStore.GetByAuthProviderIdAsync(Provider(Issuer)), Is.Null);
    }

    [TestCase("false")]
    [TestCase("\"true\"")]
    [TestCase("null")]
    public async Task UnverifiedEmail_IsNeitherStoredNorTrusted(string verified)
    {
        using var rsa = RSA.Create(2048);
        var profile = $$"""{"sub":"{{Subject}}","email":"anna@example.test","email_verified":{{verified}}}""";
        await using var factory = CreateFactory(new ZitadelHandler(rsa) { Profile = profile });
        using var client = await factory.StartAsync();
        var response = await Login(client, MintToken(rsa));
        Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        var session = new JsonWebToken((await response.Content.ReadFromJsonAsync<TokenContainer>())!.AuthToken);
        Assert.That(session.Claims.Any(claim => claim.Type == AuthService.VerifiedEmailClaim), Is.False);
        Assert.That((await factory.UserStore.GetByAuthProviderIdAsync(Provider(Issuer)))!.Email, Is.Null);
    }

    [TestCase("foreign-keys")]
    [TestCase("userinfo-error")]
    [TestCase("userinfo-timeout")]
    public async Task ProviderProblems_AreUnavailable_WithoutCreatingAUser(string problem)
    {
        using var rsa = RSA.Create(2048);
        var handler = new ZitadelHandler(rsa) { ProfileTimesOut = problem == "userinfo-timeout" };
        if (problem == "foreign-keys") handler.JwksUri = "https://auth.coflnet.com.example.test/keys";
        if (problem == "userinfo-error") handler.ProfileStatus = HttpStatusCode.BadGateway;
        await using var factory = CreateFactory(handler);
        using var client = await factory.StartAsync();
        var response = await Login(client, MintToken(rsa));
        Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.ServiceUnavailable));
        Assert.That(await factory.UserStore.GetByAuthProviderIdAsync(Provider(Issuer)), Is.Null);
    }

    [TestCase("Oidc:ClientId", null)]
    [TestCase("Oidc:NativeClientId", null)]
    [TestCase("Oidc:Audience", " ")]
    [TestCase("Oidc:Audience", "con-api")]
    [TestCase("Oidc:OrganizationId", null)]
    [TestCase("Oidc:OrganizationId", "coflnet")]
    [TestCase("Oidc:Issuer", "https://auth.coflnet.com/")]
    [TestCase("Oidc:Issuer", OidcSettings.NewIssuer)]
    [TestCase("Oidc:IssuerMigrationStartedAt", "2026-10-06T22:02:53Z")]
    public void InvalidConfiguration_RefusesStartup(string key, string? value)
    {
        var config = Settings();
        config["jwt:issuer"] = "test-api";
        config["jwt:secret"] = "test-only-secret-that-is-at-least-32-characters";
        config["Oidc:MaxAccessTokenLifetimeSeconds"] = "300";
        config[key] = value;
        var error = Assert.Throws<InvalidOperationException>(() => RelationshipManagerApp.Build([], builder =>
            builder.Configuration.AddInMemoryCollection(config), environmentName: "Production"));
        Assert.That(error!.Message, Does.Contain("Oidc:").Or.Contain("Issuer migration"));
    }
}
