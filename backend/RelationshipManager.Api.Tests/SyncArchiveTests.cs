using System.IO.Compression;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using RelationshipManager.Api.Models;
using RelationshipManager.Api.Services;

namespace RelationshipManager.Api.Tests;

public sealed class SyncArchiveTests
{
    private const string Route = "/api/sync/key/export";
    private static readonly string KeyId = new('a', 64);
    private const string Salt = "export-test-salt";

    [Test]
    public async Task DownloadsExactCiphertextAndMetadataAndBindsReceiptToAccountAndSnapshot()
    {
        var storage = new PackedSyncServiceTests.MemoryStorage();
        await using var factory = new TestWebApplicationFactory { Storage = storage };
        using var client = await factory.StartAsync();
        var owner = await AuthorizeAsync(client, factory);
        var outsider = Guid.NewGuid();
        var wrapped = "con:v1:" + Convert.ToBase64String(new byte[60]);
        var sharingKey = Guid.NewGuid();
        await factory.SharingStore.TrySave(owner, new()
        {
            Generation = 1, Preferences = "con:v1:ciphertext",
            AccountKeys = { [sharingKey] = "con:v1:encrypted-key" }
        });
        await factory.SyncStore.TryRegisterSyncKeyAsync(owner, KeyId, false);
        await factory.SyncStore.TrySetSyncKeyBackupAsync(owner, KeyId, wrapped);

        var original = $"{owner}/person/one_1";
        var missing = $"{owner}/person/missing_1";
        var packed = new PackReference("abc12345abc12345abc12345abc12345", 2, 256);
        var physical = packed.PhysicalKey(owner);
        var chunk = $"{owner}/recording_chunk/one_0001";
        storage.Objects[original] = "con:v1:original-ciphertext"u8.ToArray();
        storage.Objects[physical] = new byte[258];
        storage.Objects[chunk] = Enumerable.Range(0, 2048).Select(i => (byte)i).ToArray();
        storage.Objects[$"{outsider}/person/foreign_1"] = "foreign"u8.ToArray();
        await factory.SyncStore.InsertSyncEntryAsync(new SyncEntry
        {
            UserId = owner, BlobType = "person", BlobId = "one", Version = 1, S3Key = original
        });
        await factory.SyncStore.InsertSyncEntryAsync(new SyncEntry
        {
            UserId = owner, BlobType = "person", BlobId = "one", Version = 2,
            S3Key = packed.ToString(), Size = packed.Length, Checksum = "ciphertext-checksum"
        });
        await factory.SyncStore.InsertSyncEntryAsync(new SyncEntry
        {
            UserId = owner, BlobType = "person", BlobId = "missing", Version = 3, S3Key = missing
        });
        await factory.SyncStore.UpsertUserObjectAsync(new UserObject
        {
            UserId = owner, BlobType = "person", BlobId = "one", S3Key = packed.ToString(), Version = 2,
            Size = packed.Length
        });

        using var response = await client.GetAsync($"{Route}?language=de&userId={outsider}");
        Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        Assert.That(response.Headers.CacheControl?.NoStore, Is.True);
        Assert.That(response.Headers.GetValues("X-Accel-Buffering").Single(), Is.EqualTo("no"));
        Assert.That(response.Content.Headers.ContentType?.MediaType, Is.EqualTo("application/zip"));
        using var zip = new ZipArchive(await response.Content.ReadAsStreamAsync());
        var readme = await ReadTextAsync(zip, "README.txt");
        Assert.That(readme, Does.Contain("Con encrypted cloud archive").And.Contain("Konto-ID")
            .And.Contain("Coflnet").And.Contain(owner.ToString()).And.Contain(KeyId)
            .And.Contain("forgotten the password").And.Contain("vergessen hast"));
        using var json = JsonDocument.Parse(await ReadTextAsync(zip, "sync-archive.json"));
        var manifest = json.RootElement;
        Assert.That(manifest.GetProperty("namespaceId").GetGuid(), Is.EqualTo(owner));
        Assert.That(manifest.GetProperty("userId").GetGuid(), Is.EqualTo(owner));
        Assert.That(manifest.GetProperty("salt").GetString(), Is.EqualTo(Salt));
        Assert.That(manifest.GetProperty("keyId").GetString(), Is.EqualTo(KeyId));
        Assert.That(manifest.GetProperty("wrappedKey").GetString(), Is.EqualTo(wrapped));
        Assert.That(manifest.GetProperty("kdf").GetProperty("iterations").GetInt32(), Is.EqualTo(600000));
        Assert.That(manifest.GetProperty("entries").GetArrayLength(), Is.EqualTo(3));
        Assert.That(manifest.GetProperty("objects")[0].GetProperty("s3Key").GetString(), Is.EqualTo(packed.ToString()));
        Assert.That(manifest.GetProperty("missingBlobKeys")[0].GetString(), Is.EqualTo(missing));
        Assert.That(manifest.GetProperty("sharingPreferences").GetString(), Is.EqualTo("con:v1:ciphertext"));
        Assert.That(manifest.GetProperty("sharingAccountKeys").GetProperty(sharingKey.ToString()).GetString(),
            Is.EqualTo("con:v1:encrypted-key"));

        var exported = new List<string>();
        foreach (var blob in manifest.GetProperty("blobFiles").EnumerateArray())
        {
            var key = blob.GetProperty("s3Key").GetString()!;
            exported.Add(key);
            var entry = zip.GetEntry(blob.GetProperty("path").GetString()!)!;
            using var bytes = new MemoryStream();
            await using var data = await entry.OpenAsync();
            await data.CopyToAsync(bytes);
            Assert.That(entry.CompressedLength, Is.EqualTo(entry.Length), "Restore can seek within stored ZIP entries.");
            Assert.That(bytes.ToArray(), Is.EqualTo(storage.Objects[key]));
        }
        Assert.That(exported, Is.EquivalentTo(new[] { original, physical, chunk }));
        Assert.That(zip.Entries.Last().FullName, Is.EqualTo("receipt.txt"));
        var receipt = (await ReadTextAsync(zip, "receipt.txt")).Trim();
        var archive = new SyncArchiveService(factory.SyncStore, factory.UserStore, factory.SharingStore, storage,
            new SyncKeyService(factory.SyncStore, factory.SharingStore), factory.Configuration, factory.Clock);
        Assert.That(await archive.MatchesReceiptAsync(owner, receipt, default), Is.True);

        await AuthorizeAsync(client, factory, outsider);
        Assert.That(await archive.MatchesReceiptAsync(outsider, receipt, default), Is.False);
        storage.Objects[chunk][0]++;
        Assert.That(await archive.MatchesReceiptAsync(owner, receipt, default), Is.False);
    }

    [Test]
    public async Task RequiresAuthenticationAndReturnsRetryableFailureWhenStorageUnavailable()
    {
        await using var factory = new TestWebApplicationFactory();
        using var client = await factory.StartAsync();
        using var denied = await client.GetAsync(Route);
        Assert.That(denied.StatusCode, Is.EqualTo(HttpStatusCode.Unauthorized));
        await AuthorizeAsync(client, factory);
        using var unavailable = await client.GetAsync(Route);
        Assert.That(unavailable.StatusCode, Is.EqualTo(HttpStatusCode.ServiceUnavailable));
        Assert.That(unavailable.Headers.CacheControl?.NoStore, Is.True);
    }

    [Test]
    public async Task MissingLiveBlobPreventsExportAndResetReceipt()
    {
        await using var factory = new TestWebApplicationFactory { Storage = new PackedSyncServiceTests.MemoryStorage() };
        using var client = await factory.StartAsync();
        var owner = await AuthorizeAsync(client, factory);
        await factory.SyncStore.UpsertUserObjectAsync(new()
        {
            UserId = owner, BlobType = "person", BlobId = "one", S3Key = $"{owner}/person/one_1"
        });
        using var response = await client.GetAsync(Route);
        Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.ServiceUnavailable));
        Assert.That(response.Content.Headers.ContentType?.MediaType, Is.EqualTo("application/json"));
    }

    [TestCase(true)]
    [TestCase(false)]
    public async Task StreamDoesNotIssueReceiptIfBlobTruncatesOrSnapshotChanges(bool truncate)
    {
        var storage = new PackedSyncServiceTests.MemoryStorage();
        await using var factory = new TestWebApplicationFactory { Storage = storage };
        using var client = await factory.StartAsync();
        var owner = await AuthorizeAsync(client, factory);
        var key = $"{owner}/person/one_1";
        storage.Objects[key] = "ciphertext"u8.ToArray();
        storage.OpenSnapshot = item =>
        {
            var source = storage.Objects[item.Key];
            if (truncate) return new MemoryStream(source[..^1]);
            storage.Objects[$"{owner}/person/late_1"] = "late"u8.ToArray();
            return new MemoryStream(source);
        };
        var archive = new SyncArchiveService(factory.SyncStore, factory.UserStore, factory.SharingStore, storage,
            new SyncKeyService(factory.SyncStore, factory.SharingStore), factory.Configuration, factory.Clock);
        using var destination = new MemoryStream();
        await Assert.ThrowsAsync<S3UnavailableException>(() => archive.WriteAsync(owner, false, destination, default));
        destination.Position = 0;
        using var zip = new ZipArchive(destination);
        Assert.That(zip.GetEntry("receipt.txt"), Is.Null);
    }

    private static async Task<Guid> AuthorizeAsync(HttpClient client, TestWebApplicationFactory factory, Guid? id = null)
    {
        var owner = id ?? Guid.NewGuid();
        await factory.UserStore.UpsertAsync(new User { Id = owner, EncryptionKeySalt = Salt });
        client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer",
            TestAuthHelper.MintTokenWithSub(factory, owner.ToString()));
        return owner;
    }

    private static async Task<string> ReadTextAsync(ZipArchive zip, string name)
    {
        using var reader = new StreamReader(await zip.GetEntry(name)!.OpenAsync(), Encoding.UTF8);
        return await reader.ReadToEndAsync();
    }
}
