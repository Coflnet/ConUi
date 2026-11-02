using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;

namespace RelationshipManager.Api.Tests;

/// <summary>
/// In-test certificate authority for the PEM TLS tests. Every window hangs off one whole-second anchor (root ±2d,
/// intermediate ±1d, leaf ±1h): certificates store whole seconds, and windows computed from separate UtcNow reads let
/// a child outlive its issuer by a second, which makes CertificateRequest.Create throw (VerApi 7ea4bde).
/// </summary>
internal static class PemTestCertificates
{
    public static readonly DateTimeOffset Anchor = DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds());

    public static X509Certificate2 Ca(string name, X509Certificate2? issuer = null)
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP384);
        var request = new CertificateRequest($"CN={name}", key, HashAlgorithmName.SHA384);
        request.CertificateExtensions.Add(new X509BasicConstraintsExtension(true, false, issuer is null ? 1 : 0, true));
        request.CertificateExtensions.Add(new X509KeyUsageExtension(X509KeyUsageFlags.KeyCertSign, true));
        var days = issuer is null ? 2 : 1;
        var (from, until) = (Anchor.AddDays(-days), Anchor.AddDays(days));
        using var cert = issuer is null
            ? request.CreateSelfSigned(from, until)
            : request.Create(issuer, from, until, RandomNumberGenerator.GetBytes(8));
        return WithKey(cert, key);
    }

    public static X509Certificate2 Leaf(X509Certificate2 issuer, string cn, string? dnsName = null,
        string? extendedKeyUsageOid = null, bool expired = false)
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP384);
        var request = new CertificateRequest($"CN={cn}", key, HashAlgorithmName.SHA384);
        if (dnsName is not null)
            request.CertificateExtensions.Add(DnsSan(dnsName));
        if (extendedKeyUsageOid is not null)
            request.CertificateExtensions.Add(new X509EnhancedKeyUsageExtension(new OidCollection { new Oid(extendedKeyUsageOid) }, false));
        var until = expired ? Anchor.AddMinutes(-30) : Anchor.AddHours(1);
        using var cert = request.Create(issuer, Anchor.AddHours(-1), until, RandomNumberGenerator.GetBytes(8));
        return WithKey(cert, key);
    }

    public static X509Certificate2 LeafWithRawSan(X509Certificate2 issuer, string cn, byte[] rawSan)
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP384);
        var request = new CertificateRequest($"CN={cn}", key, HashAlgorithmName.SHA384);
        request.CertificateExtensions.Add(new X509Extension(new Oid("2.5.29.17"), rawSan, false));
        using var cert = request.Create(issuer, Anchor.AddHours(-1), Anchor.AddHours(1), RandomNumberGenerator.GetBytes(8));
        return WithKey(cert, key);
    }

    public static string KeyPem(X509Certificate2 certificate) =>
        certificate.GetECDsaPrivateKey()!.ExportPkcs8PrivateKeyPem();

    private static X509Extension DnsSan(string dnsName)
    {
        var names = new SubjectAlternativeNameBuilder();
        names.AddDnsName(dnsName);
        return names.Build();
    }

    // Round-trip through PFX so the private key is usable by SslStream on every platform.
    private static X509Certificate2 WithKey(X509Certificate2 cert, ECDsa key)
    {
        if (cert.HasPrivateKey) // self-signed roots already carry their key
            return new X509Certificate2(cert.Export(X509ContentType.Pfx));
        using var withKey = cert.CopyWithPrivateKey(key);
        return new X509Certificate2(withKey.Export(X509ContentType.Pfx));
    }
}
