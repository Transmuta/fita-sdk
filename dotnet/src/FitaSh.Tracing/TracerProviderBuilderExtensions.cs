using System;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using OpenTelemetry.Trace;

namespace FitaSh.Tracing;

/// <summary>Fita's tracing in the app's OpenTelemetry.</summary>
/// <example>
/// <code>
/// builder.Services.AddOpenTelemetry().WithTracing(tracing => tracing
///     .AddAspNetCoreInstrumentation()
///     .AddFita());
/// </code>
/// </example>
public static class TracerProviderBuilderExtensions
{
    /// <summary>
    /// Adds <see cref="FitaProcessor"/> to the app's <c>TracerProvider</c>: there is still a single
    /// OpenTelemetry, and its spans also go to Fita. The instrumentation is the app's (ASP.NET Core,
    /// HttpClient, database…). For an app without OpenTelemetry, <c>builder.AddFitaTracing()</c> sets
    /// everything up in one step.
    /// </summary>
    /// <param name="builder">The app's <c>TracerProviderBuilder</c>.</param>
    /// <param name="sampleRate">The fraction of the requests that become traces (<c>0.1</c> = 10%), when
    /// neither <c>Fita.Init</c> (<c>SampleRate</c>) nor <c>FITA_SAMPLE_RATE</c> says. With none of the three,
    /// sampling stays the app's. With this option or with the variable, the app's sampler becomes Fita's,
    /// which records everything and samples by <c>trace_id</c> (the flag of a <c>traceparent</c> that arrives
    /// from outside does not decide), so that a request with an error always goes whole (a <c>SetSampler</c>
    /// after this one wins).</param>
    [SuppressMessage("Reliability", "CA2000", Justification = "The processor now belongs to the TracerProvider, which disposes of it.")]
    public static TracerProviderBuilder AddFita(this TracerProviderBuilder builder, double? sampleRate = null)
    {
        ArgumentNullException.ThrowIfNull(builder);
        return new FitaProcessor(sampleRate).AddTo(builder.AddSource(FitaTracingHostExtensions.SdkSource));
    }

    /// <summary><c>FITA_SAMPLE_RATE</c>, which wins, or <paramref name="option"/>; between 0 and 1.</summary>
    internal static double? Rate(double? option)
    {
        var raw = Environment.GetEnvironmentVariable("FITA_SAMPLE_RATE")?.Trim();
        double? rate = option;
        if (!string.IsNullOrEmpty(raw) && double.TryParse(raw, NumberStyles.Float, CultureInfo.InvariantCulture, out var parsed)) rate = parsed;
        return Clamp(rate);
    }

    internal static double? Clamp(double? rate)
    {
        if (rate is not { } r) return null;
        if (!double.IsFinite(r)) return 1.0;
        return Math.Clamp(r, 0.0, 1.0);
    }
}
