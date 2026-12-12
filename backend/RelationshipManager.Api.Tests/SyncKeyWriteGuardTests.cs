using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using RelationshipManager.Api.Models;
using RelationshipManager.Api.Services;
using RelationshipManager.Api.Tests.Fakes;

namespace RelationshipManager.Api.Tests;

public sealed class SyncKeyWriteGuardTests
{
    private static readonly string KeyId = new('a', 64);
    private static readonly string WrongKey = new('b', 64);
    private const string Id = "12345678-0000-0000-0000-000000000000";

    [TestCase("POST", "/api/sync/upload")]
    [TestCase("POST", "/api/sync/commit")]
    [TestCase("POST", "/api/sync/commit/batch")]
    [TestCase("DELETE", "/api/sync/person/p1")]
    [TestCase("POST", "/api/sync/proxy-upload/person/p1")]
    [TestCase("POST", "/api/sync/upload/batch")]
    [TestCase("POST", "/api/sharing/preferences")]
    [TestCase("POST", "/api/sharing/invites")]
    [TestCase("POST", $"/api/sharing/invites/{Id}/request")]
    [TestCase("POST", $"/api/sharing/invites/{Id}/rekey")]
    [TestCase("POST", $"/api/sharing/invites/{Id}/finish-rekey")]
    [TestCase("POST", $"/api/sharing/invites/{Id}/retain")]
    [TestCase("POST", $"/api/sharing/owners/{Id}/records")]
    [TestCase("POST", $"/api/sharing/files/{Id}/{Id}/{Id}/0")]
    public async Task RandomEnrollmentRejectsOldAndWrongKeyWrites(string method, string path)
    {
        await using var factory = new TestWebApplicationFactory();
        using var client = await factory.StartAsync();
        var user = Authorize(client, factory);
        await factory.SyncStore.TryRegisterSyncKeyAsync(user, KeyId, legacy: false);
        foreach (var key in new[] { null, WrongKey })
        {
            using var request = new HttpRequestMessage(new HttpMethod(method), path);
            if (key is not null) request.Headers.Add(SyncKeyService.HeaderName, key);
            using var response = await client.SendAsync(request);
            Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));
            Assert.That(await response.Content.ReadAsStringAsync(), Does.Contain("sync_key_conflict"));
        }
    }

    [Test]
    public async Task ExistingLegacyCiphertextAllowsOldWritesBeforeAndAfterEnrollment()
    {
        await using var factory = new TestWebApplicationFactory();
        using var client = await factory.StartAsync();
        var user = Authorize(client, factory);
        var commit = new CommitEntry { BlobType = "person", BlobId = "p1", S3Key = $"{user}/person/p1", Size = 60 };
        using var firstWrite = await client.PostAsJsonAsync("/api/sync/commit", commit);
        Assert.That(firstWrite.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));
        Assert.That(await factory.SyncStore.GetSyncEntriesAsync(user), Is.Empty);

        // A live orphan recording chunk is still encrypted data belonging to the account.
        await factory.SyncStore.UpsertUserObjectAsync(new()
        {
            UserId = user, BlobType = "recording_chunk_v1", BlobId = "orphan", S3Key = $"{user}/recording_chunk_v1/orphan"
        });
        Assert.That((await client.GetFromJsonAsync<SyncKeyResponse>("/api/sync/key"))?.Mode, Is.EqualTo("legacy"));
        using var currentLegacy = await client.PostAsJsonAsync("/api/sync/commit", commit);
        Assert.That(currentLegacy.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        await factory.SyncStore.TryRegisterSyncKeyAsync(user, KeyId, legacy: true);
        using var migratedLegacy = await client.PostAsJsonAsync("/api/sync/commit", commit);
        Assert.That(migratedLegacy.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        client.DefaultRequestHeaders.Add(SyncKeyService.HeaderName, WrongKey);
        using var mismatched = await client.PostAsJsonAsync("/api/sync/commit", commit);
        Assert.That(mismatched.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));
    }

    [Test]
    public async Task MatchingKeyCanWriteAndMultipleHeaderValuesAreRejected()
    {
        await using var factory = new TestWebApplicationFactory();
        using var client = await factory.StartAsync();
        var user = Authorize(client, factory);
        await TestAuthHelper.RegisterRandomSyncKeyAsync(client);
        var preferences = new SharePreferences("encrypted-preferences", 0);
        using var write = await client.PostAsJsonAsync("/api/sharing/preferences", preferences);
        Assert.That(write.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        Assert.That((await factory.SharingStore.GetState(user)).Preferences, Is.EqualTo(preferences.Envelope));

        client.DefaultRequestHeaders.Add(SyncKeyService.HeaderName, KeyId);
        using var ambiguous = await client.PostAsJsonAsync("/api/sharing/preferences", new SharePreferences("unexpected", 1));
        Assert.That(ambiguous.StatusCode, Is.EqualTo(HttpStatusCode.Conflict));
        Assert.That((await factory.SharingStore.GetState(user)).Preferences, Is.EqualTo(preferences.Envelope));
    }

    [Test]
    public async Task OldWriteRechecksEnrollmentAfterReadingLegacyData()
    {
        var store = new RegisterDuringLegacyCheck();
        var keys = new SyncKeyService(store, new InMemorySharingStore());
        Assert.That(await keys.CanWriteAsync(Guid.NewGuid(), default), Is.False);
    }

    private sealed class RegisterDuringLegacyCheck : InMemorySyncStore
    {
        public override async Task<bool> HasLiveObjectsAsync(Guid userId)
        {
            await TryRegisterSyncKeyAsync(userId, KeyId, legacy: false);
            return true;
        }
    }

    private static Guid Authorize(HttpClient client, TestWebApplicationFactory factory)
    {
        var user = Guid.NewGuid();
        client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer",
            TestAuthHelper.MintTokenWithSub(factory, user.ToString()));
        return user;
    }
}
