using System.Text.Json;
using Cassandra;

namespace RelationshipManager.Api.Data;

public sealed record PairingState(Guid Owner, DateTimeOffset ExpiresAt, string SenderTokenHash,
    string? PublicKey = null, string? ReceiverTokenHash = null, string? Envelope = null);

public interface IPairingStore
{
    Task<PairingState?> GetAsync(Guid id);
    Task<bool> TryCreateAsync(Guid id, PairingState state);
    Task<bool> TryChangeAsync(Guid id, PairingState previous, PairingState? next);
}

public sealed class CassandraPairingStore(ICassandraConnection connection, TimeProvider clock) : IPairingStore
{
    private readonly Lazy<Task> _schema = new(() => connection.Session.ExecuteAsync(new SimpleStatement(
        "CREATE TABLE IF NOT EXISTS pairings_v1 (id uuid PRIMARY KEY, state text)")));

    public async Task<PairingState?> GetAsync(Guid id)
    {
        await _schema.Value;
        var rows = await connection.Session.ExecuteAsync(new SimpleStatement(
            "SELECT state FROM pairings_v1 WHERE id = ?", id).SetConsistencyLevel(ConsistencyLevel.Serial));
        var row = rows.FirstOrDefault();
        return row is null || row.IsNull("state") ? null : JsonSerializer.Deserialize<PairingState>(row.GetValue<string>("state"));
    }

    public async Task<bool> TryCreateAsync(Guid id, PairingState state)
    {
        await _schema.Value;
        var ttl = SecondsRemaining(state);
        return ttl > 0 && await Apply("INSERT INTO pairings_v1 (id, state) VALUES (?, ?) IF NOT EXISTS USING TTL ?",
            id, JsonSerializer.Serialize(state), ttl);
    }

    public async Task<bool> TryChangeAsync(Guid id, PairingState previous, PairingState? next)
    {
        await _schema.Value;
        var ttl = SecondsRemaining(previous);
        if (ttl <= 0) return false;

        var expected = JsonSerializer.Serialize(previous);
        return next is null
            ? await Apply("DELETE FROM pairings_v1 WHERE id = ? IF state = ?", id, expected)
            : await Apply("UPDATE pairings_v1 USING TTL ? SET state = ? WHERE id = ? IF state = ?",
                ttl, JsonSerializer.Serialize(next), id, expected);
    }

    // Every write uses the remaining lifetime, so a change cannot renew a pairing.
    private int SecondsRemaining(PairingState state) => (int)Math.Ceiling((state.ExpiresAt - clock.GetUtcNow()).TotalSeconds);

    private async Task<bool> Apply(string query, params object[] values)
    {
        var rows = await connection.Session.ExecuteAsync(new SimpleStatement(query, values)
            .SetConsistencyLevel(ConsistencyLevel.Quorum).SetSerialConsistencyLevel(ConsistencyLevel.Serial));
        return rows.First().GetValue<bool>("[applied]");
    }
}
