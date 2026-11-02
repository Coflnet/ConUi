using System.Net;
using System.Net.Security;
using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging.Abstractions;
using RelationshipManager.Api.Data;
using static RelationshipManager.Api.Tests.PemTestCertificates;

namespace RelationshipManager.Api.Tests;

public class CassandraTlsConfigurationTests
{
    private const string PfxPassword = "test-only";
    private string _dir = null!;

    [SetUp]
    public void CreateDirectory() => _dir = Directory.CreateTempSubdirectory("con-tls-config-").FullName;

    [TearDown]
    public void DeleteDirectory() => Directory.Delete(_dir, true);

    [Test]
    public void NoTlsKeys_ReturnsNoSslOptions()
    {
        var cassandra = Config(new() { ["HOSTS"] = "scylla", ["KEYSPACE"] = "con_stories" });

        Assert.That(CassandraTlsConfiguration.CreateSslOptions(cassandra, NullLogger.Instance), Is.Null);
    }

    [Test]
    public void PfxKeys_WithoutTlsSection_KeepPreviousBehaviour()
    {
        using var ca = Ca("ca");
        using var client = Leaf(ca, "con-client");
        var cassandra = Config(new()
        {
            ["X509Certificate_PATHS"] = WritePfx(client, "client.pfx"),
            ["X509Certificate_PASSWORD"] = PfxPassword,
            ["TLS_SERVER_NAME"] = "sky-client"
        });

        var ssl = CassandraTlsConfiguration.CreateSslOptions(cassandra, NullLogger.Instance);

        Assert.That(ssl, Is.Not.Null);
        Assert.That(ssl!.SslProtocol, Is.EqualTo(SslProtocols.Tls12));
        Assert.That(((X509Certificate2)ssl.CertificateCollection[0]).Thumbprint, Is.EqualTo(client.Thumbprint));
        Assert.That(ssl.HostNameResolver(IPAddress.Loopback), Is.EqualTo("sky-client"));
        // Unchanged legacy semantics: without X509Certificate_VALIDATION_PATH any presented chain is accepted.
        using var untrusted = Ca("untrusted");
        Assert.That(ssl.RemoteCertValidationCallback(this, untrusted, new X509Chain(), SslPolicyErrors.RemoteCertificateChainErrors), Is.True);
    }

    [Test]
    public void PfxKeys_WithoutPassword_StillFailWithPreviousMessage()
    {
        var cassandra = Config(new() { ["X509Certificate_PATHS"] = Path.Combine(_dir, "client.pfx") });

        var error = Assert.Throws<InvalidOperationException>(() => CassandraTlsConfiguration.CreateSslOptions(cassandra, NullLogger.Instance));

        Assert.That(error!.Message, Is.EqualTo("CASSANDRA:X509Certificate_PASSWORD must be set if CASSANDRA:X509Certificate_PATHS is set."));
    }

    private string WritePfx(X509Certificate2 certificate, string file)
    {
        var path = Path.Combine(_dir, file);
        File.WriteAllBytes(path, certificate.Export(X509ContentType.Pfx, PfxPassword));
        return path;
    }

    private static IConfiguration Config(Dictionary<string, string?> values) =>
        new ConfigurationBuilder().AddInMemoryCollection(values).Build();
}
