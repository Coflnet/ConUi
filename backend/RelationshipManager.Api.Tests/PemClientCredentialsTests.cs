using System.Security.Cryptography.X509Certificates;
using Microsoft.Extensions.Logging;
using RelationshipManager.Api.Data;
using static RelationshipManager.Api.Tests.PemTestCertificates;

namespace RelationshipManager.Api.Tests;

public class PemClientCredentialsTests
{
    private string _dir = null!;

    [SetUp]
    public void CreateDirectory() => _dir = Directory.CreateTempSubdirectory("con-pem-client-").FullName;

    [TearDown]
    public void DeleteDirectory() => Directory.Delete(_dir, true);

    private string P(string name) => Path.Combine(_dir, name);

    [Test]
    public void Load_RegistersOnlyTheIntermediateOfARootIntermediateLeafChain()
    {
        using var root = Ca("root");
        using var inter = Ca("inter", root);
        using var leaf = Leaf(inter, "client");
        WriteClient(leaf, inter, root);
        var registered = new List<string>();

        Create(root, new CapturingLogger(), registered).Load();

        Assert.That(registered, Is.EqualTo(new[] { inter.Thumbprint }));
    }

    [Test]
    public void Load_FailsWhenLeafDoesNotChainToConfiguredCa()
    {
        using var root = Ca("root");
        using var inter = Ca("inter", root);
        using var otherRoot = Ca("other");
        using var leaf = Leaf(inter, "client");
        WriteClient(leaf, inter);

        var credentials = Create(otherRoot, new CapturingLogger());

        Assert.Throws<InvalidOperationException>(credentials.Load);
    }

    [Test]
    public void TryReload_PicksUpRenewedLeafOnlyWhenContentChanged()
    {
        using var root = Ca("root");
        using var first = Leaf(root, "first");
        WriteClient(first);
        var credentials = Create(root, new CapturingLogger());
        credentials.Load();
        Assert.That(credentials.TryReload(), Is.False);

        using var second = Leaf(root, "second");
        WriteClient(second);

        Assert.That(credentials.TryReload(), Is.True);
        Assert.That(((X509Certificate2)credentials.Collection[0]).Thumbprint, Is.EqualTo(second.Thumbprint));
    }

    [Test]
    public void TryReload_KeepsPreviousCertificateAndLogsWhenFileIsTruncated()
    {
        using var root = Ca("root");
        using var first = Leaf(root, "first");
        WriteClient(first);
        var logger = new CapturingLogger();
        var credentials = Create(root, logger);
        credentials.Load();
        File.WriteAllText(P("tls.crt"), "-----BEGIN CERTIFICATE-----\nMIIB");

        Assert.That(credentials.TryReload(), Is.False);

        Assert.That(((X509Certificate2)credentials.Collection[0]).Thumbprint, Is.EqualTo(first.Thumbprint));
        Assert.That(logger.Errors, Has.Count.EqualTo(1));
        Assert.That(logger.Errors[0], Does.Contain("CERT_PATH"));
    }

    [Test]
    public void SelectIntermediates_KeepsOnlyNonSelfSignedCas()
    {
        using var root = Ca("root");
        using var inter = Ca("inter", root);
        using var leaf = Leaf(inter, "leaf");

        var selected = PemClientCredentials.SelectIntermediates(new X509Certificate2Collection { leaf, inter, root });

        Assert.That(selected.Select(c => c.Thumbprint), Is.EqualTo(new[] { inter.Thumbprint }));
    }

    private void WriteClient(X509Certificate2 leaf, params X509Certificate2[] chain)
    {
        File.WriteAllText(P("tls.crt"), string.Join("\n", chain.Prepend(leaf).Select(c => c.ExportCertificatePem())) + "\n");
        File.WriteAllText(P("tls.key"), KeyPem(leaf));
    }

    private PemClientCredentials Create(X509Certificate2 root, ILogger logger, List<string>? registered = null)
    {
        File.WriteAllText(P("scylla-ca.crt"), root.ExportCertificatePem());
        Action<X509Certificate2Collection> register = registered is null
            ? _ => { }
            : c => registered.AddRange(c.Select(x => x.Thumbprint));
        return new PemClientCredentials(P("tls.crt"), P("tls.key"), P("scylla-ca.crt"), logger, register);
    }

    private sealed class CapturingLogger : ILogger
    {
        public List<string> Errors { get; } = new();
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;
        public bool IsEnabled(LogLevel logLevel) => true;

        public void Log<TState>(LogLevel level, EventId id, TState state, Exception? ex, Func<TState, Exception?, string> formatter)
        {
            if (level == LogLevel.Error)
                Errors.Add(formatter(state, ex));
        }
    }
}
