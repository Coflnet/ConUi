using System.Text.Json;
using Cassandra;
using RelationshipManager.Api.Models;

namespace RelationshipManager.Api.Data;

public interface ISharingStore
{
    Task<SharingState> GetState(Guid owner);
    Task<bool> TrySave(Guid owner, SharingState state);
    Task IndexInvite(Guid invite, Guid owner);
    Task<Guid?> FindInvite(Guid invite);
    Task IndexRecipient(Guid recipient, Guid owner);
    Task<IReadOnlyList<Guid>> FindOwners(Guid recipient);
    Task PutPayload(Guid owner, Guid payload, string ciphertext);
    Task<string?> GetPayload(Guid owner, Guid payload);
}

public sealed class CassandraSharingStore(ICassandraConnection connection) : ISharingStore
{
    private readonly Lazy<Cassandra.ISession> _session = new(() =>
    {
        var session = connection.Session;
        session.Execute("CREATE TABLE IF NOT EXISTS share_state_v1 (owner uuid PRIMARY KEY, generation bigint, data text)");
        session.Execute("CREATE TABLE IF NOT EXISTS share_invites_v1 (invite uuid PRIMARY KEY, owner uuid)");
        session.Execute("CREATE TABLE IF NOT EXISTS share_recipients_v1 (recipient uuid, owner uuid, PRIMARY KEY (recipient, owner))");
        session.Execute("CREATE TABLE IF NOT EXISTS share_payloads_v1 (owner uuid, payload uuid, data text, PRIMARY KEY ((owner, payload)))");
        return session;
    });

    private Task<RowSet> Run(string query, params object[] values) => _session.Value.ExecuteAsync(
        new SimpleStatement(query, values).SetConsistencyLevel(ConsistencyLevel.LocalQuorum));

    private async Task<bool> Apply(string query, params object[] values)
    {
        var rows = await _session.Value.ExecuteAsync(new SimpleStatement(query, values)
            .SetConsistencyLevel(ConsistencyLevel.LocalQuorum).SetSerialConsistencyLevel(ConsistencyLevel.LocalSerial));
        return rows.First().GetValue<bool>("[applied]");
    }

    public async Task<SharingState> GetState(Guid owner)
    {
        var rows = await Run("SELECT data FROM share_state_v1 WHERE owner = ?", owner);
        var row = rows.FirstOrDefault();
        return row == null ? new() : JsonSerializer.Deserialize<SharingState>(row.GetValue<string>("data"))!;
    }

    public Task<bool> TrySave(Guid owner, SharingState state) => state.Generation == 1
        ? Apply("INSERT INTO share_state_v1 (owner, generation, data) VALUES (?, ?, ?) IF NOT EXISTS",
            owner, state.Generation, JsonSerializer.Serialize(state))
        : Apply("UPDATE share_state_v1 SET generation = ?, data = ? WHERE owner = ? IF generation = ?",
            state.Generation, JsonSerializer.Serialize(state), owner, state.Generation - 1);

    public async Task IndexInvite(Guid invite, Guid owner)
    {
        if (!await Apply("INSERT INTO share_invites_v1 (invite, owner) VALUES (?, ?) IF NOT EXISTS", invite, owner) &&
            await FindInvite(invite) != owner)
            throw new Services.SharingException(409, "share_conflict");
    }

    public async Task<Guid?> FindInvite(Guid invite) =>
        (await Run("SELECT owner FROM share_invites_v1 WHERE invite = ?", invite)).FirstOrDefault()?.GetValue<Guid>("owner");

    public async Task IndexRecipient(Guid recipient, Guid owner) =>
        await Run("INSERT INTO share_recipients_v1 (recipient, owner) VALUES (?, ?)", recipient, owner);

    public async Task<IReadOnlyList<Guid>> FindOwners(Guid recipient) =>
        (await Run("SELECT owner FROM share_recipients_v1 WHERE recipient = ?", recipient))
        .Select(row => row.GetValue<Guid>("owner")).ToList();

    public async Task PutPayload(Guid owner, Guid payload, string ciphertext) =>
        await Run("INSERT INTO share_payloads_v1 (owner, payload, data) VALUES (?, ?, ?)", owner, payload, ciphertext);

    public async Task<string?> GetPayload(Guid owner, Guid payload) =>
        (await Run("SELECT data FROM share_payloads_v1 WHERE owner = ? AND payload = ?", owner, payload))
        .FirstOrDefault()?.GetValue<string>("data");
}
