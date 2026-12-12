using Microsoft.Extensions.Primitives;
using RelationshipManager.Api.Data;

namespace RelationshipManager.Api.Services;

public sealed class SyncKeyService(ISyncStore syncStore, ISharingStore sharingStore)
{
    public const string HeaderName = "X-Con-Sync-Key";

    public async Task<bool> HasLegacyDataAsync(Guid userId)
    {
        if (await syncStore.HasLiveObjectsAsync(userId))
            return true;
        var sharing = await sharingStore.GetState(userId);
        return sharing.AccountKeys.Count > 0 || !string.IsNullOrEmpty(sharing.Preferences);
    }

    public async Task<bool> CanWriteAsync(Guid userId, StringValues keyIds)
    {
        var registration = await syncStore.GetSyncKeyAsync(userId);
        if (registration is not null)
            return keyIds.Count == 0 ? registration.Legacy : keyIds.Count == 1 && keyIds[0] == registration.KeyId;

        if (keyIds.Count != 0 || !await HasLegacyDataAsync(userId))
            return false;

        // Enrollment may have happened while checking the legacy data. Honor the winning mode.
        return (await syncStore.GetSyncKeyAsync(userId))?.Legacy ?? true;
    }
}
