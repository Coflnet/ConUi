using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using RelationshipManager.Api.Data;
using RelationshipManager.Api.Errors;
using RelationshipManager.Api.Models;
using RelationshipManager.Api.Services;

namespace RelationshipManager.Api.Controllers;

[ApiController]
[Route("api/sync/key")]
[Authorize]
[ResponseCache(NoStore = true, Location = ResponseCacheLocation.None)]
public sealed class SyncKeyController(ISyncStore syncStore, SyncKeyService keys, SyncArchiveService archive,
    IS3Service storage, ISharingStore sharingStore, ILogger<SyncKeyController> logger) : ControllerBase
{
    [HttpGet]
    public async Task<ActionResult<SyncKeyResponse>> Get()
    {
        if (!TryGetUserId(out var userId)) return Unauthorized(MissingUser());

        var registration = await syncStore.GetSyncKeyAsync(userId);
        if (registration is not null)
            return Ok(new SyncKeyResponse("local", registration.KeyId, registration.WrappedKey, registration.Legacy,
                ResetPending: registration.Reset?.PreviousNamespaceId is not null));
        return Ok(new SyncKeyResponse(await keys.HasLegacyDataAsync(userId) ? "legacy" : "empty"));
    }

    [HttpPost]
    public async Task<IActionResult> Register(RegisterSyncKeyRequest request)
    {
        if (!TryGetUserId(out var userId)) return Unauthorized(MissingUser());
        if (!IsKeyId(request.KeyId)) return BadRequest(new ApiError("invalid_key_id", "A valid sync key ID is required."));

        await using var mutation = await keys.AcquireWriteLockAsync(userId, HttpContext.RequestAborted);
        if (mutation is null) return SyncBusy();
        var registration = await syncStore.GetSyncKeyAsync(userId);
        if (registration is null)
        {
            if (await keys.HasLegacyDataAsync(userId) != request.Legacy)
                return Conflict(new ApiError("sync_key_mode_conflict", "The account's sync key mode has changed."));

            if (await syncStore.TryRegisterSyncKeyAsync(userId, request.KeyId, request.Legacy))
                return Ok();
            registration = await syncStore.GetSyncKeyAsync(userId);
        }

        return registration?.KeyId == request.KeyId && registration.Legacy == request.Legacy &&
            registration.Reset?.PreviousNamespaceId is null
            ? Ok()
            : Conflict(KeyConflict());
    }

    [HttpPost("backup")]
    public async Task<IActionResult> SetBackup(StoreSyncKeyBackupRequest request)
    {
        if (!TryGetUserId(out var userId)) return Unauthorized(MissingUser());
        if (!IsKeyId(request.KeyId)) return BadRequest(new ApiError("invalid_key_id", "A valid sync key ID is required."));
        if ((request.WrappedKey is { } wrappedKey && !IsWrappedKey(wrappedKey)) ||
            (request.ExpectedWrappedKey is { } expected && !IsWrappedKey(expected)) ||
            (request.RequireEmpty && request.ExpectedWrappedKey is not null))
            return BadRequest(new ApiError("invalid_wrapped_key", "A valid encrypted key backup is required."));

        await using var mutation = await keys.AcquireWriteLockAsync(userId, HttpContext.RequestAborted);
        if (mutation is null) return SyncBusy();
        return await syncStore.TrySetSyncKeyBackupAsync(userId, request.KeyId, request.WrappedKey,
            request.ExpectedWrappedKey, request.RequireEmpty)
            ? Ok()
            : Conflict(KeyConflict());
    }

    [HttpPost("reset")]
    public async Task<IActionResult> Reset(ResetSyncKeyRequest request)
    {
        if (!TryGetUserId(out var userId)) return Unauthorized(MissingUser());
        if (!IsKeyId(request.KeyId) || request.ExpectedKeyId is { } expected && !IsKeyId(expected))
            return BadRequest(new ApiError("invalid_key_id", "A valid sync key ID is required."));

        var cancellation = HttpContext.RequestAborted;
        await using var mutation = await keys.AcquireWriteLockAsync(userId, cancellation);
        if (mutation is null) return SyncBusy();
        var current = await syncStore.GetSyncKeyAsync(userId);
        var reset = current?.Reset;

        try
        {
            if (reset is not null && current!.KeyId == request.KeyId &&
                (request.ExpectedKeyId == current.KeyId || request.ExpectedKeyId == reset.PreviousKeyId))
            {
                if (reset.PreviousNamespaceId is null) return Ok();
            }
            else
            {
                if (current?.KeyId != request.ExpectedKeyId || current?.KeyId == request.KeyId ||
                    reset?.PreviousNamespaceId is not null)
                    return Conflict(KeyConflict());
                if (string.IsNullOrEmpty(request.ExportReceipt))
                    return BadRequest(new ApiError("sync_archive_required", "Export the cloud archive before resetting."));
                if (!await archive.MatchesReceiptAsync(userId, request.ExportReceipt, cancellation))
                    return Conflict(new ApiError("sync_archive_stale", "The cloud data has changed. Export a fresh archive before resetting."));
                // Sharing envelopes are protected by the old key and cannot be rewrapped without it.
                var sharing = await sharingStore.GetState(userId);
                if (sharing.AccountKeys.Count > 0 || sharing.Records.Values.Any(record => !record.Deleted))
                    return Conflict(new ApiError("sync_sharing_key_required", "Recover the existing sync key to keep shared stories accessible."));
                if (!await mutation.StillHeldAsync()) return SyncBusy();

                reset = new SyncVaultReset(Guid.NewGuid(), current?.NamespaceId ?? userId, current?.KeyId,
                    sharing.PreferencesRevision);
                if (!await syncStore.TryStartSyncResetAsync(userId, current, request.KeyId, reset))
                    return Conflict(KeyConflict());
                current = new SyncKeyRegistration(request.KeyId, Legacy: false, Reset: reset);
            }

            var oldNamespace = reset.PreviousNamespaceId!.Value;
            if (!await ClearPreferencesAsync(userId, reset.PreviousPreferencesRevision)) return SyncBusy();
            await syncStore.DeleteVaultAsync(oldNamespace, preserveQuota: oldNamespace == userId);
            await storage.DeleteSyncObjectsAsync($"{oldNamespace}/", cancellation);
            if (!await mutation.StillHeldAsync()) return SyncBusy();
            if (!await syncStore.TryFinishSyncResetAsync(userId, current!)) return Conflict(KeyConflict());
            logger.LogInformation("Reset sync vault for account {UserId}", userId);
            return Ok();
        }
        catch (S3UnavailableException)
        {
            return StatusCode(503, new ApiError("storage_unavailable", "Blob storage is not available right now."));
        }
    }

    private async Task<bool> ClearPreferencesAsync(Guid userId, long previousRevision)
    {
        for (var attempt = 0; attempt < 8; attempt++)
        {
            var state = await sharingStore.GetState(userId);
            if (state.PreferencesRevision != previousRevision) return true;
            state.Preferences = null;
            state.PreferencesRevision++;
            state.Generation++;
            if (await sharingStore.TrySave(userId, state)) return true;
        }
        return false;
    }

    private bool TryGetUserId(out Guid userId) => Guid.TryParse(User.FindFirst("sub")?.Value, out userId);

    private static bool IsKeyId(string? value) => value is { Length: 64 } &&
        value.All(c => c is >= '0' and <= '9' or >= 'a' and <= 'f');

    private static bool IsWrappedKey(string value)
    {
        const string prefix = "con:v1:";
        if (value.Length > 4096 || !value.StartsWith(prefix, StringComparison.Ordinal))
            return false;
        var encoded = value.AsSpan(prefix.Length);
        Span<byte> decoded = stackalloc byte[3072];
        // The nonce and authentication tag occupy 28 bytes before counting the ciphertext.
        return encoded.IndexOfAny(" \t\r\n") < 0 &&
            Convert.TryFromBase64Chars(encoded, decoded, out var length) && length > 28;
    }

    private static ApiError MissingUser() => new("unauthorized", "Authentication is required.");
    private static ApiError KeyConflict() => new("sync_key_conflict", "The account has a different sync key registration.");
    private ObjectResult SyncBusy() => StatusCode(503, new ApiError("sync_busy", "Another sync change is in progress. Try again."));
}
