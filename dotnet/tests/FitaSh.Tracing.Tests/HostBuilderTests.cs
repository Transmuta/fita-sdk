using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Security.Claims;
using System.Text.Json;
using System.Threading.Tasks;
using FitaSh.AspNetCore;
using FitaSh.Internal;
using FitaSh.Tests;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Hosting.Server;
using Microsoft.AspNetCore.Hosting.Server.Features;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Http.Features;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using OpenTelemetry.Trace;
using Xunit;

namespace FitaSh.Tracing.Tests;

/// <summary>A minimal, real ASP.NET Core app (Kestrel on a free port, appsettings.json in a folder of its
/// own), with the SDK's global client: <c>builder.AddFita()</c>, the configuration, the user of
/// <c>HttpContext.User</c>, the error only once and <c>builder.AddFitaTracing()</c>.</summary>
[Collection("bridge")]
public sealed partial class HostBuilder : IDisposable
{
    private readonly FakeIngest _ingest = new();
    private readonly DirectoryInfo _root = Directory.CreateTempSubdirectory("fita-app-");
    private readonly Dictionary<string, string?> _environment = [];

    private sealed record App(WebApplication Web, HttpClient Http, string Address) : IAsyncDisposable
    {
        public Task<HttpResponseMessage> Get(string path) => Http.GetAsync(Address + path, TestContext.Current.CancellationToken);

        public async ValueTask DisposeAsync()
        {
            try
            {
                await Web.StopAsync(TestContext.Current.CancellationToken);
            }
            finally
            {
                Http.Dispose();
                await Web.DisposeAsync();
            }
        }
    }

    private void Env(string name, string? value)
    {
        if (!_environment.ContainsKey(name)) _environment[name] = Environment.GetEnvironmentVariable(name);
        Environment.SetEnvironmentVariable(name, value);
    }

    private Dictionary<string, object?> Settings(Dictionary<string, object?>? more = null)
    {
        var fita = new Dictionary<string, object?>
        {
            ["Key"] = Tracing.TestKey,
            ["Host"] = _ingest.Url,
            ["CaptureUnhandled"] = false,
            ["FlushOnExit"] = false,
        };
        foreach (var (k, v) in more ?? []) fita[k] = v;
        return fita;
    }

    // The fake users: a middleware after Fita's plays the part of authentication.
    private static void SignIn(WebApplication app) => app.Use((context, next) =>
    {
        if (context.Request.Query["as"] is { Count: > 0 } who)
            context.User = new ClaimsPrincipal(new ClaimsIdentity([new Claim(ClaimTypes.NameIdentifier, who.ToString()), new Claim(ClaimTypes.Name, "Ana Souza")], "test"));
        return next(context);
    });

    private async Task<App> Start(
        Dictionary<string, object?> fita,
        Action<WebApplicationBuilder> setup,
        Action<WebApplication> routes,
        string environment = "Production")
    {
        var json = new Dictionary<string, object?>
        {
            ["Fita"] = fita,
            ["Logging"] = new Dictionary<string, object?> { ["LogLevel"] = new Dictionary<string, object?> { ["Default"] = "Information", ["Microsoft"] = "Warning" } },
        };
        await File.WriteAllTextAsync(Path.Combine(_root.FullName, "appsettings.json"), JsonSerializer.Serialize(json), TestContext.Current.CancellationToken);
        var builder = WebApplication.CreateBuilder(new WebApplicationOptions { ContentRootPath = _root.FullName, EnvironmentName = environment });
        builder.WebHost.UseUrls("http://127.0.0.1:0");
        builder.Logging.ClearProviders();
        setup(builder);
        var app = builder.Build();
        routes(app);
        await app.StartAsync(TestContext.Current.CancellationToken);
        var address = app.Services.GetRequiredService<IServer>().Features.Get<IServerAddressesFeature>()!.Addresses.First();
        return new App(app, new HttpClient(new SocketsHttpHandler { UseProxy = false }), address);
    }

    private static IReadOnlyDictionary<string, object?> Last(IReadOnlyDictionary<string, object?> evt) =>
        (IReadOnlyDictionary<string, object?>)((IReadOnlyList<object?>)((IReadOnlyDictionary<string, object?>)evt["exception"]!)["values"]!)[^1]!;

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
    public async Task one_step_reads_appsettings_the_code_wins_over_it_and_fita_variables_win_over_both()
    {
        Env("FITA_RELEASE", "from-environment");
        await using (var app = await Start(
            Settings(new() { ["Service"] = "from-appsettings", ["Release"] = "from-appsettings", ["Redact"] = new Dictionary<string, object?> { ["Fields"] = new[] { "inner_order" } } }),
            b => b.AddFita(o => o.Service = "from-code"),
            app => app.MapGet("/ok", (ILogger<HostBuilder> log) =>
            {
                log.LogInformation("order {Order} confirmed {InnerOrder}", 88231, "x-77");
                Fita.Info("direct", new { inner_order = "x-78" });
                return Results.Ok();
            })))
        {
            Assert.Equal(HttpStatusCode.OK, (await app.Get("/ok")).StatusCode);
        }
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(3)));
        var logs = _ingest.Items("/v1/logs");
        var logged = logs.Single(l => (string?)l["message"] == "order 88231 confirmed [redacted]");
        Assert.Equal(("from-code", "from-environment", "production"), ((string)logged["service"]!, (string)logged["release"]!, (string)logged["env"]!));
        Assert.Equal(88231L, logged["Order"]);
        Assert.Equal("[redacted]", logs.Single(l => (string?)l["message"] == "direct")["inner_order"]);
        // the filter in appsettings (Microsoft: Warning) applies to Fita too
        Assert.DoesNotContain(logs, l => (l.GetValueOrDefault("logger") as string)?.StartsWith("Microsoft", StringComparison.Ordinal) == true);
    }

    [Fact]
    public async Task every_key_in_appsettings_is_read_and_the_unreadable_ones_warn_and_are_ignored()
    {
        var stderr = new StringWriter();
        var before = Console.Error;
        Console.SetError(TextWriter.Synchronized(stderr));
        try
        {
            await using var app = await Start(
                Settings(new()
                {
                    ["Region"] = "br",
                    ["Env"] = "staging",
                    ["LogLevel"] = "warn",
                    ["SampleRate"] = "0,5",
                    ["AutoUser"] = "maybe",
                    ["Enabled"] = true,
                    ["BufferBytes"] = "many",
                    ["FlagsInterval"] = "now",
                    ["Batch"] = new Dictionary<string, object?> { ["Interval"] = "00:00:02", ["MaxItems"] = 50, ["MaxBytes"] = 2048 },
                    ["Redact"] = new Dictionary<string, object?> { ["Allow"] = new[] { "cpf" }, ["FieldPatterns"] = new[] { "^inner_", "(" }, ["Patterns"] = false },
                }),
                b =>
                {
                    b.AddFita();
                    b.AddFita();
                },
                app => app.MapGet("/ok", () => "ok"));
        }
        finally
        {
            Console.SetError(before);
        }
        var client = Fita.Client;
        var c = client.Current!;
        Assert.Equal(("staging", 2, (double?)null, true), (c.Env, c.MinLevel, c.SampleRate, c.AutoUser));
        Assert.Equal(new Batching(TimeSpan.FromSeconds(2), 50, 2048), c.Batch);
        Assert.Equal((10 * 1024 * 1024, TimeSpan.FromSeconds(30)), (c.BufferBytes, c.FlagsInterval));
        Assert.Equal((false, false, true), (c.Policy.Patterns, c.Policy.IsSecretName("cpf"), c.Policy.IsSecretName("inner_1")));
        var warnings = stderr.ToString();
        Assert.Contains("Fita:SampleRate = \"0,5\" is not a number between 0 and 1, with a decimal point: it is ignored.", warnings);
        Assert.Contains("Fita:AutoUser = \"maybe\" is not true or false", warnings);
        Assert.Contains("Fita:BufferBytes = \"many\" is not an integer", warnings);
        Assert.Contains("Fita:FlagsInterval = \"now\" is not a time like 00:00:01", warnings);
        Assert.Contains("Fita:Redact:FieldPatterns = \"(\" is not a regular expression", warnings);
        Assert.Contains("builder.AddFita() was called again; the first one stays.", warnings);
    }

    /// <summary>A request where everything the SDK reads throws.</summary>
    private sealed class BrokenRequest : HttpRequestFeature, IHttpRequestFeature
    {
        string IHttpRequestFeature.Method
        {
            get => throw new InvalidOperationException("method");
            set => _ = value;
        }
    }

    [Fact]
    public async Task a_defect_in_the_measurements_or_in_tracing_never_reaches_the_request()
    {
        Bridge.Tracing = new BrokenTracing();
        var services = new ServiceCollection();
        services.AddFita(o =>
        {
            o.Key = Tracing.TestKey;
            o.Host = _ingest.Url;
            o.CaptureUnhandled = false;
            o.FlushOnExit = false;
        });
        await using var provider = services.BuildServiceProvider();
        var pipeline = new ApplicationBuilder(provider);
        pipeline.UseFita();
        pipeline.Run(context => context.Response.WriteAsync("ok"));
        var run = pipeline.Build();
        using var body = new MemoryStream();
        var features = new FeatureCollection();
        features.Set<IHttpRequestFeature>(new BrokenRequest());
        features.Set<IHttpResponseFeature>(new HttpResponseFeature());
        features.Set<IHttpResponseBodyFeature>(new StreamResponseBodyFeature(body));
        using (var span = new System.Diagnostics.Activity("Microsoft.AspNetCore.Hosting.HttpRequestIn").Start())
        {
            span.IsAllDataRequested = true;
            await run(new DefaultHttpContext(features));
        }
        Assert.Equal("ok", System.Text.Encoding.UTF8.GetString(body.ToArray()));
        Fita.Info("the rest carries on");
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(3)));
        Assert.Single(_ingest.Items("/v1/logs"));
    }

    // the measured requests: "METHOD route status" and how many
    private Dictionary<string, long> Measured() => _ingest.Points().Where(p => p.Name == "http.server.request.duration").ToDictionary(
        p => p.Labels["http.request.method"] + " " + p.Labels.GetValueOrDefault("http.route", "-") + " " + p.Labels.GetValueOrDefault("http.response.status_code", "-"),
        p => (long)p.Data["count"]!);

    [Fact]
    public async Task with_fita_not_answering_the_host_stop_and_the_end_of_the_process_wait_2_seconds_in_all()
    {
        var watch = new System.Diagnostics.Stopwatch();
        await using (var app = await Start(Settings(), b => b.AddFita(), app => app.MapGet("/ok", () => "ok")))
        {
            Assert.True(Fita.Ready(TimeSpan.FromSeconds(5)));
            _ingest.Delay = TimeSpan.FromSeconds(30);
            await app.Get("/ok");
            Fita.Info("stopping");
            watch.Start();
        }
        Assert.InRange(watch.Elapsed, TimeSpan.FromSeconds(1.5), TimeSpan.FromSeconds(3.5));
        // the shutdown has already waited for the whole share: the end of the process tries, and does not
        // wait again
        watch.Restart();
        Assert.False(Bridge.FlushBeforeExit());
        Assert.InRange(watch.Elapsed, TimeSpan.Zero, TimeSpan.FromSeconds(0.5));
    }

    [Fact]
    public async Task each_request_is_measured_once_by_the_route_template_and_never_by_the_url()
    {
        await using (var app = await Start(Settings(), b => b.AddFita(), app =>
        {
            app.UseFita(); // does not measure again
            app.UseExceptionHandler("/error");
            app.Use(async (context, next) =>
            {
                if (context.Request.Path == "/refused") context.Response.StatusCode = 401;
                else await next(context);
            });
            app.UseRouting();
            app.MapGet("/error", () => Results.StatusCode(500));
            app.MapGet("/orders/{id}", async (string id) =>
            {
                await Task.Delay(30);
                return Results.Text("ok " + id);
            });
            app.MapPost("/v1/checkout", () => Results.StatusCode(502));
            app.MapGet("/broken/{id}", IResult (string id) => throw new InvalidOperationException("broke " + id));
            app.MapGet("/slow/{id}", async (HttpContext context) => await Task.Delay(30_000, context.RequestAborted));
        }))
        {
            foreach (var path in new[] { "/orders/88231?token=must-not-leak", "/orders/88232", "/broken/88233", "/refused", "/nothing/88234" }) await app.Get(path);
            await app.Http.PostAsync(app.Address + "/v1/checkout", null, TestContext.Current.CancellationToken);
            using var leave = new System.Threading.CancellationTokenSource(TimeSpan.FromMilliseconds(300));
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => app.Http.GetAsync(app.Address + "/slow/88235", leave.Token));
            await Task.Delay(300, TestContext.Current.CancellationToken);
        }
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(3)));
        Assert.Equal(
            new Dictionary<string, long>
            {
                ["GET /orders/{id} 200"] = 2,
                ["GET /broken/{id} 500"] = 1,
                ["GET - 401"] = 1,
                ["GET - 404"] = 1,
                ["POST /v1/checkout 502"] = 1,
                // the caller gave up before the response
                ["GET /slow/{id} -"] = 1,
            },
            Measured());
        var orders = _ingest.Points().Single(p => p.Labels.GetValueOrDefault("http.route") == "/orders/{id}");
        Assert.Equal(("histogram", "s"), (orders.Kind, orders.Unit));
        Assert.InRange(Convert.ToDouble(orders.Data["sum"]), 0.055, 5);
        Assert.All(_ingest.At("/v1/metrics"), r => Assert.DoesNotContain("8823", r.Body));
    }

    [Fact]
    public async Task the_apps_error_page_does_not_take_the_place_of_the_requests_route()
    {
        await using (var app = await Start(Settings(), b => b.AddFita(), app =>
        {
            app.UseStatusCodePagesWithReExecute("/error/{0}");
            app.MapGet("/error/{code}", (string code) => Results.Text("page for " + code));
            app.MapGet("/orders/{id}", (string id) => id == "1" ? Results.Text("ok") : Results.StatusCode(404));
        }))
        {
            Assert.Equal("page for 404", await (await app.Get("/orders/2")).Content.ReadAsStringAsync(TestContext.Current.CancellationToken));
            await app.Get("/orders/1");
            await app.Get("/nothing/88234");
            await app.Get("/error/500");
        }
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(3)));
        Assert.Equal(
            new Dictionary<string, long>
            {
                ["GET /orders/{id} 404"] = 1,
                ["GET /orders/{id} 200"] = 1,
                ["GET - 404"] = 1,
                // the page asked for directly is a route like any other
                ["GET /error/{code} 200"] = 1,
            },
            Measured());
    }

    [Fact]
    public async Task an_error_nobody_handles_is_measured_as_a_500_and_appsettings_turns_the_requests_off()
    {
        await using (var app = await Start(Settings(), b => b.AddFita(), app => app.MapGet("/broken/{id}", IResult (string id) => throw new InvalidOperationException(id))))
        {
            await app.Get("/broken/1");
        }
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(3)));
        Assert.Equal(new Dictionary<string, long> { ["GET /broken/{id} 500"] = 1 }, Measured());

        Fita.Close(TimeSpan.FromSeconds(1));
        Fita.Reopen();
        var before = _ingest.At("/v1/metrics").Count;
        await using (var app = await Start(Settings(new() { ["Metrics"] = "app" }), b => b.AddFita(), app => app.MapGet("/ok", () => "ok")))
        {
            await app.Get("/ok");
        }
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(3)));
        Assert.Equal(before, _ingest.At("/v1/metrics").Count);
    }

    [Fact]
    public async Task without_use_fita_the_error_that_escapes_a_request_goes_once_and_the_500_stays()
    {
        await using (var app = await Start(Settings(), b => b.AddFita(), app =>
        {
            // the app.UseFita() of someone who sets things up by hand does nothing with builder.AddFita():
            // the error goes once
            app.UseFita();
            app.MapGet("/broken", IResult () => throw new InvalidOperationException("broke in the route"));
        }))
        {
            Assert.Equal(HttpStatusCode.InternalServerError, (await app.Get("/broken")).StatusCode);
        }
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(3)));
        var evt = Assert.Single(_ingest.Events());
        Assert.Equal("broke in the route", Last(evt)["value"]);
        Assert.Equal(false, ((IReadOnlyDictionary<string, object?>)Last(evt)["mechanism"]!)["handled"]);
    }

    [Fact]
    public async Task an_error_the_exception_handler_handles_goes_once_and_the_answer_is_the_apps()
    {
        await using (var app = await Start(Settings(), b => b.AddFita(), app =>
        {
            app.UseExceptionHandler("/error");
            app.MapGet("/error", () => Results.Text("something went wrong", statusCode: 500));
            app.MapGet("/broken", IResult () => throw new InvalidOperationException("handled by the handler"));
        }))
        {
            var response = await app.Get("/broken");
            Assert.Equal(HttpStatusCode.InternalServerError, response.StatusCode);
            Assert.Equal("something went wrong", await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken));
        }
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(3)));
        Assert.Equal("handled by the handler", Last(Assert.Single(_ingest.Events()))["value"]);
    }

    [Fact]
    public async Task in_development_the_error_page_still_shows_and_the_error_goes_once()
    {
        await using (var app = await Start(
            Settings(new() { ["Env"] = "production" }),
            b => b.AddFita(),
            app => app.MapGet("/broken", IResult () => throw new InvalidOperationException("on the error page")),
            environment: "Development"))
        {
            var response = await app.Get("/broken");
            Assert.Equal(HttpStatusCode.InternalServerError, response.StatusCode);
            Assert.Contains("on the error page", await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken));
        }
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(3)));
        Assert.Equal("on the error page", Last(Assert.Single(_ingest.Events()))["value"]);
    }

    [Fact]
    public async Task the_development_host_becomes_the_development_env_that_writes_and_does_not_send()
    {
        var stderr = new StringWriter();
        var before = Console.Error;
        Console.SetError(TextWriter.Synchronized(stderr));
        try
        {
            await using var app = await Start(Settings(), b => b.AddFita(), app => app.MapGet("/ok", () =>
            {
                Fita.Info("local");
                return Results.Ok();
            }), environment: "Development");
            await app.Get("/ok");
            Fita.Flush(TimeSpan.FromSeconds(1));
        }
        finally
        {
            Console.SetError(before);
        }
        Assert.Empty(_ingest.At("/v1/logs"));
        Assert.Contains("(development, not sent) log", stderr.ToString());
        Assert.Contains("\"env\":\"development\"", stderr.ToString());
    }

    [Fact]
    public async Task the_logged_in_user_becomes_the_requests_user_and_with_user_wins()
    {
        await using (var app = await Start(Settings(), b =>
        {
            b.AddFita();
            b.AddFitaTracing();
        }, app =>
        {
            SignIn(app);
            app.MapGet("/order", (ILogger<HostBuilder> log) =>
            {
                log.LogInformation("through ILogger");
                Fita.Info("through Fita");
                Fita.CaptureError(new InvalidOperationException("gateway down"));
                return Results.StatusCode(502);
            });
            app.MapGet("/explicit", () =>
            {
                using (Fita.WithUser("u_other")) Fita.Info("explicit");
                return Results.Ok();
            });
        }))
        {
            await app.Get("/order?as=u_4932");
            await app.Get("/order");
            await app.Get("/explicit?as=u_4932");
        }
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(3)));
        var logs = _ingest.Items("/v1/logs");
        Assert.Equal(["u_4932", null], logs.Where(l => (string?)l["message"] == "through ILogger").Select(l => l.GetValueOrDefault("user_id")));
        Assert.Equal(["u_4932", null], logs.Where(l => (string?)l["message"] == "through Fita").Select(l => l.GetValueOrDefault("user_id")));
        Assert.Equal("u_other", logs.Single(l => (string?)l["message"] == "explicit")["user_id"]);
        var events = _ingest.Events();
        Assert.Equal(2, events.Count);
        Assert.Contains(events, e => e.GetValueOrDefault("user") is IReadOnlyDictionary<string, object?> u && (string?)u["id"] == "u_4932");
        // only the id: neither the user's name nor the email goes out
        Assert.DoesNotContain("Ana Souza", string.Join("\n", _ingest.All().Select(r => r.Body)));
        var servers = Spans().Where(s => (long)s["kind"]! == 2).ToList();
        Assert.Equal(3, servers.Count);
        Assert.Equal(1, servers.Count(s => Attrs(s).GetValueOrDefault("enduser.id") as string == "u_4932"));
        Assert.Equal(1, servers.Count(s => Attrs(s).GetValueOrDefault("enduser.id") as string == "u_other"));
    }

    [Fact]
    public async Task auto_user_false_in_appsettings_leaves_the_user_out()
    {
        await using (var app = await Start(Settings(new() { ["AutoUser"] = false }), b => b.AddFita(), app =>
        {
            SignIn(app);
            app.MapGet("/order", () =>
            {
                Fita.Info("no user");
                return Results.Ok();
            });
        }))
        {
            await app.Get("/order?as=u_4932");
        }
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(3)));
        Assert.False(_ingest.Items("/v1/logs").Single(l => (string?)l["message"] == "no user").ContainsKey("user_id"));
    }

    [Fact]
    public async Task add_fita_tracing_measures_asp_net_core_and_http_client_and_keeps_only_the_requests_with_an_error()
    {
        await using (var app = await Start(Settings(new() { ["SampleRate"] = 0 }), b =>
        {
            b.AddFita(o => o.TracePropagationTargets = ["127.0.0.1"]);
            b.AddFitaTracing();
        }, app =>
        {
            app.MapGet("/ok", async () =>
            {
                using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false });
                await http.GetAsync(_ingest.Url + "/from-app-ok");
                return Results.Ok();
            });
            app.MapGet("/handled", async () =>
            {
                using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false });
                await http.GetAsync(_ingest.Url + "/from-app");
                Fita.CaptureError(new InvalidOperationException("gateway down"));
                return Results.StatusCode(502);
            });
            app.MapGet("/broken", IResult () => throw new InvalidOperationException("broke"));
        }))
        {
            await app.Get("/ok?token=must-not-leak");
            await app.Get("/handled?token=must-not-leak");
            await app.Get("/broken");
        }
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(3)));
        var spans = Spans();
        var servers = spans.Where(s => (long)s["kind"]! == 2).ToList();
        Assert.Equal(["GET /broken", "GET /handled"], servers.Select(s => (string)s["name"]!).Order(StringComparer.Ordinal));
        Assert.All(servers, s => Assert.Equal(2L, ((IReadOnlyDictionary<string, object?>)s["status"]!)["code"]));
        var broken = Attrs(servers.Single(s => (string?)s["name"] == "GET /broken"));
        Assert.Equal(("GET", "/broken", "/broken", "500"), ((string)broken["http.request.method"]!, (string)broken["http.route"]!, (string)broken["url.path"]!, (string)broken["http.response.status_code"]!));
        Assert.Equal("System.InvalidOperationException", broken["error.type"]);
        // the test's own requests to the app are HttpClient's too: the one that matters is the one inside the
        // request
        var client = Assert.Single(spans, s => (long)s["kind"]! == 3 && ((string)Attrs(s)["url.full"]!).Contains("/from-app", StringComparison.Ordinal));
        Assert.EndsWith("/from-app", (string)Attrs(client)["url.full"]!, StringComparison.Ordinal);
        Assert.Contains(servers, s => s["traceId"]!.Equals(client["traceId"]));
        Assert.DoesNotContain("must-not-leak", string.Join("\n", _ingest.At("/v1/traces").Select(r => r.Body)));
        Assert.True(_ingest.At("/from-app")[0].Headers.ContainsKey("traceparent"));
    }

    private static (string Warnings, List<ServiceDescriptor> Services) AddTracing(Action<TracerProviderBuilder> configure, int times = 1)
    {
        var stderr = new StringWriter();
        var before = Console.Error;
        Console.SetError(TextWriter.Synchronized(stderr));
        try
        {
            var builder = WebApplication.CreateSlimBuilder();
            for (var i = 0; i < times; i++) builder.AddFitaTracing(configure);
            return (stderr.ToString(), builder.Services.Where(s => s.ServiceType.Name == "TracingLifetime").ToList());
        }
        finally
        {
            Console.SetError(before);
        }
    }

    private static async Task Stop(ServiceDescriptor lifetime) =>
        await ((Microsoft.Extensions.Hosting.IHostedService)lifetime.ImplementationInstance!).StopAsync(TestContext.Current.CancellationToken);

    [Fact]
    public async Task add_fita_tracing_twice_and_a_configuration_that_throws_warn_and_tracing_carries_on()
    {
        var (warnings, services) = AddTracing(_ => throw new InvalidOperationException("from the configuration"), times: 2);
        Assert.Contains("the configuration of AddFitaTracing threw an error, and tracing carried on without it: from the configuration", warnings);
        Assert.Contains("builder.AddFitaTracing() was called again; the first one stays.", warnings);
        Assert.NotNull(Bridge.Tracing);
        await Stop(Assert.Single(services));
        Assert.Null(Bridge.Tracing);
    }

    [Fact]
    public async Task tracing_that_does_not_start_leaves_the_app_without_it()
    {
        var (warnings, services) = AddTracing(t => t.AddProcessor(_ => throw new InvalidOperationException("from the processor")));
        Assert.Contains("tracing did not start, and the app carries on without it: from the processor", warnings);
        // and the place is free for .AddFita() in the app's OpenTelemetry
        Assert.Null(Bridge.Tracing);
        await Stop(Assert.Single(services));
    }

    public void Dispose()
    {
        Fita.Close(TimeSpan.FromMilliseconds(500));
        Fita.Reopen();
        _ingest.Dispose();
        Bridge.Tracing = null;
        foreach (var (name, value) in _environment) Environment.SetEnvironmentVariable(name, value);
        try
        {
            _root.Delete(recursive: true);
        }
        catch (IOException)
        {
            // the temporary folder stays
        }
    }
}
