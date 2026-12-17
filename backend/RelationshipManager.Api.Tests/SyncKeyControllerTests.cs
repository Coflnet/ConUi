using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;
using RelationshipManager.Api.Models;

namespace RelationshipManager.Api.Tests;

public sealed class SyncKeyControllerTests
{
    private const string KeyRoute = "/api/sync/key";
    private const string BackupRoute = KeyRoute + "/backup";
    private static readonly string KeyId = new('a', 64);
    private static readonly string OtherKey = new('b', 64);

    [Test]
    public async Task KeyEndpointsRequireAuthentication()
    {
        await using var factory = new TestWebApplicationFactory();
        using var client = await factory.StartAsync();
        using var read = await client.GetAsync(KeyRoute);
        using var register = await client.PostAsJsonAsync(KeyRoute, new { keyId = KeyId, legacy = false });
        using var backup = await client.PostAsJsonAsync(BackupRoute, new { keyId = KeyId, wrappedKey = (string?)null });
        using var reset = await client.PostAsJsonAsync(KeyRoute + "/reset", new ResetSyncKeyRequest(KeyId, null, null));
        Assert.That(new[] { read.StatusCode, register.StatusCode, backup.StatusCode, reset.StatusCode },
            Is.All.EqualTo(HttpStatusCode.Unauthorized));
    }

    [TestCase("live-sync")]
    [TestCase("deleted-sync")]
    [TestCase("preferences")]
    [TestCase("sharing-key")]
    [TestCase("empty")]
    public async Task LegacyClaimDependsOnExistingLiveAccountData(string existing)
    {
        await using var factory = new TestWebApplicationFactory();
        using var client = await factory.StartAsync();
        var userId = Authorize(client, factory);
        if (existing is "live-sync" or "deleted-sync")
            await factory.SyncStore.UpsertUserObjectAsync(new()
            {
                UserId = userId, BlobType = "person", BlobId = "p1", S3Key = "encrypted-blob", IsDeleted = existing == "deleted-sync"
            });
        if (existing == "preferences")
            await factory.SharingStore.TrySave(userId, new() { Generation = 1, Preferences = "encrypted-preferences" });
        if (existing == "sharing-key")
            await factory.SharingStore.TrySave(userId, new() { Generation = 1, AccountKeys = { [Guid.NewGuid()] = "encrypted-key" } });

        var legacy = existing is "live-sync" or "preferences" or "sharing-key";
        using var read = await client.GetAsync(KeyRoute);
        var metadata = await read.Content.ReadFromJsonAsync<JsonElement>();
        Assert.That(read.Headers.CacheControl?.NoStore, Is.True);
        Assert.That(metadata.GetProperty("mode").GetString(), Is.EqualTo(legacy ? "legacy" : "empty"));
        Assert.That(metadata.GetProperty("keyId").ValueKind, Is.EqualTo(JsonValueKind.Null));
        Assert.That(metadata.GetProperty("wrappedKey").ValueKind, Is.EqualTo(JsonValueKind.Null));

        using var wrongMode = await client.PostAsJsonAsync(KeyRoute, new { keyId = KeyId, legacy = !legacy });
        Assert.That(wrongMode.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));
        using var register = await client.PostAsJsonAsync(KeyRoute, new { keyId = KeyId, legacy });
        Assert.That(register.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        Assert.That(await register.Content.ReadAsStringAsync(), Is.Empty);
        Assert.That(await client.GetFromJsonAsync<SyncKeyResponse>(KeyRoute),
            Is.EqualTo(new SyncKeyResponse("local", KeyId, Legacy: legacy)));
    }

    [Test]
    public async Task RegistrationHasOneWinnerAndRetriesCannotReplaceIt()
    {
        await using var factory = new TestWebApplicationFactory();
        using var client = await factory.StartAsync();
        Authorize(client, factory);
        var contenders = new[] { KeyId, OtherKey };
        var results = await Task.WhenAll(contenders.Select(keyId => client.PostAsJsonAsync(KeyRoute, new { keyId, legacy = false })));
        try
        {
            Assert.That(results.Select(r => r.StatusCode), Is.EquivalentTo(new[] { HttpStatusCode.OK, HttpStatusCode.Conflict }));
            var winner = contenders[Array.FindIndex(results, r => r.IsSuccessStatusCode)];
            using var retry = await client.PostAsJsonAsync(KeyRoute, new { keyId = winner, legacy = false });
            using var wrongMode = await client.PostAsJsonAsync(KeyRoute, new { keyId = winner, legacy = true });
            Assert.That(retry.StatusCode, Is.EqualTo(HttpStatusCode.OK));
            Assert.That(wrongMode.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));
            Assert.That((await client.GetFromJsonAsync<SyncKeyResponse>(KeyRoute))?.KeyId, Is.EqualTo(winner));
        }
        finally
        {
            foreach (var response in results) response.Dispose();
        }
    }

    [Test]
    public async Task BackupIsBoundToRegisteredKeyAndAccountAndCanBeRemoved()
    {
        await using var factory = new TestWebApplicationFactory();
        using var client = await factory.StartAsync();
        var owner = Authorize(client, factory);
        var wrapped = "con:v1:" + Convert.ToBase64String(new byte[60]);
        using var beforeRegistration = await client.PostAsJsonAsync(BackupRoute, new { keyId = KeyId, wrappedKey = wrapped });
        Assert.That(beforeRegistration.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));
        using var register = await client.PostAsJsonAsync(KeyRoute, new { keyId = KeyId, legacy = false });
        Assert.That(register.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        using var set = await client.PostAsJsonAsync(BackupRoute, new { keyId = KeyId, wrappedKey = wrapped });
        Assert.That(set.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        Assert.That(await set.Content.ReadAsStringAsync(), Is.Empty);
        using var wrongKey = await client.PostAsJsonAsync(BackupRoute, new { keyId = OtherKey, wrappedKey = (string?)null });
        Assert.That(wrongKey.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));

        Authorize(client, factory);
        Assert.That(await client.GetFromJsonAsync<SyncKeyResponse>(KeyRoute), Is.EqualTo(new SyncKeyResponse("empty")));
        using var otherAccount = await client.PostAsJsonAsync(BackupRoute, new { keyId = KeyId, wrappedKey = (string?)null });
        Assert.That(otherAccount.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));

        Authorize(client, factory, owner);
        Assert.That((await client.GetFromJsonAsync<SyncKeyResponse>(KeyRoute))?.WrappedKey, Is.EqualTo(wrapped));
        using var remove = await client.PostAsJsonAsync(BackupRoute, new { keyId = KeyId, wrappedKey = (string?)null });
        Assert.That(remove.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        Assert.That(await client.GetFromJsonAsync<SyncKeyResponse>(KeyRoute),
            Is.EqualTo(new SyncKeyResponse("local", KeyId, Legacy: false)));
    }

    [Test]
    public async Task BackupCanRequireAnEmptyOrUnchangedPasswordSlot()
    {
        await using var factory = new TestWebApplicationFactory();
        using var client = await factory.StartAsync();
        var owner = Authorize(client, factory);
        await factory.SyncStore.TryRegisterSyncKeyAsync(owner, KeyId, legacy: false);
        var first = "con:v1:" + Convert.ToBase64String(new byte[60]);
        var replacement = "con:v1:" + Convert.ToBase64String(Enumerable.Repeat((byte)1, 60).ToArray());
        using var create = await client.PostAsJsonAsync(BackupRoute,
            new StoreSyncKeyBackupRequest(KeyId, first, RequireEmpty: true));
        using var duplicate = await client.PostAsJsonAsync(BackupRoute,
            new StoreSyncKeyBackupRequest(KeyId, replacement, RequireEmpty: true));
        using var replace = await client.PostAsJsonAsync(BackupRoute,
            new StoreSyncKeyBackupRequest(KeyId, replacement, ExpectedWrappedKey: first));
        using var staleRemoval = await client.PostAsJsonAsync(BackupRoute,
            new StoreSyncKeyBackupRequest(KeyId, null, ExpectedWrappedKey: first));
        Assert.That(create.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        Assert.That(duplicate.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));
        Assert.That(replace.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        Assert.That(staleRemoval.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));
        Assert.That((await client.GetFromJsonAsync<SyncKeyResponse>(KeyRoute))?.WrappedKey, Is.EqualTo(replacement));
    }

    [Test]
    public async Task InvalidRequestsCannotRegisterOrRemoveABackup()
    {
        await using var factory = new TestWebApplicationFactory();
        using var client = await factory.StartAsync();
        Authorize(client, factory);
        using var invalidKey = await client.PostAsJsonAsync(KeyRoute, new { keyId = KeyId.ToUpperInvariant(), legacy = false });
        using var missingMode = await client.PostAsJsonAsync(KeyRoute, new { keyId = KeyId });
        Assert.That(invalidKey.StatusCode, Is.EqualTo(HttpStatusCode.BadRequest));
        Assert.That(missingMode.StatusCode, Is.EqualTo(HttpStatusCode.BadRequest));
        using var register = await client.PostAsJsonAsync(KeyRoute, new { keyId = KeyId, legacy = false });
        Assert.That(register.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        var wrapped = "con:v1:" + Convert.ToBase64String(new byte[60]);
        using var set = await client.PostAsJsonAsync(BackupRoute, new { keyId = KeyId, wrappedKey = wrapped });
        Assert.That(set.StatusCode, Is.EqualTo(HttpStatusCode.OK));

        foreach (var invalid in new[] { "plaintext", "con:v1:%%%%", "con:v1:AAAA", wrapped + "\n", "con:v1:" + new string('A', 4096) })
        {
            using var response = await client.PostAsJsonAsync(BackupRoute, new { keyId = KeyId, wrappedKey = invalid });
            Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.BadRequest));
        }

        using var missingBackup = await client.PostAsJsonAsync(BackupRoute, new { keyId = KeyId });
        Assert.That(missingBackup.StatusCode, Is.EqualTo(HttpStatusCode.BadRequest));
        Assert.That((await client.GetFromJsonAsync<SyncKeyResponse>(KeyRoute))?.WrappedKey, Is.EqualTo(wrapped));
    }

    private static Guid Authorize(HttpClient client, TestWebApplicationFactory factory, Guid? user = null)
    {
        var userId = user ?? Guid.NewGuid();
        client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer",
            TestAuthHelper.MintTokenWithSub(factory, userId.ToString()));
        return userId;
    }
}
