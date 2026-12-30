using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text.RegularExpressions;
using Xunit;
using Map = System.Collections.Generic.IReadOnlyDictionary<string, object?>;

namespace FitaSh.Tests;

/// <summary>The part of the contract that is only a server SDK's, one test case per case in each
/// file.</summary>
public class ServerContract
{
    private static IReadOnlyList<object?> List(Map c, string name) => c.GetValueOrDefault(name) as IReadOnlyList<object?> ?? [];

    private static IEnumerable<string> Texts(object? list) => ((IReadOnlyList<object?>)list!).OfType<string>();

    private static IEnumerable<Regex> Expressions(object? list) => ((IReadOnlyList<object?>)list!).OfType<Map>().Select(m => new Regex((string)m["regex"]!));

    public static TheoryData<int> Devices => ContractFiles.Cases("devices.json", "cases");

    [Theory, MemberData(nameof(Devices))]
    public void device(int i)
    {
        var c = ContractFiles.Case("devices.json", "cases", i);
        Assert.Equal(c["expected"], Device.Of((string?)c["user_agent"]));
    }

    public static TheoryData<int> Bursts => ContractFiles.Cases("burst.json", "cases");

    [Theory, MemberData(nameof(Bursts))]
    public void burst(int i)
    {
        var c = ContractFiles.Case("burst.json", "cases", i);
        var limits = (Map)c["limits"]!;
        var burst = new Burst(Convert.ToInt32(limits["max"], CultureInfo.InvariantCulture), Convert.ToInt64(limits["period_ms"], CultureInfo.InvariantCulture));
        var kept = new List<object?>();
        var summaries = new List<object?>();
        long? flushAt;
        void Say(object before, int dropped)
        {
            if (dropped > 0) summaries.Add(new Dictionary<string, object?> { ["before"] = before, ["dropped"] = (long)dropped });
        }
        void Flush()
        {
            Say("flush", burst.Drain());
            flushAt = null;
        }
        var logs = List(c, "logs");
        var levels = List(c, "levels");
        flushAt = c["flush_at"] is { } at ? Convert.ToInt64(at, CultureInfo.InvariantCulture) : (long?)null;
        for (var n = 0; n < logs.Count; n++)
        {
            if (flushAt <= Convert.ToInt64(logs[n], CultureInfo.InvariantCulture)) Flush();
            var high = levels.Count > n && levels[n] is "warn" or "error";
            var keep = burst.Admit(Convert.ToInt64(logs[n], CultureInfo.InvariantCulture), high, out var dropped);
            Say((long)n, dropped);
            if (keep) kept.Add((long)n);
        }
        if (flushAt is not null) Flush();
        ContractFiles.Same(c["kept"], kept);
        ContractFiles.Same(c["summaries"], summaries);
    }

    [Fact]
    public void burst_defaults()
    {
        Assert.SkipWhen(ContractFiles.Dir is null, "without the contract/ folder");
        var d = (Map)ContractFiles.Read("burst.json")["default"]!;
        Assert.Equal((10_000L, 5_000L), (d["max"], d["period_ms"]));
        Assert.Equal((10_000, TimeSpan.FromSeconds(5)), Config([]).Burst);
    }

    private static Config Config(Dictionary<string, string> env, Action<FitaOptions>? configure = null)
    {
        var options = new FitaOptions { Key = ClientBase.TestKey, Release = "r1" };
        configure?.Invoke(options);
        return new ConfigReader(name => env.GetValueOrDefault(name), new Guard(System.IO.TextWriter.Null), ConfigReader.ShortestFlagsInterval).Read(options)!;
    }

    public static TheoryData<int> Routines => ContractFiles.Cases("routine.json", "cases");
    public static TheoryData<int> RoutineEnv => ContractFiles.Cases("routine.json", "env");

    [Theory, MemberData(nameof(Routines))]
    public void routine(int i)
    {
        var c = ContractFiles.Case("routine.json", "cases", i);
        var list = Routine.Paths(Texts(c["extra"]), c.GetValueOrDefault("routine") is true);
        Assert.Equal(c["expected"], Routine.IsIgnored((string)c["path"]!, list));
    }

    [Theory, MemberData(nameof(RoutineEnv))]
    public void routine_env(int i)
    {
        var c = ContractFiles.Case("routine.json", "env", i);
        var defaults = Texts(ContractFiles.Read("routine.json")["default_paths"]).ToList();
        var got = Config(new() { ["FITA_IGNORE_PATHS"] = (string)c["value"]! }).IgnorePaths;
        Assert.Equal(defaults.Concat(Texts(c["expected"])), got);
    }

    public static TheoryData<int> Statics => ContractFiles.Cases("static-assets.json", "cases");
    public static TheoryData<int> StaticEnv => ContractFiles.Cases("static-assets.json", "env");

    [Theory, MemberData(nameof(Statics))]
    public void static_assets(int i)
    {
        var c = ContractFiles.Case("static-assets.json", "cases", i);
        var on = c.GetValueOrDefault("ignore_static_assets") is not false;
        Assert.Equal(c["expected"], on && Routine.IsStaticAsset((string?)c["method"], (string?)c["path"]));
    }

    [Theory, MemberData(nameof(StaticEnv))]
    public void static_assets_env(int i)
    {
        var c = ContractFiles.Case("static-assets.json", "env", i);
        foreach (var code in new[] { true, false })
        {
            var got = Config(new() { ["FITA_IGNORE_STATIC_ASSETS"] = (string)c["value"]! }, o => o.IgnoreStaticAssets = code).IgnoreStaticAssets;
            Assert.Equal(c["expected"] ?? code, got);
        }
    }

    [Fact]
    public void static_assets_lists()
    {
        Assert.SkipWhen(ContractFiles.Dir is null, "without the contract/ folder");
        var file = ContractFiles.Read("static-assets.json");
        Assert.All(Texts(file["extensions"]), e => Assert.True(Routine.IsStaticAsset("GET", "/x." + e), e));
        Assert.All(Texts(file["metadata_paths"]).Concat(Texts(file["build_files"])), p => Assert.True(Routine.IsStaticAsset("GET", p), p));
        Assert.All(Texts(file["build_folders"]), p => Assert.True(Routine.IsStaticAsset("GET", p + "x"), p));
    }

    public static TheoryData<int> TargetCases => ContractFiles.Cases("targets.json", "cases");
    public static TheoryData<int> TargetEnv => ContractFiles.Cases("targets.json", "env");

    [Theory, MemberData(nameof(TargetCases))]
    public void targets(int i)
    {
        var c = ContractFiles.Case("targets.json", "cases", i);
        Assert.Equal(c["expected"], new Targets(Texts(c["targets"]), Expressions(c["targets"])).Match(new Uri((string)c["url"]!, UriKind.RelativeOrAbsolute)));
    }

    [Theory, MemberData(nameof(TargetEnv))]
    public void targets_env(int i)
    {
        var c = ContractFiles.Case("targets.json", "env", i);
        var env = c["env"] is string value ? new Dictionary<string, string> { ["FITA_TRACE_PROPAGATION_TARGETS"] = value } : [];
        var got = Config(env, o => o.TracePropagationTargets = c["code"] is null ? [] : [.. Texts(c["code"])]).Targets;
        Assert.Equal(Texts(c["expected"]), got.Texts);
    }

    public static TheoryData<int> Ignored => ContractFiles.Cases("ignore_errors.json", "cases");

    [Theory, MemberData(nameof(Ignored))]
    public void ignore_errors(int i)
    {
        var c = ContractFiles.Case("ignore_errors.json", "cases", i);
        var error = (Map)c["error"]!;
        Assert.Equal(c["ignored"], new IgnoredErrors(Texts(c["patterns"]), Expressions(c["patterns"])).Has((string)error["type"]!, (string)error["message"]!));
    }

    public static TheoryData<int> Lines => ContractFiles.Cases("log-lines.json", "cases");

    [Theory, MemberData(nameof(Lines))]
    public void log_lines(int i)
    {
        var c = ContractFiles.Case("log-lines.json", "cases", i);
        var expected = (Map)c["expected"]!;
        var line = (string)c["line"]!;
        var got = LogLines.Read(line);
        Assert.Equal(expected["message"], got?.Message ?? line);
        Assert.Equal(expected["level"], got?.Level ?? c["level"]);
        if (expected["fields"] is null) Assert.Null(got);
        else ContractFiles.Same(expected["fields"], Redact.Clean(got!.Value.Fields, new Policy(null)));
    }

    [Fact]
    public void log_lines_names()
    {
        Assert.SkipWhen(ContractFiles.Dir is null, "without the contract/ folder");
        var file = ContractFiles.Read("log-lines.json");
        Assert.Equal(file["max_bytes"], (long)LogLines.MaxBytes);
        var names = (Map)file["names"]!;
        Assert.Equal(Texts(names["message"]), LogLines.MessageNames);
        Assert.Equal(Texts(names["level"]), LogLines.LevelNames);
        Assert.Equal(Texts(names["time"]), LogLines.TimeNames);
        ContractFiles.Same(names["levels"], LogLines.Levels.ToDictionary(p => p.Key, p => (object?)p.Value));
    }

    public static TheoryData<int> Urls => ContractFiles.Cases("breadcrumbs.json", "urls");

    [Theory, MemberData(nameof(Urls))]
    public void breadcrumb_urls(int i)
    {
        var c = ContractFiles.Case("breadcrumbs.json", "urls", i);
        Assert.Equal(c["expected"], Address.Clean((string)c["input"]!, false));
        Assert.Equal(c["full"], Address.Clean((string)c["input"]!, true));
    }

    [Fact]
    public void breadcrumb_limits_levels_and_hosts()
    {
        Assert.SkipWhen(ContractFiles.Dir is null, "without the contract/ folder");
        var file = ContractFiles.Read("breadcrumbs.json");
        var max = Convert.ToInt32(file["max"], CultureInfo.InvariantCulture);
        var textMax = Convert.ToInt32(file["message_max"], CultureInfo.InvariantCulture);
        foreach (var (level, name) in (Map)file["levels"]!)
        {
            var trail = new Trail();
            for (var n = 0; n <= max; n++) trail.Log(level, n + " " + new string('x', textMax), null, new Policy(null));
            var steps = trail.Values(new Policy(null)).Cast<Map>().ToList();
            Assert.Equal(max, steps.Count);
            Assert.StartsWith("1 ", (string)steps[0]["message"]!);
            Assert.All(steps, step => Assert.Equal((name, textMax), (step["level"], ((string)step["message"]!).Length)));
        }
        foreach (var host in Texts(file["secret_hosts"]))
        {
            Assert.Equal("/[redacted]", Address.CleanPath(host.Replace("*", "tenant", StringComparison.Ordinal), "/a/b", false));
        }
    }

    public static TheoryData<int> Contexts => ContractFiles.Cases("person.json", "contexts");
    public static TheoryData<int> Ids => ContractFiles.Cases("person.json", "ids");
    public static TheoryData<int> Kept => ContractFiles.Cases("person.json", "kept");

    private static Traits TraitsOf(object? traits)
    {
        var t = (Map)traits!;
        return new Traits { Email = t.GetValueOrDefault("email") as string, Company = t.GetValueOrDefault("company") as string, Device = t.GetValueOrDefault("device") as string, Properties = t.GetValueOrDefault("properties") };
    }

    [Theory, MemberData(nameof(Contexts))]
    public void person_contexts(int i)
    {
        var c = ContractFiles.Case("person.json", "contexts", i);
        ContractFiles.Same(c["expected"], Person.Of(TraitsOf(c["traits"])).FlagContext(Person.IdOf((string?)c["id"]), (string?)c.GetValueOrDefault("request_device")));
    }

    [Theory, MemberData(nameof(Ids))]
    public void person_ids(int i)
    {
        var c = ContractFiles.Case("person.json", "ids", i);
        // an id is a text in .NET: a number is the app's to write
        Assert.Equal(c["expected"], Person.IdOf(Convert.ToString(c["id"], CultureInfo.InvariantCulture)));
    }

    [Theory, MemberData(nameof(Kept))]
    public void person_kept(int i)
    {
        var c = ContractFiles.Case("person.json", "kept", i);
        ContractFiles.Same(c["expected"], Person.Of(TraitsOf(c["traits"])).Kept([.. List(c, "keep_properties").Cast<string>()]));
    }

    public static TheoryData<int> RuleBodies => ContractFiles.Cases("flag_rules.json", "cases");

    [Theory, MemberData(nameof(RuleBodies))]
    public void flag_rules(int i)
    {
        var c = ContractFiles.Case("flag_rules.json", "cases", i);
        Assert.Equal(((Map)c["expected"]!)["keys"] is { } keys ? Texts(keys) : null, FlagRules.Read(c["body"])?.Keys);
    }

    /// <summary>What a driver keeps on its error, under the names .NET's use.</summary>
    private sealed class DriverError(Map given, Exception? inner) : Exception("it failed", inner)
    {
        public object? Code => given.GetValueOrDefault("code");
        public object? Errno => given.GetValueOrDefault("errno");
        public object? Port => given.GetValueOrDefault("port");
        public object? Address => given.GetValueOrDefault("address");
        public object? Status => given.GetValueOrDefault("status");
        public object? TableName => given.GetValueOrDefault("table");
        public object? ConstraintName => given.GetValueOrDefault("constraint");
        public object? Detail => given.GetValueOrDefault("detail");
        public object? Sql => given.GetValueOrDefault("sql");
        public object? Query => given.GetValueOrDefault("query");
        public object? Config => given.GetValueOrDefault("config");
    }

    public static TheoryData<int> Details => ContractFiles.Cases("error_details.json", "cases");
    public static TheoryData<int> Groups => ContractFiles.Cases("error_details.json", "groups");

    [Theory, MemberData(nameof(Details))]
    public void error_details(int i)
    {
        var c = ContractFiles.Case("error_details.json", "cases", i);
        Exception? error = null;
        foreach (var link in List(c, "chain").Cast<Map>().Reverse()) error = new DriverError(link, error);
        ContractFiles.Same(c["expected"], ErrorDetails.Of(error!).ToDictionary(p => "error." + p.Key, p => p.Value));
    }

    [Theory, MemberData(nameof(Groups))]
    public void error_groups(int i)
    {
        var c = ContractFiles.Case("error_details.json", "groups", i);
        var inner = Texts(c["errors"]).Select(m => new InvalidOperationException(m)).ToList();
        var got = Errors.ExceptionValues(new AggregateException((string)c["message"]!, inner)).Select(v => (string)v["value"]!).ToList();
        var expected = Texts(c["expected"]).ToList();
        Assert.Equal(expected[..^1], got[..^1]);
        // .NET's group writes the ones inside after its own message
        Assert.Equal(string.Concat((string)c["message"]!, inner.Aggregate("", (text, e) => text + " (" + e.Message + ")")).Trim(), got[^1].Trim());
    }

    [Fact]
    public void capturing_nothing()
    {
        Assert.SkipWhen(ContractFiles.Dir is null, "without the contract/ folder");
        var value = Assert.Single(Errors.ExceptionValues(null));
        Assert.Equal("Error", value["type"]);
        Assert.StartsWith((string)ContractFiles.Read("error_details.json")["nothing"]!, (string)value["value"]!);
    }
}

/// <summary>The contract's cases that need a client and a Fita on the other side.</summary>
public class ServerContractSending : ClientBase
{
    public static TheoryData<int> Beats => ContractFiles.Cases("heartbeats.json", "cases");

    [Theory, MemberData(nameof(Beats))]
    public void heartbeats(int i)
    {
        var c = ContractFiles.Case("heartbeats.json", "cases", i);
        var client = Start();
        client.Heartbeat(
            (string?)c["slug"],
            c.GetValueOrDefault("status") is "error" ? HeartbeatStatus.Error : HeartbeatStatus.Ok,
            c.GetValueOrDefault("duration_ms") is { } ms ? TimeSpan.FromMilliseconds(Convert.ToDouble(ms, CultureInfo.InvariantCulture)) : null);
        Assert.True(client.Flush(TimeSpan.FromSeconds(5)));
        if (c["expected"] is not Map expected)
        {
            Assert.Empty(Ingest.At("/api/1/envelope/"));
            Assert.Contains("Heartbeat needs", Warnings);
            return;
        }
        var lines = Assert.Single(Ingest.At("/api/1/envelope/")).Body.Split('\n');
        ContractFiles.Same(new Dictionary<string, object?> { ["type"] = "check_in" }, Received.Parse(lines[1]));
        var sent = new Dictionary<string, object?>((Map)Received.Parse(lines[2])!);
        Assert.Matches("^[0-9a-f]{32}$", (string)sent["check_in_id"]!);
        Assert.Equal(("production", "r1"), (sent["environment"], sent["release"]));
        foreach (var name in new[] { "check_in_id", "environment", "release" }) sent.Remove(name);
        ContractFiles.Same(expected, sent);
    }

    [Fact]
    public void errors_go_together()
    {
        Assert.SkipWhen(ContractFiles.Dir is null, "without the contract/ folder");
        var c = (Map)ContractFiles.Read("sending.json")["case"]!;
        int Number(string name) => Convert.ToInt32(c[name], CultureInfo.InvariantCulture);
        Ingest.Delay = TimeSpan.FromMilliseconds(Number("answer_ms"));
        var client = Start();
        for (var n = 0; n < Number("errors"); n++) client.CaptureError(new InvalidOperationException("e" + n), null);
        Assert.True(client.Close(TimeSpan.FromMilliseconds(Number("within_ms"))));
        Assert.Equal(Number("errors"), Ingest.At("/api/1/envelope/").Count);
    }
}
