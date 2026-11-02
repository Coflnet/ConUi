using System.Formats.Asn1;
using System.Net.Security;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using Cassandra;

namespace RelationshipManager.Api.Data;

/// <summary>
/// PEM mutual TLS for Cassandra/Scylla, matching Coflnet.Core 0.7.5 and VerApi (CASSANDRA:TLS:CA_CERT_PATH, CERT_PATH,
/// KEY_PATH, SERVER_NAME). The CA file is the only trust anchor and SERVER_NAME is checked against the DNS SANs, or the
/// CN when the certificate has none.
/// </summary>
public static class CassandraPemTls
{
    private const string ServerAuthOid = "1.3.6.1.5.5.7.3.1";
    private const string SubjectAlternativeNameOid = "2.5.29.17";

    public static SSLOptions CreateSslOptions(IConfiguration tls, ILogger logger,
        Action<X509Certificate2Collection>? registerIntermediates = null)
    {
        var caPath = RequiredFile(tls, "CA_CERT_PATH");
        var certPath = RequiredFile(tls, "CERT_PATH");
        var keyPath = RequiredFile(tls, "KEY_PATH");
        var serverName = Required(tls, "SERVER_NAME");
        DisposeAll(LoadRoots(caPath)); // fail fast on an unparsable CA bundle
        var credentials = new PemClientCredentials(certPath, keyPath, caPath, logger, registerIntermediates);
        credentials.Load();
        var options = new SSLOptions(SslProtocols.Tls12 | SslProtocols.Tls13, false,
            (_, certificate, chain, errors) => ValidateServerCertificate(certificate, chain, errors, caPath, serverName));
        options.SetCertificateCollection(credentials.Collection);
        // The driver reads CertificateCollection after this resolver runs for each new connection. It swallows
        // resolver exceptions and falls back to the IP, so errors are handled here and SERVER_NAME is always returned.
        options.SetHostNameResolver(_ =>
        {
            if (credentials.TryReload())
                options.SetCertificateCollection(credentials.Collection);
            return serverName;
        });
        return options;
    }

    /// <summary>
    /// Accepts the server only if it chains to the configured CA and carries SERVER_NAME. Chain and name errors from
    /// the platform are expected (private CA, IP-based target host) and re-checked here; any other error rejects.
    /// </summary>
    public static bool ValidateServerCertificate(X509Certificate? certificate, X509Chain? peerChain,
        SslPolicyErrors errors, string caPath, string serverName)
    {
        var allowed = SslPolicyErrors.RemoteCertificateChainErrors | SslPolicyErrors.RemoteCertificateNameMismatch;
        if (certificate is null || (errors & ~allowed) != 0)
            return false;
        try
        {
            using var leaf = new X509Certificate2(certificate);
            return MatchesServerName(leaf, serverName) && BuildsToConfiguredCa(leaf, peerChain, caPath);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or CryptographicException or AsnContentException or InvalidOperationException)
        {
            return false;
        }
    }

    private static bool BuildsToConfiguredCa(X509Certificate2 leaf, X509Chain? peerChain, string caPath)
    {
        var roots = LoadRoots(caPath);
        try
        {
            return BuildsToRoots(leaf, peerChain, roots);
        }
        finally
        {
            DisposeAll(roots);
        }
    }

    private static bool BuildsToRoots(X509Certificate2 leaf, X509Chain? peerChain, X509Certificate2Collection roots)
    {
        using var chain = new X509Chain();
        chain.ChainPolicy.TrustMode = X509ChainTrustMode.CustomRootTrust;
        chain.ChainPolicy.CustomTrustStore.AddRange(roots);
        chain.ChainPolicy.RevocationMode = X509RevocationMode.NoCheck;
        chain.ChainPolicy.DisableCertificateDownloads = true;
        chain.ChainPolicy.ApplicationPolicy.Add(new Oid(ServerAuthOid));
        // Intermediates sent by the server only complete the path; they are never trusted.
        foreach (var element in peerChain?.ChainElements ?? Enumerable.Empty<X509ChainElement>())
            chain.ChainPolicy.ExtraStore.Add(element.Certificate);
        return chain.Build(leaf);
    }

    private static bool MatchesServerName(X509Certificate2 certificate, string serverName)
    {
        var dnsNames = DnsSubjectAlternativeNames(certificate);
        if (dnsNames.Count > 0)
            return dnsNames.Any(name => NameMatches(name, serverName));
        return NameMatches(certificate.GetNameInfo(X509NameType.SimpleName, false), serverName);
    }

    private static List<string> DnsSubjectAlternativeNames(X509Certificate2 certificate)
    {
        var names = new List<string>();
        var san = certificate.Extensions.FirstOrDefault(e => e.Oid?.Value == SubjectAlternativeNameOid);
        if (san is null)
            return names;
        var sequence = new AsnReader(san.RawData, AsnEncodingRules.DER).ReadSequence();
        var dnsNameTag = new Asn1Tag(TagClass.ContextSpecific, 2);
        while (sequence.HasData)
        {
            if (sequence.PeekTag() == dnsNameTag)
                names.Add(sequence.ReadCharacterString(UniversalTagNumber.IA5String, dnsNameTag));
            else
                sequence.ReadEncodedValue();
        }
        return names;
    }

    private static bool NameMatches(string pattern, string serverName)
    {
        if (string.Equals(pattern, serverName, StringComparison.OrdinalIgnoreCase))
            return true;
        if (!pattern.StartsWith("*.", StringComparison.Ordinal))
            return false;
        var dot = serverName.IndexOf('.');
        return dot > 0 && string.Equals(pattern[1..], serverName[dot..], StringComparison.OrdinalIgnoreCase);
    }

    private static X509Certificate2Collection LoadRoots(string caPath)
    {
        var roots = new X509Certificate2Collection();
        roots.ImportFromPemFile(caPath);
        return roots.Count > 0 ? roots : throw new InvalidOperationException("CASSANDRA:TLS:CA_CERT_PATH contains no certificates.");
    }

    private static void DisposeAll(X509Certificate2Collection certificates)
    {
        foreach (var certificate in certificates)
            certificate.Dispose();
    }

    private static string Required(IConfiguration tls, string key)
    {
        var value = tls[key];
        return !string.IsNullOrWhiteSpace(value) ? value
            : throw new InvalidOperationException($"CASSANDRA:TLS:{key} must be set for PEM mutual TLS.");
    }

    private static string RequiredFile(IConfiguration tls, string key)
    {
        var path = Required(tls, key);
        return File.Exists(path) ? path
            : throw new InvalidOperationException($"CASSANDRA:TLS:{key} points to a file that does not exist or is not readable.");
    }
}
