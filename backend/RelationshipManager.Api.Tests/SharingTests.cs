using System.Buffers.Text;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Net.Sockets;
using System.Text.Json;
using Microsoft.Extensions.Configuration;
using RelationshipManager.Api.Models;
using RelationshipManager.Api.Services;
using RelationshipManager.Api.Tests.Fakes;

namespace RelationshipManager.Api.Tests;

public class SharingTests
{
    private readonly Guid _owner = Guid.NewGuid();
    private const string Key = "opaque-account-encrypted-key";
    private const string Ciphertext = "opaque-encrypted-payload-no-story-content-on-server";
    private static SharingService Create(InMemorySharingStore store) => new(store, TimeProvider.System, new ConfigurationBuilder().Build());

    private async Task<Guid> Invite(SharingService service, Guid recipient, string permission)
    {
        var invite = Guid.NewGuid();
        var email = $"{recipient:N}@example.com";
        await service.Invite(_owner, new(invite, permission, email, Key, null));
        await service.Request(invite, recipient, email, "Reader", new(Key, false));
        await service.Approve(_owner, invite);
        return invite;
    }

    private static WriteSharedRecord Story(Guid id, Dictionary<Guid, string> wraps) =>
        new(id, "story", null, null, 0, 1, Ciphertext, Key, wraps);

    [Test]
    public async Task InviteEmailBindsExistingQrLinkAndRequiresTheOwnersSyncKey()
    {
        await using var factory = new TestWebApplicationFactory();
        using var owner = await factory.StartAsync();
        using var recipient = new HttpClient { BaseAddress = owner.BaseAddress };
        await Login(owner, "qr-owner", "owner@example.com");
        await Login(recipient, "qr-recipient", "recipient@example.com");
        await TestAuthHelper.RegisterRandomSyncKeyAsync(owner);
        await TestAuthHelper.RegisterRandomSyncKeyAsync(recipient);
        var invite = Guid.NewGuid();
        var path = $"/api/sharing/invites/{invite}";
        var request = new SetShareInviteEmail("Recipient@example.com");
        (await owner.PostAsJsonAsync("/api/sharing/invites", new CreateShareInvite(invite, "view", null, Key, null))).EnsureSuccessStatusCode();
        var matchesBefore = await recipient.GetFromJsonAsync<JsonElement>(path);
        Assert.That(matchesBefore.GetProperty("emailMatches").GetBoolean(), Is.True);

        Assert.That((await recipient.PostAsJsonAsync(path + "/email", request)).StatusCode, Is.EqualTo(HttpStatusCode.NotFound));
        using var ownerWithoutKey = new HttpClient { BaseAddress = owner.BaseAddress };
        ownerWithoutKey.DefaultRequestHeaders.Authorization = owner.DefaultRequestHeaders.Authorization;
        Assert.That((await ownerWithoutKey.PostAsJsonAsync(path + "/email", request)).StatusCode, Is.EqualTo(HttpStatusCode.Conflict));
        using var response = await owner.PostAsJsonAsync(path + "/email", request);
        response.EnsureSuccessStatusCode();
        var delivery = await response.Content.ReadFromJsonAsync<JsonElement>();
        Assert.That(delivery.GetProperty("emailDeliveryFailed").GetBoolean(), Is.False);

        var preview = await recipient.GetFromJsonAsync<JsonElement>(path);
        Assert.That(preview.GetProperty("emailMatches").GetBoolean(), Is.True);
        Assert.That(preview.GetProperty("id").GetGuid(), Is.EqualTo(invite));
        (await owner.PostAsJsonAsync(path + "/email", new SetShareInviteEmail("recipient@EXAMPLE.com"))).EnsureSuccessStatusCode();
        Assert.That((await owner.PostAsJsonAsync(path + "/email", new SetShareInviteEmail("someone-else@example.com"))).StatusCode,
            Is.EqualTo(HttpStatusCode.Conflict));
        (await recipient.PostAsJsonAsync(path + "/request", new RequestShareAccess(Key, false))).EnsureSuccessStatusCode();
        Assert.That((await owner.PostAsJsonAsync(path + "/email", request)).StatusCode, Is.EqualTo(HttpStatusCode.NotFound));
    }

    [Test]
    public async Task InviteEmailRejectsInvalidAddressesAndExistingShares()
    {
        var service = Create(new());
        var invite = Guid.NewGuid();
        var reserved = "recipient@example.com";
        await service.Invite(_owner, new(Guid.NewGuid(), "view", reserved, Key, null));
        await service.Invite(_owner, new(invite, "view", null, Key, null));
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.SetInviteEmail(_owner, invite, new("not an email"))))!.Slug,
            Is.EqualTo("invalid_share_request"));
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.SetInviteEmail(_owner, invite, new(reserved))))!.Slug,
            Is.EqualTo("share_already_exists"));
    }

    [Test]
    public async Task InviteEmailVerifiesTheLinkSecretBeforeAttemptingSmtp()
    {
        var store = new InMemorySharingStore();
        using var smtp = new TcpListener(IPAddress.Loopback, 0);
        smtp.Start();
        var config = new ConfigurationBuilder().AddInMemoryCollection(new Dictionary<string, string?>
        {
            ["Sharing:Smtp:Host"] = "127.0.0.1",
            ["Sharing:Smtp:Port"] = ((IPEndPoint)smtp.LocalEndpoint).Port.ToString(),
        }).Build();
        var service = new SharingService(store, TimeProvider.System, config);
        var invite = Guid.Parse("59f3f9c4-e5ab-4206-8470-b85f078c22bd");
        // ShareCrypto's HKDF and HMAC with a synthetic secret containing bytes 0 through 31.
        const string proof = "c6c802b431b1e8c2a9fe2271284b1ad7f38ebfa96630419b62e6afbd73c0767d";
        var email = "recipient@example.com";
        await service.Invite(_owner, new(invite, "view", null, Key, null, KeyProof: proof));
        var wrongSecret = Base64Url.EncodeToString(new byte[32]);
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.SetInviteEmail(_owner, invite, new(email, wrongSecret))))!.Status,
            Is.EqualTo(403));
        Assert.That((await store.GetState(_owner)).Grants[invite].ExpectedEmail, Is.Null);
        Assert.That(smtp.Pending(), Is.False);

        var secret = Base64Url.EncodeToString(Enumerable.Range(0, 32).Select(value => (byte)value).ToArray());
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        var delivery = service.SetInviteEmail(_owner, invite, new(email, secret));
        (await smtp.AcceptTcpClientAsync(timeout.Token)).Dispose();
        Assert.That(await delivery.WaitAsync(timeout.Token), Is.True);
        Assert.That((await store.GetState(_owner)).Grants[invite].ExpectedEmail, Is.EqualTo(email));
    }

    [Test]
    public async Task InviteOwnerHintIsOptInAndDoesNotGrantAccess()
    {
        var service = Create(new());
        var id = Guid.NewGuid();
        await service.Invite(_owner, new(id, "view", null, Key, null));
        var legacy = await Assert.ThrowsAsync<SharingException>(() => service.Preview(id, _owner, null));
        var hint = await Assert.ThrowsAsync<SharingException>(() => service.Preview(id, _owner, null, identifyOwner: true));
        Assert.That(legacy!.Slug, Is.EqualTo("share_not_found"));
        Assert.That(hint!.Slug, Is.EqualTo("share_own_invite"));
        Assert.That(hint.Status, Is.EqualTo(404));
        Assert.That(await service.Preview(id, Guid.NewGuid(), null, identifyOwner: true), Is.Not.Null);
    }

    [Test]
    public async Task VerifiedEmailAndOwnerApprovalAreRequiredBeforeReading()
    {
        var service = Create(new());
        var recipient = Guid.NewGuid();
        var invite = Guid.NewGuid();
        var story = Guid.NewGuid();
        await service.Invite(_owner, new(invite, "view", "VERIFIED@example.com", Key, null));
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Request(invite, recipient, null, null, new(Key, false))))!.Slug,
            Is.EqualTo("verified_email_required"));
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Request(invite, recipient, "wrong@example.com", null, new(Key, false))))!.Slug,
            Is.EqualTo("share_email_mismatch"));
        await service.Request(invite, recipient, "verified@example.com", null, new(Key, false));
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Approve(recipient, invite)))!.Status, Is.EqualTo(404));
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Write(_owner, _owner, Story(story, new() { [invite] = Key }))))!.Status,
            Is.EqualTo(403));
        await service.Approve(_owner, invite);
        await service.Write(_owner, _owner, Story(story, new() { [invite] = Key }));
        Assert.That(await service.Records(recipient), Has.Count.EqualTo(1));
        Assert.That(await service.Records(Guid.NewGuid()), Is.Empty);
    }

    [TestCase(true)]
    [TestCase(false)]
    public async Task SharingBackRequiresConsentAndApprovalAndKeepsSeparateOwnership(bool shareBack)
    {
        var store = new InMemorySharingStore();
        var service = Create(store);
        var b = Guid.NewGuid();
        var invite = Guid.NewGuid();
        var forward = await service.Invite(_owner, new(invite, "view", null, Key, null, ReturnAccountKey: "key-for-A"), "A");
        var reverse = forward.ReturnId!.Value;
        await service.Request(invite, b, "b@example.com", "B", new(Key, false, ReturnAccountKey: "key-for-B", ShareBack: shareBack));
        var bStory = Story(Guid.NewGuid(), new() { [reverse] = Key });
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Write(b, b, bStory)))!.Status, Is.EqualTo(403));
        await service.Approve(_owner, invite);
        await service.Approve(_owner, invite);
        var aStory = Story(Guid.NewGuid(), new() { [invite] = Key });
        await service.Write(_owner, _owner, aStory);
        Assert.That(await service.Record(b, _owner, aStory.Id), Is.Not.Null);
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Permission(_owner, invite, "contribute")))!.Status, Is.EqualTo(403));
        if (!shareBack)
        {
            Assert.That((await store.GetState(b)).Grants, Is.Empty);
            Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Write(b, b, bStory)))!.Status, Is.EqualTo(403));
            Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.ShareBack(Guid.NewGuid(), _owner, invite)))!.Status, Is.EqualTo(403));
            await service.ShareBack(b, _owner, invite);
        }
        var state = await store.GetState(b);
        Assert.That(state.Grants[reverse].Recipient, Is.EqualTo(_owner));
        Assert.That(state.AccountKeys[reverse], Is.EqualTo("key-for-B"));
        Assert.That((await store.GetState(_owner)).AccountKeys[reverse], Is.EqualTo("key-for-A"));
        var files = new SharingFiles(store, new PackedSyncServiceTests.MemoryStorage(), TimeProvider.System);
        var file = Guid.NewGuid();
        var upload = Guid.NewGuid();
        var recording = new byte[80];
        await files.Reserve(b, new(bStory.Id, file, upload, recording.Length - 28));
        await files.Put(b, bStory.Id, upload, file, 0, recording.Length, new MemoryStream(recording));
        bStory = bStory with { Files = new() { [file] = new(upload, 1, recording.Length - 28, true) } };
        await service.Write(b, b, bStory, "B");
        using var audio = await files.Get(_owner, b, bStory.Id, upload, file, 0);
        Assert.That(audio.Length, Is.EqualTo(recording.Length));
        var visible = JsonSerializer.SerializeToElement(await service.Record(_owner, b, bStory.Id));
        Assert.That(visible.GetProperty("Header").GetProperty("Author").GetGuid(), Is.EqualTo(b));
        Assert.That(visible.GetProperty("Header").GetProperty("Permission").GetString(), Is.EqualTo("view"));
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Write(_owner, b,
            bStory with { BaseRevision = 1, AuthorEnvelope = null, Wraps = null })))!.Status, Is.EqualTo(403));
        await service.Revoke(b, b, reverse);
        await service.Approve(_owner, invite);
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Record(_owner, b, bStory.Id)))!.Status, Is.EqualTo(404));
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => files.Get(_owner, b, bStory.Id, upload, file, 0)))!.Status, Is.EqualTo(404));
        Assert.That(await service.Record(b, _owner, aStory.Id), Is.Not.Null);
    }

    [Test]
    public async Task ACommentReachesAllReadersAndAPerspectiveReachesOnlyItsPair()
    {
        var service = Create(new());
        var contributor = Guid.NewGuid();
        var reader = Guid.NewGuid();
        var first = await Invite(service, contributor, "contribute");
        var second = await Invite(service, reader, "view");
        var original = Guid.NewGuid();
        var comment = Guid.NewGuid();
        var perspective = Guid.NewGuid();
        await service.Write(_owner, _owner, Story(original, new() { [first] = Key, [second] = Key }));
        await service.Write(contributor, _owner, new(comment, "comment", original, null, 0, 1, Ciphertext, null, null));
        await service.Write(contributor, _owner,
            new(perspective, "perspective", original, first, 0, 1, Ciphertext, Key, new() { [first] = Key }));
        Assert.That(await service.Records(_owner), Has.Count.EqualTo(3));
        Assert.That(await service.Records(reader), Has.Count.EqualTo(2));
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Record(reader, _owner, perspective)))!.Status, Is.EqualTo(404));
        await service.Revoke(_owner, _owner, first);
        Assert.That(await service.Records(contributor), Has.Count.EqualTo(1));
        Assert.That(await service.Records(reader), Has.Count.EqualTo(2));
        Assert.That(await service.Records(_owner), Has.Count.EqualTo(3));
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Write(_owner, _owner,
            Story(original, new() { [second] = Key }) with { BaseRevision = 1 })))!.Slug, Is.EqualTo("share_rotation_required"));
        Assert.That(await service.Write(_owner, _owner,
            Story(original, new() { [second] = Key }) with { BaseRevision = 1, KeyVersion = 2 }), Is.EqualTo(2));
        Assert.That(await service.Record(reader, _owner, comment), Is.Not.Null);
    }

    [Test]
    public async Task OnlyTheAuthorCanEditAndMustUseTheCurrentRevision()
    {
        var service = Create(new());
        var editor = Guid.NewGuid();
        var viewer = Guid.NewGuid();
        var edit = await Invite(service, editor, "contribute");
        var view = await Invite(service, viewer, "view");
        var id = Guid.NewGuid();
        var initial = Story(id, new() { [edit] = Key, [view] = Key });
        await service.Write(_owner, _owner, initial);
        var change = initial with { BaseRevision = 1, Wraps = null, AuthorEnvelope = null };
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Write(viewer, _owner, change)))!.Status, Is.EqualTo(403));
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Write(editor, _owner, change)))!.Status, Is.EqualTo(403));
        await service.Write(_owner, _owner, change);
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Write(_owner, _owner, change)))!.Slug,
            Is.EqualTo("share_revision_conflict"));
    }

    [Test]
    public async Task PendingInvitationsUseSlotsAndOnlyOneConcurrentRequestGetsTheLastSlot()
    {
        var service = Create(new());
        for (var index = 0; index < 48; index++)
        {
            var grant = await service.Invite(_owner, new(Guid.NewGuid(), "view", null, Key, null));
            Assert.That(grant.PremiumNotice, Is.EqualTo(index >= 2));
        }
        var results = await Task.WhenAll(Enumerable.Range(0, 2).Select(_ => Task.Run(async () =>
        {
            try
            {
                await service.Invite(_owner, new(Guid.NewGuid(), "view", null, Key, null));
                return true;
            }
            catch (SharingException error) when (error.Slug == "share_capacity") { return false; }
        })));
        Assert.That(results.Count(value => value), Is.EqualTo(1));
    }

    [Test]
    public async Task AttachmentChunksRequireAReservationAndAnActiveStoryGrant()
    {
        var store = new InMemorySharingStore();
        var service = Create(store);
        var storage = new PackedSyncServiceTests.MemoryStorage();
        var files = new SharingFiles(store, storage, TimeProvider.System);
        var recipient = Guid.NewGuid();
        var grant = await Invite(service, recipient, "view");
        var story = Guid.NewGuid();
        var file = Guid.NewGuid();
        var upload = Guid.NewGuid();
        var ciphertext = new byte[60];
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => files.Put(_owner, story, upload, file, 0,
            ciphertext.Length, new MemoryStream(ciphertext))))!.Status, Is.EqualTo(403));
        await files.Reserve(_owner, new(story, file, upload, ciphertext.Length - 28));
        await files.Put(_owner, story, upload, file, 0, ciphertext.Length, new MemoryStream(ciphertext));
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => files.Get(recipient, _owner, story, upload, file, 0)))!.Status,
            Is.EqualTo(404));
        await service.Write(_owner, _owner, Story(story, new() { [grant] = Key }) with
        { Files = new() { [file] = new(upload, 1, ciphertext.Length - 28) } });
        using var downloaded = await files.Get(recipient, _owner, story, upload, file, 0);
        Assert.That(downloaded.Length, Is.EqualTo(ciphertext.Length));
        await service.Revoke(_owner, _owner, grant);
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => files.Get(recipient, _owner, story, upload, file, 0)))!.Status,
            Is.EqualTo(404));
    }

    [Test]
    public async Task DefaultCollectionMediaIsHiddenFromAnExistingSelectiveReader()
    {
        var store = new InMemorySharingStore();
        var service = Create(store);
        var selectiveReader = Guid.NewGuid();
        var selective = await Invite(service, selectiveReader, "view");
        var collectionReader = Guid.NewGuid();
        var collection = Guid.NewGuid();
        await service.Invite(_owner, new(collection, "view", null, Key, null, ReturnAccountKey: Key));
        await service.Request(collection, collectionReader, "reader@example.com", "Reader", new(Key, false));
        await service.Approve(_owner, collection);
        var files = new SharingFiles(store, new PackedSyncServiceTests.MemoryStorage(), TimeProvider.System);
        var story = Story(Guid.NewGuid(), new() { [selective] = Key, [collection] = Key });
        var file = Guid.NewGuid();
        var upload = Guid.NewGuid();
        await files.Reserve(_owner, new(story.Id, file, upload, 12));
        await files.Put(_owner, story.Id, upload, file, 0, 40, new MemoryStream(new byte[40]));
        await service.Write(_owner, _owner, story with { Files = new() { [file] = new(upload, 1, 12, true, "encrypted-file-description") } });
        var header = JsonSerializer.SerializeToElement(await service.Record(selectiveReader, _owner, story.Id)).GetProperty("Header");
        Assert.That(header.GetProperty("Files").EnumerateObject().Count(), Is.Zero);
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => files.Get(selectiveReader, _owner, story.Id, upload, file, 0)))!.Status, Is.EqualTo(404));
        using var audio = await files.Get(collectionReader, _owner, story.Id, upload, file, 0);
        Assert.That(audio.Length, Is.EqualTo(40));
    }

    [Test]
    public async Task RekeyPreservesTheGrantAndRejectsFutureWritesUnderTheOldKey()
    {
        var service = Create(new());
        var recipient = Guid.NewGuid();
        var grant = await Invite(service, recipient, "view");
        var story = Guid.NewGuid();
        await service.Write(_owner, _owner, Story(story, new() { [grant] = Key }));
        var rotation = Guid.NewGuid();
        var proof = new string('a', 64);
        await service.StartRotation(_owner, grant, new(rotation, Key, proof));
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Request(rotation, recipient,
            $"{recipient:N}@example.com", null, new(Key, false, new string('b', 64)))))!.Status, Is.EqualTo(403));
        await service.Request(rotation, recipient, $"{recipient:N}@example.com", null, new(Key, false, proof));
        await service.CompleteRotation(_owner, grant, new(rotation, new() { [story] = Key }));
        Assert.That(await service.Records(recipient), Has.Count.EqualTo(1));
        Assert.That((await Assert.ThrowsAsync<SharingException>(() => service.Write(_owner, _owner,
            Story(story, new()) with { BaseRevision = 1, Wraps = null, AuthorEnvelope = null })))!.Slug,
            Is.EqualTo("share_rotation_required"));
        await service.Write(_owner, _owner, Story(story, new() { [grant] = Key }) with { BaseRevision = 1, KeyVersion = 2 });
        Assert.That(await service.Records(recipient), Has.Count.EqualTo(1));
    }

    [Test]
    public async Task ApprovalAndEncryptedPublicationWorkThroughAuthenticatedRoutes()
    {
        await using var factory = new TestWebApplicationFactory();
        using var owner = await factory.StartAsync();
        using var recipient = new HttpClient { BaseAddress = owner.BaseAddress };
        await Login(owner, "story-owner", "owner@example.com");
        await Login(recipient, "story-reader", "reader@example.com");
        await TestAuthHelper.RegisterRandomSyncKeyAsync(owner);
        await TestAuthHelper.RegisterRandomSyncKeyAsync(recipient);
        var ownerProfile = await owner.GetFromJsonAsync<JsonElement>("/api/auth/me");
        var ownerId = ownerProfile.GetProperty("id").GetGuid();
        var grantId = Guid.NewGuid();
        var recordId = Guid.NewGuid();
        var prefix = $"/api/sharing/owners/{ownerId}/records";
        var invite = new CreateShareInvite(grantId, "contribute", "reader@example.com", Key, null);
        (await owner.PostAsJsonAsync("/api/sharing/invites", invite)).EnsureSuccessStatusCode();
        var preview = await recipient.GetFromJsonAsync<JsonElement>($"/api/sharing/invites/{grantId}");
        Assert.That(preview.GetProperty("email").GetString(), Is.EqualTo("reader@example.com"));
        (await recipient.PostAsJsonAsync($"/api/sharing/invites/{grantId}/request", new RequestShareAccess(Key, false))).EnsureSuccessStatusCode();
        Assert.That((await recipient.GetAsync($"{prefix}/{recordId}")).StatusCode, Is.EqualTo(HttpStatusCode.NotFound));
        (await owner.PostAsJsonAsync($"/api/sharing/invites/{grantId}/approve", new { })).EnsureSuccessStatusCode();
        (await owner.PostAsJsonAsync(prefix, Story(recordId, new() { [grantId] = Key }))).EnsureSuccessStatusCode();
        var published = await recipient.GetFromJsonAsync<JsonElement>($"{prefix}/{recordId}");
        Assert.That(published.GetProperty("ciphertext").GetString(), Is.EqualTo(Ciphertext));
        Assert.That(published.GetProperty("header").GetProperty("authorEnvelope").ValueKind, Is.EqualTo(JsonValueKind.Null));
        (await owner.PostAsJsonAsync($"/api/sharing/owners/{ownerId}/invites/{grantId}/revoke", new { })).EnsureSuccessStatusCode();
        Assert.That((await recipient.GetAsync($"{prefix}/{recordId}")).StatusCode, Is.EqualTo(HttpStatusCode.NotFound));
    }

    private static async Task Login(HttpClient client, string userId, string email)
    {
        using var response = await client.PostAsJsonAsync("/api/auth/dev", new { userId, email });
        response.EnsureSuccessStatusCode();
        var token = await response.Content.ReadFromJsonAsync<JsonElement>();
        client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token.GetProperty("authToken").GetString());
    }
}
