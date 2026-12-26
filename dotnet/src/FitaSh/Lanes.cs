using System;
using System.Collections.Generic;
using System.Linq;

namespace FitaSh;

/// <summary>
/// A client's queues, one per destination: one that fails does not hold up the others, and each has its own
/// limit (the log one, the whole of it; the others, a quarter).
/// </summary>
internal sealed class Lanes
{
    private const int ErrorsAtOnce = 20;
    private readonly Lane[] _all;

    public Lanes(Config c, Guard guard)
    {
        var batch = c.Batch;
        var quarter = c.BufferBytes / 4;

        Lane Build(string name, string what, string path, int maxItems, int maxBytes, int buffer, TimeSpan interval, Func<Key, Dictionary<string, string>> headers, Func<List<byte[]>, byte[]> body, int parallel = 1) => new(
            name,
            maxItems,
            maxBytes,
            buffer,
            interval,
            items => ActiveSpan.Untraced(() => Http.Send(c.Host + path, headers(c.Key), body(items))),
            (status, code) => guard.WarnRefused(what, status, code),
            n => guard.Warn("dropped:" + what, "the " + what + " queue is full (is Fita not responding?): " + n + " items dropped, lowest level first."),
            parallel);

        Logs = Build("logs", "logs", "/v1/logs", batch.MaxItems, batch.MaxBytes, c.BufferBytes, batch.Interval, Headers.Bearer, Payload.List);
        // one error per envelope, and right away; Fita answers each one only once it is stored, about a second
        // later, and one at a time a burst would still be in the queue when the process ends
        Errors = Build("errors", "errors", "/api/1/envelope/", 1, Batching.Default.MaxBytes, quarter, TimeSpan.Zero, Headers.Sentry, items => items[0], ErrorsAtOnce);
        Events = Build("events", "events", "/v1/events", batch.MaxItems, batch.MaxBytes, quarter, batch.Interval, Headers.Bearer, Payload.List);
        // each item of the traces is already a resourceSpans of up to 100 spans
        Traces = Build("traces", "traces", "/v1/traces", Math.Min(100, batch.MaxItems), batch.MaxBytes, quarter, batch.Interval, Headers.Bearer, items => Payload.Join("{\"resourceSpans\":[", items, "]}"));
        // each item is already a whole period, with up to 500 points
        Metrics = Build("metrics", "metrics", "/v1/metrics", 20, batch.MaxBytes, quarter, batch.Interval, Headers.Bearer, items => Payload.Join("{\"resourceMetrics\":[", items, "]}"));
        _all = [Logs, Errors, Events, Traces, Metrics];
    }

    public Lane Logs { get; }

    public Lane Errors { get; }

    public Lane Events { get; }

    public Lane Traces { get; }

    public Lane Metrics { get; }

    /// <summary>How many items are waiting to be sent, in all of them.</summary>
    public int Size => _all.Sum(lane => lane.Size);

    /// <summary>Asks all of them to send at the same time and waits for them until the deadline. <c>true</c>
    /// if all of them emptied.</summary>
    public bool Flush(long deadline)
    {
        foreach (var lane in _all) lane.RequestFlush();
        var ok = true;
        foreach (var lane in _all) ok &= lane.Flush(deadline);
        return ok;
    }

    /// <summary>None of them accepts anything more.</summary>
    public void Close()
    {
        foreach (var lane in _all) lane.Close();
    }
}
