using Cassandra;
using Cassandra.Data.Linq;
using Cassandra.Mapping;
using RelationshipManager.Api.Models;
using System.Text.Json;

namespace RelationshipManager.Api.Data;

public class CassandraSyncStore : ISyncStore
{
    private readonly ICassandraConnection _connection;
    private readonly Lazy<Table<SyncEntry>> _syncTable;
    private readonly Lazy<Table<UserObject>> _userObjectsTable;
    private readonly Lazy<Table<UserDevice>> _userDevicesTable;
    private readonly Lazy<Table<UserStorageLimit>> _storageLimitsTable;
    private readonly Lazy<Cassandra.ISession> _syncKeysSession;

    public CassandraSyncStore(ICassandraConnection connection)
    {
        _connection = connection;
        _syncKeysSession = new(() =>
        {
            var session = _connection.Session;
            session.Execute("CREATE TABLE IF NOT EXISTS sync_keys_v1 (user_id uuid PRIMARY KEY, key_id text, legacy boolean, wrapped_key text, reset_state text)");
            bool HasResetColumn() => session.Execute(new SimpleStatement(
                "SELECT column_name FROM system_schema.columns WHERE keyspace_name = ? AND table_name = 'sync_keys_v1' AND column_name = 'reset_state'",
                session.Keyspace)).Any();
            if (!HasResetColumn())
            {
                try { session.Execute("ALTER TABLE sync_keys_v1 ADD reset_state text"); }
                catch (InvalidQueryException) when (HasResetColumn()) { }
            }
            session.Execute("CREATE TABLE IF NOT EXISTS sync_write_locks (user_id uuid PRIMARY KEY, lock_id uuid)");
            return session;
        });

        // Every table is built lazily (and CreateIfNotExists only runs then), so constructing
        // this store never opens a Cassandra connection by itself.
        _syncTable = new Lazy<Table<SyncEntry>>(() =>
        {
            var mapping = new MappingConfiguration()
                .Define(new Map<SyncEntry>()
                    .TableName("sync_entries")
                    .PartitionKey(e => e.UserId)
                    .ClusteringKey(e => e.Version, SortOrder.Descending)
                    .ClusteringKey(e => e.BlobType)
                    .ClusteringKey(e => e.BlobId)
                );
            var table = new Table<SyncEntry>(_connection.Session, mapping);
            table.CreateIfNotExists();
            return table;
        });

        _userObjectsTable = new Lazy<Table<UserObject>>(() =>
        {
            var mapping = new MappingConfiguration()
                .Define(new Map<UserObject>()
                    .TableName("user_objects")
                    .PartitionKey(e => e.UserId)
                    .ClusteringKey(e => e.BlobType)
                    .ClusteringKey(e => e.BlobId)
                );
            var table = new Table<UserObject>(_connection.Session, mapping);
            table.CreateIfNotExists();
            return table;
        });

        _userDevicesTable = new Lazy<Table<UserDevice>>(() =>
        {
            var mapping = new MappingConfiguration()
                .Define(new Map<UserDevice>()
                    .TableName("user_devices")
                    .PartitionKey(e => e.UserId)
                    .ClusteringKey(e => e.DeviceId)
                );
            var table = new Table<UserDevice>(_connection.Session, mapping);
            table.CreateIfNotExists();
            return table;
        });

        _storageLimitsTable = new Lazy<Table<UserStorageLimit>>(() =>
        {
            var mapping = new MappingConfiguration()
                .Define(new Map<UserStorageLimit>()
                    .TableName("user_storage_limits")
                    .PartitionKey(e => e.UserId)
                );
            var table = new Table<UserStorageLimit>(_connection.Session, mapping);
            table.CreateIfNotExists();
            return table;
        });
    }

    public async Task InsertSyncEntryAsync(SyncEntry entry)
        => await _syncTable.Value.Insert(entry).SetConsistencyLevel(ConsistencyLevel.LocalQuorum).ExecuteAsync();

    public async Task<List<SyncEntry>> GetSyncEntriesAsync(Guid userId)
    {
        var entries = await _syncTable.Value.Where(e => e.UserId == userId)
            .SetConsistencyLevel(ConsistencyLevel.LocalQuorum).ExecuteAsync();
        return entries.ToList();
    }

    public async Task<List<SyncEntry>> GetSyncEntriesAfterAsync(Guid userId, long version)
    {
        var entries = await _syncTable.Value.Where(e => e.UserId == userId && e.Version > version)
            .SetConsistencyLevel(ConsistencyLevel.LocalQuorum).ExecuteAsync();
        return entries.ToList();
    }

    public async Task<UserObject?> GetUserObjectAsync(Guid userId, string blobType, string blobId)
    {
        var objects = await _userObjectsTable.Value
            .Where(e => e.UserId == userId && e.BlobType == blobType && e.BlobId == blobId)
            .SetConsistencyLevel(ConsistencyLevel.LocalQuorum).ExecuteAsync();
        return objects.FirstOrDefault();
    }

    public async Task<List<UserObject>> GetUserObjectsAsync(Guid userId)
    {
        var objects = await _userObjectsTable.Value.Where(e => e.UserId == userId)
            .SetConsistencyLevel(ConsistencyLevel.LocalQuorum).ExecuteAsync();
        return objects.ToList();
    }

    public async Task UpsertUserObjectAsync(UserObject userObject)
        => await _userObjectsTable.Value.Insert(userObject).SetConsistencyLevel(ConsistencyLevel.LocalQuorum).ExecuteAsync();

    public async Task<bool> HasLiveObjectsAsync(Guid userId)
    {
        var objects = await _userObjectsTable.Value.Where(e => e.UserId == userId)
            .Select(e => new { e.IsDeleted, e.S3Key }).SetConsistencyLevel(ConsistencyLevel.LocalQuorum).ExecuteAsync();
        return objects.Any(e => !e.IsDeleted && !string.IsNullOrEmpty(e.S3Key));
    }

    public void EnsureSyncKeySchema() => _ = _syncKeysSession.Value;
    public async Task<SyncKeyRegistration?> GetSyncKeyAsync(Guid userId)
    {
        var rows = await _syncKeysSession.Value.ExecuteAsync(
            new SimpleStatement("SELECT key_id, legacy, wrapped_key, reset_state FROM sync_keys_v1 WHERE user_id = ?", userId)
                .SetConsistencyLevel(ConsistencyLevel.LocalQuorum));
        var row = rows.FirstOrDefault();
        return row == null ? null : new(row.GetValue<string>("key_id"), row.GetValue<bool>("legacy"),
            row.GetValue<string?>("wrapped_key"), row.GetValue<string?>("reset_state") is { } reset
                ? JsonSerializer.Deserialize<SyncVaultReset>(reset) : null);
    }

    public Task<bool> TryRegisterSyncKeyAsync(Guid userId, string keyId, bool legacy) =>
        ApplySyncKeyChange("INSERT INTO sync_keys_v1 (user_id, key_id, legacy) VALUES (?, ?, ?) IF NOT EXISTS", userId, keyId, legacy);

    public async Task<bool> TrySetSyncKeyBackupAsync(Guid userId, string keyId, string? wrappedKey,
        string? expectedWrappedKey = null, bool requireEmpty = false)
    {
        var current = await GetSyncKeyAsync(userId);
        return current?.KeyId == keyId && current.Reset?.PreviousNamespaceId is null &&
            (!requireEmpty || current.WrappedKey is null) &&
            (expectedWrappedKey is null || current.WrappedKey == expectedWrappedKey) &&
            await ApplySyncKeyChange("UPDATE sync_keys_v1 SET wrapped_key = ? WHERE user_id = ? IF key_id = ? AND reset_state = ? AND wrapped_key = ?",
                wrappedKey, userId, keyId, SerializeReset(current.Reset), current.WrappedKey);
    }

    public Task<bool> TryStartSyncResetAsync(Guid userId, SyncKeyRegistration? current, string keyId, SyncVaultReset reset) =>
        current is null
            ? ApplySyncKeyChange("INSERT INTO sync_keys_v1 (user_id, key_id, legacy, reset_state) VALUES (?, ?, false, ?) IF NOT EXISTS",
                userId, keyId, SerializeReset(reset))
            : ApplySyncKeyChange("UPDATE sync_keys_v1 SET key_id = ?, legacy = false, wrapped_key = null, reset_state = ? WHERE user_id = ? IF key_id = ? AND reset_state = ? AND wrapped_key = ?",
                keyId, SerializeReset(reset), userId, current.KeyId, SerializeReset(current.Reset), current.WrappedKey);

    public Task<bool> TryFinishSyncResetAsync(Guid userId, SyncKeyRegistration current) =>
        ApplySyncKeyChange("UPDATE sync_keys_v1 SET reset_state = ? WHERE user_id = ? IF key_id = ? AND reset_state = ?",
            SerializeReset(current.Reset! with { PreviousNamespaceId = null }), userId, current.KeyId, SerializeReset(current.Reset));

    public Task<bool> TryAcquireSyncWriteLockAsync(Guid userId, Guid token) =>
        ApplySyncKeyChange("INSERT INTO sync_write_locks (user_id, lock_id) VALUES (?, ?) IF NOT EXISTS USING TTL 120", userId, token);

    public Task<bool> RenewSyncWriteLockAsync(Guid userId, Guid token) =>
        ApplySyncKeyChange("UPDATE sync_write_locks USING TTL 120 SET lock_id = ? WHERE user_id = ? IF lock_id = ?", token, userId, token);

    public async Task ReleaseSyncWriteLockAsync(Guid userId, Guid token) =>
        await ApplySyncKeyChange("DELETE FROM sync_write_locks WHERE user_id = ? IF lock_id = ?", userId, token);

    private static string? SerializeReset(SyncVaultReset? reset) => reset is null ? null : JsonSerializer.Serialize(reset);

    public async Task DeleteVaultAsync(Guid namespaceId, bool preserveQuota)
    {
        await _syncTable.Value.Where(e => e.UserId == namespaceId).Delete()
            .SetConsistencyLevel(ConsistencyLevel.LocalQuorum).ExecuteAsync();
        await _userObjectsTable.Value.Where(e => e.UserId == namespaceId).Delete()
            .SetConsistencyLevel(ConsistencyLevel.LocalQuorum).ExecuteAsync();
        var storage = _storageLimitsTable.Value.Where(e => e.UserId == namespaceId);
        if (!preserveQuota)
            await storage.Delete().SetConsistencyLevel(ConsistencyLevel.LocalQuorum).ExecuteAsync();
        else if (await GetStorageLimitAsync(namespaceId) is { } quota)
        {
            quota.UsedBytes = 0;
            await UpsertStorageLimitAsync(quota);
        }
    }

    private async Task<bool> ApplySyncKeyChange(string query, params object?[] values)
    {
        var rows = await _syncKeysSession.Value.ExecuteAsync(new SimpleStatement(query, values)
            .SetConsistencyLevel(ConsistencyLevel.LocalQuorum).SetSerialConsistencyLevel(ConsistencyLevel.LocalSerial));
        return rows.First().GetValue<bool>("[applied]");
    }

    public async Task<UserDevice?> GetDeviceAsync(Guid userId, string deviceId)
    {
        var devices = await _userDevicesTable.Value
            .Where(d => d.UserId == userId && d.DeviceId == deviceId)
            .ExecuteAsync();
        return devices.FirstOrDefault();
    }

    public async Task<List<UserDevice>> GetDevicesAsync(Guid userId)
    {
        var devices = await _userDevicesTable.Value.Where(d => d.UserId == userId).ExecuteAsync();
        return devices.ToList();
    }

    public async Task UpsertDeviceAsync(UserDevice device)
        => await _userDevicesTable.Value.Insert(device).ExecuteAsync();

    public async Task<UserStorageLimit?> GetStorageLimitAsync(Guid userId)
    {
        var limits = await _storageLimitsTable.Value.Where(s => s.UserId == userId)
            .SetConsistencyLevel(ConsistencyLevel.LocalQuorum).ExecuteAsync();
        return limits.FirstOrDefault();
    }

    public async Task UpsertStorageLimitAsync(UserStorageLimit limit)
        => await _storageLimitsTable.Value.Insert(limit).SetConsistencyLevel(ConsistencyLevel.LocalQuorum).ExecuteAsync();
}
