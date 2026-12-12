using System.Text.Json.Serialization;

namespace RelationshipManager.Api.Models;

public sealed record SyncKeyRegistration(string KeyId, bool Legacy, string? WrappedKey = null);

public sealed record RegisterSyncKeyRequest(string KeyId, [property: JsonRequired] bool Legacy);

public sealed record StoreSyncKeyBackupRequest(string KeyId, [property: JsonRequired] string? WrappedKey);

public sealed record SyncKeyResponse(string Mode, string? KeyId = null, string? WrappedKey = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Legacy = null);
