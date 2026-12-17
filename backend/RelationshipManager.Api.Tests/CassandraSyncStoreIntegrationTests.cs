using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging.Abstractions;
using RelationshipManager.Api.Data;
using RelationshipManager.Api.Models;

namespace RelationshipManager.Api.Tests;

public sealed class CassandraSyncStoreIntegrationTests
{
    [Test]
    public async Task LocalScyllaMigratesRegistrationAndEnforcesVaultAndLeaseCas()
    {
        if (Environment.GetEnvironmentVariable("CONUI_TEST_LOCAL_SCYLLA") != "1" ||
            Environment.GetEnvironmentVariable("CASSANDRA__HOSTS") != "127.0.0.1")
            Assert.Ignore("Set CONUI_TEST_LOCAL_SCYLLA=1 and CASSANDRA__HOSTS=127.0.0.1 to test local disposable Scylla.");

        var keyspace = $"conui_sync_regression_{Guid.NewGuid():N}"[..38];
        var config = new ConfigurationBuilder().AddJsonFile("appsettings.Development.json")
            .AddInMemoryCollection(new Dictionary<string, string?>
        {
            ["CASSANDRA:HOSTS"] = "127.0.0.1",
            ["CASSANDRA:KEYSPACE"] = keyspace,
        }).Build();
        var connection = new CassandraConnection(config, NullLogger<CassandraConnection>.Instance);
        using var session = connection.Session;
        try
        {
            session.Execute("CREATE TABLE sync_keys_v1 (user_id uuid PRIMARY KEY, key_id text, legacy boolean, wrapped_key text)");
            var oldKey = new string('a', 64);
            var newKey = new string('b', 64);
            var owner = Guid.NewGuid();
            var freshNamespace = Guid.NewGuid();
            session.Execute(new Cassandra.SimpleStatement(
                "INSERT INTO sync_keys_v1 (user_id, key_id, legacy, wrapped_key) VALUES (?, ?, true, ?)",
                owner, oldKey, "legacy-backup"));
            var first = new CassandraSyncStore(connection);
            var second = new CassandraSyncStore(connection);
            var original = await first.GetSyncKeyAsync(owner);
            Assert.That(original, Is.EqualTo(new SyncKeyRegistration(oldKey, true, "legacy-backup")));
            var firstLock = Guid.NewGuid();
            var secondLock = Guid.NewGuid();
            Assert.That(await first.TryAcquireSyncWriteLockAsync(owner, firstLock), Is.True);
            Assert.That(await second.TryAcquireSyncWriteLockAsync(owner, secondLock), Is.False);
            Assert.That(await second.RenewSyncWriteLockAsync(owner, secondLock), Is.False);
            await second.ReleaseSyncWriteLockAsync(owner, secondLock);
            Assert.That(await first.RenewSyncWriteLockAsync(owner, firstLock), Is.True);
            await first.ReleaseSyncWriteLockAsync(owner, firstLock);
            Assert.That(await second.TryAcquireSyncWriteLockAsync(owner, secondLock), Is.True);

            var reset = new SyncVaultReset(freshNamespace, owner, oldKey, 0);
            Assert.That(await second.TryStartSyncResetAsync(owner, original, newKey, reset), Is.True);
            Assert.That(await first.TryStartSyncResetAsync(owner, original, oldKey, reset), Is.False);
            Assert.That(await first.TrySetSyncKeyBackupAsync(owner, newKey, "new-backup"), Is.False);
            var pending = (await first.GetSyncKeyAsync(owner))!;
            Assert.That(pending, Is.EqualTo(new SyncKeyRegistration(newKey, false, Reset: reset)));

            await first.InsertSyncEntryAsync(new SyncEntry { UserId = owner, BlobType = "person", BlobId = "one" });
            await first.UpsertUserObjectAsync(new UserObject { UserId = owner, BlobType = "person", BlobId = "one" });
            await first.UpsertStorageLimitAsync(new UserStorageLimit { UserId = owner, LimitBytes = 250, UsedBytes = 125 });
            await first.UpsertUserObjectAsync(new UserObject { UserId = freshNamespace, BlobType = "person", BlobId = "two" });
            await second.DeleteVaultAsync(owner, preserveQuota: true);
            Assert.That(await first.GetSyncEntriesAsync(owner), Is.Empty);
            Assert.That(await first.GetUserObjectsAsync(owner), Is.Empty);
            Assert.That((await first.GetUserObjectsAsync(freshNamespace)).Single().BlobId, Is.EqualTo("two"));
            var quota = (await first.GetStorageLimitAsync(owner))!;
            Assert.That(quota.LimitBytes, Is.EqualTo(250));
            Assert.That(quota.UsedBytes, Is.Zero);

            Assert.That(await second.TryFinishSyncResetAsync(owner, pending), Is.True);
            Assert.That(await first.TryFinishSyncResetAsync(owner, pending), Is.False);
            Assert.That(await first.TrySetSyncKeyBackupAsync(owner, newKey, "new-backup", requireEmpty: true), Is.True);
            Assert.That(await first.TrySetSyncKeyBackupAsync(owner, newKey, "duplicate-backup", requireEmpty: true), Is.False);
            Assert.That(await first.TrySetSyncKeyBackupAsync(owner, newKey, null, expectedWrappedKey: "new-backup"), Is.True);
            await second.ReleaseSyncWriteLockAsync(owner, secondLock);

            var unregistered = Guid.NewGuid();
            var unregisteredReset = new SyncVaultReset(Guid.NewGuid(), unregistered, null, 0);
            Assert.That(await second.TryStartSyncResetAsync(unregistered, null, newKey, unregisteredReset), Is.True);
            Assert.That(await first.GetSyncKeyAsync(unregistered),
                Is.EqualTo(new SyncKeyRegistration(newKey, false, Reset: unregisteredReset)));
        }
        finally
        {
            session.DeleteKeyspaceIfExists(keyspace);
        }
    }
}
