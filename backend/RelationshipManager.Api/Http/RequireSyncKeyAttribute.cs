using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.Filters;
using RelationshipManager.Api.Errors;
using RelationshipManager.Api.Services;

namespace RelationshipManager.Api.Http;

[AttributeUsage(AttributeTargets.Method)]
public sealed class RequireSyncKeyAttribute() : TypeFilterAttribute(typeof(RequireSyncKeyFilter));

internal sealed class RequireSyncKeyFilter(SyncKeyService keys) : IAsyncResourceFilter
{
    public async Task OnResourceExecutionAsync(ResourceExecutingContext context, ResourceExecutionDelegate next)
    {
        var http = context.HttpContext;
        if (!Guid.TryParse(http.User.FindFirst("sub")?.Value, out var userId))
            context.Result = new UnauthorizedObjectResult(new ApiError("unauthorized", "Authentication is required."));
        else if (!await keys.CanWriteAsync(userId, http.Request.Headers[SyncKeyService.HeaderName]))
            context.Result = new ConflictObjectResult(new ApiError("sync_key_conflict", "Unlock the account's sync key before writing encrypted data."));
        else
            await next();
    }
}
