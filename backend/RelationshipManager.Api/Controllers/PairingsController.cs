using System.Buffers;
using System.Buffers.Text;
using System.Security.Cryptography;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.RateLimiting;
using RelationshipManager.Api.Data;
using RelationshipManager.Api.Errors;

namespace RelationshipManager.Api.Controllers;

[ApiController]
[Authorize]
[Route("api/pairings")]
[Consumes("application/json")]
[RequestSizeLimit(32768)]
[ResponseCache(NoStore = true, Location = ResponseCacheLocation.None)]
public sealed class PairingsController(IPairingStore store, TimeProvider clock) : ControllerBase
{
    [EnableRateLimiting("share-invitations")]
    [HttpPost]
    public async Task<IActionResult> Create(CreateRequest request)
    {
        if (!TryGetUserId(out var userId)) return Unauthorized();

        var id = Guid.NewGuid();
        var (senderToken, tokenHash) = NewToken();
        var expiresAt = clock.GetUtcNow().AddMinutes(5);
        var state = new PairingState(userId, expiresAt, tokenHash);
        if (!await store.TryCreateAsync(id, state) || expiresAt <= clock.GetUtcNow()) return Gone();

        return Ok(new { id, senderToken, expiresAt = expiresAt.UtcDateTime });
    }

    [HttpPost("{id:guid}/claim")]
    public Task<IActionResult> Claim(Guid id, ClaimRequest request) => Run(id, async state =>
    {
        if (state.PublicKey is not null) return Conflict();
        if (!TryDecodeCanonical(request.PublicKey, stackalloc byte[32]))
            return BadRequest(new ApiError("invalid_public_key", "A valid pairing public key is required."));

        var (receiverToken, tokenHash) = NewToken();
        var next = state with { PublicKey = request.PublicKey, ReceiverTokenHash = tokenHash };
        return await store.TryChangeAsync(id, state, next) ? Ok(new { receiverToken }) : null;
    });

    [HttpPost("{id:guid}/status")]
    public Task<IActionResult> Status(Guid id, SenderRequest request) => Run(id, state => Task.FromResult<IActionResult?>(
        Matches(request.SenderToken, state.SenderTokenHash) ? Ok(new { state.PublicKey }) : Forbid()));

    [HttpPost("{id:guid}/send")]
    public Task<IActionResult> Send(Guid id, SendRequest request) => Run(id, async state =>
    {
        if (!Matches(request.SenderToken, state.SenderTokenHash)) return Forbid();
        if (state.PublicKey is null) return Conflict();
        if (state.Envelope is not null) return Gone();
        if (!IsEnvelope(request.Envelope))
            return BadRequest(new ApiError("invalid_envelope", "A valid encrypted pairing envelope is required."));

        return await store.TryChangeAsync(id, state, state with { Envelope = request.Envelope }) ? NoContent() : null;
    });

    [HttpPost("{id:guid}/receive")]
    public Task<IActionResult> Receive(Guid id, ReceiveRequest request) => Run(id, async state =>
    {
        if (!Matches(request.ReceiverToken, state.ReceiverTokenHash)) return Forbid();
        if (state.Envelope is null) return Ok(new { state.Envelope });

        return await store.TryChangeAsync(id, state, null) ? Ok(new { state.Envelope }) : null;
    });

    [HttpPost("{id:guid}/cancel")]
    public Task<IActionResult> Cancel(Guid id, SenderRequest request) => Run(id, async state =>
    {
        if (!Matches(request.SenderToken, state.SenderTokenHash)) return Forbid();

        return await store.TryChangeAsync(id, state, null) ? NoContent() : null;
    });

    private async Task<IActionResult> Run(Guid id, Func<PairingState, Task<IActionResult?>> action)
    {
        if (!TryGetUserId(out var userId)) return Unauthorized();

        // A failed compare-and-set means another request advanced or removed this pairing.
        while (true)
        {
            var state = await store.GetAsync(id);
            if (state is null || state.ExpiresAt <= clock.GetUtcNow()) return Gone();
            if (state.Owner != userId) return Forbid();

            var result = await action(state);
            if (result is not null) return state.ExpiresAt <= clock.GetUtcNow() ? Gone() : result;
        }
    }

    private bool TryGetUserId(out Guid userId) => Guid.TryParse(User.FindFirst("sub")?.Value, out userId);

    private IActionResult Gone() => StatusCode(StatusCodes.Status410Gone);

    private static (string Token, string Hash) NewToken()
    {
        var bytes = RandomNumberGenerator.GetBytes(32);
        return (Base64Url.EncodeToString(bytes), Convert.ToHexString(SHA256.HashData(bytes)));
    }

    private static bool Matches(string? token, string? hash)
    {
        Span<byte> bytes = stackalloc byte[32];
        return hash is not null && TryDecodeCanonical(token, bytes) &&
            CryptographicOperations.FixedTimeEquals(SHA256.HashData(bytes), Convert.FromHexString(hash));
    }

    private static bool TryDecodeCanonical(string? value, Span<byte> bytes) => value is { Length: 43 } &&
        Base64Url.DecodeFromChars(value, bytes, out _, out var length) == OperationStatus.Done && length == bytes.Length &&
        Base64Url.EncodeToString(bytes) == value;

    private static bool IsEnvelope(string? value)
    {
        if (value is null || value.Length > 4096 || value.AsSpan().IndexOfAny(" \t\r\n") >= 0) return false;
        // AES-GCM uses a 12-byte nonce and 16-byte authentication tag in addition to the ciphertext.
        return Convert.TryFromBase64String(value, stackalloc byte[3072], out var length) && length > 28;
    }

    public sealed class CreateRequest;

    public sealed class ClaimRequest
    {
        public string? PublicKey { get; set; }
    }

    public class SenderRequest
    {
        public string? SenderToken { get; set; }
    }

    public sealed class SendRequest : SenderRequest
    {
        public string? Envelope { get; set; }
    }

    public sealed class ReceiveRequest
    {
        public string? ReceiverToken { get; set; }
    }
}
