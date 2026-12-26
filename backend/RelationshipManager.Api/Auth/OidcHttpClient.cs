namespace RelationshipManager.Api.Auth;

public static class OidcHttpClient
{
    /// <summary>Discovery, signing keys and UserInfo. With ZITADEL no request may leave the issuer's origin.</summary>
    public static void AddOidcHttpClient(this IServiceCollection services, OidcSettings settings)
    {
        var client = services.AddHttpClient("oidc", http => http.Timeout = TimeSpan.FromSeconds(8));
        if (!settings.IsZitadel) return;
        client.AddHttpMessageHandler(() => new IssuerOriginHandler(new Uri(OidcSettings.ZitadelIssuer)));
        client.ConfigurePrimaryHttpMessageHandler((handler, _) => RefuseRedirects(handler));
    }

    // The primary handler follows redirects below IssuerOriginHandler, which would never see them.
    private static void RefuseRedirects(HttpMessageHandler handler)
    {
        if (handler is SocketsHttpHandler sockets) sockets.AllowAutoRedirect = false;
    }

    private sealed class IssuerOriginHandler(Uri issuer) : DelegatingHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            if (!IsOnIssuerOrigin(request.RequestUri))
                throw new HttpRequestException("OIDC request outside the issuer's origin refused.");
            return base.SendAsync(request, cancellationToken);
        }

        private bool IsOnIssuerOrigin(Uri? url) => url != null && Uri.Compare(url, issuer,
            UriComponents.SchemeAndServer, UriFormat.SafeUnescaped, StringComparison.OrdinalIgnoreCase) == 0;
    }
}
