using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging.Abstractions;
using RelationshipManager.Api.Controllers;
using RelationshipManager.Api.Data;
using RelationshipManager.Api.Services;
using RelationshipManager.Api.Tests.Fakes;

namespace RelationshipManager.Api.Tests;

/// <summary>
/// Regression: a failing Cassandra connect (e.g. an unreadable PEM key) was cached by the Lazy session and swallowed
/// by /health/ready's bare catch, leaving the pod unready forever with nothing in the logs.
/// </summary>
public class CassandraConnectionFailureLoggingTests
{
    private sealed class Clock : TimeProvider
    {
        public DateTimeOffset Now { get; set; } = DateTimeOffset.UnixEpoch.AddYears(56);
        public override DateTimeOffset GetUtcNow() => Now;
    }

    [Test]
    public void FailingConnect_IsLoggedOnceWithTypeAndMessage()
    {
        var logger = new ListLogger<CassandraConnection>();
        var connection = new CassandraConnection(MissingKeyConfig(), logger);

        Assert.Throws<InvalidOperationException>(() => _ = connection.Session);
        Assert.Throws<InvalidOperationException>(() => _ = connection.Session);

        Assert.That(logger.Messages.Count(m => m.StartsWith("Cassandra connection failed")), Is.EqualTo(1));
        var failure = logger.Messages.Single(m => m.StartsWith("Cassandra connection failed"));
        Assert.That(failure, Does.Contain("InvalidOperationException: CASSANDRA:TLS:CA_CERT_PATH must be set"));
    }

    [Test]
    public async Task Ready_LogsWhyCassandraIsUnavailable()
    {
        var logger = new ListLogger<ReadinessFailureLog>();
        var controller = Controller(new FakeCassandraConnection { Reachable = false }, new ReadinessFailureLog(logger, new Clock()));

        var result = await controller.Ready();

        Assert.That(((ObjectResult)result).StatusCode, Is.EqualTo(StatusCodes.Status503ServiceUnavailable));
        Assert.That(logger.Messages, Has.Some.Contains("InvalidOperationException: Cassandra is unreachable (fake)"));
    }

    [Test]
    public void ReadinessFailureLog_LogsAtMostOncePerInterval()
    {
        var logger = new ListLogger<ReadinessFailureLog>();
        var clock = new Clock();
        var log = new ReadinessFailureLog(logger, clock);
        var failure = new InvalidOperationException("down", new TimeoutException("inner"));

        log.CassandraUnavailable(failure);
        clock.Now += ReadinessFailureLog.Interval - TimeSpan.FromSeconds(1);
        log.CassandraUnavailable(failure);
        Assert.That(logger.Messages, Has.Count.EqualTo(1));
        Assert.That(logger.Messages[0], Does.Contain("InvalidOperationException: down -> TimeoutException: inner"));

        clock.Now += TimeSpan.FromSeconds(1);
        log.CassandraUnavailable(failure);
        Assert.That(logger.Messages, Has.Count.EqualTo(2));
    }

    private static IConfiguration MissingKeyConfig() => new ConfigurationBuilder().AddInMemoryCollection(new Dictionary<string, string?>
    {
        ["CASSANDRA:HOSTS"] = "127.0.0.1",
        ["CASSANDRA:KEYSPACE"] = "con_stories",
        ["CASSANDRA:USER"] = "test-user",
        ["CASSANDRA:PASSWORD"] = "test-only",
        ["CASSANDRA:TLS:SERVER_NAME"] = "sky-client"
    }).Build();

    private static HealthController Controller(ICassandraConnection cassandra, ReadinessFailureLog failureLog)
    {
        var s3 = new S3Service(new ConfigurationBuilder().Build(), NullLogger<S3Service>.Instance);
        return new HealthController(cassandra, s3, new FakeTranscriptionService(), failureLog, new InMemorySyncStore())
        {
            ControllerContext = new ControllerContext { HttpContext = new DefaultHttpContext() }
        };
    }
}
