using System.Collections.Concurrent;
using RelationshipManager.Api.Data;

namespace RelationshipManager.Api.Tests.Fakes;

public sealed class InMemoryPairingStore : IPairingStore
{
    private readonly ConcurrentDictionary<Guid, PairingState> _states = new();

    public Task<PairingState?> GetAsync(Guid id) => Task.FromResult(_states.GetValueOrDefault(id));

    public Task<bool> TryCreateAsync(Guid id, PairingState state) => Task.FromResult(_states.TryAdd(id, state));

    public Task<bool> TryChangeAsync(Guid id, PairingState previous, PairingState? next) => Task.FromResult(next is null
        ? _states.TryRemove(new KeyValuePair<Guid, PairingState>(id, previous))
        : _states.TryUpdate(id, next, previous));
}
