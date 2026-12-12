using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging.Abstractions;
using RelationshipManager.Api.Data;
using static RelationshipManager.Api.Tests.PemTestCertificates;
using SSLOptions = Cassandra.SSLOptions;

namespace RelationshipManager.Api.Tests;

public class CassandraPemTlsTests
{
    private const string ServerName = "sky-client";
    private const string ServerAuth = "1.3.6.1.5.5.7.3.1";
    private const string ClientAuth = "1.3.6.1.5.5.7.3.2";
    private string _dir = null!;

    [SetUp]
    public void CreateDirectory() => _dir = Directory.CreateTempSubdirectory("con-pem-tls-").FullName;

    [TearDown]
    public void DeleteDirectory() => Directory.Delete(_dir, true);

    [Test]
    public void TestChain_ValidityWindowsAreStrictlyNested()
    {
        // Regression (VerApi 7ea4bde): CI failed when the intermediate's notAfter landed one second after the root's.
        using var root = Ca("root");
        using var inter = Ca("inter", root);
        using var leaf = Leaf(inter, "client");

        Assert.That(inter.NotAfter < root.NotAfter && inter.NotBefore > root.NotBefore, Is.True);
        Assert.That(leaf.NotAfter < inter.NotAfter && leaf.NotBefore > inter.NotBefore, Is.True);
    }

    [Test]
    public void Validate_AcceptsServerIssuedByConfiguredCaWithMatchingSan()
    {
        using var ca = Ca("ca");
        using var server = Leaf(ca, "ignored", ServerName);
        Assert.That(Validate(server, WritePem(ca, "ca.pem"), SslPolicyErrors.RemoteCertificateChainErrors), Is.True);
    }

    [Test]
    public void Validate_AcceptsCommonNameOnlyServerCertificate()
    {
        // The deployed Scylla node certificate is CN=sky-client without SANs.
        using var ca = Ca("ca");
        using var server = Leaf(ca, ServerName);
        Assert.That(Validate(server, WritePem(ca, "ca.pem"), SslPolicyErrors.RemoteCertificateChainErrors | SslPolicyErrors.RemoteCertificateNameMismatch), Is.True);
    }

    [Test]
    public void Validate_AcceptsServerBehindIntermediateSentByPeer()
    {
        using var root = Ca("root");
        using var inter = Ca("inter", root);
        using var server = Leaf(inter, ServerName, ServerName);
        using var peerChain = new X509Chain();
        peerChain.ChainPolicy.TrustMode = X509ChainTrustMode.CustomRootTrust;
        peerChain.ChainPolicy.CustomTrustStore.Add(root);
        peerChain.ChainPolicy.ExtraStore.Add(inter);
        peerChain.ChainPolicy.RevocationMode = X509RevocationMode.NoCheck;
        peerChain.Build(server);

        var accepted = CassandraPemTls.ValidateServerCertificate(server, peerChain, SslPolicyErrors.RemoteCertificateChainErrors, WritePem(root, "ca.pem"), ServerName);

        Assert.That(accepted, Is.True);
    }

    [Test]
    public void Validate_RejectsServerFromAnotherCa()
    {
        using var ca = Ca("ca");
        using var otherCa = Ca("other");
        using var server = Leaf(otherCa, "x", ServerName);
        Assert.That(Validate(server, WritePem(ca, "ca.pem")), Is.False);
    }

    [Test]
    public void Validate_RejectsServerWithWrongName()
    {
        using var ca = Ca("ca");
        using var server = Leaf(ca, "other-host", "other-host");
        Assert.That(Validate(server, WritePem(ca, "ca.pem")), Is.False);
    }

    [Test]
    public void Validate_RejectsWhenCommonNameMatchesButSanDoesNot()
    {
        using var ca = Ca("ca");
        using var server = Leaf(ca, ServerName, "other-host");
        Assert.That(Validate(server, WritePem(ca, "ca.pem")), Is.False);
    }

    [Test]
    public void Validate_RejectsExpiredServer()
    {
        using var ca = Ca("ca");
        using var server = Leaf(ca, ServerName, ServerName, expired: true);
        Assert.That(Validate(server, WritePem(ca, "ca.pem"), SslPolicyErrors.RemoteCertificateChainErrors), Is.False);
    }

    [Test]
    public void Validate_RequiresServerAuthWhenExtendedKeyUsageIsPresent()
    {
        using var ca = Ca("ca");
        using var clientOnly = Leaf(ca, ServerName, ServerName, ClientAuth);
        using var serverAuth = Leaf(ca, ServerName, ServerName, ServerAuth);
        var caPath = WritePem(ca, "ca.pem");

        Assert.That(Validate(clientOnly, caPath), Is.False);
        Assert.That(Validate(serverAuth, caPath), Is.True);
    }

    [Test]
    public void Validate_RejectsInsteadOfThrowingWhenSanIsMalformed()
    {
        using var ca = Ca("ca");
        using var server = LeafWithRawSan(ca, ServerName, new byte[] { 0x30, 0x05, 0x82 });
        Assert.That(Validate(server, WritePem(ca, "ca.pem")), Is.False);
    }

    [Test]
    public void Validate_RejectsUnrelatedPolicyErrors()
    {
        using var ca = Ca("ca");
        using var server = Leaf(ca, "x", ServerName);
        Assert.That(Validate(server, WritePem(ca, "ca.pem"), SslPolicyErrors.RemoteCertificateNotAvailable), Is.False);
    }

    [TestCase(true)]
    [TestCase(false)]
    public async Task Handshake_UsesServerNameAndPinsConfiguredCa(bool serverFromConfiguredCa)
    {
        using var ca = Ca("ca");
        using var otherCa = Ca("other");
        using var client = Leaf(ca, "con-client");
        using var server = Leaf(serverFromConfiguredCa ? ca : otherCa, ServerName);
        var ssl = CassandraPemTls.CreateSslOptions(PemSection(ca, client), NullLogger.Instance, _ => { });

        Assert.That(ssl.HostNameResolver(IPAddress.Loopback), Is.EqualTo(ServerName));
        await AssertHandshake(ssl, server, serverFromConfiguredCa);
    }

    [Test]
    public void CreateSslOptions_FailsFastWhenKeyFileIsMissing()
    {
        using var ca = Ca("ca");
        using var client = Leaf(ca, "con-client");
        var tls = Config(new()
        {
            ["CA_CERT_PATH"] = WritePem(ca, "ca.pem"),
            ["CERT_PATH"] = WritePem(client, "client.crt"),
            ["KEY_PATH"] = Path.Combine(_dir, "missing.key"),
            ["SERVER_NAME"] = ServerName
        });

        var error = Assert.Throws<InvalidOperationException>(() => CassandraPemTls.CreateSslOptions(tls, NullLogger.Instance, _ => { }));

        Assert.That(error!.Message, Does.Contain("KEY_PATH"));
    }

    [Test]
    public void CreateSslOptions_FailsFastWhenServerNameIsMissing()
    {
        using var ca = Ca("ca");
        using var client = Leaf(ca, "con-client");
        var tls = PemSection(ca, client);
        tls["SERVER_NAME"] = "";

        var error = Assert.Throws<InvalidOperationException>(() => CassandraPemTls.CreateSslOptions(tls, NullLogger.Instance, _ => { }));

        Assert.That(error!.Message, Does.Contain("SERVER_NAME"));
    }

    private static bool Validate(X509Certificate2 server, string caPath, SslPolicyErrors errors = SslPolicyErrors.None) =>
        CassandraPemTls.ValidateServerCertificate(server, null, errors, caPath, ServerName);

    private IConfiguration PemSection(X509Certificate2 ca, X509Certificate2 client)
    {
        var keyPath = Path.Combine(_dir, "client.key");
        File.WriteAllText(keyPath, KeyPem(client));
        return Config(new()
        {
            ["CA_CERT_PATH"] = WritePem(ca, "ca.pem"),
            ["CERT_PATH"] = WritePem(client, "client.crt"),
            ["KEY_PATH"] = keyPath,
            ["SERVER_NAME"] = ServerName
        });
    }

    private string WritePem(X509Certificate2 certificate, string file)
    {
        var path = Path.Combine(_dir, file);
        File.WriteAllText(path, certificate.ExportCertificatePem());
        return path;
    }

    private static IConfiguration Config(Dictionary<string, string?> values) =>
        new ConfigurationBuilder().AddInMemoryCollection(values).Build();

    private static async Task AssertHandshake(SSLOptions ssl, X509Certificate2 serverCertificate, bool accepted)
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        var serverTask = AuthenticateServer(listener, serverCertificate, deadline.Token);
        using var client = new TcpClient();
        await client.ConnectAsync(IPAddress.Loopback, ((IPEndPoint)listener.LocalEndpoint).Port, deadline.Token);
        using var stream = new SslStream(client.GetStream(), false, ssl.RemoteCertValidationCallback);
        var options = new SslClientAuthenticationOptions
        {
            TargetHost = ssl.HostNameResolver(IPAddress.Loopback),
            EnabledSslProtocols = ssl.SslProtocol,
            CertificateRevocationCheckMode = X509RevocationMode.NoCheck
        };
        if (accepted)
            await stream.AuthenticateAsClientAsync(options, deadline.Token);
        else
            await Assert.ThrowsAsync<AuthenticationException>(() => stream.AuthenticateAsClientAsync(options, deadline.Token));
        await serverTask;
    }

    private static async Task AuthenticateServer(TcpListener listener, X509Certificate2 certificate, CancellationToken token)
    {
        using var connection = await listener.AcceptTcpClientAsync(token);
        using var serverStream = new SslStream(connection.GetStream());
        try
        {
            await serverStream.AuthenticateAsServerAsync(new SslServerAuthenticationOptions
            {
                ServerCertificate = certificate,
                EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13,
                CertificateRevocationCheckMode = X509RevocationMode.NoCheck
            }, token);
        }
        catch (Exception ex) when (ex is AuthenticationException or IOException) { }
    }
}
