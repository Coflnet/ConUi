using System.Collections.Concurrent;
using System.Text.Json;
using RelationshipManager.Api.Data;
using RelationshipManager.Api.Models;
using RelationshipManager.Api.Services;

namespace RelationshipManager.Api.Tests.Fakes;

public sealed class InMemorySharingStore : ISharingStore
{
    private readonly ConcurrentDictionary<Guid, (long Generation, string Data)> _states = new();
    private readonly ConcurrentDictionary<Guid, Guid> _invites = new();
    private readonly ConcurrentDictionary<(Guid Recipient, Guid Owner), byte> _recipients = new();
    private readonly ConcurrentDictionary<(Guid Owner, Guid Payload), string> _payloads = new();

    public Task<SharingState> GetState(Guid owner) => Task.FromResult(_states.TryGetValue(owner, out var value)
        ? JsonSerializer.Deserialize<SharingState>(value.Data)! : new SharingState());

    public Task<bool> TrySave(Guid owner, SharingState state)
    {
        var next = (state.Generation, JsonSerializer.Serialize(state));
        if (state.Generation == 1) return Task.FromResult(_states.TryAdd(owner, next));
        return Task.FromResult(_states.TryGetValue(owner, out var previous) && previous.Generation == state.Generation - 1 &&
            _states.TryUpdate(owner, next, previous));
    }

    public Task IndexInvite(Guid invite, Guid owner)
    {
        if (_invites.GetOrAdd(invite, owner) != owner) throw new SharingException(409, "share_conflict");
        return Task.CompletedTask;
    }

    public Task<Guid?> FindInvite(Guid invite) => Task.FromResult(_invites.TryGetValue(invite, out var owner) ? (Guid?)owner : null);
    public Task IndexRecipient(Guid recipient, Guid owner)
    {
        _recipients.TryAdd((recipient, owner), 0);
        return Task.CompletedTask;
    }

    public Task<IReadOnlyList<Guid>> FindOwners(Guid recipient) => Task.FromResult<IReadOnlyList<Guid>>(
        _recipients.Keys.Where(item => item.Recipient == recipient).Select(item => item.Owner).ToList());

    public Task PutPayload(Guid owner, Guid payload, string ciphertext)
    {
        _payloads[(owner, payload)] = ciphertext;
        return Task.CompletedTask;
    }

    public Task<string?> GetPayload(Guid owner, Guid payload) => Task.FromResult(_payloads.GetValueOrDefault((owner, payload)));
}
