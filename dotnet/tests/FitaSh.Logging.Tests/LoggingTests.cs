using System;
using System.Collections.Generic;
using System.Linq;
using FitaSh.NLog;
using FitaSh.Tests;
using NLog;
using NLog.Config;
using Serilog;
using Serilog.Context;
using Serilog.Events;
using Xunit;

namespace FitaSh.Logging.Tests;

// the SDK has a single global client: the tests here do not run at the same time
[CollectionDefinition("global", DisableParallelization = true)]
public sealed class Global;

[Collection("global")]
public abstract class GlobalClient : IDisposable
{
    protected readonly FakeIngest Ingest = new();

    protected GlobalClient()
    {
        Fita.Init(new FitaOptions
        {
            Key = "fita_br_sec_test1234567890",
            Host = Ingest.Url,
            Service = "logs",
            Env = "staging",
            CaptureUnhandled = false,
            FlushOnExit = false,
            Redact = { Fields = { "inner_order" } },
        });
    }

    protected List<IReadOnlyDictionary<string, object?>> Logs()
    {
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(3)));
        return Ingest.Items("/v1/logs");
    }

    public void Dispose()
    {
        Fita.Close(TimeSpan.FromMilliseconds(500));
        Fita.Reopen();
        Ingest.Dispose();
        GC.SuppressFinalize(this);
    }
}

/// <summary>The SDK's options in a structured log: the real Serilog and NLog read every property.</summary>
public sealed class KeyInLogs : GlobalClient
{
    private const string Secret = "SECRET1234567890";

    private static FitaOptions Options => new() { Key = "fita_br_sec_" + Secret, Service = "shop" };

    [Fact]
    public void destructuring_the_options_in_serilog_and_in_nlog_does_not_show_the_key()
    {
        var text = new System.IO.StringWriter();
        var console = new TextSink(text);
        using (var log = new LoggerConfiguration().WriteTo.Sink(console).WriteTo.Fita().CreateLogger()) log.Information("started with {@Options}", Options);

        var config = new LoggingConfiguration();
        var memory = new global::NLog.Targets.MemoryTarget { Layout = "${message}" };
        config.AddRuleForAllLevels(memory);
        config.AddRuleForAllLevels(new FitaTarget());
        using (var factory = new LogFactory { Configuration = config }) factory.GetLogger("app").Info("started in nlog with {@Options}", Options);

        Assert.Contains("shop", text.ToString());
        Assert.DoesNotContain(Secret, text.ToString());
        Assert.Contains("shop", string.Join("\n", memory.Logs));
        Assert.DoesNotContain(Secret, string.Join("\n", memory.Logs));
        Assert.Equal(2, Logs().Count);
        Assert.All(Ingest.At("/v1/logs"), r => Assert.DoesNotContain(Secret, r.Body));
    }

    private sealed class TextSink(System.IO.TextWriter output) : global::Serilog.Core.ILogEventSink
    {
        public void Emit(LogEvent logEvent) => output.WriteLine(logEvent.RenderMessage(System.Globalization.CultureInfo.InvariantCulture));
    }
}

/// <summary>An app object in place of the message, in a hole without a name and in a text already
/// built.</summary>
public sealed class ObjectsInMessages : GlobalClient
{
    private const string Secret = "s3cret";

    private sealed record Login(string User, string Password);

    [Fact]
    public void the_password_of_an_object_does_not_leave_by_serilog_nor_by_nlog()
    {
        var someone = new Login("ana", Secret);
        using (var log = new LoggerConfiguration().WriteTo.Fita().CreateLogger())
        {
            log.Information("{Login}", someone);
            log.Information("{0}", someone);
            log.Information("login " + someone);
            log.Information(new InvalidOperationException("failed " + someone), "{@Login}", someone);
            log.Information("{Body}", "{\"password\":\"" + Secret + "\"}");
            log.Information("{Pairs}", new Dictionary<string, string> { ["password"] = Secret });
        }
        var config = new LoggingConfiguration();
        config.AddRuleForAllLevels(new FitaTarget());
        using (var factory = new LogFactory { Configuration = config })
        {
            var nlog = factory.GetLogger("app");
            nlog.Info(someone);
            nlog.Info("{0}", someone);
            nlog.Info("{Login}", someone);
            nlog.Info($"login {someone}");
            nlog.Error(new InvalidOperationException("failed " + someone));
            nlog.Info(System.Globalization.CultureInfo.InvariantCulture, new { Password = Secret });
        }
        var logs = Logs();
        Assert.Equal(12, logs.Count);
        Assert.Equal(2, logs.Count(l => (string)l["message"]! == "login Login { User = ana, Password = [redacted] }"));
        Assert.All(Ingest.At("/v1/logs"), r => Assert.DoesNotContain(Secret, r.Body));
    }
}

public sealed class SerilogSink : GlobalClient
{
    private sealed record Customer(string Name, string Password);

    [Fact]
    public void the_events_go_with_the_message_the_properties_the_source_and_the_user()
    {
        using (var log = new LoggerConfiguration().MinimumLevel.Debug().Enrich.FromLogContext().WriteTo.Fita().CreateLogger())
        {
            using (Fita.WithUser("u_4932"))
            using (LogContext.PushProperty("Shop", "x"))
            {
                log.ForContext<SerilogSink>().Information("order {Order} confirmed for {@Customer}", 88231, new Customer("Ana", "secret-123"));
            }
            log.Debug("detail {Items} {InnerOrder}", new[] { 1, 2 }, "x-77");
            log.Warning("warning");
            log.Error(new InvalidOperationException("gateway down"), "failed {Order}", 7);
            log.Fatal("end");
        }
        var logs = Logs();
        var first = logs.Single(l => ((string)l["message"]!).StartsWith("order 88231 confirmed", StringComparison.Ordinal));
        Assert.Equal("info", first["level"]);
        Assert.Equal(88231L, first["Order"]);
        Assert.Equal("x", first["Shop"]);
        Assert.Equal("u_4932", first["user_id"]);
        Assert.Equal(typeof(SerilogSink).FullName, first["logger"]);
        Assert.Equal("[redacted]", ((IReadOnlyDictionary<string, object?>)first["Customer"]!)["Password"]);
        var detail = logs.Single(l => (string?)l["level"] == "debug");
        Assert.Equal(new List<object?> { 1L, 2L }, detail["Items"]);
        Assert.Equal("[redacted]", detail["InnerOrder"]);
        Assert.Equal(["debug", "info", "warn", "error", "error"], logs.Select(l => (string)l["level"]!).Order(Comparer<string>.Create((a, b) => Rank(a).CompareTo(Rank(b)))));
        var failed = logs.Single(l => (string?)l["message"] == "failed 7");
        Assert.Equal("gateway down", ((IReadOnlyDictionary<string, object?>)failed["error"]!)["message"]);
        Assert.Equal("order 88231 confirmed for {\"Name\":\"Ana\",\"Password\":\"[redacted]\"}", first["message"]);
        Assert.DoesNotContain("secret-123", string.Join("\n", Ingest.All().Select(r => r.Body)));
        // a log with an error is a log: the error event only comes from Fita.CaptureError and from the
        // unhandled one
        Assert.Empty(Ingest.Events());
    }

    private static int Rank(string level) => Array.IndexOf(["debug", "info", "warn", "error"], level);

    [Fact]
    public void the_sinks_minimum_level_is_respected()
    {
        using (var log = new LoggerConfiguration().MinimumLevel.Debug().WriteTo.Fita(LogEventLevel.Warning).CreateLogger())
        {
            log.Information("stays");
            log.Warning("goes");
        }
        Assert.Equal(["goes"], Logs().Select(l => (string)l["message"]!));
    }

    [Fact]
    public void before_init_nothing_leaves_and_nothing_breaks()
    {
        Fita.Close(TimeSpan.Zero);
        using (var log = new LoggerConfiguration().WriteTo.Fita().CreateLogger()) log.Information("without the SDK");
        Fita.Flush(TimeSpan.FromMilliseconds(200));
        Assert.Empty(Ingest.At("/v1/logs"));
    }
}

public sealed class NLogTarget : GlobalClient
{
    private sealed record Customer(string Name, string Password);

    private static LogFactory Factory(Action<LoggingConfiguration> rules)
    {
        var factory = new LogFactory();
        var config = new LoggingConfiguration(factory);
        rules(config);
        factory.Configuration = config;
        return factory;
    }

    [Fact]
    public void the_logs_go_with_the_message_the_properties_the_scope_the_logger_and_the_user()
    {
        using (var factory = Factory(c => c.AddRuleForAllLevels(new FitaTarget())))
        {
            var log = factory.GetLogger("app.orders");
            using (Fita.WithUser("u_4932"))
            using (ScopeContext.PushProperty("Shop", "x"))
            {
                log.Info("order {Order} confirmed {InnerOrder}", 88231, "x-77");
                log.Info("login of {User} with {Password} and {@Customer}", "ana", "abc123", new Customer("Ana", "secret-123"));
            }
            log.Trace("trace");
            log.Debug("detail");
            log.Warn("warning");
            log.Error(new InvalidOperationException("gateway down"), "failed {Order}", 7);
            log.Fatal("end");
        }
        var logs = Logs();
        var first = logs.Single(l => (string?)l["message"] == "order 88231 confirmed [redacted]");
        Assert.Equal("info", first["level"]);
        Assert.Equal(88231L, first["Order"]);
        Assert.Equal("x", first["Shop"]);
        Assert.Equal("u_4932", first["user_id"]);
        Assert.Equal("app.orders", first["logger"]);
        Assert.Equal("[redacted]", first["InnerOrder"]);
        // NLog 5 puts the text between quotes; 6 does not
        var quote = typeof(LogEventInfo).Assembly.GetName().Version!.Major < 6 ? "\"" : "";
        Assert.Equal("login of " + quote + "ana" + quote + " with [redacted] and {\"Name\":\"Ana\",\"Password\":\"[redacted]\"}", logs.Single(l => ((string)l["message"]!).StartsWith("login", StringComparison.Ordinal))["message"]);
        Assert.DoesNotContain("abc123", string.Join("\n", Ingest.All().Select(r => r.Body)));
        Assert.DoesNotContain("secret-123", string.Join("\n", Ingest.All().Select(r => r.Body)));
        Assert.Equal(["debug", "debug", "warn", "error", "error"], logs.Where(l => l != first && (string?)l["level"] != "info").Select(l => (string)l["level"]!));
        var failed = logs.Single(l => (string?)l["message"] == "failed 7");
        Assert.Equal("gateway down", ((IReadOnlyDictionary<string, object?>)failed["error"]!)["message"]);
        Assert.Empty(Ingest.Events());
    }

    [Fact]
    public void the_target_works_from_the_nlog_config_by_its_type_name()
    {
        const string Xml = """
            <nlog>
              <extensions><add assembly="FitaSh.NLog" /></extensions>
              <targets><target name="fita" type="Fita" /></targets>
              <rules><logger name="*" minlevel="Warn" writeTo="fita" /></rules>
            </nlog>
            """;
        using (var factory = new LogFactory())
        {
            factory.Configuration = XmlLoggingConfiguration.CreateFromXmlString(Xml, factory);
            var log = factory.GetLogger("app");
            log.Info("stays");
            log.Warn("goes");
        }
        Assert.Equal(["goes"], Logs().Select(l => (string)l["message"]!));
    }
}
