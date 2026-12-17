using System.Collections.Concurrent;
using RelationshipManager.Api.Data;
using RelationshipManager.Api.Models;

namespace RelationshipManager.Api.Tests.Fakes;

/// <summary>In-memory stand-in for <see cref="CassandraSyncStore"/> so tests never need Cassandra.</summary>
public class InMemorySyncStore : ISyncStore
{
    private readonly ConcurrentDictionary<(Guid UserId, long Version, string BlobType, string BlobId), SyncEntry> _syncEntries = new();
    private readonly ConcurrentDictionary<(Guid UserId, string BlobType, string BlobId), UserObject> _userObjects = new();
    private readonly ConcurrentDictionary<(Guid UserId, string DeviceId), UserDevice> _devices = new();
    private readonly ConcurrentDictionary<Guid, UserStorageLimit> _storageLimits = new();
    private readonly ConcurrentDictionary<Guid, SyncKeyRegistration> _syncKeys = new();
    private readonly ConcurrentDictionary<Guid, Guid> _writeLocks = new();

    public Task InsertSyncEntryAsync(SyncEntry entry)
    {
        _syncEntries[(entry.UserId, entry.Version, entry.BlobType, entry.BlobId)] = entry;
        return Task.CompletedTask;
    }

    public Task<List<SyncEntry>> GetSyncEntriesAsync(Guid userId)
        => Task.FromResult(_syncEntries.Values.Where(e => e.UserId == userId).ToList());

    public Task<UserObject?> GetUserObjectAsync(Guid userId, string blobType, string blobId)
        => Task.FromResult(_userObjects.TryGetValue((userId, blobType, blobId), out var obj) ? obj : null);

    public Task<List<UserObject>> GetUserObjectsAsync(Guid userId)
        => Task.FromResult(_userObjects.Values.Where(o => o.UserId == userId).ToList());

    public Task UpsertUserObjectAsync(UserObject userObject)
    {
        _userObjects[(userObject.UserId, userObject.BlobType, userObject.BlobId)] = userObject;
        return Task.CompletedTask;
    }

    public virtual Task<bool> HasLiveObjectsAsync(Guid userId) =>
        Task.FromResult(_userObjects.Values.Any(e => e.UserId == userId && !e.IsDeleted && !string.IsNullOrEmpty(e.S3Key)));

    public void EnsureSyncKeySchema() { }
    public Task<SyncKeyRegistration?> GetSyncKeyAsync(Guid userId) => Task.FromResult(_syncKeys.GetValueOrDefault(userId));

    public Task<bool> TryRegisterSyncKeyAsync(Guid userId, string keyId, bool legacy) =>
        Task.FromResult(_syncKeys.TryAdd(userId, new(keyId, legacy)));

    public Task<bool> TrySetSyncKeyBackupAsync(Guid userId, string keyId, string? wrappedKey,
        string? expectedWrappedKey = null, bool requireEmpty = false)
    {
        while (_syncKeys.TryGetValue(userId, out var registration) && registration.KeyId == keyId &&
            registration.Reset?.PreviousNamespaceId is null && (!requireEmpty || registration.WrappedKey is null) &&
            (expectedWrappedKey is null || registration.WrappedKey == expectedWrappedKey))
        {
            if (_syncKeys.TryUpdate(userId, registration with { WrappedKey = wrappedKey }, registration))
                return Task.FromResult(true);
        }

        return Task.FromResult(false);
    }

    public Task<bool> TryStartSyncResetAsync(Guid userId, SyncKeyRegistration? current, string keyId, SyncVaultReset reset)
    {
        var target = new SyncKeyRegistration(keyId, Legacy: false, Reset: reset);
        return Task.FromResult(current is null ? _syncKeys.TryAdd(userId, target) : _syncKeys.TryUpdate(userId, target, current));
    }

    public Task<bool> TryFinishSyncResetAsync(Guid userId, SyncKeyRegistration current) =>
        Task.FromResult(_syncKeys.TryUpdate(userId, current with { Reset = current.Reset! with { PreviousNamespaceId = null } }, current));

    public Task DeleteVaultAsync(Guid namespaceId, bool preserveQuota)
    {
        foreach (var key in _syncEntries.Keys.Where(k => k.UserId == namespaceId)) _syncEntries.TryRemove(key, out _);
        foreach (var key in _userObjects.Keys.Where(k => k.UserId == namespaceId)) _userObjects.TryRemove(key, out _);
        if (!preserveQuota) _storageLimits.TryRemove(namespaceId, out _);
        else if (_storageLimits.TryGetValue(namespaceId, out var quota)) quota.UsedBytes = 0;
        return Task.CompletedTask;
    }

    public Task<bool> TryAcquireSyncWriteLockAsync(Guid userId, Guid token) =>
        Task.FromResult(_writeLocks.TryAdd(userId, token));

    public void ExpireWriteLock(Guid userId) => _writeLocks.TryRemove(userId, out _);

    public Task<bool> RenewSyncWriteLockAsync(Guid userId, Guid token) =>
        Task.FromResult(_writeLocks.TryGetValue(userId, out var current) && current == token);

    public Task ReleaseSyncWriteLockAsync(Guid userId, Guid token)
    {
        _writeLocks.TryRemove(new KeyValuePair<Guid, Guid>(userId, token));
        return Task.CompletedTask;
    }

    public Task<UserDevice?> GetDeviceAsync(Guid userId, string deviceId)
        => Task.FromResult(_devices.TryGetValue((userId, deviceId), out var device) ? device : null);

    public Task<List<UserDevice>> GetDevicesAsync(Guid userId)
        => Task.FromResult(_devices.Values.Where(d => d.UserId == userId).ToList());

    public Task UpsertDeviceAsync(UserDevice device)
    {
        _devices[(device.UserId, device.DeviceId)] = device;
        return Task.CompletedTask;
    }

    public Task<UserStorageLimit?> GetStorageLimitAsync(Guid userId)
        => Task.FromResult(_storageLimits.TryGetValue(userId, out var limit) ? limit : null);

    public Task UpsertStorageLimitAsync(UserStorageLimit limit)
    {
        _storageLimits[limit.UserId] = limit;
        return Task.CompletedTask;
    }
}
