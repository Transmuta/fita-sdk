using System;
using System.Diagnostics;
using System.Diagnostics.CodeAnalysis;
using System.Threading;
using System.Threading.Tasks;
using FitaSh.Internal;
using FitaSh.Tracing;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using OpenTelemetry;
using OpenTelemetry.Trace;

namespace FitaSh;

/// <summary>Fita's tracing in one step, for an app that does not have OpenTelemetry yet.</summary>
/// <example>
/// <code>
/// var builder = WebApplication.CreateBuilder(args);
/// builder.AddFita();          // from FitaSh.AspNetCore
/// builder.AddFitaTracing();   // each request and each HttpClient call becomes a trace
/// </code>
/// </example>
public static class FitaTracingHostExtensions
{
    // the spans of Fita.Span
    internal const string SdkSource = "FitaSh";

    /// <summary>What already measures itself with <c>Activity</c>, without an instrumentation package: the
    /// requests that come into ASP.NET Core, the ones that go out through <c>HttpClient</c> and the libraries
    /// that carry their own (Npgsql, MySqlConnector, MongoDB, RabbitMQ and MassTransit), besides
    /// <see cref="Fita.Span(string, Action, object?)"/>.</summary>
    public static readonly string[] Sources =
    [
        "Microsoft.AspNetCore",
        "System.Net.Http",
        SdkSource,
        "Npgsql",
        "MySqlConnector",
        "MongoDB.Driver",
        "RabbitMQ.Client.Publisher",
        "RabbitMQ.Client.Subscriber",
        "MassTransit",
    ];

    /// <summary>
    /// Sets up a <c>TracerProvider</c> with the <see cref="Sources"/> and Fita's processor, and shuts it down
    /// when the host stops (the traces still waiting are decided and go into the queue). An app that already
    /// sets up its own OpenTelemetry uses <c>.AddFita()</c> on the <c>TracerProviderBuilder</c>, and not
    /// this: one Fita processor per process. The <c>traceparent</c> goes only in the <c>HttpClient</c> calls to
    /// the addresses in <see cref="FitaOptions.TracePropagationTargets"/>; a queue's message always carries it.
    /// </summary>
    /// <param name="builder">The app's builder (<c>WebApplication.CreateBuilder</c>,
    /// <c>Host.CreateApplicationBuilder</c>).</param>
    /// <param name="configure">Adds what else to measure, such as a library's <c>ActivitySource</c>
    /// (<c>t.AddSource("Npgsql")</c>) or a package's instrumentation.</param>
    /// <param name="sampleRate">The fraction of the requests that become traces, when neither
    /// <c>Fita.Init</c> nor <c>FITA_SAMPLE_RATE</c> says. A request with an error always goes whole.</param>
    [SuppressMessage("Reliability", "CA2000", Justification = "The processor now belongs to the TracerProvider, which disposes of it.")]
    public static TBuilder AddFitaTracing<TBuilder>(this TBuilder builder, Action<TracerProviderBuilder>? configure = null, double? sampleRate = null)
        where TBuilder : IHostApplicationBuilder
    {
        ArgumentNullException.ThrowIfNull(builder);
        foreach (var service in builder.Services)
        {
            if (service.ServiceType == typeof(TracingLifetime))
            {
                Bridge.Warn("tracing:twice", "builder.AddFitaTracing() was called again; the first one stays.");
                return builder;
            }
        }
        TracerProvider? provider = null;
        FitaProcessor? processor = null;
        try
        {
            // records everything: Fita is what samples, by trace_id, and a trace with an error goes whole
            var tracing = Sdk.CreateTracerProviderBuilder().AddSource(Sources).SetSampler(new FitaSampler(sampleRate));
            if (configure is not null)
            {
                try
                {
                    configure(tracing);
                }
                catch (Exception error)
                {
                    Bridge.Warn("tracing:configure", "the configuration of AddFitaTracing threw an error, and tracing carried on without it: " + error.Message);
                }
            }
            processor = new FitaProcessor(sampleRate);
            provider = processor.AddTo(tracing).Build();
            if (processor.IsActive) DistributedContextPropagator.Current = new FitaPropagator(DistributedContextPropagator.Current);
        }
        catch (Exception error)
        {
            // without this, it would stay as this process's Fita processor, and the app's would send nothing
            processor?.Shutdown();
            Bridge.Warn("tracing:start", "tracing did not start, and the app carries on without it: " + error.Message);
        }
        var lifetime = new TracingLifetime(provider);
        builder.Services.AddSingleton(lifetime);
        builder.Services.AddSingleton<IHostedService>(lifetime);
        return builder;
    }

    private sealed class TracingLifetime(TracerProvider? provider) : IHostedService
    {
        public Task StartAsync(CancellationToken cancellationToken) => Task.CompletedTask;

        public Task StopAsync(CancellationToken cancellationToken)
        {
            try
            {
                FitaPropagator.Remove();
                provider?.Dispose();
            }
            catch (Exception)
            {
                // tracing never takes the app down
            }
            return Task.CompletedTask;
        }
    }
}
