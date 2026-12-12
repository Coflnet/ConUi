using Cassandra;
using Cassandra.Data.Linq;
using Cassandra.Mapping;
using RelationshipManager.Api.Models;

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
            session.Execute("CREATE TABLE IF NOT EXISTS sync_keys_v1 (user_id uuid PRIMARY KEY, key_id text, legacy boolean, wrapped_key text)");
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
        => await _syncTable.Value.Insert(entry).ExecuteAsync();

    public async Task<List<SyncEntry>> GetSyncEntriesAsync(Guid userId)
    {
        var entries = await _syncTable.Value.Where(e => e.UserId == userId).ExecuteAsync();
        return entries.ToList();
    }

    public async Task<List<SyncEntry>> GetSyncEntriesAfterAsync(Guid userId, long version)
    {
        var entries = await _syncTable.Value.Where(e => e.UserId == userId && e.Version > version).ExecuteAsync();
        return entries.ToList();
    }

    public async Task<UserObject?> GetUserObjectAsync(Guid userId, string blobType, string blobId)
    {
        var objects = await _userObjectsTable.Value
            .Where(e => e.UserId == userId && e.BlobType == blobType && e.BlobId == blobId)
            .ExecuteAsync();
        return objects.FirstOrDefault();
    }

    public async Task<List<UserObject>> GetUserObjectsAsync(Guid userId)
    {
        var objects = await _userObjectsTable.Value.Where(e => e.UserId == userId).ExecuteAsync();
        return objects.ToList();
    }

    public async Task UpsertUserObjectAsync(UserObject userObject)
        => await _userObjectsTable.Value.Insert(userObject).ExecuteAsync();

    public async Task<bool> HasLiveObjectsAsync(Guid userId)
    {
        var objects = await _userObjectsTable.Value.Where(e => e.UserId == userId)
            .Select(e => new { e.IsDeleted, e.S3Key }).SetConsistencyLevel(ConsistencyLevel.LocalQuorum).ExecuteAsync();
        return objects.Any(e => !e.IsDeleted && !string.IsNullOrEmpty(e.S3Key));
    }

    public async Task<SyncKeyRegistration?> GetSyncKeyAsync(Guid userId)
    {
        var rows = await _syncKeysSession.Value.ExecuteAsync(
            new SimpleStatement("SELECT key_id, legacy, wrapped_key FROM sync_keys_v1 WHERE user_id = ?", userId)
                .SetConsistencyLevel(ConsistencyLevel.LocalQuorum));
        var row = rows.FirstOrDefault();
        return row == null ? null : new(row.GetValue<string>("key_id"), row.GetValue<bool>("legacy"),
            row.GetValue<string?>("wrapped_key"));
    }

    public Task<bool> TryRegisterSyncKeyAsync(Guid userId, string keyId, bool legacy) =>
        ApplySyncKeyChange("INSERT INTO sync_keys_v1 (user_id, key_id, legacy) VALUES (?, ?, ?) IF NOT EXISTS", userId, keyId, legacy);

    public Task<bool> TrySetSyncKeyBackupAsync(Guid userId, string keyId, string? wrappedKey) =>
        ApplySyncKeyChange("UPDATE sync_keys_v1 SET wrapped_key = ? WHERE user_id = ? IF key_id = ?", wrappedKey, userId, keyId);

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
        var limits = await _storageLimitsTable.Value.Where(s => s.UserId == userId).ExecuteAsync();
        return limits.FirstOrDefault();
    }

    public async Task UpsertStorageLimitAsync(UserStorageLimit limit)
        => await _storageLimitsTable.Value.Insert(limit).ExecuteAsync();
}
