using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.AspNetCore.Builder;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.IdentityModel.JsonWebTokens;
using Microsoft.IdentityModel.Tokens;
using RelationshipManager.Api.Auth;
using RelationshipManager.Api.Models;

namespace RelationshipManager.Api.Tests;

public class ZitadelLoginTests
{
    private const string Issuer = OidcSettings.ZitadelIssuer;
    private const string ForeignOrigin = "https://auth.coflnet.com.example.test";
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
        public string? RedirectedPath { get; set; }
        public List<string> Requests { get; } = [];
        public string? ProfileToken { get; private set; }
        public int ProfileRequests { get; private set; }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var url = request.RequestUri!.AbsoluteUri;
            Requests.Add(url);
            if (request.RequestUri.AbsolutePath == RedirectedPath) return Redirect();
            if (url == Issuer + "/.well-known/openid-configuration")
                return Json(JsonSerializer.Serialize(new
                {
                    issuer = Issuer, jwks_uri = JwksUri, userinfo_endpoint = ForeignOrigin + "/userinfo"
                }));
            if (url == JwksUri) return Json(JsonSerializer.Serialize(new { keys = new[] { PublicKey() } }));
            if (url != Issuer + "/oidc/v1/userinfo") throw new InvalidOperationException("Unexpected request URL.");
            ProfileRequests++;
            ProfileToken = request.Headers.Authorization?.Parameter;
            if (ProfileTimesOut) throw new TaskCanceledException("timeout");
            return Json(Profile, ProfileStatus);
        }

        private static Task<HttpResponseMessage> Redirect()
        {
            var response = new HttpResponseMessage(HttpStatusCode.Redirect);
            response.Headers.Location = new Uri(ForeignOrigin + "/redirected");
            return Task.FromResult(response);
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

    private static string MintToken(RSA rsa, string? changedClaim = null, object? value = null, int expiresInMinutes = 5, int notBeforeInSeconds = -1200)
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
            NotBefore = DateTime.UtcNow.AddSeconds(notBeforeInSeconds),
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
        Assert.That(config.TryGetProperty("googleProviderId", out _), Is.False);
    }

    [Test]
    public async Task Config_ServesTheGoogleProvider_WithoutChangingTheScopes()
    {
        using var rsa = RSA.Create(2048);
        await using var factory = CreateFactory(new ZitadelHandler(rsa));
        factory.ConfigOverrides["Oidc:GoogleProviderId"] = "105";
        using var client = await factory.StartAsync();
        var config = await client.GetFromJsonAsync<JsonElement>("/api/auth/config");
        Assert.That(config.GetProperty("googleProviderId").GetString(), Is.EqualTo("105"));
        Assert.That(config.GetProperty("scope").GetString(), Does.Not.Contain("idp"));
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

    [Test]
    public async Task NotBefore_WithinTheClockTolerance_IsAccepted()
    {
        using var rsa = RSA.Create(2048);
        await using var factory = CreateFactory(new ZitadelHandler(rsa));
        using var client = await factory.StartAsync();
        var response = await Login(client, MintToken(rsa, notBeforeInSeconds: 30));
        Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.OK), await response.Content.ReadAsStringAsync());
    }

    [Test]
    public async Task NotBefore_BeyondTheClockTolerance_IsRejected()
    {
        using var rsa = RSA.Create(2048);
        await AssertRejected(rsa, new ZitadelHandler(rsa), MintToken(rsa, notBeforeInSeconds: 120), 0);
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
        if (problem == "foreign-keys") handler.JwksUri = ForeignOrigin + "/keys";
        if (problem == "userinfo-error") handler.ProfileStatus = HttpStatusCode.BadGateway;
        await using var factory = CreateFactory(handler);
        using var client = await factory.StartAsync();
        var response = await Login(client, MintToken(rsa));
        Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.ServiceUnavailable));
        Assert.That(await factory.UserStore.GetByAuthProviderIdAsync(Provider(Issuer)), Is.Null);
    }

    [TestCase(ForeignOrigin + "/keys")]
    [TestCase("http://auth.coflnet.com/oauth/v2/keys")]
    [TestCase("https://auth.coflnet.com:8443/oauth/v2/keys")]
    public async Task ForeignKeys_AreNeverRequested(string jwksUri)
    {
        using var rsa = RSA.Create(2048);
        var handler = new ZitadelHandler(rsa) { JwksUri = jwksUri };
        await AssertUnavailable(handler, MintToken(rsa));
        Assert.That(handler.Requests, Is.Not.Empty.And.All.EqualTo(Issuer + "/.well-known/openid-configuration"));
    }

    [Test]
    public async Task ForeignUserInfoEndpoint_IsNeverRequested()
    {
        using var rsa = RSA.Create(2048);
        var handler = new ZitadelHandler(rsa);
        await using var factory = CreateFactory(handler);
        using var client = await factory.StartAsync();
        Assert.That((await Login(client, MintToken(rsa))).StatusCode, Is.EqualTo(HttpStatusCode.OK));
        Assert.That(handler.ProfileRequests, Is.EqualTo(1));
        Assert.That(handler.Requests, Has.All.StartsWith(Issuer + "/"));
    }

    [TestCase("/.well-known/openid-configuration")]
    [TestCase("/oauth/v2/keys")]
    [TestCase("/oidc/v1/userinfo")]
    public async Task Redirects_AreRefused(string path)
    {
        using var rsa = RSA.Create(2048);
        var handler = new ZitadelHandler(rsa) { RedirectedPath = path };
        await AssertUnavailable(handler, MintToken(rsa));
        Assert.That(handler.Requests, Has.Member(Issuer + path).And.All.StartsWith(Issuer + "/"));
    }

    private static async Task AssertUnavailable(ZitadelHandler handler, string token)
    {
        await using var factory = CreateFactory(handler);
        using var client = await factory.StartAsync();
        Assert.That((await Login(client, token)).StatusCode, Is.EqualTo(HttpStatusCode.ServiceUnavailable));
    }

    [TestCase(Issuer, false)]
    [TestCase(OidcSettings.NewIssuer, true)]
    public async Task OnlyZitadel_StopsTheRealHttpHandlerFromFollowingRedirects(string issuer, bool follows)
    {
        var config = StartupSettings();
        config["Oidc:Issuer"] = issuer;
        if (follows) config["Oidc:NativeClientId"] = config["Oidc:OrganizationId"] = null;
        await using var app = Build(config);
        var handler = app.Services.GetRequiredService<IHttpMessageHandlerFactory>().CreateHandler("oidc");
        while (handler is DelegatingHandler outer) handler = outer.InnerHandler!;
        Assert.That(((SocketsHttpHandler)handler).AllowAutoRedirect, Is.EqualTo(follows));
    }

    [TestCase(null)]
    [TestCase(" ")]
    public async Task BlankedSignIn_StartsDisabled_DespiteLeftoverZitadelIds(string? blank)
    {
        var config = StartupSettings();
        config["Oidc:GoogleProviderId"] = "105";
        config["Oidc:Issuer"] = config["Oidc:ClientId"] = config["Oidc:Audience"] = blank;
        await using var app = Build(config);
        var settings = app.Services.GetRequiredService<OidcSettings>();
        Assert.That(settings.Enabled, Is.False);
        Assert.That(settings.NativeClientId, Is.Null);
        Assert.That(settings.OrganizationId, Is.Null);
        Assert.That(settings.GoogleProviderId, Is.Null);
    }

    private static Dictionary<string, string?> StartupSettings() => new(Settings())
    {
        ["jwt:issuer"] = "test-api",
        ["jwt:secret"] = "test-only-secret-that-is-at-least-32-characters"
    };

    private static WebApplication Build(Dictionary<string, string?> config) => RelationshipManagerApp.Build([], builder =>
        builder.Configuration.AddInMemoryCollection(config), environmentName: "Production");

    [TestCase("Oidc:GoogleProviderId", "google")]
    [TestCase("Oidc:GoogleProviderId", "105 openid")]
    [TestCase("Oidc:Issuer", null)]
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
        var config = StartupSettings();
        config["Oidc:MaxAccessTokenLifetimeSeconds"] = "300";
        config[key] = value;
        var error = Assert.Throws<InvalidOperationException>(() => Build(config));
        Assert.That(error!.Message, Does.Contain("Oidc:").Or.Contain("Issuer migration"));
    }

    [Test]
    public void GoogleProvider_WithKeycloak_RefusesStartup()
    {
        var config = StartupSettings();
        config["Oidc:Issuer"] = OidcSettings.NewIssuer;
        config["Oidc:NativeClientId"] = config["Oidc:OrganizationId"] = null;
        config["Oidc:GoogleProviderId"] = "105";
        var error = Assert.Throws<InvalidOperationException>(() => Build(config));
        Assert.That(error!.Message, Does.Contain("Oidc:GoogleProviderId"));
    }
}
