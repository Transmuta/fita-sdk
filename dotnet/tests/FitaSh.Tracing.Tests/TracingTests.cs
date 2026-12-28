using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net.Http;
using FitaSh.Internal;
using FitaSh.Tests;
using OpenTelemetry;
using OpenTelemetry.Trace;
using Xunit;

namespace FitaSh.Tracing.Tests;

// there is a single Bridge per process: the tests that touch it do not run at the same time
[Collection("bridge")]
public sealed class Tracing : IDisposable
{
    public const string TestKey = "fita_br_sec_test1234567890";
    private static readonly ActivitySource Source = new("app.test", "1.2.3");
    private readonly FakeIngest _ingest = new();
    private readonly StringWriter _stderr = new();
    private TracerProvider? _provider;
    private Client? _client;

    private Client Start(double? sampleRate = null)
    {
        _client = new Client(TextWriter.Synchronized(_stderr), _ => null);
        _client.Init(new FitaOptions { Key = TestKey, Host = _ingest.Url, Service = "checkout", Release = "r1", CaptureUnhandled = false, FlushOnExit = false, SampleRate = sampleRate });
        return _client;
    }

    private TracerProvider Provider(Action<TracerProviderBuilder>? more = null, double? sampleRate = null)
    {
        var builder = Sdk.CreateTracerProviderBuilder().AddSource(Source.Name).SetSampler(new AlwaysOnSampler());
        more?.Invoke(builder);
        _provider = builder.AddFita(sampleRate).Build();
        return _provider!;
    }

    private FitaProcessor Processor() => (FitaProcessor)typeof(BaseProcessor<Activity>).Assembly
        .GetType("OpenTelemetry.Trace.TracerProviderSdk")!
        .GetProperty("Processor", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Public)!
        .GetValue(_provider)!;

    private List<IReadOnlyDictionary<string, object?>> Spans() =>
        _ingest.At("/v1/traces")
            .SelectMany(r => (IReadOnlyList<object?>)((IReadOnlyDictionary<string, object?>)r.Json()!)["resourceSpans"]!)
            .Cast<IReadOnlyDictionary<string, object?>>()
            .SelectMany(rs => (IReadOnlyList<object?>)rs["scopeSpans"]!)
            .Cast<IReadOnlyDictionary<string, object?>>()
            .SelectMany(ss => (IReadOnlyList<object?>)ss["spans"]!)
            .Cast<IReadOnlyDictionary<string, object?>>()
            .ToList();

    private static Dictionary<string, object?> Attrs(IReadOnlyDictionary<string, object?> span) =>
        ((IReadOnlyList<object?>)span["attributes"]!).Cast<IReadOnlyDictionary<string, object?>>()
            .ToDictionary(a => (string)a["key"]!, a => ((IReadOnlyDictionary<string, object?>)a["value"]!).Values.First());

    [Fact]
    public void the_values_in_a_query_do_not_leave_in_its_name_either()
    {
        var c = Start();
        using var provider = Provider();
        var tags = new Dictionary<string, object?> { ["db.system"] = "mysql", ["db.statement"] = "select\n'ana@example.com', 7 from `users`", ["server.address"] = "db" };
        Source.StartActivity("select\n'ana@example.com',", ActivityKind.Client, default(ActivityContext), tags)?.Dispose();
        // past the cut of a long text, which would lose the quote that closes it
        Source.StartActivity("SELECT", ActivityKind.Internal, default(ActivityContext), new Dictionary<string, object?> { ["db.query.text"] = "select '" + string.Concat(Enumerable.Repeat("ana ", 20_000)) + "', name" })?.Dispose();
        provider.ForceFlush();
        Assert.True(c.Flush(TimeSpan.FromSeconds(5)));
        var spans = Spans().ToDictionary(s => (string)s["name"]!, Attrs);
        Assert.Equal("select\n?, ? from `users`", spans["select\n?,"]["db.statement"]);
        Assert.Equal("select ?, name", spans["SELECT"]["db.query.text"]);
    }

    [Fact]
    public void the_spans_go_as_otlp_json_through_the_same_queue_key_and_redaction()
    {
        var c = Start();
        Provider();
        using (var server = Source.StartActivity("GET /v1/checkout", ActivityKind.Server))
        {
            server!.SetTag("url.query", "token=must-not-leak&id=7");
            server.SetTag("http.response.status_code", 502);
            using var child = Source.StartActivity("charge");
            child!.SetTag("password", "x");
        }
        Assert.True(c.Flush(TimeSpan.FromSeconds(3)));
        var req = _ingest.WaitFor("/v1/traces")[0];
        Assert.Equal("Bearer " + TestKey, req.Headers["authorization"]);
        Assert.DoesNotContain("must-not-leak", req.Body);
        var resource = ((IReadOnlyList<object?>)((IReadOnlyDictionary<string, object?>)((IReadOnlyDictionary<string, object?>)((IReadOnlyList<object?>)((IReadOnlyDictionary<string, object?>)req.Json()!)["resourceSpans"]!)[0]!)["resource"]!)["attributes"]!)
            .Cast<IReadOnlyDictionary<string, object?>>().ToDictionary(a => (string)a["key"]!, a => ((IReadOnlyDictionary<string, object?>)a["value"]!).Values.First());
        Assert.Equal("checkout", resource["service.name"]);
        Assert.Equal("r1", resource["service.version"]);
        Assert.Equal("dotnet", resource["telemetry.sdk.language"]);
        var spans = Spans();
        var server2 = spans.Single(s => (string?)s["name"] == "GET /v1/checkout");
        var child2 = spans.Single(s => (string?)s["name"] == "charge");
        Assert.Equal(2L, server2["kind"]);
        Assert.Equal(1L, child2["kind"]);
        Assert.Equal(server2["spanId"], child2["parentSpanId"]);
        Assert.Equal(server2["traceId"], child2["traceId"]);
        Assert.Matches("^[0-9a-f]{32}$", (string)server2["traceId"]!);
        Assert.Matches("^[0-9]+$", (string)server2["startTimeUnixNano"]!);
        Assert.Equal("token=[redacted]&id=7", Attrs(server2)["url.query"]);
        Assert.Equal("502", Attrs(server2)["http.response.status_code"]);
        Assert.Equal("[redacted]", Attrs(child2)["password"]);
    }

    [Fact]
    public void a_credential_in_the_name_of_a_span_or_of_an_event_does_not_leave()
    {
        var c = Start();
        Provider();
        using (var span = Source.StartActivity("GET /cb?token=must-not-leak", ActivityKind.Server))
            span!.AddEvent(new ActivityEvent("refused Bearer must-not-leak-1"));
        Assert.True(c.Flush(TimeSpan.FromSeconds(3)));
        var sent = Assert.Single(Spans());
        Assert.Equal("GET /cb?token=[redacted]", sent["name"]);
        Assert.Equal("refused Bearer [redacted]", ((IReadOnlyDictionary<string, object?>)((IReadOnlyList<object?>)sent["events"]!)[0]!)["name"]);
    }

    [Fact]
    public void the_names_of_spans_and_events_and_the_status_follow_the_contract()
    {
        var cases = Sampling.Read("names").Cast<IReadOnlyDictionary<string, object?>>().ToList();
        Assert.SkipWhen(cases.Count == 0, "without the contract/ folder");
        var c = Start();
        Provider();
        foreach (var input in cases.Select(x => (string)x["input"]!))
        {
            using var span = Source.StartActivity(input);
            span!.AddEvent(new ActivityEvent(input));
            span.SetStatus(ActivityStatusCode.Error, input);
        }
        Assert.True(c.Flush(TimeSpan.FromSeconds(3)));
        var got = Spans().Select(s => string.Join('\n', s["name"], ((IReadOnlyDictionary<string, object?>)((IReadOnlyList<object?>)s["events"]!)[0]!)["name"], ((IReadOnlyDictionary<string, object?>)s["status"]!)["message"]));
        Assert.Equal(cases.Select(x => string.Join('\n', x["expected"], x["expected"], x["expected"])).Order(StringComparer.Ordinal), got.Order(StringComparer.Ordinal));
    }

    [Fact]
    public void the_user_the_variant_the_log_and_the_error_go_in_the_active_span_and_in_the_root()
    {
        var c = Start();
        Provider();
        string traceId;
        using (var server = Source.StartActivity("GET /", ActivityKind.Server))
        {
            traceId = server!.TraceId.ToHexString();
            using var inner = Source.StartActivity("handler");
            using (c.WithUser("u_4932"))
            {
                c.Flag("new-checkout", false);
                c.Write("info", "inside", null);
                c.CaptureError(new InvalidOperationException("gateway down"), null);
            }
        }
        c.Flush(TimeSpan.FromSeconds(3));
        var spans = Spans();
        var root = spans.Single(s => (string?)s["name"] == "GET /");
        var inner2 = spans.Single(s => (string?)s["name"] == "handler");
        Assert.Equal("u_4932", Attrs(root)["enduser.id"]);
        Assert.Equal("u_4932", Attrs(inner2)["enduser.id"]);
        Assert.Equal(2L, ((IReadOnlyDictionary<string, object?>)inner2["status"]!)["code"]);
        var events = ((IReadOnlyList<object?>)inner2["events"]!).Cast<IReadOnlyDictionary<string, object?>>().ToList();
        Assert.Equal("exception", Assert.Single(events)["name"]);
        var log = Assert.Single(_ingest.Items("/v1/logs"));
        Assert.Equal(traceId, log["trace_id"]);
        Assert.Equal(inner2["spanId"], log["span_id"]);
        var evt = _ingest.Events()[0];
        var trace = (IReadOnlyDictionary<string, object?>)((IReadOnlyDictionary<string, object?>)evt["contexts"]!)["trace"]!;
        Assert.Equal(traceId, trace["trace_id"]);
    }

    [Fact]
    public void the_flag_variant_goes_in_the_span_with_the_rules_loaded()
    {
        _ingest.Rules =
        [
            new Dictionary<string, object?>
            {
                ["key"] = "new-checkout",
                ["kind"] = "toggle",
                ["variants"] = new List<object?> { new Dictionary<string, object?> { ["key"] = "off", ["value"] = "false" }, new Dictionary<string, object?> { ["key"] = "on", ["value"] = "true" } },
                ["fallback"] = "off",
                ["on"] = true,
                ["rules"] = new List<object?> { new Dictionary<string, object?> { ["who"] = new Dictionary<string, object?> { ["kind"] = "everyone" }, ["percent"] = 100L, ["split"] = new Dictionary<string, object?> { ["on"] = 100L } } },
                ["rest"] = "off",
            },
        ];
        var c = Start();
        Assert.True(c.Ready(TimeSpan.FromSeconds(5)));
        Provider();
        using (Source.StartActivity("GET /", ActivityKind.Server))
        {
            using (c.WithUser("u_1")) Assert.True(c.Flag("new-checkout", false));
        }
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Equal("on", Attrs(Spans().Single())["flag.new-checkout"]);
    }

    [Fact]
    public void the_sdks_own_requests_never_become_spans()
    {
        var c = Start();
        // from .NET 9 on, HttpClient emits its spans through the "System.Net.Http" ActivitySource
        Provider(b => b.AddSource("System.Net.Http"));
        using (Source.StartActivity("GET /", ActivityKind.Server)) c.Write("info", "a log", null);
        Assert.True(c.Flush(TimeSpan.FromSeconds(3)));
        Assert.True(c.Flush(TimeSpan.FromSeconds(3)));
        var spans = Spans();
        Assert.Single(spans);
        Assert.DoesNotContain(_ingest.All(), r => r.Headers.ContainsKey("traceparent"));
    }

    [Fact]
    public async System.Threading.Tasks.Task the_apps_requests_still_become_spans()
    {
        var c = Start();
        Provider(b => b.AddSource("System.Net.Http"));
        using var http = new HttpClient();
        await http.GetAsync(_ingest.Url + "/from-app", TestContext.Current.CancellationToken);
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Contains(Spans(), s => Attrs(s).TryGetValue("url.full", out var url) && ((string)url!).EndsWith("/from-app", StringComparison.Ordinal));
        Assert.True(_ingest.At("/from-app")[0].Headers.ContainsKey("traceparent"));
    }

    [Fact]
    public void the_spans_before_init_wait_for_it()
    {
        Provider();
        using (Source.StartActivity("before", ActivityKind.Server))
        {
        }
        var c = Start();
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Equal("before", Spans().Single()["name"]);
    }

    [Fact]
    public void without_tracing_the_sdk_does_not_touch_the_apps_spans()
    {
        var c = Start();
        using var listener = new ActivityListener
        {
            ShouldListenTo = s => s.Name == Source.Name,
            Sample = (ref ActivityCreationOptions<ActivityContext> _) => ActivitySamplingResult.AllDataAndRecorded,
        };
        ActivitySource.AddActivityListener(listener);
        Activity? span;
        using (span = Source.StartActivity("without Fita"))
        {
            using (c.WithUser("u_1")) c.Write("info", "x", null);
        }
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Null(span!.GetTagItem("enduser.id"));
        Assert.False(_ingest.Items("/v1/logs")[0].ContainsKey("trace_id"));
    }

    [Fact]
    public void fita_sample_rate_wins_over_the_option()
    {
        Environment.SetEnvironmentVariable("FITA_SAMPLE_RATE", "0.25");
        try
        {
            Assert.Equal(0.25, TracerProviderBuilderExtensions.Rate(1.0));
        }
        finally
        {
            Environment.SetEnvironmentVariable("FITA_SAMPLE_RATE", null);
        }
        Assert.Equal(0.5, TracerProviderBuilderExtensions.Rate(0.5));
        Assert.Null(TracerProviderBuilderExtensions.Rate(null));
        Assert.Equal(1.0, TracerProviderBuilderExtensions.Rate(7));
        Assert.Equal(0.0, TracerProviderBuilderExtensions.Rate(-1));
    }

    // ----- a request with an error always becomes a whole trace (the sampleRate of Fita.Init) -----

    private static void Request(string name, bool error, Client c)
    {
        using var server = Source.StartActivity(name, ActivityKind.Server);
        using (Source.StartActivity(name + " database"))
        {
        }
        using var handler = Source.StartActivity(name + " handler");
        if (error) c.CaptureError(new InvalidOperationException("gateway down"), null);
    }

    [Fact]
    public void with_sample_rate_0_the_request_with_an_error_arrives_whole_and_the_one_without_does_not()
    {
        var c = Start(sampleRate: 0);
        Provider();
        Request("GET /ok", false, c);
        Request("GET /broken", true, c);
        Assert.True(c.Flush(TimeSpan.FromSeconds(3)));
        var names = Spans().Select(s => (string)s["name"]!).OrderBy(n => n, StringComparer.Ordinal).ToList();
        Assert.Equal(["GET /broken", "GET /broken database", "GET /broken handler"], names);
    }

    [Fact]
    public void with_sample_rate_1_nothing_waits()
    {
        var c = Start(sampleRate: 1);
        Provider();
        using (var server = Source.StartActivity("GET /", ActivityKind.Server))
        {
            using (Source.StartActivity("child"))
            {
            }
            c.Flush(TimeSpan.FromSeconds(3));
            // the child went out before the root span ended
            Assert.Equal("child", Spans().Single()["name"]);
        }
    }

    [Fact]
    public void fitas_sample_rate_ignores_an_app_sampler_that_drops_everything()
    {
        var c = Start();
        Provider(b => b.SetSampler(new AlwaysOffSampler()), sampleRate: 0);
        Request("GET /broken", true, c);
        Request("GET /ok", false, c);
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Equal(3, Spans().Count);
        Assert.All(Spans(), s => Assert.StartsWith("GET /broken", (string)s["name"]!, StringComparison.Ordinal));
    }

    [Fact]
    public void init_wins_over_the_option_of_the_tracing_package()
    {
        var c = Start(sampleRate: 1);
        Provider(sampleRate: 0);
        Request("GET /ok", false, c);
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Equal(3, Spans().Count);
    }

    [Fact]
    public void a_span_that_ends_after_the_root_follows_the_decision_of_its_trace()
    {
        var c = Start(sampleRate: 0);
        Provider();
        Activity late;
        using (var server = Source.StartActivity("GET /broken", ActivityKind.Server))
        {
            late = Source.StartActivity("in the background")!;
            Activity.Current = server;
            c.CaptureError(new InvalidOperationException("x"), null);
        }
        Activity lateOk;
        using (var server = Source.StartActivity("GET /ok", ActivityKind.Server))
        {
            lateOk = Source.StartActivity("in the background ok")!;
            Activity.Current = server;
        }
        late.Dispose();
        lateOk.Dispose();
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Equal(["GET /broken", "in the background"], Spans().Select(s => (string)s["name"]!).OrderBy(n => n, StringComparer.Ordinal));
    }

    [Fact]
    public void too_many_spans_in_a_trace_decide_early_and_warn()
    {
        var c = Start(sampleRate: 0);
        Provider();
        Processor().MaxSpansPerTrace = 3;
        using (var server = Source.StartActivity("GET /long", ActivityKind.Server))
        {
            for (var i = 0; i < 5; i++)
            {
                using (Source.StartActivity("query " + i))
                {
                }
            }
            c.CaptureError(new InvalidOperationException("late"), null);
        }
        Activity? errorEarly;
        using (var server = Source.StartActivity("GET /early-error", ActivityKind.Server))
        {
            using (errorEarly = Source.StartActivity("query with error"))
            {
                errorEarly!.SetStatus(ActivityStatusCode.Error);
            }
            for (var i = 0; i < 5; i++)
            {
                using (Source.StartActivity("after " + i))
                {
                }
            }
        }
        c.Flush(TimeSpan.FromSeconds(3));
        var names = Spans().Select(s => (string)s["name"]!).ToList();
        // the first one was decided by sampling (0) before the error; the second had already seen the error,
        // and goes on whole
        Assert.DoesNotContain(names, n => n.StartsWith("query ", StringComparison.Ordinal) && n != "query with error");
        Assert.Contains("query with error", names);
        Assert.Equal(5, names.Count(n => n.StartsWith("after ", StringComparison.Ordinal)));
        Assert.Contains("GET /early-error", names);
        Assert.Contains("a trace went over 3 spans", _stderr.ToString());
    }

    [Fact]
    public void too_many_traces_waiting_leave_the_oldest_out_and_warn()
    {
        var c = Start(sampleRate: 0);
        Provider();
        Processor().MaxTraces = 2;
        var open = new List<Activity>();
        for (var i = 0; i < 3; i++)
        {
            var root = Source.StartActivity("GET /" + i, ActivityKind.Server)!;
            using (Source.StartActivity("child " + i))
            {
            }
            Activity.Current = null;
            open.Add(root);
        }
        // the oldest one stopped waiting when the third arrived: the error that comes later no longer sends
        // it
        foreach (var i in new[] { 0, 2 })
        {
            Activity.Current = open[i];
            using (var error = Source.StartActivity("error " + i))
            {
                error!.SetStatus(ActivityStatusCode.Error);
            }
            Activity.Current = null;
        }
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Equal(["child 2", "error 2"], Spans().Select(s => (string)s["name"]!).Order(StringComparer.Ordinal));
        Assert.Contains("more than 2 traces waiting", _stderr.ToString());
        foreach (var root in open) root.Dispose();
    }

    [Fact]
    public void too_many_spans_held_in_all_leave_the_oldest_traces_out_and_warn()
    {
        var c = Start(sampleRate: 0);
        Provider();
        Processor().MaxHeldSpans = 4;
        var open = new List<Activity>();
        for (var i = 0; i < 3; i++)
        {
            var root = Source.StartActivity("GET /" + i, ActivityKind.Server)!;
            foreach (var name in i < 2 ? new[] { "a", "b" } : ["a"])
            {
                using (Source.StartActivity(i + " " + name))
                {
                }
            }
            Activity.Current = null;
            open.Add(root);
        }
        // 5 spans held, the limit is 4: the oldest trace stops waiting, and its later error does not send it
        foreach (var i in new[] { 0, 1 })
        {
            Activity.Current = open[i];
            using (var error = Source.StartActivity(i + " error"))
            {
                error!.SetStatus(ActivityStatusCode.Error);
            }
            Activity.Current = null;
        }
        foreach (var root in open) root.Dispose();
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Equal(["1 a", "1 b", "1 error", "GET /1"], Spans().Select(s => (string)s["name"]!).Order(StringComparer.Ordinal));
        Assert.Contains("more than 4 spans held", _stderr.ToString());
    }

    [Fact]
    public void a_trace_that_already_had_an_error_still_goes_past_every_limit()
    {
        var c = Start(sampleRate: 0);
        Provider();
        var processor = Processor();
        processor.MaxSpansPerTrace = 1;
        processor.MaxTraces = 1;
        processor.MaxHeldSpans = 1;
        var root = Source.StartActivity("GET /broken", ActivityKind.Server)!;
        using (var error = Source.StartActivity("error"))
        {
            error!.SetStatus(ActivityStatusCode.Error);
        }
        for (var i = 0; i < 3; i++)
        {
            using (Source.StartActivity("after " + i))
            {
            }
        }
        Activity.Current = null;
        // the other traces go over every limit while the first one has not ended yet
        for (var i = 0; i < 3; i++)
        {
            using (Source.StartActivity("GET /other" + i, ActivityKind.Server))
            {
                using (Source.StartActivity("other a"))
                {
                }
                using (Source.StartActivity("other b"))
                {
                }
            }
        }
        root.Dispose();
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Equal(["GET /broken", "after 0", "after 1", "after 2", "error"], Spans().Select(s => (string)s["name"]!).Order(StringComparer.Ordinal));
    }

    [Fact]
    public void a_trace_that_waits_too_long_is_dropped_without_being_sent()
    {
        var c = Start(sampleRate: 0);
        Provider();
        var processor = Processor();
        var now = 0L;
        processor.Clock = () => now;
        processor.MaxWait = TimeSpan.FromSeconds(30);
        var root = Source.StartActivity("GET /slow", ActivityKind.Server)!;
        using (Source.StartActivity("child"))
        {
        }
        c.Flush(TimeSpan.FromSeconds(1));
        now += 31 * Stopwatch.Frequency;
        c.Flush(TimeSpan.FromSeconds(1));
        Assert.Contains("waited for its root span for more than 30 s", _stderr.ToString());
        // decided without an error: the error that arrives later does not send it
        using (var late = Source.StartActivity("late"))
        {
            late!.SetStatus(ActivityStatusCode.Error);
        }
        root.Dispose();
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Empty(Spans());
    }

    [Fact]
    public void the_shutdown_does_not_send_a_trace_without_error_that_still_waits()
    {
        var c = Start(sampleRate: 0);
        Provider();
        var open = Source.StartActivity("GET /open", ActivityKind.Server)!;
        using (Source.StartActivity("child"))
        {
        }
        Activity.Current = null;
        var broken = Source.StartActivity("GET /broken", ActivityKind.Server)!;
        using (var child = Source.StartActivity("error"))
        {
            child!.SetStatus(ActivityStatusCode.Error);
        }
        Activity.Current = null;
        _provider!.Dispose();
        _provider = null;
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Equal("error", Spans().Single()["name"]);
        open.Dispose();
        broken.Dispose();
    }

    // ----- what an error is: the status, error.type, the exception event and the server's 5xx -----

    [Theory]
    [InlineData("status")]
    [InlineData("error.type")]
    [InlineData("exception")]
    [InlineData("http.response.status_code")]
    [InlineData("http.status_code")]
    public void every_form_of_error_sends_the_whole_trace(string form)
    {
        var c = Start(sampleRate: 0);
        Provider();
        using (var server = Source.StartActivity("GET /", ActivityKind.Server))
        {
            using (Source.StartActivity("check stock"))
            {
            }
            using (var handler = Source.StartActivity("handler"))
            {
                switch (form)
                {
                    case "status":
                        handler!.SetStatus(ActivityStatusCode.Error);
                        break;
                    case "error.type":
                        handler!.SetTag("error.type", "TimeoutException");
                        break;
                    case "exception":
                        handler!.AddEvent(new ActivityEvent("exception"));
                        break;
                    default:
                        server!.SetTag(form, form == "http.status_code" ? 500 : 503);
                        break;
                }
            }
        }
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Equal(["GET /", "check stock", "handler"], Spans().Select(s => (string)s["name"]!).Order(StringComparer.Ordinal));
    }

    [Theory]
    [InlineData("503", true)]
    [InlineData("404", false)]
    [InlineData("not a number", false)]
    [InlineData(500L, true)]
    [InlineData((short)500, true)]
    [InlineData(500.5, false)]
    public void the_servers_status_is_read_in_any_type(object status, bool error)
    {
        using var span = new Activity("x");
        span.SetTag("http.status_code", status);
        Assert.False(FitaProcessor.IsError(span));
        using var listener = new ActivityListener { ShouldListenTo = s => s.Name == Source.Name, Sample = (ref ActivityCreationOptions<ActivityContext> _) => ActivitySamplingResult.AllData };
        ActivitySource.AddActivityListener(listener);
        using var server = Source.StartActivity("GET /", ActivityKind.Server);
        server!.SetTag("http.status_code", status);
        Assert.Equal(error, FitaProcessor.IsError(server));
    }

    [Fact]
    public void the_old_status_in_an_attribute_is_an_error_too()
    {
        using var span = new Activity("x").SetTag("otel.status_code", "ERROR");
        Assert.True(FitaProcessor.IsError(span));
    }

    [Fact]
    public void the_decision_of_the_last_ten_thousand_traces_is_the_one_remembered()
    {
        var c = Start(sampleRate: 0);
        Provider();
        // a span that ends after the root follows its decision, while that is remembered
        Activity Late(string name)
        {
            using var root = Source.StartActivity("GET /" + name, ActivityKind.Server)!;
            var late = Source.StartActivity(name)!;
            Activity.Current = root;
            root.SetStatus(ActivityStatusCode.Error);
            return late;
        }
        var forgotten = Late("forgotten");
        for (var i = 0; i < 10_000; i++)
        {
            Activity.Current = null;
            using (Source.StartActivity("GET /ok", ActivityKind.Server))
            {
            }
        }
        var remembered = Late("remembered");
        forgotten.Dispose();
        remembered.Dispose();
        Assert.True(c.Flush(TimeSpan.FromSeconds(3)));
        Assert.Equal(["GET /forgotten", "GET /remembered", "remembered"], Spans().Select(s => (string)s["name"]!).Order(StringComparer.Ordinal));
    }

    [Fact]
    public void a_client_span_with_5xx_and_a_server_with_4xx_are_not_errors()
    {
        var c = Start(sampleRate: 0);
        Provider();
        using (var server = Source.StartActivity("GET /", ActivityKind.Server))
        {
            server!.SetTag("http.response.status_code", 404);
            using var client = Source.StartActivity("GET other", ActivityKind.Client);
            client!.SetTag("http.response.status_code", 502);
        }
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Empty(Spans());
    }

    // ----- sampling: by the trace_id, and the flag from outside does not decide -----

    private static ActivityContext Remote(string traceId, bool sampled) => new(
        ActivityTraceId.CreateFromString(traceId),
        ActivitySpanId.CreateRandom(),
        sampled ? ActivityTraceFlags.Recorded : ActivityTraceFlags.None,
        isRemote: true);

    [Fact]
    public void a_traceparent_marked_sampled_from_outside_does_not_decide()
    {
        var c = Start();
        Provider(sampleRate: 0);
        using (var server = Source.StartActivity("GET /", ActivityKind.Server, Remote("00000000000000000000000000000001", sampled: true)))
        {
            // recorded, but not sampled: the traceparent that leaves here goes without the flag
            Assert.True(server!.IsAllDataRequested);
            Assert.False(server.Recorded);
            using (var child = Source.StartActivity("child"))
            {
                Assert.False(child!.Recorded);
            }
        }
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Empty(Spans());
    }

    [Fact]
    public void a_sampled_trace_goes_as_each_span_ends()
    {
        var c = Start();
        Provider(sampleRate: 0.5);
        // the last 52 bits of the id at 0: sampled with any fraction above 0, even without the flag from
        // outside
        using (var server = Source.StartActivity("GET /", ActivityKind.Server, Remote("fffffffffffffffffff0000000000000", sampled: false)))
        {
            Assert.True(server!.Recorded);
            using (var child = Source.StartActivity("child"))
            {
                Assert.True(child!.Recorded);
            }
            c.Flush(TimeSpan.FromSeconds(3));
            Assert.Equal("child", Spans().Single()["name"]);
        }
    }

    [Fact]
    public void a_second_fita_processor_sends_nothing_and_warns()
    {
        var c = Start();
        Provider();
        using (Sdk.CreateTracerProviderBuilder().AddSource(Source.Name).SetSampler(new AlwaysOnSampler()).AddFita().Build())
        {
            using (Source.StartActivity("once", ActivityKind.Server))
            {
            }
        }
        c.Flush(TimeSpan.FromSeconds(3));
        Assert.Single(Spans());
        Assert.Contains("there is already a Fita processor in this process", _stderr.ToString());
    }

    // ----- a tracing defect never reaches the app -----

    [Fact]
    public void a_broken_tracing_package_does_not_stop_the_sends_nor_the_calls()
    {
        Bridge.Tracing = new BrokenTracing();
        var c = Start();
        Assert.True(c.Ready(TimeSpan.FromSeconds(5)));
        c.Write("info", "carries on", null);
        Assert.True(c.Flush(TimeSpan.FromSeconds(3)));
        Assert.Equal("carries on", Assert.Single(_ingest.Items("/v1/logs"))["message"]);
    }

    private static IEnumerable<int> BrokenList()
    {
        yield return 1;
        throw new InvalidOperationException("list");
    }

    private static IEnumerable<int> EndlessList()
    {
        while (true) yield return 1;
    }

    [Fact]
    public void a_list_that_throws_never_ends_or_holds_itself_hides_only_its_attribute()
    {
        var c = Start();
        Provider();
        var cycle = new List<object?>();
        cycle.Add(cycle);
        using (var span = Source.StartActivity("GET /"))
        {
            span!.SetTag("broken", BrokenList());
            span.SetTag("endless", EndlessList());
            span.SetTag("cycle", cycle);
            span.SetTag("list", new[] { "a", "b" });
            span.SetTag("order", 7);
        }
        Assert.True(c.Flush(TimeSpan.FromSeconds(3)));
        var attributes = Attrs(Assert.Single(Spans()));
        Assert.Equal(("[unreadable]", "7"), (attributes["broken"], attributes["order"]));
        static int Count(object? array) => ((IReadOnlyList<object?>)((IReadOnlyDictionary<string, object?>)array!)["values"]!).Count;
        Assert.Equal((100, 2, 1), (Count(attributes["endless"]), Count(attributes["list"]), Count(attributes["cycle"])));
    }

    [Fact]
    public void each_type_of_attribute_and_the_old_status_go_in_otlps_form()
    {
        var c = Start();
        Provider();
        using (var span = Source.StartActivity("old"))
        {
            span!.SetTag("otel.status_code", "ERROR").SetTag("otel.status_description", "token=abc12345")
                .SetTag("yes", true).SetTag("half", 0.5).SetTag("half f", 0.25f).SetTag("infinite", double.PositiveInfinity)
                .SetTag("object", new { a = 1 });
        }
        using (var span = Source.StartActivity("ok")) span!.SetTag("otel.status_code", "OK");
        using (var span = Source.StartActivity("new")) span!.SetStatus(ActivityStatusCode.Ok);
        Assert.True(c.Flush(TimeSpan.FromSeconds(3)));
        var spans = Spans().ToDictionary(s => (string)s["name"]!);
        object? Status(string name, string key) => ((IReadOnlyDictionary<string, object?>)spans[name]["status"]!).GetValueOrDefault(key);
        Assert.Equal((2L, "token=[redacted]", 1L, 1L), (Status("old", "code"), Status("old", "message"), Status("ok", "code"), Status("new", "code")));
        var attributes = Attrs(spans["old"]);
        Assert.Equal((true, 0.5, 0.25, "Infinity"), (attributes["yes"], attributes["half"], attributes["half f"], attributes["infinite"]));
        // OTLP in JSON does not have the object here, and the old status has already become the status
        Assert.Equal(["half", "half f", "infinite", "yes"], attributes.Keys.Order(StringComparer.Ordinal));
    }

    [Fact]
    public void in_development_the_spans_stay_here()
    {
        _client = new Client(TextWriter.Synchronized(_stderr), _ => null);
        _client.Init(new FitaOptions { Key = TestKey, Host = _ingest.Url, Env = "development", CaptureUnhandled = false, FlushOnExit = false });
        Provider();
        Source.StartActivity("GET /")!.Dispose();
        _client.Flush(TimeSpan.FromSeconds(1));
        Assert.Empty(_ingest.All());
        Assert.Contains("(development, not sent) trace", _stderr.ToString());
    }

    [Fact]
    public void before_init_only_the_last_two_thousand_spans_wait()
    {
        Provider();
        for (var i = 0; i < 2005; i++) Source.StartActivity("n" + i)!.Dispose();
        var c = Start();
        Assert.True(c.Flush(TimeSpan.FromSeconds(5)));
        var names = Spans().Select(s => (string)s["name"]!).ToHashSet();
        Assert.Equal(2000, names.Count);
        Assert.DoesNotContain("n4", names);
        Assert.Contains("n5", names);
        Assert.Contains("n2004", names);
    }

    [Fact]
    public void the_providers_flush_sends_what_waited_for_init()
    {
        Provider();
        Source.StartActivity("before")!.Dispose();
        var c = Start();
        Assert.True(_provider!.ForceFlush(1000));
        Assert.Equal(1, c.Pending);
    }

    [Fact]
    public void a_sample_rate_that_is_not_a_number_keeps_everything()
    {
        Assert.Equal(1.0, TracerProviderBuilderExtensions.Rate(double.NaN));
        Assert.True(FitaProcessor.Sampled(default, 1));
        Assert.False(FitaProcessor.Sampled(default, double.NaN));
    }

    public void Dispose()
    {
        _provider?.Dispose();
        _client?.Close(TimeSpan.FromMilliseconds(500));
        _ingest.Dispose();
        if (Bridge.Tracing is not null) Bridge.Tracing = null;
    }
}

/// <summary>A tracing package where everything throws.</summary>
internal sealed class BrokenTracing : ITracingBridge
{
    private sealed class Scope : IDisposable
    {
        public void Dispose() => throw new InvalidOperationException("end");
    }

    private int _calls;

    // now at the start, now at the end
    public IDisposable? Suppress() => _calls++ % 2 == 0 ? throw new InvalidOperationException("start") : new Scope();

    public void Flush() => throw new InvalidOperationException("flush");
}
