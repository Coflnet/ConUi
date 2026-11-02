namespace RelationshipManager.Api.Services;

/// <summary>
/// Logs why /health/ready answers 503, at most once per <see cref="Interval"/>, so a pod that stays unready explains
/// itself without logging on every probe. Only exception types and messages are logged, never configuration values.
/// </summary>
public sealed class ReadinessFailureLog
{
    public static readonly TimeSpan Interval = TimeSpan.FromMinutes(1);

    private readonly ILogger<ReadinessFailureLog> _logger;
    private readonly TimeProvider _clock;
    private long _nextLogTicks;

    public ReadinessFailureLog(ILogger<ReadinessFailureLog> logger, TimeProvider clock)
    {
        _logger = logger;
        _clock = clock;
    }

    public void CassandraUnavailable(Exception exception)
    {
        if (!TryClaimLogSlot())
            return;
        _logger.LogWarning("Readiness check failed: Cassandra is unavailable ({Failure})", ExceptionDescription.Describe(exception));
    }

    private bool TryClaimLogSlot()
    {
        var now = _clock.GetUtcNow().UtcTicks;
        var next = Interlocked.Read(ref _nextLogTicks);
        if (now < next)
            return false;
        return Interlocked.CompareExchange(ref _nextLogTicks, now + Interval.Ticks, next) == next;
    }
}

/// <summary>Type and message of an exception and its inner exceptions, without stack traces.</summary>
public static class ExceptionDescription
{
    public static string Describe(Exception exception)
    {
        var parts = new List<string>();
        for (var current = exception; current != null; current = current.InnerException)
            parts.Add($"{current.GetType().Name}: {current.Message}");
        return string.Join(" -> ", parts);
    }
}
