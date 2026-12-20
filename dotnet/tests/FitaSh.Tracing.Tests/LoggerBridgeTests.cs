using System;
using System.Collections;
using System.Collections.Generic;
using System.Linq;
using FitaSh.Extensions.Logging;
using FitaSh.Internal;
using FitaSh.Tests;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Xunit;

namespace FitaSh.Tracing.Tests;

/// <summary>The <c>ILogger</c> bridge without ASP.NET Core: the levels, the scope, the event and what cannot
/// be read.</summary>
[Collection("bridge")]
public sealed class LoggerBridge : IDisposable
{
    private readonly FakeIngest _ingest = new();

    public LoggerBridge() => Fita.Init(new FitaOptions
    {
        Key = Tracing.TestKey,
        Host = _ingest.Url,
        Env = "staging",
        CaptureUnhandled = false,
        FlushOnExit = false,
    });

    private sealed class Broken
    {
        public string Name { get; } = "x";

        public override string ToString() => throw new InvalidOperationException("no text");
    }

    private sealed class BrokenScope : IEnumerable<KeyValuePair<string, object?>>
    {
        public IEnumerator<KeyValuePair<string, object?>> GetEnumerator()
        {
            yield return new("shop", "x");
            throw new InvalidOperationException("scope");
        }

        IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
    }

    private List<IReadOnlyDictionary<string, object?>> Logs()
    {
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(3)));
        return _ingest.Items("/v1/logs");
    }

    private static ILogger Logger(ServiceProvider services) => services.GetRequiredService<ILoggerFactory>().CreateLogger("app");

    private static ServiceProvider Services() => new ServiceCollection()
        .AddLogging(b => b.ClearProviders().SetMinimumLevel(LogLevel.Trace).AddFita().AddFita())
        .BuildServiceProvider();

    private sealed record Login(string User, string Password);

    [Fact]
    public void the_password_of_an_object_in_the_message_does_not_leave()
    {
        var someone = new Login("ana", "s3cret");
        using var services = Services();
        var logger = Logger(services);
        logger.LogInformation("login {Login}", someone);
#pragma warning disable CA2253, CA2254 // the hole without a name and the text built by hand are the cases this test covers
        logger.LogInformation("login {0}", someone);
        logger.LogInformation("login " + System.Text.Json.JsonSerializer.Serialize(someone).Replace("{", "{{", StringComparison.Ordinal).Replace("}", "}}", StringComparison.Ordinal));
#pragma warning restore CA2253, CA2254
        logger.Log(LogLevel.Information, default, someone, new InvalidOperationException("failed " + someone), (state, _) => "login " + state);
        logger.LogInformation("{Headers}", new Microsoft.AspNetCore.Http.HeaderDictionary { ["Cookie"] = "session=s3cret", ["Accept"] = "text/html" });
        var logs = Logs();
        Assert.Equal(5, logs.Count);
        Assert.Contains(logs, l => (string)l["message"]! == "login Login { User = ana, Password = [redacted] }");
        Assert.Contains(logs, l => (string)l["message"]! == "{\"Cookie\":\"[redacted]\",\"Accept\":[\"text/html\"]}");
        Assert.All(_ingest.At("/v1/logs"), r => Assert.DoesNotContain("s3cret", r.Body));
    }

    [Fact]
    public void each_level_and_the_event_and_the_scope_go_and_twice_is_once()
    {
        using var services = Services();
        var log = Logger(services);
        using (log.BeginScope(new Dictionary<string, object?> { ["shop"] = "x" }))
        using (log.BeginScope("a text has no fields"))
        {
            log.LogTrace("t");
            log.LogInformation(new EventId(7, "Charged"), "i");
            log.LogWarning("w");
        }
        log.LogCritical(new InvalidOperationException("end"), "c");
        log.Log(LogLevel.None, "does not go");
        var logs = Logs();
        Assert.Equal(["debug", "info", "warn", "error"], logs.Select(l => (string)l["level"]!));
        Assert.Equal((7L, "Charged", "x"), (logs[1]["event_id"], logs[1]["event_name"], logs[1]["shop"]));
        Assert.False(logs[3].ContainsKey("shop"));
        Assert.Equal("end", ((IReadOnlyDictionary<string, object?>)logs[3]["error"]!)["message"]);
    }

    [Fact]
    public void an_object_whose_text_throws_does_not_hide_the_log()
    {
        using var services = Services();
        Logger(services).LogInformation("customer {Customer} order {Order}", new Broken(), 7);
        var log = Assert.Single(Logs());
        Assert.Equal("customer {\"Name\":\"x\"} order 7", log["message"]);
        Assert.Equal(7L, log["Order"]);
    }

    [Fact]
    public void a_format_the_value_refuses_does_not_hide_the_log_nor_show_the_secret()
    {
        using var services = Services();
        Logger(services).LogInformation("order {Id:format} with {Password}", Guid.Empty, "abc123");
        Assert.Equal("order 00000000-0000-0000-0000-000000000000 with [redacted]", Assert.Single(Logs())["message"]);
        Assert.DoesNotContain("abc123", _ingest.At("/v1/logs")[0].Body);
    }

    [Fact]
    public void a_message_that_throws_without_a_template_still_goes_with_the_level_and_the_error()
    {
        using var services = Services();
        Logger(services).Log(LogLevel.Error, default, 1, new InvalidOperationException("x"), (_, _) => throw new InvalidOperationException("formatter"));
        var log = Assert.Single(Logs());
        Assert.Equal(("error", ""), (log["level"], log["message"]));
        Assert.True(log.ContainsKey("error"));
    }

    [Fact]
    public void a_scope_that_throws_does_not_hide_the_log()
    {
        using var services = Services();
        var log = Logger(services);
        using (log.BeginScope(new BrokenScope())) log.LogInformation("order {Order}", 7);
        var sent = Assert.Single(Logs());
        Assert.Equal(("order 7", "x", 7L), (sent["message"], sent["shop"], sent["Order"]));
    }

    [Fact]
    public void without_dependency_injection_the_factory_takes_the_bridge()
    {
        using (var factory = new LoggerFactory())
        {
            factory.AddFita();
            factory.CreateLogger("loose").LogInformation("from the factory");
        }
        Assert.Equal("loose", Assert.Single(Logs())["logger"]);
    }

    public void Dispose()
    {
        Fita.Close(TimeSpan.FromMilliseconds(500));
        Fita.Reopen();
        _ingest.Dispose();
        Bridge.Tracing = null;
    }
}
