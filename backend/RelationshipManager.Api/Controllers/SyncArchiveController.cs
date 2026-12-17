using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Http.Features;
using Microsoft.AspNetCore.Mvc;
using RelationshipManager.Api.Errors;
using RelationshipManager.Api.Services;

namespace RelationshipManager.Api.Controllers;

[ApiController]
[Route("api/sync/key/export")]
[Authorize]
[ResponseCache(NoStore = true, Location = ResponseCacheLocation.None)]
public sealed class SyncArchiveController(SyncArchiveService archive, ILogger<SyncArchiveController> logger)
    : ControllerBase
{
    [HttpGet]
    public async Task<IActionResult> Download([FromQuery] string? language, CancellationToken cancellationToken)
    {
        if (!Guid.TryParse(User.FindFirst("sub")?.Value, out var userId))
            return Unauthorized(new ApiError("unauthorized", "Authentication is required."));
        if (language is not (null or "en" or "de"))
            return BadRequest(new ApiError("invalid_language", "Choose en or de for the archive language."));

        Response.ContentType = "application/zip";
        Response.Headers.ContentDisposition = "attachment; filename=\"con-encrypted-sync.zip\"";
        Response.Headers["X-Accel-Buffering"] = "no";
        // ZipArchive writes an entry's small data descriptor synchronously even after OpenAsync.
        if (HttpContext.Features.Get<IHttpBodyControlFeature>() is { } bodyControl)
            bodyControl.AllowSynchronousIO = true;
        try
        {
            if (await archive.WriteAsync(userId, language == "de", Response.Body, cancellationToken))
                return new EmptyResult();
            Response.Clear();
            Response.Headers.CacheControl = "no-store";
            return Unauthorized(new ApiError("unauthorized", "Authentication is required."));
        }
        catch (S3UnavailableException ex) when (!Response.HasStarted)
        {
            logger.LogWarning(ex, "Could not start the encrypted sync archive");
            Response.Clear();
            Response.Headers.CacheControl = "no-store";
            return StatusCode(503, new ApiError("sync_export_unavailable", "Could not create the encrypted archive. Retry the export."));
        }
        catch (Exception ex) when (Response.HasStarted)
        {
            if (!cancellationToken.IsCancellationRequested)
                logger.LogWarning(ex, "The encrypted sync archive stream ended before completion");
            HttpContext.Abort();
            return new EmptyResult();
        }
    }
}
