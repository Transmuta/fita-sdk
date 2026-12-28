using System;
using System.Collections.Generic;
using FitaSh.Internal;

namespace FitaSh;

/// <summary>Where traces are delivered: <c>FitaSh.Tracing</c> converts the spans and sends them through here,
/// with the same key, the same redaction and the same queue as the rest.</summary>
internal sealed class SpanSink(Config c, Lane lane, Guard guard) : ISpanSink
{
    public string Service => c.Service;

    public string Env => c.Env;

    public string? Release => c.Release;

    public double? SampleRate => c.SampleRate;

    public void SendSpans(byte[] resourceSpans)
    {
        if (c.DryRun) guard.Print("(development, not sent) trace");
        else lane.Push(resourceSpans, 1);
    }

    public Dictionary<string, object?> Clean(Dictionary<string, object?> attributes) =>
        Redact.Clean(attributes, c.Policy) as Dictionary<string, object?> ?? [];

    public bool Ignores(string? method, string? path) =>
        Routine.IsIgnored(path, c.IgnorePaths) || (c.IgnoreStaticAssets && Routine.IsStaticAsset(method, path));

    public bool Propagates(Uri? url) => c.Targets.Match(url);

    public Dictionary<string, object?> CleanCall(Dictionary<string, object?> attributes)
    {
        if (!c.FullPaths) Address.CleanCall(attributes);
        return attributes;
    }

    public void Warn(string topic, string message) => guard.Warn(topic, message);
}
