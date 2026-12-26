using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Net.Http;
using FitaSh.Internal;

namespace FitaSh.Tracing;

/// <summary>
/// The <c>traceparent</c> in what the app sends: in an <c>HttpClient</c> call, only to the addresses the app
/// named (<see cref="FitaOptions.TracePropagationTargets"/>), and to none before <c>Fita.Init</c>. .NET's own
/// sends it to every address, and the trace's id would go to every company the app calls. What is not an HTTP
/// call keeps it: a message in the app's own queue continues the trace of the request that sent it.
/// </summary>
internal sealed class FitaPropagator(DistributedContextPropagator inner) : DistributedContextPropagator
{
    /// <inheritdoc />
    public override IReadOnlyCollection<string> Fields => inner.Fields;

    /// <inheritdoc />
    public override void Inject(Activity? activity, object? carrier, PropagatorSetterCallback? setter)
    {
        if (carrier is HttpRequestMessage request && !Goes(request.RequestUri)) return;
        inner.Inject(activity, carrier, setter);
    }

    private static bool Goes(Uri? url)
    {
        try
        {
            return Bridge.Sink?.Propagates(url) ?? false;
        }
        catch (Exception)
        {
            return false;
        }
    }

    /// <inheritdoc />
    public override void ExtractTraceIdAndState(object? carrier, PropagatorGetterCallback? getter, out string? traceId, out string? traceState) =>
        inner.ExtractTraceIdAndState(carrier, getter, out traceId, out traceState);

    /// <inheritdoc />
    public override IEnumerable<KeyValuePair<string, string?>>? ExtractBaggage(object? carrier, PropagatorGetterCallback? getter) =>
        inner.ExtractBaggage(carrier, getter);

    /// <summary>Gives .NET back the one it had.</summary>
    public static void Remove()
    {
        if (Current is FitaPropagator ours) Current = ours.Inner;
    }

    private DistributedContextPropagator Inner => inner;
}
