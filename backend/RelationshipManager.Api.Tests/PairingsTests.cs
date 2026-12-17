using System.Buffers.Text;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;
using RelationshipManager.Api.Tests.Fakes;

namespace RelationshipManager.Api.Tests;

public class PairingsTests
{
    private static readonly string PublicKey = Base64Url.EncodeToString(Enumerable.Repeat((byte)0xab, 32).ToArray());
    private static readonly string Envelope = Convert.ToBase64String(Enumerable.Repeat((byte)0xfb, 3072).ToArray());

    private sealed class Clock : TimeProvider
    {
        public DateTimeOffset Now = new(2026, 12, 12, 12, 0, 0, TimeSpan.Zero);
        public override DateTimeOffset GetUtcNow() => Now;
    }

    [Test]
    public async Task SameAccountCanTransferAcrossReplicasAndConsumeOnlyOnce()
    {
        var store = new InMemoryPairingStore();
        await using var first = new TestWebApplicationFactory { PairingStore = store };
        await using var second = new TestWebApplicationFactory { PairingStore = store };
        using var sender = await SignedInClient(first);
        using var receiver = await second.StartAsync();
        receiver.DefaultRequestHeaders.Authorization = sender.DefaultRequestHeaders.Authorization;

        var (path, senderToken, _) = await Create(sender);
        var status = await Post(sender, $"{path}/status", new { senderToken });
        Assert.That(status.GetProperty("publicKey").ValueKind, Is.EqualTo(JsonValueKind.Null));
        await CheckStatus(sender, $"{path}/send", new { senderToken, Envelope }, HttpStatusCode.Conflict);

        var claims = await Task.WhenAll(
            sender.PostAsJsonAsync($"{path}/claim", new { PublicKey }),
            receiver.PostAsJsonAsync($"{path}/claim", new { PublicKey }));
        using var firstClaim = claims[0];
        using var secondClaim = claims[1];
        Assert.That(claims.Select(response => response.StatusCode), Is.EquivalentTo(new[] { HttpStatusCode.OK, HttpStatusCode.Conflict }));
        var claimResponse = claims.Single(response => response.IsSuccessStatusCode);
        Assert.That(claimResponse.Headers.CacheControl?.NoStore, Is.True);
        var receiverToken = (await claimResponse.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("receiverToken").GetString()!;
        Assert.That(receiverToken, Is.Not.EqualTo(senderToken));
        var stored = await store.GetAsync(Guid.Parse(path.Split('/')[^1]));
        Assert.That(stored!.SenderTokenHash, Is.Not.EqualTo(senderToken));
        Assert.That(stored.ReceiverTokenHash, Is.Not.EqualTo(receiverToken));

        var claimedStatus = await Post(sender, $"{path}/status", new { senderToken });
        Assert.That(claimedStatus.GetProperty("publicKey").GetString(), Is.EqualTo(PublicKey));
        var pending = await Post(receiver, $"{path}/receive", new { receiverToken });
        Assert.That(pending.GetProperty("envelope").ValueKind, Is.EqualTo(JsonValueKind.Null));
        await CheckStatus(receiver, $"{path}/send", new { senderToken = receiverToken, Envelope }, HttpStatusCode.Forbidden);
        await CheckStatus(sender, $"{path}/receive", new { receiverToken = senderToken }, HttpStatusCode.Forbidden);

        var sends = await Task.WhenAll(
            sender.PostAsJsonAsync($"{path}/send", new { senderToken, Envelope }),
            receiver.PostAsJsonAsync($"{path}/send", new { senderToken, Envelope }));
        using var firstSend = sends[0];
        using var secondSend = sends[1];
        Assert.That(sends.Select(response => response.StatusCode), Is.EquivalentTo(new[] { HttpStatusCode.NoContent, HttpStatusCode.Gone }));

        var receives = await Task.WhenAll(
            sender.PostAsJsonAsync($"{path}/receive", new { receiverToken }),
            receiver.PostAsJsonAsync($"{path}/receive", new { receiverToken }));
        using var firstReceive = receives[0];
        using var secondReceive = receives[1];
        Assert.That(receives.Select(response => response.StatusCode), Is.EquivalentTo(new[] { HttpStatusCode.OK, HttpStatusCode.Gone }));
        var delivery = receives.Single(response => response.IsSuccessStatusCode);
        Assert.That(delivery.Headers.CacheControl?.NoStore, Is.True);
        Assert.That((await delivery.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("envelope").GetString(), Is.EqualTo(Envelope));
        await CheckStatus(sender, $"{path}/status", new { senderToken }, HttpStatusCode.Gone);
    }

    [Test]
    public async Task AuthenticationAndAccountOwnershipAreRequiredOnEveryRoute()
    {
        await using var factory = new TestWebApplicationFactory();
        using var client = await factory.StartAsync();
        await CheckStatus(client, "/api/pairings", new { }, HttpStatusCode.Unauthorized);

        var primary = await TestAuthHelper.GetDevTokenAsync(client, "first-account");
        var other = await TestAuthHelper.GetDevTokenAsync(client, "other-account");
        client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", primary);
        var (path, senderToken, _) = await Create(client);
        var receiverToken = (await Post(client, $"{path}/claim", new { PublicKey })).GetProperty("receiverToken").GetString();
        (string Route, object Body)[] actions =
        [
            ("claim", new { PublicKey }),
            ("status", new { senderToken }),
            ("send", new { senderToken, Envelope }),
            ("receive", new { receiverToken }),
            ("cancel", new { senderToken })
        ];
        foreach (var (route, body) in actions)
        {
            client.DefaultRequestHeaders.Authorization = null;
            await CheckStatus(client, $"{path}/{route}", body, HttpStatusCode.Unauthorized);
            client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", other);
            await CheckStatus(client, $"{path}/{route}", body, HttpStatusCode.Forbidden);
        }

        client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", primary);
        await CheckStatus(client, $"{path}/send", new { senderToken, Envelope }, HttpStatusCode.NoContent);
        await CheckStatus(client, $"{path}/cancel", new { senderToken }, HttpStatusCode.NoContent);
        await CheckStatus(client, $"{path}/receive", new { receiverToken }, HttpStatusCode.Gone);
    }

    [Test]
    public async Task ValidatesInputsAndExpiresFiveMinutesAfterCreation()
    {
        var clock = new Clock();
        await using var factory = new TestWebApplicationFactory { Clock = clock };
        using var client = await SignedInClient(factory);
        var (path, senderToken, expiresAt) = await Create(client);
        Assert.That(expiresAt, Is.EqualTo(clock.Now.UtcDateTime.AddMinutes(5).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")));

        await CheckStatus(client, $"{path}/claim", new { publicKey = PublicKey + "=" }, HttpStatusCode.BadRequest);
        await CheckStatus(client, $"{path}/claim", new { publicKey = new string('A', 42) + "B" }, HttpStatusCode.BadRequest);
        var missing = $"/api/pairings/{Guid.NewGuid()}/claim";
        await CheckStatus(client, missing, new { PublicKey }, HttpStatusCode.Gone);

        clock.Now = clock.Now.AddMinutes(4);
        var receiverToken = (await Post(client, $"{path}/claim", new { PublicKey })).GetProperty("receiverToken").GetString();
        await CheckStatus(client, $"{path}/send", new { senderToken, envelope = Envelope + "AAAA" }, HttpStatusCode.BadRequest);
        await CheckStatus(client, $"{path}/send", new { senderToken, envelope = "not base64" }, HttpStatusCode.BadRequest);
        await CheckStatus(client, $"{path}/send", new { senderToken, Envelope }, HttpStatusCode.NoContent);

        clock.Now = clock.Now.AddMinutes(1);
        await CheckStatus(client, $"{path}/status", new { senderToken }, HttpStatusCode.Gone);
        await CheckStatus(client, $"{path}/claim", new { PublicKey }, HttpStatusCode.Gone);
        await CheckStatus(client, $"{path}/receive", new { receiverToken }, HttpStatusCode.Gone);
    }

    private static async Task<HttpClient> SignedInClient(TestWebApplicationFactory factory)
    {
        var client = await factory.StartAsync();
        client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", await TestAuthHelper.GetDevTokenAsync(client));
        return client;
    }

    private static async Task<(string Path, string SenderToken, string ExpiresAt)> Create(HttpClient client)
    {
        var created = await Post(client, "/api/pairings", new { });
        var id = created.GetProperty("id").GetString()!;
        Assert.That(id, Is.EqualTo(Guid.Parse(id).ToString("D")));
        return ($"/api/pairings/{id}", created.GetProperty("senderToken").GetString()!, created.GetProperty("expiresAt").GetString()!);
    }

    private static async Task<JsonElement> Post(HttpClient client, string path, object payload)
    {
        using var response = await client.PostAsJsonAsync(path, payload);
        Assert.That(response.StatusCode, Is.EqualTo(HttpStatusCode.OK));
        Assert.That(response.Headers.CacheControl?.NoStore, Is.True);
        return await response.Content.ReadFromJsonAsync<JsonElement>();
    }

    private static async Task CheckStatus(HttpClient client, string path, object payload, HttpStatusCode expected)
    {
        using var response = await client.PostAsJsonAsync(path, payload);
        Assert.That(response.StatusCode, Is.EqualTo(expected));
    }
}
