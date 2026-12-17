using Microsoft.AspNetCore.RateLimiting;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using RelationshipManager.Api.Auth;
using RelationshipManager.Api.Errors;
using RelationshipManager.Api.Http;
using RelationshipManager.Api.Models;
using RelationshipManager.Api.Services;

namespace RelationshipManager.Api.Controllers;

[Authorize]
[ApiController]
[Route("api/sharing")]
[ResponseCache(NoStore = true, Location = ResponseCacheLocation.None)]
public sealed class SharingController(SharingService sharing, SharingFiles files, AuthService auth) : ControllerBase
{
    private string? VerifiedEmail => User.FindFirst(AuthService.VerifiedEmailClaim)?.Value;

    private async Task<IActionResult> Run(Func<Guid, Task<object?>> action)
    {
        if (!Guid.TryParse(User.FindFirst("sub")?.Value, out var actor)) return Unauthorized();
        try
        {
            var result = await action(actor);
            return result is IActionResult response ? response : result == null ? NoContent() : Ok(result);
        }
        catch (S3UnavailableException)
        {
            return StatusCode(503, new ApiError("storage_unavailable", "Shared file storage is unavailable."));
        }
        catch (SharingException error)
        {
            return StatusCode(error.Status, new ApiError(error.Slug, "The sharing request could not be completed."));
        }
    }

    [HttpGet]
    public Task<IActionResult> Shares() => Run(async actor => await sharing.GetShares(actor));

    [HttpPost("preferences")]
    [RequireSyncKey]
    [RequestSizeLimit(275000)]
    public Task<IActionResult> Preferences(SharePreferences request) =>
        Run(async actor => new { Revision = await sharing.Preferences(actor, request) });

    [EnableRateLimiting("share-invitations")]
    [HttpPost("invites")]
    [RequireSyncKey]
    public Task<IActionResult> Invite(CreateShareInvite invite) => Run(async actor =>
    {
        var grant = await sharing.Invite(actor, invite, (await auth.GetUserById(actor))?.Name);
        return new { grant.Id, grant.Permission, grant.Status, grant.Delivery, grant.ExpiresAt,
            grant.PremiumNotice, grant.ExpectedEmail, grant.EmailDeliveryFailed };
    });

    [EnableRateLimiting("share-invitations")]
    [HttpPost("invites/{invite:guid}/email")]
    [RequireSyncKey]
    public Task<IActionResult> SetInviteEmail(Guid invite, SetShareInviteEmail request) =>
        Run(async actor => new { EmailDeliveryFailed = await sharing.SetInviteEmail(actor, invite, request) });

    [EnableRateLimiting("share-invitations")]
    [HttpGet("invites/{invite:guid}")]
    public Task<IActionResult> Preview(Guid invite, [FromQuery] bool identifyOwner = false) =>
        Run(async actor => await sharing.Preview(invite, actor, VerifiedEmail, identifyOwner));

    [EnableRateLimiting("share-invitations")]
    [HttpPost("invites/{invite:guid}/request")]
    [RequireSyncKey]
    public Task<IActionResult> RequestAccess(Guid invite, RequestShareAccess request) => Run(async actor =>
    {
        var user = await auth.GetUserById(actor);
        await sharing.Request(invite, actor, VerifiedEmail, user?.Name, request);
        return null;
    });

    [HttpPost("invites/{invite:guid}/approve")]
    public Task<IActionResult> Approve(Guid invite) => Run(async actor => await sharing.Approve(actor, invite));

    [EnableRateLimiting("share-invitations")]
    [HttpPost("invites/{invite:guid}/rekey")]
    [RequireSyncKey]
    public Task<IActionResult> Rekey(Guid invite, StartShareRotation request) => Run(async actor => await sharing.StartRotation(actor, invite, request));

    [HttpPost("invites/{invite:guid}/finish-rekey")]
    [RequireSyncKey]
    public Task<IActionResult> FinishRekey(Guid invite, CompleteShareRotation request) => Run(async actor => await sharing.CompleteRotation(actor, invite, request));

    [HttpPost("invites/{invite:guid}/retain")]
    [RequireSyncKey]
    public Task<IActionResult> Retain(Guid invite, RetainSharedContributions request) => Run(async actor => await sharing.Retain(actor, invite, request));

    [HttpPost("invites/{invite:guid}/permission")]
    public Task<IActionResult> Permission(Guid invite, ChangeSharePermission request) =>
        Run(async actor => await sharing.Permission(actor, invite, request.Permission));

    [HttpPost("owners/{owner:guid}/invites/{invite:guid}/share-back")]
    public Task<IActionResult> ShareBack(Guid owner, Guid invite) => Run(async actor => await sharing.ShareBack(actor, owner, invite));

    [HttpPost("owners/{owner:guid}/invites/{invite:guid}/revoke")]
    public Task<IActionResult> Revoke(Guid owner, Guid invite) => Run(async actor => await sharing.Revoke(actor, owner, invite));

    [HttpPost("owners/{owner:guid}/invites/{invite:guid}/notice")]
    public Task<IActionResult> Notice(Guid owner, Guid invite, ShareNotice request) =>
        Run(async actor => await sharing.Notice(actor, owner, invite, request.WouldSponsor));

    [HttpGet("records")]
    public Task<IActionResult> Records() => Run(async actor => await sharing.Records(actor));

    [HttpPost("records/updates")]
    [RequestSizeLimit(275000)]
    public Task<IActionResult> Updates(SharedRecordUpdates request) => Run(async actor =>
    {
        var updates = await sharing.RecordUpdates(actor, request);
        return new { updates.Generations, updates.Records };
    });

    [HttpGet("owners/{owner:guid}/records/{record:guid}")]
    public Task<IActionResult> Record(Guid owner, Guid record) => Run(async actor => await sharing.Record(actor, owner, record));

    [HttpPost("owners/{owner:guid}/records")]
    [RequireSyncKey]
    [RequestSizeLimit(1200000)]
    public Task<IActionResult> Write(Guid owner, WriteSharedRecord request) =>
        Run(async actor => new { Revision = await sharing.Write(actor, owner, request, (await auth.GetUserById(actor))?.Name) });

    [HttpPost("files/reserve")]
    public Task<IActionResult> Reserve(ReserveSharedFile file) => Run(async actor => await files.Reserve(actor, file));

    [HttpPost("files/{story:guid}/{upload:guid}/{file:guid}/{chunk:int}")]
    [RequireSyncKey]
    [RequestSizeLimit(SharingFiles.EncryptedChunkLimit)]
    public Task<IActionResult> Upload(Guid story, Guid upload, Guid file, int chunk) => Run(async actor =>
    {
        await files.Put(actor, story, upload, file, chunk, Request.ContentLength, Request.Body);
        return null;
    });

    [HttpGet("owners/{owner:guid}/files/{story:guid}/{upload:guid}/{file:guid}/{chunk:int}")]
    public Task<IActionResult> Download(Guid owner, Guid story, Guid upload, Guid file, int chunk) => Run(async actor =>
        File(await files.Get(actor, owner, story, upload, file, chunk), "application/octet-stream"));
}
