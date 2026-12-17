using Microsoft.AspNetCore.Mvc;
using RelationshipManager.Api.Data;
using RelationshipManager.Api.Models;
using RelationshipManager.Api.Services;

namespace RelationshipManager.Api.Controllers;

/// <summary>
/// Liveness/readiness probes.
/// Note: minimal-API endpoints (<c>app.MapGet(...)</c> returning <c>Results.Ok(...)</c>) hit a
/// PipeWriter.UnflushedBytes serialization bug under this environment's TestServer, so these are
/// plain MVC actions like the rest of the API instead.
/// </summary>
[ApiController]
[Route("health")]
public class HealthController : ControllerBase
{
    private readonly ICassandraConnection _cassandra;
    private readonly ISyncStore _sync;
    private readonly IS3Service _s3;
    private readonly ITranscriptionService _transcription;
    private readonly ReadinessFailureLog _failureLog;

    public HealthController(ICassandraConnection cassandra, IS3Service s3, ITranscriptionService transcription, ReadinessFailureLog failureLog, ISyncStore sync)
    {
        _cassandra = cassandra;
        _sync = sync;
        _s3 = s3;
        _transcription = transcription;
        _failureLog = failureLog;
    }

    /// <summary>Liveness: always OK, never touches Cassandra/S3/transcription.</summary>
    [HttpGet]
    public IActionResult Live() => Ok(new HealthStatus { Status = "healthy", Timestamp = DateTime.UtcNow });

    /// <summary>
    /// Readiness: checks Cassandra answers a trivial query, and reports whether S3 is configured.
    /// Never reveals hosts or credentials - only booleans. 503 when Cassandra is unavailable; the cause
    /// is logged (rate-limited) so a pod that stays unready explains why.
    /// </summary>
    [HttpGet("ready")]
    public async Task<IActionResult> Ready()
    {
        var cassandraOk = await CassandraReachable();
        var status = new ReadinessStatus
        {
            Cassandra = cassandraOk,
            S3Configured = _s3.IsConfigured,
            TranscriptionConfigured = _transcription.IsConfigured
        };

        return cassandraOk ? Ok(status) : StatusCode(StatusCodes.Status503ServiceUnavailable, status);
    }

    private async Task<bool> CassandraReachable()
    {
        try
        {
            await _cassandra.PingAsync(HttpContext.RequestAborted);
            // Keep the previous replica serving if this release cannot migrate the sync tables.
            _sync.EnsureSyncKeySchema();
            return true;
        }
        catch (Exception ex)
        {
            if (!HttpContext.RequestAborted.IsCancellationRequested)
                _failureLog.CassandraUnavailable(ex);
            return false;
        }
    }
}
