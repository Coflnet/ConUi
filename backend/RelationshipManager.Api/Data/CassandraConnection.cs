using System.Text.RegularExpressions;
using Cassandra;
using RelationshipManager.Api.Services;
using CassandraSession = Cassandra.ISession;

namespace RelationshipManager.Api.Data;

/// <summary>
/// Builds the Cassandra session from the "CASSANDRA" configuration section, mirroring the
/// connection handling Coflnet's other services use (see CoflnetCore/Cassandra/CassandraServiceExtensions.cs):
/// connect without a default keyspace, create the keyspace with the configured replication if it
/// does not exist yet, then switch to it. Client-certificate TLS, which production requires for Scylla,
/// is selected by <see cref="CassandraTlsConfiguration"/>: PEM files when CASSANDRA:TLS is set, otherwise
/// PFX files when CASSANDRA:X509Certificate_PATHS is set.
/// </summary>
public class CassandraConnection : ICassandraConnection
{
    private readonly Lazy<CassandraSession> _session;
    private readonly ILogger<CassandraConnection> _logger;

    public CassandraConnection(IConfiguration config, ILogger<CassandraConnection> logger)
    {
        _logger = logger;
        // ExecutionAndPublication caches a failure: the connect (and its log line) runs once and the pod stays unready
        // until restarted, instead of every request re-running a blocking connect against a broken configuration.
        _session = new Lazy<CassandraSession>(() => ConnectOrLogFailure(config, logger), LazyThreadSafetyMode.ExecutionAndPublication);
    }

    public CassandraSession Session => _session.Value;

    public async Task PingAsync(CancellationToken cancellationToken = default)
    {
        // system.local always exists and requires no keyspace, so this proves connectivity
        // without depending on our own schema being present yet.
        await Session.ExecuteAsync(new SimpleStatement("SELECT now() FROM system.local"));
    }

    private static CassandraSession ConnectOrLogFailure(IConfiguration config, ILogger logger)
    {
        try
        {
            return Connect(config, logger);
        }
        catch (Exception ex)
        {
            logger.LogError("Cassandra connection failed ({Failure}); the failure is cached, so /health/ready stays 503 until the pod restarts.",
                ExceptionDescription.Describe(ex));
            throw;
        }
    }

    private static CassandraSession Connect(IConfiguration config, ILogger logger)
    {
        var section = config.GetSection("CASSANDRA");
        var hosts = section["HOSTS"] ?? "localhost";
        var keyspace = section["KEYSPACE"] ?? throw new InvalidOperationException("CASSANDRA:KEYSPACE must be set to a keyspace name.");
        if (Regex.IsMatch(keyspace, @"[^a-zA-Z0-9_]"))
        {
            throw new InvalidOperationException("CASSANDRA:KEYSPACE must only contain alphanumeric characters and underscores.");
        }

        logger.LogInformation("Connecting to Cassandra hosts {Hosts}, keyspace {Keyspace}", hosts, keyspace);

        var builder = Cluster.Builder()
            .AddContactPoints(hosts.Split(','))
            .WithLoadBalancingPolicy(new TokenAwarePolicy(new DCAwareRoundRobinPolicy()))
            .WithCredentials(section["USER"], section["PASSWORD"])
            .WithDefaultKeyspace(keyspace);

        var sslOptions = CassandraTlsConfiguration.CreateSslOptions(section, logger);
        if (sslOptions != null)
            builder.WithSSL(sslOptions);

        var cluster = builder.Build();
        // Connect without a default keyspace first so keyspace creation works against an empty database.
        var session = cluster.Connect(null);
        try
        {
            session.CreateKeyspaceIfNotExists(keyspace, new Dictionary<string, string>
            {
                { "class", section["REPLICATION_CLASS"] ?? "NetworkTopologyStrategy" },
                { "replication_factor", section["REPLICATION_FACTOR"] ?? "3" }
            });
            logger.LogInformation("Cassandra keyspace {Keyspace} ready", keyspace);
        }
        catch (UnauthorizedException)
        {
            logger.LogInformation("Not authorized to create keyspace {Keyspace}, assuming it already exists", keyspace);
        }
        finally
        {
            session.ChangeKeyspace(keyspace);
        }

        return session;
    }
}
