using System;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
using System.Text;
using System.Threading;
using FitaSh.Internal;
using OpenTelemetry;
using OpenTelemetry.Trace;

namespace FitaSh.Tracing;

/// <summary>
/// Fita's processor, for the app's <c>TracerProvider</c> (<c>tracing.AddFita()</c>): each span that ends
/// becomes OTLP in JSON and goes out through the queue, the key and the redaction of the main package,
/// without a second network path.
/// </summary>
/// <remarks>
/// <para>Sampling: without any fraction (not in <c>Fita.Init</c>, not here, not in <c>FITA_SAMPLE_RATE</c>),
/// or with <c>1</c>, each recorded and sampled span goes out as soon as it ends. With a lower fraction,
/// sampling is by <c>trace_id</c> (<see cref="Sampled"/>, the same cut in every language, so that services
/// agree): a span of a sampled trace goes out when it ends, and one of an unsampled trace waits. If any span
/// of the trace has an error, the trace goes whole (what was waiting and what ends later); if this process's
/// root span ends without any error, the trace leaves the memory without being sent. An error is the
/// <c>Error</c> status, the <c>error.type</c> attribute, the <c>exception</c> event or a server span with an
/// HTTP status of 500 or above. To keep memory from growing, there are limits: 1,000 spans per trace, 1,000
/// traces waiting, 50,000 spans held in total and 60 s of waiting; past any of them, the trace that is still
/// waiting (and that had no error, because an error decides right away) is left out, and the SDK warns. The
/// decision about the last 10,000 traces is remembered, for a span that ends after the root.</para>
/// <para>Before <c>Fita.Init</c>, it keeps up to 2,000 spans. While it is on, the SDK's own requests run
/// outside tracing (OpenTelemetry's <c>SuppressInstrumentationScope</c>), and the user and the variant of
/// each flag go on the active span and on the request's root span. One Fita processor per process: a second
/// one sends nothing (so that the trace does not go twice), and the SDK warns. A defect in here never reaches
/// the app: a span that could not be converted is left out.</para>
/// </remarks>
public sealed class FitaProcessor : BaseProcessor<Activity>
{
    private const int MaxWaiting = 2000;
    private const int MaxDecided = 10_000;
    private const int SpansPerItem = 100;
    private const double TwoTo52 = 4503599627370496.0;
    private const ulong Low52 = (1UL << 52) - 1;
    private static FitaProcessor? _active;
    private readonly object _lock = new();
    private readonly List<Activity> _waiting = []; // the spans from before Init
    private readonly Link _link;
    private readonly double? _option;
    private readonly double? _environment;

    // the unsampled traces still waiting, and the decision (it goes or it does not) about the last ones that
    // stopped waiting
    private readonly Dictionary<ActivityTraceId, Held> _held = [];
    private readonly Dictionary<ActivityTraceId, bool> _decided = [];
    private readonly Queue<ActivityTraceId> _decidedOrder = new();
    private int _heldSpans;
    private long _sequence;
    private long _lastSweep;
    private volatile bool _disabled; // the second processor of the process, or one that has already stopped

    // the waiting limits, the same in every language; the tests lower them
    internal int MaxSpansPerTrace { get; set; } = 1000;

    internal int MaxTraces { get; set; } = 1000;

    internal int MaxHeldSpans { get; set; } = 50_000;

    internal TimeSpan MaxWait { get; set; } = TimeSpan.FromSeconds(60);

    internal Func<long> Clock { get; set; } = Stopwatch.GetTimestamp;

    // Root: this process's root span, when seen at the start, whose end finishes the wait
    private sealed class Held(long at, long order, ActivitySpanId? root)
    {
        public readonly long At = at;
        public readonly long Order = order;
        public readonly ActivitySpanId? Root = root;
        public readonly List<Activity> Spans = [];
    }

    /// <summary>A new processor, connected to the main package, with the sampling of <c>Fita.Init</c> (or of
    /// <c>FITA_SAMPLE_RATE</c>).</summary>
    public FitaProcessor()
        : this(null)
    {
    }

    /// <summary>A new processor, connected to the main package.</summary>
    /// <param name="sampleRate">The fraction of the requests that become traces, when neither
    /// <c>Fita.Init</c> nor <c>FITA_SAMPLE_RATE</c> says.</param>
    public FitaProcessor(double? sampleRate)
    {
        _option = TracerProviderBuilderExtensions.Clamp(sampleRate);
        _environment = TracerProviderBuilderExtensions.Rate(null);
        _link = new Link(this);
        if (Interlocked.CompareExchange(ref _active, this, null) is not null)
        {
            _disabled = true;
            Warn(
                "tracing:twice",
                "there is already a Fita processor in this process (builder.AddFitaTracing() and .AddFita() in the app's OpenTelemetry, or two TracerProviders): only the first one sends the traces, so that they do not go twice.");
            return;
        }
        Bridge.Tracing = _link;
    }

    // Goes into the TracerProvider. With a fraction, the sampler becomes Fita's, which records everything.
    internal TracerProviderBuilder AddTo(TracerProviderBuilder builder)
    {
        if (TracerProviderBuilderExtensions.Rate(_option) is not null) builder.SetSampler(new FitaSampler(_option));
        return builder.AddProcessor(this);
    }

    // The warning goes through the client that is on (the same stderr as the SDK's warnings) or, before Init,
    // through the global one.
    private static void Warn(string topic, string message)
    {
        if (Bridge.Sink is { } sink) sink.Warn(topic, message);
        else Bridge.Warn(topic, message);
    }

    private static void Warn(List<(string Topic, string Message)>? warnings)
    {
        if (warnings is null) return;
        foreach (var (topic, message) in warnings) Warn(topic, message);
    }

    // FITA_SAMPLE_RATE, then Fita.Init, then the option here; with none of them, sampling is the app's.
    private double? Rate() => Bridge.Sink?.SampleRate ?? _environment ?? _option;

    /// <inheritdoc />
    public override void OnStart(Activity data)
    {
        try
        {
            if (_disabled || data is null || !data.IsAllDataRequested || !IsLocalRoot(data)) return;
            if (Rate() is not { } rate || rate >= 1 || Sampled(data.TraceId, rate)) return;
            List<(string, string)>? warnings = null;
            lock (_lock)
            {
                if (!_decided.ContainsKey(data.TraceId) && !_held.ContainsKey(data.TraceId)) Wait(data.TraceId, data.SpanId, ref warnings);
            }
            Warn(warnings);
        }
        catch (Exception)
        {
            // tracing never takes the app down
        }
    }

    /// <inheritdoc />
    public override void OnEnd(Activity data)
    {
        try
        {
            if (_disabled || data is null || !data.IsAllDataRequested) return;
            if (IsIgnored(data))
            {
                Forget(data);
                return;
            }
            if (Rate() is not { } rate || rate >= 1)
            {
                // fraction 1, or none: what the sampler (Fita's or the app's) marked goes
                if (data.Recorded) Deliver([data]);
                return;
            }
            if (Sampled(data.TraceId, rate))
            {
                Deliver([data]);
                return;
            }
            List<Activity>? send = null;
            List<(string, string)>? warnings = null;
            lock (_lock)
            {
                Hold(data, ref send, ref warnings);
                Sweep(ref warnings);
            }
            Warn(warnings);
            if (send is { Count: > 0 }) Deliver(send);
        }
        catch (Exception)
        {
            // same here
        }
    }

    // The span of a request that is not one of the app's users (the health probe, the scrape of the metrics, a
    // static file), and what it starts, by its parents in this process. Never by the trace_id: another request
    // may come from outside with the same one. The mark is the ASP.NET Core package's; without it, the path is
    // the one the app's instrumentation wrote.
    internal static bool IsIgnored(Activity span)
    {
        var request = span;
        while (request.Kind != ActivityKind.Server || request.Parent is not null)
        {
            if (request.Parent is not { } parent) return false;
            request = parent;
        }
        if (request.GetCustomProperty(Bridge.IgnoredSpan) is true) return true;
        return (request.GetTagItem("url.path") ?? request.GetTagItem("http.target")) is string path
            && Bridge.Ignores((request.GetTagItem("http.request.method") ?? request.GetTagItem("http.method")) as string, path);
    }

    // What was waiting for the end of an ignored request.
    private void Forget(Activity root)
    {
        lock (_lock)
        {
            if (_held.TryGetValue(root.TraceId, out var held) && held.Root == root.SpanId)
            {
                _held.Remove(root.TraceId);
                _heldSpans -= held.Spans.Count;
            }
        }
    }

    // The methods from here to Decide run with the lock held, and the warnings and the sending wait for it to
    // be released: writing to stderr and converting a whole trace while holding it would hold up every span
    // of the app that ends.

    // Starts waiting for a trace, and makes room if there are already too many.
    private Held Wait(ActivityTraceId id, ActivitySpanId? root, ref List<(string, string)>? warnings)
    {
        var held = new Held(Clock(), _sequence++, root);
        _held[id] = held;
        if (_held.Count > MaxTraces)
        {
            Decide(Oldest(), false);
            (warnings ??= []).Add(("tracing:traces", "more than " + MaxTraces + " traces waiting to end: the oldest ones are not sent (they were not sampled)."));
        }
        return held;
    }

    private ActivityTraceId Oldest() => _held.MinBy(h => h.Value.Order).Key;

    // Holds the span that ended and decides its trace, if it already can.
    private void Hold(Activity span, ref List<Activity>? send, ref List<(string, string)>? warnings)
    {
        var id = span.TraceId;
        if (_decided.TryGetValue(id, out var keep))
        {
            // a span that ends after the root (or after the error) follows the trace's decision
            if (keep) (send ??= []).Add(span);
            return;
        }
        if (!_held.TryGetValue(id, out var held)) held = Wait(id, null, ref warnings);
        held.Spans.Add(span);
        _heldSpans++;
        var ended = held.Root is { } root ? span.SpanId == root : IsLocalRoot(span);
        if (IsError(span))
        {
            (send ??= []).AddRange(Decide(id, true));
        }
        else if (ended)
        {
            Decide(id, false);
        }
        else if (held.Spans.Count > MaxSpansPerTrace)
        {
            Decide(id, false);
            (warnings ??= []).Add(("tracing:spans", "a trace went over " + MaxSpansPerTrace + " spans before ending: it is not sent (it was not sampled)."));
        }
        if (_heldSpans > MaxHeldSpans)
        {
            while (_heldSpans > MaxHeldSpans && _held.Count > 0) Decide(Oldest(), false);
            (warnings ??= []).Add(("tracing:memory", "more than " + MaxHeldSpans + " spans held waiting for their traces to end: the oldest traces are not sent (they were not sampled)."));
        }
    }

    // A trace that waits too long leaves without being sent (one that had an error has already gone).
    private void Sweep(ref List<(string, string)>? warnings)
    {
        if (_held.Count == 0) return;
        var now = Clock();
        if (now - _lastSweep < Stopwatch.Frequency) return;
        _lastSweep = now;
        var limit = now - (long)(MaxWait.TotalSeconds * Stopwatch.Frequency);
        List<ActivityTraceId>? late = null;
        foreach (var (id, held) in _held)
        {
            if (held.At <= limit) (late ??= []).Add(id);
        }
        if (late is null) return;
        foreach (var id in late) Decide(id, false);
        (warnings ??= []).Add(("tracing:wait", "a trace waited for its root span for more than " + MaxWait.TotalSeconds + " s: it is not sent (it was not sampled)."));
    }

    // Decides the trace and returns what it was holding, to be sent when it goes.
    private List<Activity> Decide(ActivityTraceId id, bool keep)
    {
        if (_held.Remove(id, out var held)) _heldSpans -= held.Spans.Count;
        if (_decided.TryAdd(id, keep))
        {
            _decidedOrder.Enqueue(id);
            if (_decidedOrder.Count > MaxDecided) _decided.Remove(_decidedOrder.Dequeue());
        }
        else
        {
            _decided[id] = keep;
        }
        return keep && held is not null ? held.Spans : [];
    }

    // This process's root span: without a parent here (a parent that came from outside is not an Activity),
    // or with a parent that is not recorded (which does not go to Fita).
    private static bool IsLocalRoot(Activity span) => span.Parent is not { } parent || !parent.IsAllDataRequested;

    // The span's error: the status (or the old one, by attribute), the error.type attribute, the "exception"
    // event (Fita.CaptureError and an error that escapes from the request mark the span this way) or a server
    // span with an HTTP status of 500 or above. A client that received a 5xx does not count by the status.
    internal static bool IsError(Activity span)
    {
        if (span.Status == ActivityStatusCode.Error) return true;
        if (span.GetTagItem("error.type") is not null) return true;
        if (span.GetTagItem("otel.status_code") is "ERROR") return true;
        foreach (var e in span.Events)
        {
            if (e.Name == "exception") return true;
        }
        if (span.Kind != ActivityKind.Server) return false;
        return HttpStatus(span.GetTagItem("http.response.status_code") ?? span.GetTagItem("http.status_code")) >= 500;
    }

    private static long HttpStatus(object? value) => value switch
    {
        int i => i,
        long l => l,
        short s => s,
        string text when long.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out var parsed) => parsed,
        _ => 0,
    };

    /// <summary>Whether this is the process's processor: a second one sends nothing.</summary>
    internal bool IsActive => !_disabled;

    // Sampling by trace_id (contract/traces.json): the last 13 hexadecimal digits of the id (52 bits) become
    // the number n, and the trace is sampled if n < fraction × 2^52. The number fits exactly in a double.
    internal static bool Sampled(ActivityTraceId id, double rate)
    {
        if (rate >= 1) return true;
        if (!(rate > 0)) return false;
        Span<byte> bytes = stackalloc byte[16];
        id.CopyTo(bytes);
        var n = BinaryPrimitives.ReadUInt64BigEndian(bytes[8..]) & Low52;
        return n < rate * TwoTo52;
    }

    // Sends the spans, and before them the ones that were waiting for Init; still without Init, they wait
    // too.
    private void Deliver(List<Activity> spans)
    {
        try
        {
            var sink = Bridge.Sink;
            List<Activity> batch;
            lock (_lock)
            {
                if (sink is null)
                {
                    _waiting.AddRange(spans);
                    if (_waiting.Count > MaxWaiting) _waiting.RemoveRange(0, _waiting.Count - MaxWaiting);
                    return;
                }
                batch = _waiting.Count > 0 ? [.. _waiting, .. spans] : spans;
                _waiting.Clear();
            }
            if (batch.Count == 0) return;
            var resource = new Dictionary<string, object?>
            {
                ["service.name"] = sink.Service,
                ["deployment.environment.name"] = sink.Env,
                ["telemetry.sdk.name"] = "fita-sh",
                ["telemetry.sdk.language"] = "dotnet",
                ["telemetry.sdk.version"] = Bridge.Version,
            };
            if (sink.Release is not null) resource["service.version"] = sink.Release;
            // one resourceSpans per send: the main package's queue puts several in a single request
            foreach (var part in batch.Chunk(SpansPerItem)) sink.SendSpans(Encoding.UTF8.GetBytes(Otlp.ResourceSpans(part, resource, sink)));
        }
        catch (Exception)
        {
            // same here
        }
    }

    // For Fita.Flush: the spans that were waiting for Init go into the queue, and the traces that waited too
    // long leave. A trace without an error that is still waiting is not sent.
    internal void FlushWaiting()
    {
        try
        {
            List<(string, string)>? warnings = null;
            bool waiting;
            lock (_lock)
            {
                Sweep(ref warnings);
                waiting = _waiting.Count > 0;
            }
            Warn(warnings);
            if (waiting && Bridge.Sink is not null) Deliver([]);
        }
        catch (Exception)
        {
            // same here
        }
    }

    /// <inheritdoc />
    protected override bool OnForceFlush(int timeoutMilliseconds)
    {
        FlushWaiting();
        return true;
    }

    /// <inheritdoc />
    protected override bool OnShutdown(int timeoutMilliseconds)
    {
        // the end of the app: a trace with an error has already gone, and what is still waiting without an
        // error is not sent
        FlushWaiting();
        _disabled = true;
        lock (_lock)
        {
            _held.Clear();
            _heldSpans = 0;
        }
        Bridge.ReplaceTracing(_link, null);
        Interlocked.CompareExchange(ref _active, null, this);
        return true;
    }

    private sealed class Link(FitaProcessor processor) : ITracingBridge
    {
        public IDisposable? Suppress() => SuppressInstrumentationScope.Begin();

        public void Flush() => processor.FlushWaiting();
    }
}
