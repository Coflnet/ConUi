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
public sealed class SyncKeyController(ISyncStore syncStore, SyncKeyService keys) : ControllerBase
{
    [HttpGet]
    public async Task<ActionResult<SyncKeyResponse>> Get()
    {
        if (!TryGetUserId(out var userId)) return Unauthorized(MissingUser());

        var registration = await syncStore.GetSyncKeyAsync(userId);
        if (registration is not null)
            return Ok(new SyncKeyResponse("local", registration.KeyId, registration.WrappedKey, registration.Legacy));
        return Ok(new SyncKeyResponse(await keys.HasLegacyDataAsync(userId) ? "legacy" : "empty"));
    }

    [HttpPost]
    public async Task<IActionResult> Register(RegisterSyncKeyRequest request)
    {
        if (!TryGetUserId(out var userId)) return Unauthorized(MissingUser());
        if (!IsKeyId(request.KeyId)) return BadRequest(new ApiError("invalid_key_id", "A valid sync key ID is required."));

        var registration = await syncStore.GetSyncKeyAsync(userId);
        if (registration is null)
        {
            if (await keys.HasLegacyDataAsync(userId) != request.Legacy)
                return Conflict(new ApiError("sync_key_mode_conflict", "The account's sync key mode has changed."));

            if (await syncStore.TryRegisterSyncKeyAsync(userId, request.KeyId, request.Legacy))
                return Ok();
            registration = await syncStore.GetSyncKeyAsync(userId);
        }

        return registration?.KeyId == request.KeyId && registration.Legacy == request.Legacy
            ? Ok()
            : Conflict(KeyConflict());
    }

    [HttpPost("backup")]
    public async Task<IActionResult> SetBackup(StoreSyncKeyBackupRequest request)
    {
        if (!TryGetUserId(out var userId)) return Unauthorized(MissingUser());
        if (!IsKeyId(request.KeyId)) return BadRequest(new ApiError("invalid_key_id", "A valid sync key ID is required."));
        if (request.WrappedKey is { } wrappedKey && !IsWrappedKey(wrappedKey))
            return BadRequest(new ApiError("invalid_wrapped_key", "A valid encrypted key backup is required."));

        return await syncStore.TrySetSyncKeyBackupAsync(userId, request.KeyId, request.WrappedKey)
            ? Ok()
            : Conflict(KeyConflict());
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
}
