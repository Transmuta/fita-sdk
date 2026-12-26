// The end-to-end test scenario (e2e/README.md), as a customer's ASP.NET Core app would run: builder.AddFita()
// and builder.AddFitaTracing(), without an OpenTelemetry package in the app. The key comes from the environment
// (FITA_KEY, FITA_HOST, FITA_SERVICE and FITA_RELEASE, the code of the run); appsettings.json brings a
// Fita:Service that FITA_SERVICE overrides and Fita:SampleRate 0, which only lets through the trace of the
// request with an error (the end-to-end test's FITA_SAMPLE_RATE says the same). The user comes from
// HttpContext.User, without WithUser.
using System;
using System.Collections.Generic;
using System.Linq;
using System.Net.Http;
using System.Security.Claims;
using System.Text.Json;
using System.Text.RegularExpressions;
using FitaSh;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Hosting.Server;
using Microsoft.AspNetCore.Hosting.Server.Features;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;

var run = Environment.GetEnvironmentVariable("FITA_RELEASE") ?? "";

if (args.FirstOrDefault() == "crash")
{
    // the error that escapes unhandled: .NET writes to stderr and ends as always, and the error arrives
    Fita.Init();
    Process(run);
    return 0;
}

var problems = new List<string>();
void Expect(string what, object? got, object? want)
{
    if (!Equals(got, want)) problems.Add($"{what}: got {got ?? "null"}, expected {want ?? "null"}");
}

var builder = WebApplication.CreateBuilder(new WebApplicationOptions { Args = args, ContentRootPath = AppContext.BaseDirectory });
builder.WebHost.UseUrls("http://127.0.0.1:0");

// turns the SDK on: ILogger, each request's error and the logged-in user go by themselves. In the code, only a name
// that looks like a credential's and isn't one: the app lets it through (contract/redact.json, version 2)
builder.AddFita(o => o.Redact.Allow.Add("token_count"));
Expect("flag before the rules", Fita.Flag("new-checkout", false), false);
Expect("ready", Fita.Ready(TimeSpan.FromSeconds(5)), true);

// traces in one step: what .NET itself already measures (ASP.NET Core and HttpClient) and Fita.Span
builder.AddFitaTracing();

var app = builder.Build();

// the app's fake authentication: the user u_4932 comes in logged in, as they would through a cookie or a token
app.Use((context, next) =>
{
    context.User = new ClaimsPrincipal(new ClaimsIdentity([new Claim(ClaimTypes.NameIdentifier, "u_4932")], "scenario"));
    return next(context);
});

// The user's work happens inside a request that the app itself receives. Both requests come in through a single
// route, with the step in the URL: the metrics have to arrive with the template (/v1/{step}), and never with the
// URL (/v1/checkout).
app.MapGet("/v1/{step}", (string step, ILogger<Checkout> log) =>
{
    if (step != "checkout")
    {
        // the request without an error: with fraction 0, it does not become a trace
        Fita.Info("stock checked");
        return Results.Ok();
    }
    // without WithUser: the user is the one in HttpContext.User
    Expect("new-checkout", Fita.Flag("new-checkout", false), true);
    Expect("internal-limit", Fita.Flag("internal-limit", false), true);
    Fita.Identify("u_4932", email: "ana@example.com", company: "Shop X");
    Fita.Track("purchased", new { revenue = 129.9, order = 88231 });
    // an emoji cut in half, in the same batch: if it went out cut, Fita would reject the whole request
    Fita.Info("broken \ud83d", new Fields { ["field \ud83d"] = "\ude00" });
    Fita.Track("broken \ud83d", new { field = "\ud83d" });
    Fita.Info("charging order", new
    {
        order = 88231,
        password = "must-not-leak",
        cpf = "529.982.247-25",
        prompt_tokens = 812,
        hasPassword = true,
        token_count = 3,
        reset_token = 482913,
    });
    log.LogInformation("order {Order} confirmed", 88231);
    // a structured logger's line: its own message, level and fields (contract/log-lines.json)
    log.LogInformation(JsonSerializer.Serialize(new { message = "payment queued", severity = "warning", gateway = "pix" }));
    // two calls become a single point, with the sum
    for (var i = 0; i < 2; i++) Fita.Metric("orders.paid", 1, new { gateway = "pix", password = "must-not-leak" }, MetricType.Counter);
    Fita.Metric("queue.emails", 7);
    Fita.Metric("charge.duration", 0.2, type: MetricType.Histogram, unit: "s");
    // a span without an error inside the request with an error: it has to arrive along with it, with fraction 0
    Fita.Span("check stock", () => { });
    try
    {
        Checkout.Charge(run);
    }
    catch (GatewayException error)
    {
        var id = Fita.CaptureError(error, new { order = 88231 });
        Expect("error id", id is not null && Regex.IsMatch(id, "^[0-9a-f]{32}$"), true);
    }
    return Results.StatusCode(502);
});

// the health probe, failing: even with an error, the routine doesn't become a trace (contract/routine.json)
app.MapGet("/healthz", () =>
{
    Fita.Info("health probed");
    return Results.StatusCode(503);
});

await app.StartAsync();
var address = app.Services.GetRequiredService<IServer>().Features.Get<IServerAddressesFeature>()!.Addresses.First();
// without a proxy: the call is to the machine itself
using (var http = new HttpClient(new SocketsHttpHandler { UseProxy = false }))
{
    var response = await http.GetAsync(address + "/v1/checkout?token=must-not-leak");
    Expect("the request responded", (int)response.StatusCode, 502);
    var probe = await http.GetAsync(address + "/healthz");
    Expect("the health probe responded", (int)probe.StatusCode, 503);
    var quiet = await http.GetAsync(address + "/v1/stock");
    Expect("the request without an error responded", (int)quiet.StatusCode, 200);
}
await app.StopAsync();
await app.DisposeAsync();

Expect("close", Fita.Close(TimeSpan.FromSeconds(10)), true);

if (problems.Count > 0)
{
    Console.Error.WriteLine("the scenario failed:\n" + string.Join("", problems.Select(p => "  " + p + "\n")));
    return 2;
}
return 0;

static void Process(string run) => throw new InvalidOperationException("unhandled crash " + run);

internal sealed class GatewayException(string message, Exception cause) : Exception(message, cause);

internal sealed class Checkout
{
    public static void Charge(string run)
    {
        try
        {
            throw new TimeoutException("database timeout");
        }
        catch (TimeoutException cause)
        {
            throw new GatewayException("gateway down " + run, cause);
        }
    }
}
