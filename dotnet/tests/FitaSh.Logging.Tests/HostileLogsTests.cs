using System;
using System.Collections.Generic;
using System.Linq;
using FitaSh.NLog;
using FitaSh.Serilog;
using NLog;
using NLog.Config;
using Serilog;
using Serilog.Events;
using Serilog.Parsing;
using Xunit;

namespace FitaSh.Logging.Tests;

/// <summary>What a logging library sends and cannot be read: the log goes, without the bad piece.</summary>
public sealed class HostileLogs : GlobalClient
{
    private sealed class Broken : IFormattable
    {
        public string ToString(string? format, IFormatProvider? formatProvider) => throw new InvalidOperationException("no text");

        public override string ToString() => throw new InvalidOperationException("no text");
    }

    [Fact]
    public void in_serilog_a_format_the_value_refuses_does_not_hide_the_log_nor_show_the_secret()
    {
        using (var log = new LoggerConfiguration().WriteTo.Fita().CreateLogger())
        {
            log.Information("order {Id:format} confirmed", Guid.Empty);
            log.Information("order {Id:format} with {Password}", Guid.Empty, "abc123");
        }
        var logs = Logs();
        Assert.Equal(["order {Id:format} confirmed", "order 00000000-0000-0000-0000-000000000000 with [redacted]"], logs.Select(l => (string)l["message"]!));
        Assert.All(logs, l => Assert.Equal("00000000-0000-0000-0000-000000000000", l["Id"]));
        Assert.DoesNotContain("abc123", string.Join("\n", Ingest.All().Select(r => r.Body)));
    }

    [Fact]
    public void every_form_of_serilog_value_becomes_a_field()
    {
        LogEventPropertyValue deep = new ScalarValue("bottom");
        for (var i = 0; i < 12; i++) deep = new SequenceValue([deep]);
        var map = new DictionaryValue([new(new ScalarValue(1), new ScalarValue("one")), new(new ScalarValue(null), new ScalarValue("null"))]);
        var sink = new FitaSink();
        sink.Emit(new LogEvent(
            DateTimeOffset.UtcNow,
            LogEventLevel.Verbose,
            null,
            new MessageTemplate("values", [new TextToken("values")]),
            [new("map", map), new("bottom", deep), new("nothing", new ScalarValue(null)), new("SourceContext", new ScalarValue(7))]));
        sink.Emit(null!);
        var log = Assert.Single(Logs());
        Assert.Equal("debug", log["level"]);
        Assert.Equal(new Dictionary<string, object?> { ["1"] = "one", [""] = "null" }, log["map"]);
        Assert.Contains("[depth]", Ingest.At("/v1/logs")[0].Body);
        // a SourceContext that is not text is a field like any other
        Assert.Equal(7L, log["SourceContext"]);
        Assert.False(log.ContainsKey("logger"));
    }

    [Fact]
    public void an_nlog_event_without_a_level_does_not_go()
    {
        using var factory = new LogFactory();
        using var target = new FitaTarget();
        var config = new LoggingConfiguration(factory);
        config.AddRuleForAllLevels(target);
        factory.Configuration = config;
        target.WriteAsyncLogEvent(new global::NLog.Common.AsyncLogEventInfo(new LogEventInfo(LogLevel.Off, "app", "does not go"), _ => { }));
        target.WriteAsyncLogEvent(new global::NLog.Common.AsyncLogEventInfo(new LogEventInfo(LogLevel.Warn, "app", "goes"), _ => { }));
        Assert.Equal(["goes"], Logs().Select(l => (string)l["message"]!));
    }

    [Fact]
    public void in_nlog_an_object_that_throws_does_not_hide_the_log()
    {
        using (var factory = new LogFactory { ThrowExceptions = false })
        {
            var config = new LoggingConfiguration(factory);
            config.AddRuleForAllLevels(new FitaTarget());
            factory.Configuration = config;
            factory.GetLogger("app").Info("value {Value} of order {Order}", new Broken(), 7);
        }
        var log = Assert.Single(Logs());
        // NLog itself is what did not read the values: 5 leaves the whole template, and 6, without the hole
        // that failed
        Assert.StartsWith("value {", (string)log["message"]!);
        Assert.Equal("app", log["logger"]);
    }

    [Fact]
    public void a_line_of_json_becomes_a_log_with_its_own_level_and_fields_in_both()
    {
        const string Line = "{\"message\":\"payment queued\",\"severity\":\"warning\",\"gateway\":\"pix\",\"password\":\"abc123\"}";
        using (var log = new LoggerConfiguration().WriteTo.Fita().CreateLogger()) log.Write(LogEventLevel.Information, "{Line:l}", Line);
        using (var factory = new LogFactory())
        {
            var config = new LoggingConfiguration(factory);
            config.AddRuleForAllLevels(new FitaTarget());
            factory.Configuration = config;
            factory.GetLogger("app").Info(Line);
        }
        var logs = Logs();
        Assert.Equal(2, logs.Count);
        Assert.All(logs, l => Assert.Equal(("payment queued", "warn", "pix", "[redacted]"), (l["message"], l["level"], l["gateway"], l["password"])));
        Assert.DoesNotContain("abc123", string.Concat(Ingest.All().Select(r => r.Body)));
    }
}
