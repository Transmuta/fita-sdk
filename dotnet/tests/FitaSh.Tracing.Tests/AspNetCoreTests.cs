using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading.Tasks;
using FitaSh.AspNetCore;
using FitaSh.Internal;
using FitaSh.Tests;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Hosting.Server;
using Microsoft.AspNetCore.Hosting.Server.Features;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using OpenTelemetry.Trace;
using Xunit;

namespace FitaSh.Tracing.Tests;

/// <summary>The real ASP.NET Core (Kestrel on a free port), with the SDK's global client: <c>AddFita</c>, the
/// <c>ILogger</c> bridge, <c>UseFita</c> and the request's span.</summary>
[Collection("bridge")]
public sealed class AspNetCore : IDisposable
{
    private readonly FakeIngest _ingest = new();

    [Fact]
    public async Task add_fita_and_use_fita_send_the_logger_the_unhandled_error_and_the_request_span()
    {
        var builder = WebApplication.CreateSlimBuilder();
        builder.WebHost.UseUrls("http://127.0.0.1:0");
        builder.Logging.ClearProviders();
        builder.Logging.SetMinimumLevel(LogLevel.Information);
        builder.Logging.AddFilter("Microsoft", LogLevel.Warning);
        builder.Services.AddFita(o =>
        {
            o.Key = Tracing.TestKey;
            o.Host = _ingest.Url;
            o.Service = "web";
            o.CaptureUnhandled = false;
            o.FlushOnExit = false;
        });
        using var provider = Sdk.CreateTracerProviderBuilder().AddSource("Microsoft.AspNetCore").SetSampler(new AlwaysOnSampler()).AddFita().Build();
        await using var app = builder.Build();
        app.UseFita();
        app.MapGet("/v1/checkout", (ILogger<AspNetCore> log) =>
        {
            using (Fita.WithUser("u_4932"))
            {
                log.LogInformation("order {Order} confirmed", 88231);
                log.LogInformation("login of {User} with {Password} and {Customer}", "ana", "abc123", new Customer("Ana", "secret-123"));
                return Results.StatusCode(502);
            }
        });
        app.MapGet("/broken", IResult () => throw new InvalidOperationException("broke in the route"));
        await app.StartAsync(TestContext.Current.CancellationToken);
        var address = app.Services.GetRequiredService<IServer>().Features.Get<IServerAddressesFeature>()!.Addresses.First();
        using var http = new HttpClient();
        var ok = await http.GetAsync(address + "/v1/checkout?token=must-not-leak", TestContext.Current.CancellationToken);
        var boom = await http.GetAsync(address + "/broken", TestContext.Current.CancellationToken);
        Assert.Equal(HttpStatusCode.BadGateway, ok.StatusCode);
        Assert.Equal(HttpStatusCode.InternalServerError, boom.StatusCode);
        await app.StopAsync(TestContext.Current.CancellationToken);
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(3)));

        var log = _ingest.Items("/v1/logs").Single(l => (string?)l["message"] == "order 88231 confirmed");
        Assert.Equal("info", log["level"]);
        Assert.Equal(88231L, log["Order"]);
        Assert.Equal("u_4932", log["user_id"]);
        Assert.Equal(typeof(AspNetCore).FullName, log["logger"]);
        Assert.Matches("^[0-9a-f]{32}$", (string)log["trace_id"]!);

        var login = _ingest.Items("/v1/logs").Single(l => ((string)l["message"]!).StartsWith("login of", StringComparison.Ordinal));
        Assert.Equal("login of ana with [redacted] and {\"Name\":\"Ana\",\"Password\":\"[redacted]\"}", login["message"]);
        Assert.DoesNotContain("abc123", string.Join("\n", _ingest.All().Select(r => r.Body)));
        Assert.DoesNotContain("secret-123", string.Join("\n", _ingest.All().Select(r => r.Body)));

        var evt = _ingest.Events().Single();
        var last = (IReadOnlyDictionary<string, object?>)((IReadOnlyList<object?>)((IReadOnlyDictionary<string, object?>)evt["exception"]!)["values"]!)[^1]!;
        Assert.Equal("broke in the route", last["value"]);
        Assert.Equal(false, ((IReadOnlyDictionary<string, object?>)last["mechanism"]!)["handled"]);

        var body = string.Join("\n", _ingest.At("/v1/traces").Select(r => r.Body));
        Assert.Contains((string)log["trace_id"]!, body);
        Assert.Contains("\"enduser.id\"", body);
        Assert.DoesNotContain("must-not-leak", body);
    }

    private sealed record Customer(string Name, string Password);

    public void Dispose()
    {
        Fita.Close(TimeSpan.FromMilliseconds(500));
        Fita.Reopen();
        _ingest.Dispose();
        Bridge.Tracing = null;
    }
}
