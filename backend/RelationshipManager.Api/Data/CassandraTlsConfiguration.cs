using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;
using Cassandra;

namespace RelationshipManager.Api.Data;

/// <summary>
/// Chooses the TLS settings for the Cassandra/Scylla connection from the "CASSANDRA" configuration section:
/// a PFX client certificate when CASSANDRA:X509Certificate_PATHS is set, otherwise no TLS.
/// </summary>
public static class CassandraTlsConfiguration
{
    public static SSLOptions? CreateSslOptions(IConfiguration cassandra, ILogger logger)
    {
        var certificatePaths = cassandra["X509Certificate_PATHS"];
        if (string.IsNullOrEmpty(certificatePaths))
            return null;
        return CreatePfxOptions(cassandra, certificatePaths, logger);
    }

    // Moved unchanged from CassandraConnection.Connect.
    private static SSLOptions CreatePfxOptions(IConfiguration section, string certificatePaths, ILogger logger)
    {
        var password = section["X509Certificate_PASSWORD"]
            ?? throw new InvalidOperationException("CASSANDRA:X509Certificate_PASSWORD must be set if CASSANDRA:X509Certificate_PATHS is set.");
        CustomRootCaCertificateValidator? certificateValidator = null;
        var validationCertificatePath = section["X509Certificate_VALIDATION_PATH"];
        if (!string.IsNullOrEmpty(validationCertificatePath))
        {
            certificateValidator = new CustomRootCaCertificateValidator(new X509Certificate2(validationCertificatePath, password));
        }

        var sslOptions = new SSLOptions(
            SslProtocols.Tls12,
            false,
            (sender, certificate, chain, errors) => certificate != null && chain != null && (certificateValidator?.Validate(certificate, chain, errors) ?? true)
        ).SetCertificateCollection(new X509Certificate2Collection(certificatePaths.Split(',').Select(p => new X509Certificate2(p, password)).ToArray()));
        var tlsServerName = section["TLS_SERVER_NAME"];
        if (!string.IsNullOrWhiteSpace(tlsServerName))
            sslOptions.SetHostNameResolver(_ => tlsServerName);
        logger.LogInformation("Using Cassandra client certificate TLS");
        return sslOptions;
    }
}
