using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using FitaSh.Tests;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using OpenTelemetry.Trace;
using Xunit;
using Map = System.Collections.Generic.IReadOnlyDictionary<string, object?>;

namespace FitaSh.Tracing.Tests;

/// <summary>What each request carries: its route, its device, its steps, its user; and the requests that
/// become neither a trace nor a metric.</summary>
public sealed partial class HostBuilder
{
    private static readonly SocketsHttpHandler Direct = new() { UseProxy = false };

    private static List<Map> StepsOf(Map evt) => evt.TryGetValue("breadcrumbs", out var b) ? [.. ((IReadOnlyList<object?>)((Map)b!)["values"]!).Cast<Map>()] : [];

    private static void Sends() => Assert.True(Fita.Flush(TimeSpan.FromSeconds(5)));

    [Fact]
    public async Task an_error_carries_the_route_and_what_was_around_it_even_from_the_error_page()
    {
        await using (var app = await Start(Settings(), b => b.AddFita(), app =>
        {
            app.UseExceptionHandler(e => e.Run(context => context.Response.WriteAsync("sorry")));
            app.MapGet("/orders/{id}", IResult (string id) =>
            {
                using var user = Fita.WithUser("u_" + id);
                using var fields = Fita.WithFields(new { order = id });
                Fita.Info("charging " + id);
                Fita.Track("viewed");
                throw new InvalidOperationException("declined");
            });
        }))
        {
            await Task.WhenAll(Enumerable.Range(0, 20).Select(n => app.Get("/orders/" + n + "?token=secret")));
        }
        Sends();
        var events = _ingest.Events();
        Assert.Equal(20, events.Count);
        foreach (var evt in events)
        {
            var id = (string)((Map)evt["extra"]!)["order"]!;
            ContractSame(new() { ["method"] = "GET", ["url"] = "/orders/{id}" }, evt["request"]);
            Assert.Equal("u_" + id, ((Map)evt["user"]!)["id"]);
            Assert.Equal("charging " + id, Assert.Single(StepsOf(evt), s => (string)s["category"]! == "log" && ((string)s["message"]!).StartsWith("charging", StringComparison.Ordinal))["message"]);
        }
        Assert.All(_ingest.Items("/v1/events"), e => Assert.Equal("/orders/{id}", e["path"]));
    }

    private static void ContractSame(Dictionary<string, object?> expected, object? actual) =>
        Assert.Equal(expected.OrderBy(p => p.Key), ((Map)actual!).OrderBy(p => p.Key));

    [Fact]
    public async Task the_flags_of_a_request_know_its_device()
    {
        _ingest.Rules = [new Dictionary<string, object?>
        {
            ["key"] = "phone",
            ["kind"] = "toggle",
            ["variants"] = new List<object?> { new Dictionary<string, object?> { ["key"] = "on", ["value"] = "true" }, new Dictionary<string, object?> { ["key"] = "off", ["value"] = "false" } },
            ["fallback"] = "off",
            ["on"] = true,
            ["rules"] = new List<object?> { new Dictionary<string, object?>
            {
                ["who"] = new Dictionary<string, object?> { ["kind"] = "device", ["value"] = "mobile" },
                ["percent"] = 100L,
                ["split"] = new Dictionary<string, object?> { ["on"] = 100L },
            } },
        }];
        await using var app = await Start(Settings(), b => b.AddFita(), app => app.MapGet("/", () => Fita.Flag("phone", false) ? "phone" : "other"));
        Assert.True(Fita.Ready(TimeSpan.FromSeconds(5)));
        Assert.Equal("other", await (await app.Get("/")).Content.ReadAsStringAsync(TestContext.Current.CancellationToken));
        app.Http.DefaultRequestHeaders.TryAddWithoutValidation("User-Agent", "Mozilla/5.0 (iPhone; CPU iPhone OS 18_2 like Mac OS X) Mobile/15E148");
        Assert.Equal("phone", await (await app.Get("/")).Content.ReadAsStringAsync(TestContext.Current.CancellationToken));
    }

    private void RoutineApp(WebApplication app)
    {
        async Task<IResult> Probe()
        {
            using var http = new HttpClient(Direct, disposeHandler: false);
            await http.GetAsync(_ingest.Url + "/ping");
            Fita.Span("check the database", () => { });
            Fita.Error("probed");
            return Results.StatusCode(503);
        }
        app.MapGet("/healthz/{part?}", Probe);
        app.MapGet("/internal/ping", Probe);
        app.MapGet("/assets/app.js", () => "x");
        app.MapPost("/assets/app.js", () => "x");
        app.MapGet("/orders", () => Fita.Span("calculate", () => "x"));
    }

    [Theory]
    [InlineData(1.0), InlineData(0.0000001)]
    public async Task probes_and_static_files_become_neither_a_trace_nor_a_metric(double rate)
    {
        var fita = Settings(new() { ["IgnorePaths"] = new[] { "/internal" }, ["SampleRate"] = rate });
        await using (var app = await Start(fita, b =>
        {
            b.AddFita();
            b.AddFitaTracing();
        }, RoutineApp))
        {
            foreach (var path in new[] { "/healthz", "/healthz/db?x=1", "/internal/ping", "/assets/app.js", "/orders" }) await app.Get(path);
            await app.Http.PostAsync(app.Address + "/assets/app.js", null, TestContext.Current.CancellationToken);
        }
        Sends();
        // the test's own calls to the app are HttpClient's too, outside any request
        var spans = Spans().Where(s => !s.ContainsKey("parentSpanId") ? (long)s["kind"]! != 3 : true).Where(s => (long)s["kind"]! != 3 || ((string)Attrs(s)["url.full"]!).EndsWith("/ping", StringComparison.Ordinal)).Select(s => (string)s["name"]!).Order(StringComparer.Ordinal);
        if (rate == 1.0) Assert.Equal(["GET /orders", "POST /assets/app.js", "calculate"], spans);
        else Assert.Empty(spans);
        Assert.Equal(["GET /orders 200", "POST /assets/app.js 200"], Measured().Keys.Order(StringComparer.Ordinal));
        // what the probe logs is the app's own
        Assert.Equal(3, _ingest.Items("/v1/logs").Count(l => (string)l["message"]! == "probed"));
    }

    [Fact]
    public async Task trace_routine_and_ignore_static_assets_keep_them()
    {
        await using (var app = await Start(Settings(new() { ["TraceRoutine"] = true, ["IgnoreStaticAssets"] = false }), b =>
        {
            b.AddFita();
            b.AddFitaTracing();
        }, RoutineApp))
        {
            await app.Get("/healthz");
            await app.Get("/assets/app.js");
        }
        Sends();
        Assert.Equal(["GET /assets/app.js", "GET /healthz/{part?}"], Spans().Where(s => (long)s["kind"]! == 2).Select(s => (string)s["name"]!).Order(StringComparer.Ordinal));
        Assert.Equal(2, Measured().Count);
    }

    [Fact]
    public async Task the_traceparent_goes_only_to_the_apps_own_addresses_and_the_path_of_a_call_hides_its_secret()
    {
        using var other = new FakeIngest();
        await using (var app = await Start(Settings(new() { ["TracePropagationTargets"] = new[] { _ingest.Url } }), b =>
        {
            b.AddFita();
            b.AddFitaTracing();
        }, app => app.MapGet("/", async () =>
        {
            using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false });
            await http.GetAsync(_ingest.Url + "/mine");
            await http.GetAsync(other.Url + "/bot123:AAsecret/sendMessage");
            // a message in the app's own queue continues the trace
            var headers = new Dictionary<string, string>();
            DistributedContextPropagator.Current.Inject(Activity.Current, headers, static (carrier, name, value) => ((Dictionary<string, string>)carrier!)[name] = value);
            return headers.ContainsKey("traceparent") ? Results.Ok() : Results.NotFound();
        })))
        {
            Assert.Equal(HttpStatusCode.OK, (await app.Get("/")).StatusCode);
        }
        Assert.False(DistributedContextPropagator.Current is FitaPropagator);
        Sends();
        Assert.True(_ingest.At("/mine")[0].Headers.ContainsKey("traceparent"));
        Assert.False(other.At("/bot123:AAsecret/sendMessage")[0].Headers.ContainsKey("traceparent"));
        var call = Spans().Single(s => (long)s["kind"]! == 3 && ((string)Attrs(s)["url.full"]!).StartsWith(other.Url, StringComparison.Ordinal));
        Assert.Equal(other.Url + "/[redacted]/sendMessage", Attrs(call)["url.full"]);
    }

    private sealed class Job : BackgroundService
    {
        protected override async Task ExecuteAsync(CancellationToken stoppingToken)
        {
            using var user = Fita.WithUser("u_job");
            await Task.Yield();
            throw new InvalidOperationException("the job broke");
        }
    }

    [Fact]
    public async Task the_error_that_escapes_from_a_background_service_goes_once_with_its_user()
    {
        await using (await Start(Settings(), b =>
        {
            b.AddFita();
            b.Services.AddHostedService<Job>();
            b.Services.Configure<HostOptions>(o => o.BackgroundServiceExceptionBehavior = BackgroundServiceExceptionBehavior.Ignore);
        }, _ => { }))
        {
            _ingest.WaitFor("/api/1/envelope/");
        }
        Sends();
        var evt = Assert.Single(_ingest.Events());
        Assert.Equal("u_job", ((Map)evt["user"]!)["id"]);
        Assert.Equal("the job broke", Last(evt)["value"]);
        ContractSame(new() { ["type"] = "background_service", ["handled"] = false }, Last(evt)["mechanism"]);
    }

    [Fact]
    public void the_apps_own_opentelemetry_gets_the_spans_of_the_sdk_and_the_routine_by_its_path()
    {
        Fita.Init(new FitaOptions { Key = Tracing.TestKey, Host = _ingest.Url, Release = "r1", CaptureUnhandled = false, FlushOnExit = false });
        using var source = new ActivitySource("app");
        using (OpenTelemetry.Sdk.CreateTracerProviderBuilder().AddSource("app").AddFita().Build())
        {
            void Request(string path)
            {
                using var request = source.StartActivity("request", ActivityKind.Server);
                request?.SetTag("http.request.method", "GET");
                request?.SetTag("url.path", path);
                Fita.Span("work", () => { });
            }
            Request("/healthz");
            Request("/orders");
            using var driver = source.StartActivity("insert", ActivityKind.Client);
            driver?.AddException(new InvalidOperationException("23505: duplicate key\n\nDETAIL: Key (email)=(ana@example.com) already exists."));
            driver?.SetStatus(ActivityStatusCode.Error, "23505: duplicate key\n\nDETAIL: Key (email)=(ana@example.com) already exists.");
        }
        Sends();
        Assert.Equal(["insert", "request", "work"], Spans().Select(s => (string)s["name"]!).Order(StringComparer.Ordinal));
        var body = string.Concat(_ingest.At("/v1/traces").Select(r => r.Body));
        Assert.Contains("23505: duplicate key", body);
        Assert.DoesNotContain("ana@example.com", body);
    }
}
