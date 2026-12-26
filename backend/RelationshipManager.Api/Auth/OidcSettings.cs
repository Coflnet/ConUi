namespace RelationshipManager.Api.Auth;

/// <summary>Server-owned public configuration; clients cannot supply an authority.</summary>
public sealed class OidcSettings
{
    public string? Issuer { get; }
    public string? ClientId { get; }
    public string? Audience { get; }
    public const string OldIssuer = "https://app.rfind.de/auth/realms/con";
    public const string NewIssuer = "https://auth.coflnet.com/auth/realms/con";
    public const string ZitadelIssuer = "https://auth.coflnet.com";
    /// <summary>ZITADEL only: the mobile client. <see cref="ClientId"/> is the browser client.</summary>
    public string? NativeClientId { get; }
    public string? OrganizationId { get; }
    /// <summary>ZITADEL only, optional: lets clients skip the login page for Google.</summary>
    public string? GoogleProviderId { get; }
    /// <summary>ZITADEL only: the scopes clients must request to get a token this API accepts.</summary>
    public string? Scope { get; }
    public bool IsZitadel => Issuer == ZitadelIssuer;
    public bool AcceptsClient(string clientId) => clientId == ClientId || NativeClientId != null && clientId == NativeClientId;
    public string? AccountNamespaceIssuer { get; }
    private readonly DateTimeOffset? _migrationStart, _migrationDeadline;
    public bool AcceptsIssuer(string issuer) => issuer == Issuer || issuer == OldIssuer && _migrationStart != null
        && DateTimeOffset.UtcNow >= _migrationStart && DateTimeOffset.UtcNow < _migrationDeadline;
    public bool Enabled => Issuer != null;
    public bool RequireHttps { get; } = true;

    public OidcSettings(IConfiguration config, IHostEnvironment environment)
    {
        Issuer = config["Oidc:Issuer"];
        ClientId = config["Oidc:ClientId"];
        Audience = config["Oidc:Audience"];
        NativeClientId = Optional(config["Oidc:NativeClientId"]);
        OrganizationId = Optional(config["Oidc:OrganizationId"]);
        GoogleProviderId = Optional(config["Oidc:GoogleProviderId"]);
        AccountNamespaceIssuer = Issuer;
        var migration = config["Oidc:IssuerMigrationStartedAt"];
        if (!string.IsNullOrEmpty(migration))
        {
            if (Issuer != NewIssuer || !DateTimeOffset.TryParse(migration, System.Globalization.CultureInfo.InvariantCulture, System.Globalization.DateTimeStyles.None, out var started)
                || started.Offset != TimeSpan.Zero || !(migration.EndsWith('Z') || migration.EndsWith("+00:00"))
                || !int.TryParse(config["Oidc:MaxAccessTokenLifetimeSeconds"], out var lifetime) || lifetime is < 1 or > 86400)
                throw new InvalidOperationException("Issuer migration requires exact new issuer, UTC start and explicit access-token lifetime.");
            _migrationStart = started;
            _migrationDeadline = started.AddSeconds(lifetime + 600);
            // This stable ownership namespace remains after old JWT acceptance ends.
            AccountNamespaceIssuer = OldIssuer;
        }
        if (IsZitadel)
        {
            if (!IsClientId(ClientId) || !IsClientId(NativeClientId) || !IsNumericId(Audience) || !IsNumericId(OrganizationId))
                throw new InvalidOperationException("ZITADEL requires Oidc:ClientId (browser), Oidc:NativeClientId (mobile), "
                    + "and numeric Oidc:Audience (project ID) and Oidc:OrganizationId.");
            if (GoogleProviderId != null && !IsNumericId(GoogleProviderId))
                throw new InvalidOperationException("Oidc:GoogleProviderId must be a numeric ID.");
            Scope = $"openid profile email urn:zitadel:iam:org:id:{OrganizationId} urn:zitadel:iam:org:project:id:{Audience}:aud";
            return;
        }
        if (string.IsNullOrWhiteSpace(Issuer) && string.IsNullOrWhiteSpace(ClientId) && string.IsNullOrWhiteSpace(Audience))
        {
            Issuer = ClientId = Audience = NativeClientId = OrganizationId = GoogleProviderId = null;
            return;
        }
        if (NativeClientId != null || OrganizationId != null || GoogleProviderId != null)
            throw new InvalidOperationException(
                $"Oidc:NativeClientId, Oidc:OrganizationId and Oidc:GoogleProviderId require Oidc:Issuer {ZitadelIssuer}.");
        if (string.IsNullOrWhiteSpace(ClientId) || string.IsNullOrWhiteSpace(Audience)
            || !Uri.TryCreate(Issuer, UriKind.Absolute, out var uri)
            || !string.IsNullOrEmpty(uri.UserInfo) || !string.IsNullOrEmpty(uri.Query)
            || !string.IsNullOrEmpty(uri.Fragment) || Issuer!.EndsWith('/'))
            throw new InvalidOperationException("Oidc:Issuer, ClientId and Audience must be configured together with a valid issuer URL.");

        RequireHttps = !(environment.IsDevelopment()
            && config.GetValue("Oidc:AllowInsecureLocalhost", false)
            && uri.IsLoopback && uri.Scheme == Uri.UriSchemeHttp);
        if (RequireHttps && uri.Scheme != Uri.UriSchemeHttps)
            throw new InvalidOperationException("OIDC requires HTTPS; HTTP loopback is allowed only explicitly in Development.");
    }

    private static string? Optional(string? value) => string.IsNullOrWhiteSpace(value) ? null : value;
    private static bool IsClientId(string? value) => !string.IsNullOrEmpty(value) && !value.Any(char.IsWhiteSpace);
    private static bool IsNumericId(string? value) => !string.IsNullOrEmpty(value) && value.All(char.IsAsciiDigit);
}
