using System.IO.Compression;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using RelationshipManager.Api.Models;
using RelationshipManager.Api.Services;

namespace RelationshipManager.Api.Tests;

public sealed class SyncResetTests
{
    private const string ResetRoute = "/api/sync/key/reset";
    private static readonly string OldKey = new('a', 64);
    private static readonly string NewKey = new('b', 64);
    private static readonly string OtherKey = new('c', 64);
    private static readonly string WrappedKey = "con:v1:" + Convert.ToBase64String(new byte[32]);

    [Test]
    public async Task ResetFencesOldClientsAndPurgesOnlyThePreviousVault()
    {
        var storage = new PackedSyncServiceTests.MemoryStorage();
        await using var factory = new TestWebApplicationFactory { Storage = storage };
        using var client = await factory.StartAsync();
        var owner = await AuthorizeAsync(client, factory);
        await factory.SharingStore.TrySave(owner, new()
        {
            Generation = 1, Preferences = "old-preferences", PreferencesRevision = 1
        });
        await factory.SyncStore.TryRegisterSyncKeyAsync(owner, OldKey, legacy: true);
        await factory.SyncStore.TrySetSyncKeyBackupAsync(owner, OldKey, WrappedKey);
        var oldPhysicalKey = $"{owner}/person/one_1";
        storage.Objects[oldPhysicalKey] = [1];
        storage.Objects[$"{owner}/person/abandoned_2"] = [2];
        var unrelatedKey = $"{owner}/shared-files/{Guid.NewGuid()}/{Guid.NewGuid()}/{Guid.NewGuid()}/0";
        storage.Objects[unrelatedKey] = [3];
        await factory.SyncStore.UpsertStorageLimitAsync(new() { UserId = owner, LimitBytes = 5000 });
        using var oldCommit = await SendAsync(client, HttpMethod.Post, "/api/sync/commit",
            new CommitEntry { BlobType = "person", BlobId = "one", S3Key = oldPhysicalKey, Size = 1 });
        Assert.That(oldCommit.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        using var legacyRead = await client.GetAsync("/api/sync/all");
        Assert.That(legacyRead.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        var receipt = await ExportAsync(client);

        var replacements = new[] { NewKey, OtherKey };
        var responses = await Task.WhenAll(replacements.Select(keyId =>
            client.PostAsJsonAsync(ResetRoute, new ResetSyncKeyRequest(keyId, OldKey, receipt))));
        try
        {
            Assert.That(responses.Select(r => r.StatusCode),
                Is.EquivalentTo(new[] { HttpStatusCode.OK, HttpStatusCode.Conflict }));
            var winner = replacements[Array.FindIndex(responses, r => r.IsSuccessStatusCode)];
            var loser = responses.Single(r => !r.IsSuccessStatusCode);
            Assert.That(await loser.Content.ReadAsStringAsync(), Does.Contain("sync_key_conflict"));
            Assert.That(await client.GetFromJsonAsync<SyncKeyResponse>("/api/sync/key"),
                Is.EqualTo(new SyncKeyResponse("local", winner, Legacy: false)));
            Assert.That(await factory.SyncStore.GetSyncEntriesAsync(owner), Is.Empty);
            Assert.That(await factory.SyncStore.GetUserObjectsAsync(owner), Is.Empty);
            Assert.That(storage.Objects.Keys, Is.EqualTo(new[] { unrelatedKey }));
            var sharing = await factory.SharingStore.GetState(owner);
            Assert.That(sharing.Preferences, Is.Null);
            Assert.That(sharing.PreferencesRevision, Is.EqualTo(2));

            using var upload = await SendAsync(client, HttpMethod.Post, "/api/sync/upload",
                new BlobUploadRequest { BlobType = "person", BlobId = "one" }, winner);
            Assert.That(upload.StatusCode, Is.EqualTo(HttpStatusCode.OK));
            var currentUpload = (await upload.Content.ReadFromJsonAsync<BlobUploadResponse>())!;
            var registration = (await factory.SyncStore.GetSyncKeyAsync(owner))!;
            Assert.That(currentUpload.S3Key, Does.StartWith($"{registration.NamespaceId}/person/one_").And.Not.StartWith($"{owner}/"));

            // A previously minted PUT may still land in the retired prefix.
            storage.Objects[oldPhysicalKey] = [4];
            storage.Objects[currentUpload.S3Key] = [5];
            using var mixed = await SendAsync(client, HttpMethod.Post, "/api/sync/commit",
                new CommitEntry { BlobType = "person", BlobId = "one", S3Key = oldPhysicalKey, Size = 1 }, winner);
            Assert.That(mixed.StatusCode, Is.EqualTo(HttpStatusCode.BadRequest));
            using var commit = await SendAsync(client, HttpMethod.Post, "/api/sync/commit",
                new CommitEntry { BlobType = "person", BlobId = "one", S3Key = currentUpload.S3Key, Size = 1 }, winner);
            Assert.That(commit.StatusCode, Is.EqualTo(HttpStatusCode.OK));

            foreach (var key in new[] { OldKey, null })
            {
                using var updates = await SendAsync(client, HttpMethod.Post, "/api/sync/updates", new SyncRequest(), key);
                using var download = await SendAsync(client, HttpMethod.Get, "/api/sync/download/person/one", key: key);
                using var delete = await SendAsync(client, HttpMethod.Delete, "/api/sync/person/one", key: key);
                Assert.That(new[] { updates.StatusCode, download.StatusCode, delete.StatusCode }, Is.All.EqualTo(HttpStatusCode.Conflict));
            }

            using var retry = await client.PostAsJsonAsync(ResetRoute, new ResetSyncKeyRequest(winner, OldKey, receipt));
            Assert.That(retry.StatusCode, Is.EqualTo(HttpStatusCode.OK));
            using var current = await SendAsync(client, HttpMethod.Post, "/api/sync/updates", new SyncRequest(), winner);
            var updatesNow = (await current.Content.ReadFromJsonAsync<SyncResponse>())!;
            Assert.That(updatesNow.Entries.Single().UserId, Is.EqualTo(owner));
            Assert.That(updatesNow.Entries.Single().S3Key, Is.EqualTo(currentUpload.S3Key));
            Assert.That(updatesNow.StorageInfo!.UsedBytes, Is.EqualTo(1));
            Assert.That(updatesNow.StorageInfo.LimitBytes, Is.EqualTo(5000));
        }
        finally
        {
            foreach (var response in responses) response.Dispose();
        }
    }

    [Test]
    public async Task ResetDoesNotStrandEncryptedSharingKeys()
    {
        await using var factory = new TestWebApplicationFactory { Storage = new PackedSyncServiceTests.MemoryStorage() };
        using var client = await factory.StartAsync();
        var owner = await AuthorizeAsync(client, factory);
        await factory.SyncStore.TryRegisterSyncKeyAsync(owner, OldKey, false);
        var share = Guid.NewGuid();
        await factory.SharingStore.TrySave(owner, new()
        {
            Generation = 1, Preferences = "preferences", AccountKeys = { [share] = "encrypted-share-key" }
        });
        var receipt = await ExportAsync(client);
        using var response = await client.PostAsJsonAsync(ResetRoute, new ResetSyncKeyRequest(NewKey, OldKey, receipt));
        Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));
        Assert.That(await response.Content.ReadAsStringAsync(), Does.Contain("sync_sharing_key_required"));
        Assert.That((await factory.SyncStore.GetSyncKeyAsync(owner))!.KeyId, Is.EqualTo(OldKey));
        var state = await factory.SharingStore.GetState(owner);
        Assert.That(state.AccountKeys[share], Is.EqualTo("encrypted-share-key"));
        Assert.That(state.Preferences, Is.EqualTo("preferences"));
    }

    [Test]
    public async Task ResetRequiresCurrentReceiptAndResumesAfterStorageFailure()
    {
        var storage = new PackedSyncServiceTests.MemoryStorage();
        await using var factory = new TestWebApplicationFactory { Storage = storage };
        using var client = await factory.StartAsync();
        var owner = await AuthorizeAsync(client, factory);
        var key = $"{owner}/person/one_1";
        storage.Objects[key] = [1];
        var receipt = await ExportAsync(client);
        storage.Objects[key] = [2];
        using var stale = await client.PostAsJsonAsync(ResetRoute, new ResetSyncKeyRequest(NewKey, null, receipt));
        Assert.That(stale.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));
        Assert.That(await stale.Content.ReadAsStringAsync(), Does.Contain("sync_archive_stale"));
        Assert.That(await factory.SyncStore.GetSyncKeyAsync(owner), Is.Null);
        Assert.That(storage.Objects[key], Is.EqualTo(new byte[] { 2 }));

        using var missing = await client.PostAsJsonAsync(ResetRoute, new ResetSyncKeyRequest(NewKey, null, null));
        Assert.That(missing.StatusCode, Is.EqualTo(HttpStatusCode.BadRequest));
        using var missingExpected = await client.PostAsJsonAsync(ResetRoute, new { keyId = NewKey, exportReceipt = receipt });
        Assert.That(missingExpected.StatusCode, Is.EqualTo(HttpStatusCode.BadRequest));
        receipt = await ExportAsync(client);
        storage.BeforeDeletePrefix = () => throw new S3UnavailableException("test delete failure");
        using var failed = await client.PostAsJsonAsync(ResetRoute, new ResetSyncKeyRequest(NewKey, null, receipt));
        Assert.That(failed.StatusCode, Is.EqualTo(HttpStatusCode.ServiceUnavailable));
        Assert.That(await client.GetFromJsonAsync<SyncKeyResponse>("/api/sync/key"),
            Is.EqualTo(new SyncKeyResponse("local", NewKey, Legacy: false, ResetPending: true)));
        using var blocked = await SendAsync(client, HttpMethod.Get, "/api/sync/all", key: NewKey);
        Assert.That(blocked.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));
        using var backup = await client.PostAsJsonAsync("/api/sync/key/backup", new StoreSyncKeyBackupRequest(NewKey, WrappedKey));
        Assert.That(backup.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));

        storage.BeforeDeletePrefix = null;
        using var resumed = await client.PostAsJsonAsync(ResetRoute, new ResetSyncKeyRequest(NewKey, NewKey, null));
        Assert.That(resumed.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        Assert.That(storage.Objects, Is.Empty);
        Assert.That(await client.GetFromJsonAsync<SyncKeyResponse>("/api/sync/key"),
            Is.EqualTo(new SyncKeyResponse("local", NewKey, Legacy: false)));
    }

    [Test]
    public async Task UploadLosingItsLeaseIsNotAcknowledged()
    {
        var storage = new PackedSyncServiceTests.MemoryStorage();
        await using var factory = new TestWebApplicationFactory { Storage = storage };
        using var client = await factory.StartAsync();
        var owner = await AuthorizeAsync(client, factory);
        await factory.SyncStore.TryRegisterSyncKeyAsync(owner, OldKey, false);
        storage.BeforeUpload = () =>
        {
            factory.SyncStore.ExpireWriteLock(owner);
            return Task.CompletedTask;
        };
        using var response = await SendAsync(client, HttpMethod.Post, "/api/sync/proxy-upload/person/one?version=1", "ciphertext", OldKey);
        Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.ServiceUnavailable));
        Assert.That(await response.Content.ReadAsStringAsync(), Does.Contain("sync_busy"));
    }

    [Test]
    public async Task UploadInProgressInvalidatesAnOlderReceiptBeforeResetCanStart()
    {
        var storage = new PackedSyncServiceTests.MemoryStorage();
        await using var factory = new TestWebApplicationFactory { Storage = storage };
        using var client = await factory.StartAsync();
        var owner = await AuthorizeAsync(client, factory);
        await factory.SyncStore.TryRegisterSyncKeyAsync(owner, OldKey, legacy: false);
        var receipt = await ExportAsync(client);
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var unblock = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        storage.BeforeUpload = async () =>
        {
            started.SetResult();
            await unblock.Task.WaitAsync(TimeSpan.FromSeconds(5));
        };
        var uploading = SendAsync(client, HttpMethod.Post, "/api/sync/proxy-upload/person/one?version=1", "ciphertext", OldKey);
        try
        {
            await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
            var secondReplicaKeys = new SyncKeyService(factory.SyncStore, factory.SharingStore);
            await using var gate = await secondReplicaKeys.AcquireWriteLockAsync(owner, default);
            Assert.That(gate, Is.Null);
            Assert.That(await client.GetFromJsonAsync<SyncKeyResponse>("/api/sync/key"),
                Is.EqualTo(new SyncKeyResponse("local", OldKey, Legacy: false)));
        }
        finally
        {
            unblock.TrySetResult();
        }

        using var uploaded = await uploading;
        Assert.That(uploaded.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        using var stale = await client.PostAsJsonAsync(ResetRoute, new ResetSyncKeyRequest(NewKey, OldKey, receipt));
        Assert.That(stale.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));
        Assert.That(await stale.Content.ReadAsStringAsync(), Does.Contain("sync_archive_stale"));
    }

    private static async Task<Guid> AuthorizeAsync(HttpClient client, TestWebApplicationFactory factory)
    {
        var owner = Guid.NewGuid();
        await factory.UserStore.UpsertAsync(new User { Id = owner, EncryptionKeySalt = "reset-test-salt" });
        client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer",
            TestAuthHelper.MintTokenWithSub(factory, owner.ToString()));
        return owner;
    }

    private static async Task<string> ExportAsync(HttpClient client)
    {
        using var response = await client.GetAsync("/api/sync/key/export");
        response.EnsureSuccessStatusCode();
        using var zip = new ZipArchive(await response.Content.ReadAsStreamAsync());
        using var reader = new StreamReader(await zip.GetEntry("receipt.txt")!.OpenAsync());
        return (await reader.ReadToEndAsync()).Trim();
    }

    private static async Task<HttpResponseMessage> SendAsync(HttpClient client, HttpMethod method, string path,
        object? body = null, string? key = null)
    {
        using var request = new HttpRequestMessage(method, path);
        if (body is not null) request.Content = JsonContent.Create(body);
        if (key is not null) request.Headers.Add(SyncKeyService.HeaderName, key);
        return await client.SendAsync(request);
    }
}
