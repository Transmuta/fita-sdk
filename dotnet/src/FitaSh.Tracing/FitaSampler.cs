using System;
using System.Diagnostics;
using FitaSh.Internal;
using OpenTelemetry.Trace;

namespace FitaSh.Tracing;

/// <summary>
/// Fita's sampler: it records every span and only decides the sampled flag. The child of a span of this
/// process follows its parent; without a parent, or with a parent that came from outside (the
/// <c>traceparent</c>), sampling is by <c>trace_id</c> (<see cref="FitaProcessor.Sampled"/>). The flag that
/// comes from outside does not decide: browsers and phones send every <c>traceparent</c> marked as sampled.
/// An unsampled span is still recorded, and <see cref="FitaProcessor"/> holds it until it knows whether the
/// trace had an error.
/// </summary>
/// <param name="sampleRate">The option of the tracing package; <c>FITA_SAMPLE_RATE</c> and <c>Fita.Init</c>
/// win over it, and with none of the three the fraction is 1.</param>
internal sealed class FitaSampler(double? sampleRate) : Sampler
{
    private static readonly SamplingResult Keep = new(SamplingDecision.RecordAndSample);
    private static readonly SamplingResult RecordOnly = new(SamplingDecision.RecordOnly);
    private readonly double? _fallback = TracerProviderBuilderExtensions.Rate(sampleRate);

    /// <inheritdoc />
    public override SamplingResult ShouldSample(in SamplingParameters samplingParameters)
    {
        try
        {
            var parent = samplingParameters.ParentContext;
            var keep = parent.TraceId != default && !parent.IsRemote
                ? (parent.TraceFlags & ActivityTraceFlags.Recorded) != 0
                : FitaProcessor.Sampled(samplingParameters.TraceId, Bridge.Sink?.SampleRate ?? _fallback ?? 1);
            return keep ? Keep : RecordOnly;
        }
        catch (Exception)
        {
            // tracing never takes the app down
            return Keep;
        }
    }
}
