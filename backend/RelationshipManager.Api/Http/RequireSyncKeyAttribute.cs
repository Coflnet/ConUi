using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.Filters;
using RelationshipManager.Api.Errors;
using RelationshipManager.Api.Services;

namespace RelationshipManager.Api.Http;

[AttributeUsage(AttributeTargets.Method)]
public sealed class RequireSyncKeyAttribute : TypeFilterAttribute
{
    public RequireSyncKeyAttribute() : base(typeof(RequireSyncKeyFilter))
        => Arguments = [true, false];
}

[AttributeUsage(AttributeTargets.Method)]
public sealed class ReadSyncKeyAttribute : TypeFilterAttribute
{
    public ReadSyncKeyAttribute(bool allowUnkeyedAfterReset = false) : base(typeof(RequireSyncKeyFilter))
        => Arguments = [false, allowUnkeyedAfterReset];
}

internal sealed class RequireSyncKeyFilter(SyncKeyService keys, bool write, bool allowUnkeyedAfterReset) : IAsyncResourceFilter, IAsyncResultFilter
{
    public static readonly object Namespace = new();
    private SyncKeyService.WriteLock? _mutation;

    private static ObjectResult Busy() =>
        new(new ApiError("sync_busy", "Another sync change is in progress. Try again.")) { StatusCode = 503 };

    public async Task OnResultExecutionAsync(ResultExecutingContext context, ResultExecutionDelegate next)
    {
        // A slow upload may have lost its lease and written to a retired namespace.
        if (_mutation is not null && !await _mutation.StillHeldAsync()) context.Result = Busy();
        await next();
    }

    public async Task OnResourceExecutionAsync(ResourceExecutingContext context, ResourceExecutionDelegate next)
    {
        var http = context.HttpContext;
        if (!Guid.TryParse(http.User.FindFirst("sub")?.Value, out var userId))
        {
            context.Result = new UnauthorizedObjectResult(new ApiError("unauthorized", "Authentication is required."));
            return;
        }

        await using var mutation = write ? await keys.AcquireWriteLockAsync(userId, http.RequestAborted) : null;
        if (write && mutation is null)
        {
            context.Result = Busy();
            return;
        }

        var namespaceId = await keys.GetNamespaceAsync(userId, http.Request.Headers[SyncKeyService.HeaderName], write, allowUnkeyedAfterReset);
        if (namespaceId is null)
        {
            context.Result = new ConflictObjectResult(new ApiError("sync_key_conflict", "Unlock the account's current sync key."));
            return;
        }

        _mutation = mutation;
        http.Items[Namespace] = namespaceId;
        await next();
    }
}
