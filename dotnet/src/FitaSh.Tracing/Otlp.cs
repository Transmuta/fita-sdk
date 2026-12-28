using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
using FitaSh.Internal;

namespace FitaSh.Tracing;

/// <summary>
/// OTLP in JSON (<c>POST /v1/traces</c>): the ids in hexadecimal, the times in nanoseconds (text, because
/// they go past JSON's integer), the kind of the span in OTLP's numbering (the one of <c>ActivityKind</c>
/// starts at 0; OTLP's, at 1) and the attributes with the type of each value, already redacted. Before
/// that, the values in a database's query become <c>?</c> (<see cref="QueryText"/>).
/// </summary>
internal static class Otlp
{
    // the same limits as redaction (contract/redact.json)
    private const int MaxItems = 100;
    private const int MaxDepth = 10;

    private const string LegacyStatus = "otel.status_code";
    private const string LegacyDescription = "otel.status_description";

    private static string Nanos(DateTime utc) => ((utc.Ticks - DateTime.UnixEpoch.Ticks) * 100).ToString(CultureInfo.InvariantCulture);

    // The value with its type, as OTLP asks; what has no type there is left out.
    private static Dictionary<string, object?>? Value(object? v) => v switch
    {
        string s => new() { ["stringValue"] = s },
        bool b => new() { ["boolValue"] = b },
        long or int or short or sbyte or byte or ushort or uint => new() { ["intValue"] = Convert.ToInt64(v, CultureInfo.InvariantCulture).ToString(CultureInfo.InvariantCulture) },
        double d when double.IsFinite(d) => new() { ["doubleValue"] = d },
        float f when float.IsFinite(f) => new() { ["doubleValue"] = (double)f },
        IReadOnlyList<object?> list => new() { ["arrayValue"] = new Dictionary<string, object?> { ["values"] = list.Select(Value).Where(x => x is not null).Cast<object?>().ToList() } },
        _ => null,
    };

    // The span's values in redaction's model: a list becomes a list, and the rest stays as it came. What goes
    // over the limits would be cut by redaction anyway: stopping earlier protects against an endless list and
    // one that contains itself.
    private static object? Plain(object? v, int depth = 0)
    {
        if (v is null or string || v is not IEnumerable items || depth >= MaxDepth) return v;
        try
        {
            return items.Cast<object?>().Take(MaxItems).Select(item => Plain(item, depth + 1)).ToList();
        }
        catch (Exception)
        {
            // a list that throws when read hides only this attribute, and not the span
            return "[unreadable]";
        }
    }

    private static Dictionary<string, object?> Raw(IEnumerable<KeyValuePair<string, object?>> source)
    {
        var raw = new Dictionary<string, object?>(StringComparer.Ordinal);
        foreach (var (k, v) in source)
        {
            if (k is not null) raw[k] = Plain(v);
        }
        return raw;
    }

    // The attributes, after redaction.
    private static List<object?> Attributes(Dictionary<string, object?> raw, ISpanSink sink, bool call = false)
    {
        var output = new List<object?>();
        foreach (var (k, v) in sink.Clean(call ? sink.CleanCall(raw) : raw))
        {
            if (Value(v) is { } value) output.Add(new Dictionary<string, object?> { ["key"] = k, ["value"] = value });
        }
        return output;
    }

    // A loose text (the name of the span, which an instrumentation may build with the URL) with the same
    // redaction.
    private static string Text(string value, ISpanSink sink) =>
        sink.Clean(new() { ["m"] = value }).GetValueOrDefault("m") as string ?? "";

    // The span, or null when a defect in it does not let it be converted: the others in the request carry on.
    private static Dictionary<string, object?>? Span(Activity s, ISpanSink sink)
    {
        try
        {
            var start = s.StartTimeUtc;
            var attributes = Raw(s.TagObjects.Where(t => t.Key is not (LegacyStatus or LegacyDescription)));
            // before the redaction, which cuts a long text
            var name = QueryText.HideSpan(s.DisplayName, attributes);
            var output = new Dictionary<string, object?>
            {
                ["traceId"] = s.TraceId.ToHexString(),
                ["spanId"] = s.SpanId.ToHexString(),
                ["name"] = Text(name, sink),
                ["kind"] = (long)s.Kind + 1,
                ["startTimeUnixNano"] = Nanos(start),
                ["endTimeUnixNano"] = Nanos(start + s.Duration),
                ["attributes"] = Attributes(attributes, sink, s.Kind == ActivityKind.Client),
                ["events"] = s.Events.Select(e => (object?)new Dictionary<string, object?>
                {
                    ["timeUnixNano"] = Nanos(e.Timestamp.UtcDateTime),
                    ["name"] = Text(e.Name, sink),
                    ["attributes"] = Attributes(Raw(e.Tags), sink),
                }).ToList(),
                ["status"] = Status(s, sink),
            };
            if (s.ParentSpanId != default) output["parentSpanId"] = s.ParentSpanId.ToHexString();
            return output;
        }
        catch (Exception)
        {
            return null;
        }
    }

    // The span's status; older instrumentations marked it by attribute.
    private static Dictionary<string, object?> Status(Activity s, ISpanSink sink)
    {
        var status = new Dictionary<string, object?>
        {
            ["code"] = s.Status switch
            {
                ActivityStatusCode.Ok => 1L,
                ActivityStatusCode.Error => 2L,
                _ => s.GetTagItem(LegacyStatus) switch { "OK" => 1L, "ERROR" => 2L, _ => 0L },
            },
        };
        var description = s.StatusDescription ?? s.GetTagItem(LegacyDescription) as string;
        if (!string.IsNullOrEmpty(description)) status["message"] = Text(description, sink);
        return status;
    }

    /// <summary>One <c>resourceSpans</c> with the spans, grouped by instrumentation scope.</summary>
    public static string ResourceSpans(IEnumerable<Activity> spans, Dictionary<string, object?> resource, ISpanSink sink)
    {
        var scopes = spans
            .Select(s => (s.Source, Span: Span(s, sink)))
            .Where(x => x.Span is not null)
            .GroupBy(x => (x.Source.Name, x.Source.Version))
            .Select(group =>
            {
                var scope = new Dictionary<string, object?> { ["name"] = group.Key.Name };
                if (!string.IsNullOrEmpty(group.Key.Version)) scope["version"] = group.Key.Version;
                return (object?)new Dictionary<string, object?> { ["scope"] = scope, ["spans"] = group.Select(x => (object?)x.Span).ToList() };
            })
            .ToList();
        return Bridge.WriteJson(new Dictionary<string, object?>
        {
            ["resource"] = new Dictionary<string, object?> { ["attributes"] = Attributes(Raw(resource), sink) },
            ["scopeSpans"] = scopes,
        });
    }
}
