using Microsoft.Extensions.Primitives;
using RelationshipManager.Api.Data;

namespace RelationshipManager.Api.Services;

public sealed class SyncKeyService(ISyncStore syncStore, ISharingStore sharingStore, ILogger<SyncKeyService>? logger = null)
{
    public const string HeaderName = "X-Con-Sync-Key";

    public async Task<bool> HasLegacyDataAsync(Guid userId)
    {
        if (await syncStore.HasLiveObjectsAsync(userId))
            return true;
        var sharing = await sharingStore.GetState(userId);
        return sharing.AccountKeys.Count > 0 || !string.IsNullOrEmpty(sharing.Preferences);
    }

    public async Task<bool> CanWriteAsync(Guid userId, StringValues keyIds) =>
        await GetNamespaceAsync(userId, keyIds, write: true) is not null;

    public async Task<Guid?> GetNamespaceAsync(Guid userId, StringValues keyIds, bool write, bool allowUnkeyedAfterReset = false)
    {
        var registration = await syncStore.GetSyncKeyAsync(userId);
        if (registration is null && write)
        {
            if (keyIds.Count != 0 || !await HasLegacyDataAsync(userId))
                return null;

            // Enrollment may have happened while checking the legacy data. Honor the winning mode.
            registration = await syncStore.GetSyncKeyAsync(userId);
        }

        if (registration is null && !write) return userId;
        if (registration?.Reset?.PreviousNamespaceId is not null)
            return null;
        var matches = keyIds.Count == 1 && keyIds[0] == registration?.KeyId;
        var allowsUnkeyed = registration is null || registration.Legacy ||
            !write && (registration.NamespaceId is null || allowUnkeyedAfterReset);
        return matches || keyIds.Count == 0 && allowsUnkeyed ? registration?.NamespaceId ?? userId : null;
    }

    public async Task<WriteLock?> AcquireWriteLockAsync(Guid userId, CancellationToken cancellationToken)
    {
        var token = Guid.NewGuid();
        var started = TimeProvider.System.GetTimestamp();
        do
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (await syncStore.TryAcquireSyncWriteLockAsync(userId, token))
                return new WriteLock(syncStore, userId, token, logger);
            await Task.Delay(Random.Shared.Next(40, 100), cancellationToken);
        } while (TimeProvider.System.GetElapsedTime(started) < TimeSpan.FromSeconds(2));
        return null;
    }

    public sealed class WriteLock : IAsyncDisposable
    {
        private readonly ISyncStore _store;
        private readonly Guid _userId;
        private readonly Guid _token;
        private readonly ILogger? _logger;
        private readonly CancellationTokenSource _stop = new();
        private readonly Task _renewal;
        private volatile bool _lost;

        internal WriteLock(ISyncStore store, Guid userId, Guid token, ILogger? logger)
        {
            _store = store;
            _userId = userId;
            _token = token;
            _logger = logger;
            _renewal = RenewAsync();
        }

        public async Task<bool> StillHeldAsync() =>
            !_lost && await _store.RenewSyncWriteLockAsync(_userId, _token);

        private async Task RenewAsync()
        {
            try
            {
                using var timer = new PeriodicTimer(TimeSpan.FromSeconds(30));
                while (await timer.WaitForNextTickAsync(_stop.Token))
                {
                    if (await StillHeldAsync()) continue;
                    _lost = true;
                    return;
                }
            }
            catch (OperationCanceledException) when (_stop.IsCancellationRequested) { }
            catch (Exception ex)
            {
                _lost = true;
                _logger?.LogWarning(ex, "Unable to renew sync mutation lock");
            }
        }

        public async ValueTask DisposeAsync()
        {
            await _stop.CancelAsync();
            await _renewal;
            _stop.Dispose();
            try { await _store.ReleaseSyncWriteLockAsync(_userId, _token); }
            catch (Exception ex) { _logger?.LogWarning(ex, "Unable to release sync mutation lock before it expires"); }
        }
    }
}
