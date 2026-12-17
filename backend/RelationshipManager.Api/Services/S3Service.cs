using Amazon.S3;
using Amazon.S3.Model;

namespace RelationshipManager.Api.Services;

/// <summary>
/// Thrown when a caller asks for an S3 operation but S3 is not configured, or the bucket could
/// not be reached. Controllers translate this into a 503 response.
/// </summary>
public class S3UnavailableException : Exception
{
    public S3UnavailableException(string message, Exception? inner = null) : base(message, inner)
    {
    }
}

public sealed record S3StoredObject(string Key, long Size, string ETag);

public interface IS3Service
{
    /// <summary>True when S3 configuration (endpoint/bucket/credentials) is present.</summary>
    bool IsConfigured { get; }

    Task<string> GetUploadUrlAsync(string key, TimeSpan expiry);
    Task<string> GetDownloadUrlAsync(string key, TimeSpan expiry);
    Task DeleteObjectAsync(string key);
    Task<bool> ObjectExistsAsync(string key);
    Task<long> GetObjectSizeAsync(string key);
    Task UploadAsync(string key, Stream data, string contentType = "application/octet-stream");
    Task<Stream?> DownloadAsync(string key);
    Task<Stream?> DownloadRangeAsync(string key, long offset, long length);
    Task<IReadOnlyList<S3StoredObject>> ListObjectsAsync(string prefix, CancellationToken cancellationToken = default);
    Task<Stream> DownloadSnapshotAsync(S3StoredObject item, CancellationToken cancellationToken);
    Task DeletePrefixAsync(string prefix, CancellationToken cancellationToken = default);
}

/// <summary>
/// S3-compatible blob storage client. Nothing here talks to S3 during construction: the client
/// and the bucket access check are both created lazily on first use, so the API can
/// start even when S3 is not configured or not reachable. Callers get an
/// <see cref="S3UnavailableException"/> in that case instead of a crash at start-up.
/// </summary>
public class S3Service : IS3Service
{
    private readonly string? _bucket;
    private readonly Protocol _protocol;
    private readonly Lazy<AmazonS3Client>? _client;
    private readonly ILogger<S3Service> _logger;
    private Task? _bucketEnsureTask;
    private readonly SemaphoreSlim _bucketEnsureLock = new(1, 1);

    public bool IsConfigured { get; }

    public S3Service(IConfiguration config, ILogger<S3Service> logger,
        Amazon.Runtime.HttpClientFactory? httpClientFactory = null)
    {
        _logger = logger;
        var endpoint = config["S3:ENDPOINT"];
        var accessKey = config["S3:ACCESS_KEY"];
        var secretKey = config["S3:SECRET_KEY"];
        _bucket = config["S3:BUCKET"];

        IsConfigured = !string.IsNullOrWhiteSpace(endpoint)
            && !string.IsNullOrWhiteSpace(accessKey)
            && !string.IsNullOrWhiteSpace(secretKey)
            && !string.IsNullOrWhiteSpace(_bucket);

        if (!IsConfigured)
        {
            _logger.LogWarning("S3 is not configured; blob storage endpoints will respond with 503 until S3:ENDPOINT, S3:ACCESS_KEY, S3:SECRET_KEY and S3:BUCKET are set");
            return;
        }

        var usePathStyle = config.GetValue("S3:USE_PATH_STYLE", true);
        _protocol = endpoint!.StartsWith("http://", StringComparison.OrdinalIgnoreCase) ? Protocol.HTTP : Protocol.HTTPS;
        _client = new Lazy<AmazonS3Client>(() =>
        {
            var s3Config = new AmazonS3Config
            {
                ServiceURL = endpoint,
                ForcePathStyle = usePathStyle,
                AuthenticationRegion = new Uri(endpoint!).Host.EndsWith(".r2.cloudflarestorage.com", StringComparison.OrdinalIgnoreCase)
                    ? "auto" : null,
                HttpClientFactory = httpClientFactory
            };
            return new AmazonS3Client(accessKey, secretKey, s3Config);
        });
    }

    private AmazonS3Client Client => _client?.Value
        ?? throw new S3UnavailableException("S3 is not configured");

    /// <summary>Checks access to the preprovisioned bucket, at most once, the first time it is actually needed.</summary>
    private async Task EnsureReadyAsync(CancellationToken cancellationToken = default)
    {
        if (!IsConfigured)
        {
            throw new S3UnavailableException("S3 is not configured");
        }

        await _bucketEnsureLock.WaitAsync(cancellationToken);
        try
        {
            _bucketEnsureTask ??= CheckBucketAccessAsync(cancellationToken);
            await _bucketEnsureTask;
        }
        catch
        {
            // allow a retry on the next call instead of permanently failing
            _bucketEnsureTask = null;
            throw;
        }
        finally
        {
            _bucketEnsureLock.Release();
        }
    }

    private async Task CheckBucketAccessAsync(CancellationToken cancellationToken)
    {
        try
        {
            // Object-scoped credentials can list this bucket without permission to list or create buckets.
            await Client.ListObjectsV2Async(new ListObjectsV2Request { BucketName = _bucket, MaxKeys = 1 }, cancellationToken);
        }
        catch (Exception ex) when (ex is not OperationCanceledException || !cancellationToken.IsCancellationRequested)
        {
            _logger.LogError(ex, "S3 is not reachable");
            throw new S3UnavailableException("S3 is not reachable", ex);
        }
    }

    public async Task<string> GetUploadUrlAsync(string key, TimeSpan expiry)
    {
        await EnsureReadyAsync();
        var request = new GetPreSignedUrlRequest
        {
            BucketName = _bucket,
            Key = key,
            Expires = DateTime.UtcNow.Add(expiry),
            Verb = HttpVerb.PUT,
            Protocol = _protocol,
            ContentType = "application/octet-stream"
        };

        return Client.GetPreSignedURL(request);
    }

    public async Task<string> GetDownloadUrlAsync(string key, TimeSpan expiry)
    {
        await EnsureReadyAsync();
        var request = new GetPreSignedUrlRequest
        {
            BucketName = _bucket,
            Key = key,
            Expires = DateTime.UtcNow.Add(expiry),
            Verb = HttpVerb.GET,
            Protocol = _protocol
        };

        return Client.GetPreSignedURL(request);
    }

    public async Task DeleteObjectAsync(string key)
    {
        await EnsureReadyAsync();
        await Client.DeleteObjectAsync(new DeleteObjectRequest
        {
            BucketName = _bucket,
            Key = key
        });
    }

    public async Task<bool> ObjectExistsAsync(string key)
    {
        await EnsureReadyAsync();
        try
        {
            await Client.GetObjectMetadataAsync(_bucket, key);
            return true;
        }
        catch (AmazonS3Exception ex) when (ex.StatusCode == System.Net.HttpStatusCode.NotFound)
        {
            return false;
        }
    }

    public async Task<long> GetObjectSizeAsync(string key)
    {
        await EnsureReadyAsync();
        var metadata = await Client.GetObjectMetadataAsync(_bucket, key);
        return metadata.ContentLength;
    }

    public async Task UploadAsync(string key, Stream data, string contentType = "application/octet-stream")
    {
        await EnsureReadyAsync();
        var request = new PutObjectRequest
        {
            BucketName = _bucket,
            Key = key,
            InputStream = data,
            ContentType = contentType,
            UseChunkEncoding = false // R2 does not support streaming SigV4 payloads.
        };
        await Client.PutObjectAsync(request);
    }

    public async Task<Stream?> DownloadRangeAsync(string key, long offset, long length)
    {
        if (offset < 0 || length <= 0 || length > PackReference.MaxPackSize || offset > PackReference.MaxPackSize - length)
            throw new ArgumentOutOfRangeException(nameof(length));
        await EnsureReadyAsync();
        try
        {
            var end = offset + length - 1;
            using var response = await Client.GetObjectAsync(new GetObjectRequest
            {
                BucketName = _bucket, Key = key, ByteRange = new ByteRange(offset, end)
            });
            var range = response.ContentRange?.Split('/');
            if (response.HttpStatusCode != System.Net.HttpStatusCode.PartialContent || response.ContentLength != length ||
                range?.Length != 2 || range[0] != $"bytes {offset}-{end}" ||
                !long.TryParse(range[1], out var total) || total <= end || total > PackReference.MaxPackSize)
                throw new S3UnavailableException("Blob storage returned an invalid packed range.");
            var bytes = new byte[(int)length];
            await response.ResponseStream.ReadExactlyAsync(bytes);
            if (response.ResponseStream.ReadByte() != -1)
                throw new S3UnavailableException("Blob storage returned an oversized packed range.");
            return new MemoryStream(bytes, writable: false);
        }
        catch (AmazonS3Exception ex) when (ex.StatusCode == System.Net.HttpStatusCode.NotFound)
        {
            return null;
        }
        catch (EndOfStreamException ex)
        {
            throw new S3UnavailableException("Blob storage returned a truncated packed range.", ex);
        }
    }

    public async Task<Stream?> DownloadAsync(string key)
    {
        await EnsureReadyAsync();
        try
        {
            var response = await Client.GetObjectAsync(_bucket, key);
            return response.ResponseStream;
        }
        catch (AmazonS3Exception ex) when (ex.StatusCode == System.Net.HttpStatusCode.NotFound)
        {
            return null;
        }
    }

    public async Task<IReadOnlyList<S3StoredObject>> ListObjectsAsync(string prefix,
        CancellationToken cancellationToken = default)
    {
        await EnsureReadyAsync(cancellationToken);
        var result = new List<S3StoredObject>();
        try
        {
            string? continuation = null;
            do
            {
                var page = await Client.ListObjectsV2Async(new ListObjectsV2Request
                {
                    BucketName = _bucket, Prefix = prefix, ContinuationToken = continuation
                }, cancellationToken);
                foreach (var item in page.S3Objects ?? [])
                {
                    if (!item.Key.StartsWith(prefix, StringComparison.Ordinal) ||
                        item.Size is not { } size || size < 0 || string.IsNullOrEmpty(item.ETag))
                        throw new S3UnavailableException("Blob storage returned an invalid object listing.");
                    result.Add(new(item.Key, size, item.ETag));
                }
                continuation = page.IsTruncated == true
                    ? page.NextContinuationToken ?? throw new S3UnavailableException("Blob storage listing is incomplete.")
                    : null;
            } while (continuation is not null);
            return result;
        }
        catch (Exception ex) when (ex is Amazon.Runtime.AmazonServiceException or HttpRequestException)
        {
            throw new S3UnavailableException("Could not list encrypted blobs.", ex);
        }
    }

    public async Task<Stream> DownloadSnapshotAsync(S3StoredObject item, CancellationToken cancellationToken)
    {
        await EnsureReadyAsync(cancellationToken);
        try
        {
            var response = await Client.GetObjectAsync(new GetObjectRequest
            {
                BucketName = _bucket, Key = item.Key, EtagToMatch = item.ETag
            }, cancellationToken);
            if (response.ContentLength == item.Size && response.ETag == item.ETag)
                return response.ResponseStream;
            response.Dispose();
            throw new S3UnavailableException("An encrypted blob changed while being exported.");
        }
        catch (Exception ex) when (ex is Amazon.Runtime.AmazonServiceException or HttpRequestException)
        {
            throw new S3UnavailableException("Could not download an encrypted blob from the snapshot.", ex);
        }
    }

    public async Task DeletePrefixAsync(string prefix, CancellationToken cancellationToken = default)
    {
        if (!prefix.EndsWith('/') || !Guid.TryParseExact(prefix.AsSpan(0, prefix.Length - 1), "D", out _))
            throw new ArgumentException("Expected a sync namespace prefix.", nameof(prefix));
        await EnsureReadyAsync(cancellationToken);
        try
        {
            while (true)
            {
                var page = await Client.ListObjectsV2Async(
                    new ListObjectsV2Request { BucketName = _bucket, Prefix = prefix }, cancellationToken);
                var objects = page.S3Objects ?? [];
                if (objects.Count == 0)
                {
                    if (page.IsTruncated == true)
                        throw new S3UnavailableException("Blob storage listing is incomplete.");
                    return;
                }
                if (objects.Any(item => !item.Key.StartsWith(prefix, StringComparison.Ordinal)))
                    throw new S3UnavailableException("Blob storage returned a key outside the sync namespace.");
                await Client.DeleteObjectsAsync(new DeleteObjectsRequest
                {
                    BucketName = _bucket, Quiet = true,
                    Objects = objects.Select(item => new KeyVersion { Key = item.Key }).ToList()
                }, cancellationToken);
            }
        }
        catch (Exception ex) when (ex is Amazon.Runtime.AmazonServiceException or DeleteObjectsException or HttpRequestException)
        {
            throw new S3UnavailableException("Could not delete the encrypted blobs.", ex);
        }
    }
}
