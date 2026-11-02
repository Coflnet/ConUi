using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;
using Cassandra;

namespace RelationshipManager.Api.Data;

/// <summary>
/// Chooses the TLS settings for the Cassandra/Scylla connection from the "CASSANDRA" configuration section:
/// <list type="number">
/// <item>CASSANDRA:TLS present: per-service PEM client certificate with strict server validation (<see cref="CassandraPemTls"/>).
/// It takes precedence over any PFX keys still present in the OpenBao-provided configuration file.</item>
/// <item>Otherwise CASSANDRA:X509Certificate_PATHS set: the previous PFX client certificate handling, unchanged.</item>
/// <item>Otherwise no TLS.</item>
/// </list>
/// </summary>
public static class CassandraTlsConfiguration
{
    public static SSLOptions? CreateSslOptions(IConfiguration cassandra, ILogger logger,
        Action<X509Certificate2Collection>? registerIntermediates = null)
    {
        var pemTls = cassandra.GetSection("TLS");
        if (pemTls.Exists())
            return CreatePemOptions(pemTls, logger, registerIntermediates);
        var certificatePaths = cassandra["X509Certificate_PATHS"];
        if (string.IsNullOrEmpty(certificatePaths))
            return null;
        return CreatePfxOptions(cassandra, certificatePaths, logger);
    }

    private static SSLOptions CreatePemOptions(IConfiguration tls, ILogger logger,
        Action<X509Certificate2Collection>? registerIntermediates)
    {
        var options = CassandraPemTls.CreateSslOptions(tls, logger, registerIntermediates);
        logger.LogInformation("Using Cassandra PEM client certificate TLS with server name {ServerName}", tls["SERVER_NAME"]);
        return options;
    }

    // Moved unchanged from CassandraConnection.Connect; kept as-is until every deployment uses CASSANDRA:TLS.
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
