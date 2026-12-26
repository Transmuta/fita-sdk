using System;
using System.Diagnostics;
using System.Linq;
using FitaSh.Internal;

namespace FitaSh;

/// <summary>
/// The active span of the trace (the <c>Activity</c>, from .NET itself): where the <c>trace_id</c> and the
/// <c>span_id</c> of logs and errors come from, and where the user, the variant of the flags and the error
/// go.
/// </summary>
/// <remarks>Only with Fita's tracing on: without it, the SDK does not touch the app's spans. A tracing defect
/// never reaches the app.</remarks>
internal static class ActiveSpan
{
    /// <summary>Where the spans of <c>Fita.Span</c> come from; <c>FitaSh.Tracing</c> listens to it.</summary>
    public static readonly ActivitySource Source = new("FitaSh", Fita.Version);

    /// <summary>The active span, with Fita's tracing on.</summary>
    public static Activity? Current()
    {
        if (Bridge.Tracing is null) return null;
        var span = Activity.Current;
        return span is { IdFormat: ActivityIdFormat.W3C } ? span : null;
    }

    /// <summary>The ids of the active span, or <c>null</c>.</summary>
    public static (string TraceId, string SpanId)? Ids() => Ids(Current());

    /// <summary>The ids of a span, or <c>null</c> without one.</summary>
    public static (string TraceId, string SpanId)? Ids(Activity? span) =>
        span is null ? null : (span.TraceId.ToHexString(), span.SpanId.ToHexString());

    /// <summary>Marks the active span and the root span of this process (the request), which is where Fita
    /// counts the user and the variant.</summary>
    public static void Tag(string name, string value) => OnActiveAndRoot(span => span.SetTag(name, value));

    /// <summary>The same as <see cref="Tag"/>, without replacing what the span already has.</summary>
    public static void TagIfMissing(string name, string value) =>
        OnActiveAndRoot(span => span.SetTag(name, span.GetTagItem(name) ?? value));

    private static void OnActiveAndRoot(Action<Activity> fn)
    {
        try
        {
            var span = Current();
            if (span is not { IsAllDataRequested: true }) return;
            fn(span);
            var root = span;
            while (root.Parent is { } parent) root = parent;
            if (!ReferenceEquals(root, span) && root.IsAllDataRequested && !root.IsStopped) fn(root);
        }
        catch (Exception)
        {
            // a tracing defect never reaches the app
        }
    }

    /// <summary>Marks the span with the error, once: its trace goes whole, even when it was not
    /// sampled.</summary>
    public static void RecordError(Activity? span, Exception error)
    {
        try
        {
            if (span is not { IsAllDataRequested: true }) return;
            var message = Errors.Message(error);
            span.SetStatus(ActivityStatusCode.Error, message);
            // a Fita.Span around the CaptureError sees the same error
            foreach (var known in span.EnumerateEvents())
            {
                if (known.Name == "exception" && known.Tags.Any(tag => tag.Key == "exception.message" && message.Equals(tag.Value))) return;
            }
            span.AddEvent(new ActivityEvent("exception", tags: new ActivityTagsCollection
            {
                ["exception.type"] = Errors.TypeName(error),
                ["exception.message"] = message,
                ["exception.stacktrace"] = Errors.StackText(error),
            }));
        }
        catch (Exception)
        {
            // same here
        }
    }

    /// <summary>Runs the SDK's own requests outside tracing: without this, each request would become a span,
    /// which would become another request.</summary>
    public static T Untraced<T>(Func<T> fn)
    {
        IDisposable? scope = null;
        try
        {
            scope = Bridge.Tracing?.Suppress();
        }
        catch (Exception)
        {
            // without the suppression, the request goes out just the same
        }
        try
        {
            return fn();
        }
        finally
        {
            try
            {
                scope?.Dispose();
            }
            catch (Exception)
            {
                // same here
            }
        }
    }
}
