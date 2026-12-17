using System.Text.Json.Serialization;

namespace RelationshipManager.Api.Models;

public sealed record SyncKeyRegistration(string KeyId, bool Legacy, string? WrappedKey = null, SyncVaultReset? Reset = null)
{
    public Guid? NamespaceId => Reset?.NamespaceId;
}

public sealed record SyncVaultReset(Guid NamespaceId, Guid? PreviousNamespaceId, string? PreviousKeyId,
    long PreviousPreferencesRevision);

public sealed record RegisterSyncKeyRequest(string KeyId, [property: JsonRequired] bool Legacy);

public sealed record StoreSyncKeyBackupRequest(string KeyId, [property: JsonRequired] string? WrappedKey,
    string? ExpectedWrappedKey = null, bool RequireEmpty = false);

public sealed record ResetSyncKeyRequest(string KeyId, [property: JsonRequired] string? ExpectedKeyId, string? ExportReceipt);

public sealed record SyncKeyResponse(string Mode, string? KeyId = null, string? WrappedKey = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Legacy = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] bool ResetPending = false);
