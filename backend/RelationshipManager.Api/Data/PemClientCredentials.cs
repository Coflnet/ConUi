using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;

namespace RelationshipManager.Api.Data;

/// <summary>
/// Cassandra client certificate loaded from PEM files (CASSANDRA:TLS:CERT_PATH / KEY_PATH). Files are read once per
/// reload and the certificate is only rebuilt (and its intermediates re-registered) when the content changed, so a
/// renewed leaf is picked up by new connections without a restart.
/// </summary>
public sealed class PemClientCredentials
{
    private readonly string _certPath;
    private readonly string _keyPath;
    private readonly string _caPath;
    private readonly ILogger _logger;
    private readonly Action<X509Certificate2Collection> _registerIntermediates;
    private readonly object _gate = new();
    private byte[]? _contentHash;

    public PemClientCredentials(string certPath, string keyPath, string caPath, ILogger logger,
        Action<X509Certificate2Collection>? registerIntermediates = null)
    {
        _certPath = certPath;
        _keyPath = keyPath;
        _caPath = caPath;
        _logger = logger;
        _registerIntermediates = registerIntermediates ?? CurrentUserCaStore.Add;
    }

    /// <summary>The last successfully loaded certificate; replaced (never mutated) on renewal.</summary>
    public X509CertificateCollection Collection { get; private set; } = new();

    /// <summary>Loads the files at startup. Throws so a misconfigured service fails fast.</summary>
    public void Load() => Reload();

    /// <summary>Reloads for a new connection. Failures are logged and the last good certificate is kept.</summary>
    public bool TryReload()
    {
        try
        {
            return Reload();
        }
        catch (Exception ex)
        {
            _logger.LogError("Reloading Cassandra TLS client certificate failed ({ExceptionType}); keeping the previous certificate. Check CASSANDRA:TLS:CERT_PATH ({CertPath}) and KEY_PATH ({KeyPath}).",
                ex.GetType().Name, _certPath, _keyPath);
            return false;
        }
    }

    private bool Reload()
    {
        lock (_gate)
        {
            var certPem = File.ReadAllText(_certPath);
            var keyPem = File.ReadAllText(_keyPath);
            var hash = SHA256.HashData(Encoding.UTF8.GetBytes(certPem + "\0" + keyPem));
            if (_contentHash is not null && hash.AsSpan().SequenceEqual(_contentHash))
                return false;
            var certificate = BuildCertificate(certPem, keyPem);
            RegisterIntermediates(certPem);
            Collection = new X509CertificateCollection { certificate };
            _contentHash = hash;
            return true;
        }
    }

    private static X509Certificate2 BuildCertificate(string certPem, string keyPem)
    {
        using var pem = X509Certificate2.CreateFromPem(FirstPemBlock(certPem), keyPem);
        // Re-import so the private key is persisted in a form SslStream can use on every platform.
        return new X509Certificate2(pem.Export(X509ContentType.Pfx));
    }

    private static string FirstPemBlock(string pem)
    {
        var fields = PemEncoding.Find(pem);
        return pem[fields.Location];
    }

    private void RegisterIntermediates(string certPem)
    {
        var bundle = new X509Certificate2Collection();
        bundle.ImportFromPem(certPem);
        var roots = new X509Certificate2Collection();
        try
        {
            var intermediates = SelectIntermediates(bundle);
            if (intermediates.Count == 0)
                return;
            roots.ImportFromPemFile(_caPath);
            if (!ChainsToRoots(bundle[0], roots, intermediates))
                throw new InvalidOperationException("CASSANDRA:TLS:CERT_PATH does not chain to CASSANDRA:TLS:CA_CERT_PATH.");
            _registerIntermediates(intermediates);
        }
        finally
        {
            foreach (var certificate in bundle.Concat(roots))
                certificate.Dispose();
        }
    }

    /// <summary>Certificates after the leaf that are CAs and not self-signed. Roots and the leaf are never selected.</summary>
    public static X509Certificate2Collection SelectIntermediates(X509Certificate2Collection bundle) =>
        new(bundle.Skip(1).Where(IsIntermediateCa).ToArray());

    private static bool IsIntermediateCa(X509Certificate2 certificate) =>
        !certificate.SubjectName.RawData.AsSpan().SequenceEqual(certificate.IssuerName.RawData) &&
        certificate.Extensions.OfType<X509BasicConstraintsExtension>().Any(e => e.CertificateAuthority);

    private static bool ChainsToRoots(X509Certificate2 leaf, X509Certificate2Collection roots, X509Certificate2Collection intermediates)
    {
        using var chain = new X509Chain();
        chain.ChainPolicy.TrustMode = X509ChainTrustMode.CustomRootTrust;
        chain.ChainPolicy.CustomTrustStore.AddRange(roots);
        chain.ChainPolicy.ExtraStore.AddRange(intermediates);
        chain.ChainPolicy.RevocationMode = X509RevocationMode.NoCheck;
        chain.ChainPolicy.DisableCertificateDownloads = true;
        return chain.Build(leaf);
    }
}

/// <summary>
/// SslStream on Linux builds client chains from the platform stores, so client intermediates go to the CurrentUser CA
/// store. That store lives under $HOME, which must be writable (the chart sets HOME=/tmp/pki-home).
/// </summary>
internal static class CurrentUserCaStore
{
    public static void Add(X509Certificate2Collection intermediates)
    {
        try
        {
            AddMissing(intermediates);
        }
        catch (Exception ex) when (ex is CryptographicException or IOException or UnauthorizedAccessException)
        {
            throw new InvalidOperationException("The CurrentUser CA certificate store is not writable; mount a writable HOME to deliver client intermediates.", ex);
        }
    }

    private static void AddMissing(X509Certificate2Collection intermediates)
    {
        using var store = new X509Store(StoreName.CertificateAuthority, StoreLocation.CurrentUser);
        store.Open(OpenFlags.ReadWrite);
        var existing = store.Certificates;
        try
        {
            foreach (var certificate in intermediates.Where(c => !Contains(existing, c)))
                store.Add(certificate);
        }
        finally
        {
            foreach (var certificate in existing)
                certificate.Dispose();
        }
    }

    private static bool Contains(X509Certificate2Collection store, X509Certificate2 certificate) =>
        store.Any(e => e.Thumbprint == certificate.Thumbprint);
}
