using RelationshipManager.Api.Models;

namespace RelationshipManager.Api.Data;

/// <summary>
/// Cassandra access for the sync tables. Kept separate from <see cref="Services.SyncService"/> so
/// tests can substitute an in-memory implementation instead of talking to a real cluster. This does
/// not change the table layout the Flutter app depends on - it only moves the existing queries
/// behind an interface.
/// </summary>
public interface ISyncStore
{
    Task InsertSyncEntryAsync(SyncEntry entry);
    Task<List<SyncEntry>> GetSyncEntriesAsync(Guid userId);
    async Task<List<SyncEntry>> GetSyncEntriesAfterAsync(Guid userId, long version) =>
        (await GetSyncEntriesAsync(userId)).Where(entry => entry.Version > version).ToList();

    Task<UserObject?> GetUserObjectAsync(Guid userId, string blobType, string blobId);
    Task<List<UserObject>> GetUserObjectsAsync(Guid userId);
    Task UpsertUserObjectAsync(UserObject userObject);
    Task<bool> HasLiveObjectsAsync(Guid userId);

    void EnsureSyncKeySchema();
    Task<SyncKeyRegistration?> GetSyncKeyAsync(Guid userId);
    Task<bool> TryRegisterSyncKeyAsync(Guid userId, string keyId, bool legacy);
    Task<bool> TrySetSyncKeyBackupAsync(Guid userId, string keyId, string? wrappedKey,
        string? expectedWrappedKey = null, bool requireEmpty = false);
    Task<bool> TryStartSyncResetAsync(Guid userId, SyncKeyRegistration? current, string keyId, SyncVaultReset reset);
    Task<bool> TryFinishSyncResetAsync(Guid userId, SyncKeyRegistration current);
    Task DeleteVaultAsync(Guid namespaceId, bool preserveQuota);

    Task<bool> TryAcquireSyncWriteLockAsync(Guid userId, Guid token);
    Task<bool> RenewSyncWriteLockAsync(Guid userId, Guid token);
    Task ReleaseSyncWriteLockAsync(Guid userId, Guid token);

    Task<UserDevice?> GetDeviceAsync(Guid userId, string deviceId);
    Task<List<UserDevice>> GetDevicesAsync(Guid userId);
    Task UpsertDeviceAsync(UserDevice device);

    Task<UserStorageLimit?> GetStorageLimitAsync(Guid userId);
    Task UpsertStorageLimitAsync(UserStorageLimit limit);
}
