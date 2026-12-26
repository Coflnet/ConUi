namespace RelationshipManager.Api.Models;

public class User
{
    public Guid Id { get; set; }
    public string? Name { get; set; }
    public string? Email { get; set; }
    public string AuthProviderId { get; set; } = string.Empty;
    public DateTime CreatedAt { get; set; }
    public DateTime LastSeenAt { get; set; }
    public string? EncryptionKeySalt { get; set; } // Salt used for key derivation
}

public class TokenContainer
{
    public string AuthToken { get; set; } = string.Empty;
}

public class LoginRequest
{
    public string FirebaseToken { get; set; } = string.Empty;
}

// For mock login in development
public class DevLoginRequest
{
    public string UserId { get; set; } = string.Empty;
    public string? Name { get; set; }
    public string? Email { get; set; }
}

public class OidcLoginRequest
{
    [System.ComponentModel.DataAnnotations.Required]
    public string AccessToken { get; set; } = string.Empty;
}

/// <summary>Public sign-in settings. The ZITADEL-only fields are absent for Keycloak.</summary>
public record SignInConfiguration(bool Enabled, string? Issuer, string? ClientId,
    [property: System.Text.Json.Serialization.JsonIgnore(Condition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull)] string? NativeClientId,
    [property: System.Text.Json.Serialization.JsonIgnore(Condition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull)] string? Scope,
    [property: System.Text.Json.Serialization.JsonIgnore(Condition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull)] string? GoogleProviderId);
