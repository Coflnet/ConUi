using System.Net;
using System.Net.Security;
using System.Security.Authentication;
using System.Security.Cryptography;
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
    public void PemSection_TakesPrecedenceOverPfxKeysAndLoadsClientKey()
    {
        using var ca = Ca("ca");
        using var client = Leaf(ca, "con-client");
        var values = PemValues(ca, client);
        // The OpenBao config file still carries the PFX keys; PEM must win without touching them.
        values["X509Certificate_PATHS"] = Path.Combine(_dir, "missing.pfx");
        values["TLS_SERVER_NAME"] = "legacy-name";

        var ssl = CassandraTlsConfiguration.CreateSslOptions(Config(values), NullLogger.Instance, _ => { });

        Assert.That(ssl, Is.Not.Null);
        Assert.That(ssl!.CertificateCollection, Has.Count.EqualTo(1));
        var certificate = (X509Certificate2)ssl.CertificateCollection[0];
        Assert.That(certificate.Thumbprint, Is.EqualTo(client.Thumbprint));
        Assert.That(certificate.HasPrivateKey, Is.True);
        Assert.That(ssl.HostNameResolver(IPAddress.Loopback), Is.EqualTo("sky-client"));
        Assert.That(ssl.SslProtocol, Is.EqualTo(SslProtocols.Tls12 | SslProtocols.Tls13));
    }

    [Test]
    public void IncompletePemSection_FailsInsteadOfFallingBackToPfx()
    {
        using var ca = Ca("ca");
        using var client = Leaf(ca, "con-client");
        var values = PemValues(ca, client);
        values.Remove("TLS:KEY_PATH");
        values["X509Certificate_PATHS"] = WritePfx(client, "client.pfx");
        values["X509Certificate_PASSWORD"] = PfxPassword;

        var error = Assert.Throws<InvalidOperationException>(() => CassandraTlsConfiguration.CreateSslOptions(Config(values), NullLogger.Instance, _ => { }));

        Assert.That(error!.Message, Does.Contain("CASSANDRA:TLS:KEY_PATH"));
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

    [Test]
    public void ChartEnvironmentVariables_SelectPemTls()
    {
        // The Helm chart sets CASSANDRA__TLS__* environment variables; the double underscore maps to CASSANDRA:TLS:*.
        using var ca = Ca("ca");
        using var client = Leaf(ca, "con-client");
        var prefix = $"CON_TLS_TEST_{RandomNumberGenerator.GetHexString(8)}_";
        var env = PemValues(ca, client).ToDictionary(e => prefix + "CASSANDRA__" + e.Key.Replace(":", "__"), e => e.Value);
        try
        {
            foreach (var (key, value) in env)
                Environment.SetEnvironmentVariable(key, value);
            var config = new ConfigurationBuilder().AddEnvironmentVariables(prefix).Build();

            var ssl = CassandraTlsConfiguration.CreateSslOptions(config.GetSection("CASSANDRA"), NullLogger.Instance, _ => { });

            Assert.That(ssl!.SslProtocol, Is.EqualTo(SslProtocols.Tls12 | SslProtocols.Tls13));
        }
        finally
        {
            foreach (var key in env.Keys)
                Environment.SetEnvironmentVariable(key, null);
        }
    }

    private Dictionary<string, string?> PemValues(X509Certificate2 ca, X509Certificate2 client)
    {
        var keyPath = Path.Combine(_dir, "tls.key");
        File.WriteAllText(keyPath, KeyPem(client));
        return new()
        {
            ["TLS:SERVER_NAME"] = "sky-client",
            ["TLS:CA_CERT_PATH"] = WriteText("scylla-ca.crt", ca.ExportCertificatePem()),
            ["TLS:CERT_PATH"] = WriteText("tls.crt", client.ExportCertificatePem()),
            ["TLS:KEY_PATH"] = keyPath
        };
    }

    private string WritePfx(X509Certificate2 certificate, string file)
    {
        var path = Path.Combine(_dir, file);
        File.WriteAllBytes(path, certificate.Export(X509ContentType.Pfx, PfxPassword));
        return path;
    }

    private string WriteText(string file, string content)
    {
        var path = Path.Combine(_dir, file);
        File.WriteAllText(path, content);
        return path;
    }

    private static IConfiguration Config(Dictionary<string, string?> values) =>
        new ConfigurationBuilder().AddInMemoryCollection(values).Build();
}
