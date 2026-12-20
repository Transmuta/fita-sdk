using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;
using Xunit;

namespace FitaSh.Tests;

/// <summary>The metrics contract (<c>contract/metrics.json</c>), case by case, read from the file.</summary>
public class MetricsContract
{
    public static TheoryData<int> Modes => ContractFiles.Cases("metrics.json", "mode");
    public static TheoryData<int> Lists => ContractFiles.Cases("metrics.json", "aggregate");
    public static TheoryData<int> Requests => ContractFiles.Cases("metrics.json", "requests");

    private static int Number(object? map, string name, int fallback = -1) =>
        map is IReadOnlyDictionary<string, object?> m && m.TryGetValue(name, out var v) ? Convert.ToInt32(v) : fallback;

    private static double[] Bounds(string unit)
    {
        var all = (IReadOnlyDictionary<string, object?>)ContractFiles.Read("metrics.json")["bounds"]!;
        return ((IReadOnlyList<object?>)(all.GetValueOrDefault(unit) ?? all["default"])!).Select(Convert.ToDouble).ToArray();
    }

    [Fact]
    public void the_interval_the_limits_and_the_bounds()
    {
        Assert.SkipWhen(ContractFiles.Dir is null, "without the contract/ folder");
        var c = ContractFiles.Read("metrics.json");
        Assert.Equal(Number(c, "interval_seconds"), Aggregator.Interval.TotalSeconds);
        var l = c["limits"];
        Assert.Equal(new MetricLimits(Number(l, "names"), Number(l, "series_per_metric"), Number(l, "series")), new MetricLimits());
        Assert.Equal(Number(l, "forget_hours"), Aggregator.Forget.TotalHours);
        Assert.Equal(
            (Number(l, "labels"), Number(l, "name_length"), Number(l, "label_name_length"), Number(l, "label_value_length")),
            (Aggregator.MaxLabels, Aggregator.MaxName, Aggregator.MaxLabelName, Aggregator.MaxLabelValue));
        Assert.Equal(3, ((IReadOnlyDictionary<string, object?>)c["bounds"]!).Count);
        foreach (var unit in new[] { "s", "By", "ms" }) Assert.Equal(Bounds(unit), Aggregator.Bounds(unit));
        Assert.True(((IReadOnlyList<object?>)c["aggregate"]!).Count >= 20);
    }

    [Theory]
    [MemberData(nameof(Modes))]
    public void what_turns_them_on(int i)
    {
        var c = ContractFiles.Case("metrics.json", "mode", i);
        // the option in C# is text; a true or false from appsettings arrives as "True" and "False"
        var got = Aggregator.Mode(c.GetValueOrDefault("option")?.ToString(), (string?)c.GetValueOrDefault("env"), c.GetValueOrDefault("public_key") is true, _ => { });
        Assert.Equal((string)c["expected"]!, got.ToString().ToLowerInvariant());
    }

    private static Dictionary<string, object?> Shape(MetricPoint p)
    {
        var shape = new Dictionary<string, object?>
        {
            ["name"] = p.Name,
            ["type"] = p.Type.ToString().ToLowerInvariant(),
            ["unit"] = p.Unit,
            ["labels"] = p.Labels.ToDictionary(l => l.Key, object? (l) => l.Value),
        };
        if (p.Type != MetricType.Histogram)
        {
            shape["value"] = p.Value;
            return shape;
        }
        Assert.Equal(Bounds(p.Unit), p.Bounds);
        Assert.Equal(p.Bounds.Length + 1, p.Counts.Length);
        shape["count"] = p.Count;
        shape["sum"] = p.Value;
        shape["buckets"] = p.Counts.Index().Where(b => b.Item > 0).ToDictionary(b => b.Index.ToString(), object? (b) => b.Item);
        return shape;
    }

    // the order of the points does not matter
    private static List<object?> Sorted(IEnumerable<object?> points) => points
        .Cast<IReadOnlyDictionary<string, object?>>()
        .OrderBy(p => p["name"] + string.Join(",", ((IReadOnlyDictionary<string, object?>)p["labels"]!).OrderBy(l => l.Key, StringComparer.Ordinal)), StringComparer.Ordinal)
        .Cast<object?>().ToList();

    [Theory]
    [MemberData(nameof(Lists))]
    public void each_list_of_calls(int i)
    {
        var c = ContractFiles.Case("metrics.json", "aggregate", i);
        var limits = c.GetValueOrDefault("limits");
        var d = new MetricLimits();
        var metrics = new Aggregator(new Policy(null), (_, _) => { }, new MetricLimits(
            Number(limits, "names", d.Names), Number(limits, "series_per_metric", d.SeriesPerMetric), Number(limits, "series", d.Series)));
        var sent = new List<object?>();
        foreach (var call in ((IReadOnlyList<object?>)c["calls"]!).Cast<IReadOnlyDictionary<string, object?>>())
        {
            if (call.GetValueOrDefault("send") is true)
            {
                sent.Add(Sorted(metrics.Drain().Select(Shape)));
                continue;
            }
            MetricType? type = Enum.TryParse<MetricType>((string?)call.GetValueOrDefault("type"), true, out var t) ? t : null;
            // C# does not let a text through in place of the number: what arrives is NaN
            var value = call["value"] is long or double ? Convert.ToDouble(call["value"]) : double.NaN;
            metrics.Record((string?)call["name"], value, call.GetValueOrDefault("labels"), type, (string?)call.GetValueOrDefault("unit"));
        }
        var expected = ((IReadOnlyList<object?>)c["expected"]!).Select(object? (points) => Sorted((IReadOnlyList<object?>)points!)).ToList();
        if (sent.Count < expected.Count) sent.Add(Sorted(metrics.Drain().Select(Shape)));
        ContractFiles.Same(expected, sent, (string)c["name"]!);
    }

    [Theory]
    [MemberData(nameof(Requests))]
    public void the_labels_of_a_request(int i)
    {
        var c = ContractFiles.Case("metrics.json", "requests", i);
        var r = (IReadOnlyDictionary<string, object?>)c["request"]!;
        int? status = r.GetValueOrDefault("status") is { } s ? Convert.ToInt32(s) : null;
        ContractFiles.Same(c["expected"], Aggregator.RequestLabels((string?)r.GetValueOrDefault("method"), (string?)r.GetValueOrDefault("route"), status));
    }
}

/// <summary>The aggregator with many threads, and the forgetting.</summary>
public class MetricsAggregator
{
    [Fact]
    public void many_threads_in_the_same_series_lose_nothing_even_while_the_period_closes()
    {
        var metrics = new Aggregator(new Policy(null), (_, _) => { });
        const int threads = 16;
        const int calls = 50_000;
        using var go = new ManualResetEventSlim();
        var all = Enumerable.Range(0, threads).Select(id => new Thread(() =>
        {
            go.Wait();
            for (var n = 0; n < calls; n++)
            {
                metrics.Record("orders", 1, new Fields { ["gateway"] = "pix" }, MetricType.Counter);
                metrics.Record("time", 0.2, new Fields { ["route"] = "r" + (n + id) % 5 }, MetricType.Histogram, "s");
            }
        })).ToList();
        foreach (var t in all) t.Start();
        go.Set();
        double sum = 0, took = 0;
        long count = 0;
        for (var last = false; ;)
        {
            foreach (var p in metrics.Drain())
            {
                if (p.Name == "orders")
                {
                    sum += p.Value;
                    continue;
                }
                Assert.Equal(p.Count, p.Counts.Sum());
                Assert.Equal(p.Count * 0.2, p.Value, 1e-3);
                count += p.Count;
                took += p.Value;
            }
            if (last) break;
            last = !all.Any(t => t.IsAlive);
            if (!last) Thread.Sleep(1);
        }
        Assert.Equal((double)threads * calls, sum);
        Assert.Equal((long)threads * calls, count);
        Assert.Equal(0.2 * threads * calls, took, 1e-2);
    }

    [Fact]
    public void after_24_hours_the_known_series_start_over()
    {
        var now = DateTimeOffset.UnixEpoch;
        var warned = new List<string>();
        var metrics = new Aggregator(new Policy(null), (topic, _) => warned.Add(topic), new MetricLimits(10, 1, 10), () => now);
        metrics.Record("m", 1, new { u = "1" });
        Assert.Single(metrics.Drain());
        metrics.Record("m", 1, new { u = "2" });
        Assert.Empty(metrics.Drain());
        Assert.Equal(["metric:series:m"], warned);
        now += Aggregator.Forget;
        metrics.Drain();
        metrics.Record("m", 1, new { u = "2" });
        Assert.Single(metrics.Drain());
    }
}

/// <summary>The metrics through the whole client: what goes to <c>/v1/metrics</c>, when it goes, and what
/// does not.</summary>
public class MetricsClient : ClientBase
{
    private Client Every(TimeSpan interval, Action<FitaOptions>? configure = null)
    {
        C = new Client(TextWriter.Synchronized(Stderr), name => Environment.GetValueOrDefault(name), interval);
        var options = new FitaOptions { Key = TestKey, Host = Ingest.Url, Service = "shop", CaptureUnhandled = false, FlushOnExit = false };
        configure?.Invoke(options);
        C.Init(options);
        return C;
    }

    private static readonly TimeSpan Wait = TimeSpan.FromSeconds(3);

    private List<MetricSent> Named(string name) => Ingest.Points().Where(p => p.Name == name).ToList();

    private HashSet<string> Names => Ingest.Points().Select(p => p.Name).ToHashSet();

    [Fact]
    public void a_thousand_calls_become_one_point_with_the_sum_in_delta()
    {
        var c = Start(o => o.Release = "2.14.1");
        for (var i = 0; i < 1000; i++) c.Metric("orders", 1, new { gateway = "pix" }, MetricType.Counter, null);
        Assert.True(c.Flush(Wait));
        Assert.Equal("Bearer " + TestKey, Assert.Single(Ingest.At("/v1/metrics")).Headers["authorization"]);
        var p = Assert.Single(Ingest.Points());
        Assert.Equal(("orders", "sum", 1000.0), (p.Name, p.Kind, Convert.ToDouble(p.Data["asDouble"])));
        Assert.Equal(new Dictionary<string, string> { ["gateway"] = "pix" }, p.Labels);
        Assert.Equal((1L, true), ((long)p.Metric["aggregationTemporality"]!, (bool)p.Metric["isMonotonic"]!));
        Assert.Equal(("checkout", "production", "2.14.1"), (p.Resource["service.name"], p.Resource["deployment.environment.name"], p.Resource["service.version"]));
        Assert.True(p.Resource.ContainsKey("host.name"));
        var start = long.Parse((string)p.Data["startTimeUnixNano"]!);
        var end = long.Parse((string)p.Data["timeUnixNano"]!);
        Assert.True(start <= end && Math.Abs(end / 1_000_000 - DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()) < 10_000);
    }

    [Fact]
    public void it_goes_by_itself_at_the_interval_and_the_next_period_starts_over()
    {
        var c = Every(TimeSpan.FromMilliseconds(60), o => o.Metrics = "app");
        c.Metric("queue", 3, null, null, null);
        Ingest.WaitFor("/v1/metrics");
        c.Metric("orders", 2, null, MetricType.Counter, null);
        Ingest.WaitFor("/v1/metrics", 2);
        Assert.Equal(["queue", "orders"], Ingest.Points().Select(p => p.Name));
    }

    [Fact]
    public void the_user_is_not_a_label_and_the_password_does_not_leave()
    {
        var c = Start();
        using (c.WithUser("u_4932")) c.Metric("logins", 1, new { password = "must-not-leak", customer = "529.982.247-25" }, null, null);
        c.Flush(Wait);
        Assert.Equal(new Dictionary<string, string> { ["customer"] = "[redacted]", ["password"] = "[redacted]" }, Named("logins")[0].Labels);
        Assert.DoesNotContain("must-not-leak", Ingest.At("/v1/metrics")[0].Body);
    }

    [Fact]
    public void with_fita_down_the_point_waits_in_the_queue_and_arrives_later()
    {
        var c = Start(o => o.Metrics = "app");
        Ingest.Status["/v1/metrics"] = 503;
        c.Metric("queue", 3, null, null, null);
        Assert.False(c.Flush(TimeSpan.FromMilliseconds(200)));
        Ingest.Status.TryRemove("/v1/metrics", out _);
        Assert.True(c.Flush(TimeSpan.FromSeconds(5)));
        Assert.Equal(3.0, Convert.ToDouble(Named("queue")[^1].Data["asDouble"]));
    }

    private sealed class Hostile
    {
        public string Shop => throw new InvalidOperationException("broke");
    }

    [Fact]
    public void it_never_throws_and_warns_about_what_did_not_go()
    {
        new Client(TextWriter.Synchronized(Stderr), _ => null).Metric("queue", 1, null, null, null);
        var c = Start();
        c.Metric("a", 1, new Hostile(), null, null);
        c.Metric("b", double.NaN, null, null, null);
        c.Metric(null, 1, null, null, null);
        c.Flush(Wait);
        Assert.Contains("\"b\" came without a number", Warnings);
        Assert.DoesNotContain("b", Names);
    }

    [Fact]
    public void numbers_booleans_and_enums_are_labels_like_in_the_other_languages_and_the_cut_takes_the_whole_emoji()
    {
        var c = Start();
        c.Metric("queue", 1, new { n = 3.0, m = 2.50m, paid = true, day = DayOfWeek.Friday, letter = 'x', times = 7, list = new[] { 1 }, longText = new string('a', 199) + "😀😀" }, null, null);
        c.Flush(Wait);
        Assert.Equal(
            new Dictionary<string, string> { ["n"] = "3", ["m"] = "2.5", ["paid"] = "true", ["day"] = "Friday", ["letter"] = "x", ["times"] = "7", ["longText"] = new string('a', 199) },
            Named("queue")[0].Labels);
    }

    [Fact]
    public void off_sends_nothing_and_app_only_the_ones_from_the_app()
    {
        var c = Start(o => o.Metrics = "off");
        c.Metric("queue", 1, null, null, null);
        c.Request("GET", "/x", 200, TimeSpan.FromSeconds(0.1));
        c.Close(Wait);
        Assert.Empty(Ingest.At("/v1/metrics"));

        Environment["FITA_METRICS"] = "app";
        c = Start(o => o.Metrics = "all");
        c.Metric("queue", 1, null, null, null);
        c.Request("GET", "/x", 200, TimeSpan.FromSeconds(0.1));
        c.Close(Wait);
        Assert.Equal(["queue"], Names);
    }

    [Fact]
    public void the_public_key_and_development_send_nothing()
    {
        var c = Start(o => o.Key = "fita_br_pub_test1234567890");
        c.Metric("queue", 1, null, null, null);
        c.Close(Wait);
        c = Start(o => o.Env = "development");
        c.Metric("queue", 1, null, null, null);
        c.Close(Wait);
        Assert.Empty(Ingest.At("/v1/metrics"));
        Assert.Contains(" metrics", Warnings);
    }

    [Fact]
    public void the_process_ones_go_on_close_with_opentelemetry_names()
    {
        var c = Start();
        GC.Collect();
        c.Close(Wait);
        var gauges = new Dictionary<string, string>
        {
            ["process.cpu.utilization"] = "1",
            ["process.memory.usage"] = "By",
            ["dotnet.gc.last_collection.heap.size"] = "By",
            ["dotnet.thread_pool.thread.count"] = "",
            ["dotnet.thread_pool.queue.length"] = "",
        };
        foreach (var (name, unit) in gauges)
        {
            var p = Assert.Single(Named(name));
            Assert.Equal(("gauge", unit), (p.Kind, p.Unit));
            Assert.Empty(p.Labels);
        }
        Assert.InRange(Convert.ToDouble(Named("process.cpu.utilization")[0].Data["asDouble"]), 0, 1);
        Assert.True(Convert.ToDouble(Named("process.memory.usage")[0].Data["asDouble"]) > 10_000_000);
        var gc = Named("dotnet.gc.collections");
        Assert.All(gc, p => Assert.Equal("sum", p.Kind));
        Assert.Contains(gc, p => p.Labels["gc.heap.generation"] == "gen2" && Convert.ToDouble(p.Data["asDouble"]) >= 1);
    }

    [Fact]
    public void the_apps_flush_does_not_send_the_process_ones()
    {
        var c = Start();
        c.Metric("queue", 1, null, null, null);
        c.Flush(Wait);
        Assert.Equal(["queue"], Names);
    }

    [Fact]
    public void in_a_function_neither_the_process_nor_the_host_name()
    {
        Environment["AWS_LAMBDA_FUNCTION_NAME"] = "charge";
        var c = Start();
        c.Metric("queue", 1, null, null, null);
        c.Close(Wait);
        Assert.False(Assert.Single(Ingest.Points()).Resource.ContainsKey("host.name"));
    }

    [Fact]
    public void the_requests_from_the_integrations_are_a_histogram_in_seconds()
    {
        var c = Start();
        c.Request("get", "/orders/{id}", 200, TimeSpan.FromMilliseconds(30));
        c.Request("GET", "/orders/{id}", 200, TimeSpan.FromMilliseconds(50));
        c.Request("GET", null, null, TimeSpan.FromSeconds(1));
        c.Flush(Wait);
        var points = Named("http.server.request.duration");
        Assert.Equal(2, points.Count);
        Assert.All(points, p =>
        {
            Assert.Equal(("histogram", "s"), (p.Kind, p.Unit));
            Assert.Equal(p.Labels.ContainsKey("http.route") ? 2L : 1L, p.Data["count"]);
            Assert.Equal(15, ((IReadOnlyList<object?>)p.Data["bucketCounts"]!).Count);
            Assert.Equal(14, ((IReadOnlyList<object?>)p.Data["explicitBounds"]!).Count);
        });
    }
}
