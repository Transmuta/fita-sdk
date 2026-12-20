using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;

namespace FitaSh;

/// <summary>The OTLP in JSON of the metrics (<c>POST /v1/metrics</c>).</summary>
internal static class MetricsOtlp
{
    /// <summary>One OTLP <c>resourceMetrics</c> in JSON, with the points grouped by name and the sum as a
    /// delta.</summary>
    public static byte[] Write(IEnumerable<MetricPoint> points, IEnumerable<KeyValuePair<string, string?>> resource, DateTimeOffset start, DateTimeOffset end)
    {
        var metrics = points.GroupBy(p => p.Name, StringComparer.Ordinal).Select(object? (group) =>
        {
            var first = group.First();
            var data = new Dictionary<string, object?>();
            if (first.Type != MetricType.Gauge) data["aggregationTemporality"] = 1;
            if (first.Type == MetricType.Counter) data["isMonotonic"] = true;
            data["dataPoints"] = group.Select(object? (p) => DataPoint(p, Nanos(start), Nanos(end))).ToList();
            var metric = new Dictionary<string, object?> { ["name"] = first.Name };
            if (first.Unit.Length > 0) metric["unit"] = first.Unit;
            metric[first.Type switch { MetricType.Gauge => "gauge", MetricType.Counter => "sum", _ => "histogram" }] = data;
            return metric;
        }).ToList();
        return Json.Bytes(new Dictionary<string, object?>
        {
            ["resource"] = new Dictionary<string, object?> { ["attributes"] = Attributes(resource) },
            ["scopeMetrics"] = new List<object?> { new Dictionary<string, object?> { ["scope"] = Client.Sdk, ["metrics"] = metrics } },
        });
    }

    private static string Nanos(DateTimeOffset t) => t.ToUnixTimeMilliseconds().ToString(CultureInfo.InvariantCulture) + "000000";

    private static List<object?> Attributes(IEnumerable<KeyValuePair<string, string?>> pairs) => pairs
        .Where(kv => !string.IsNullOrEmpty(kv.Value))
        .Select(object? (kv) => new Dictionary<string, object?> { ["key"] = kv.Key, ["value"] = new Dictionary<string, object?> { ["stringValue"] = kv.Value } })
        .ToList();

    private static Dictionary<string, object?> DataPoint(MetricPoint p, string start, string end)
    {
        var d = new Dictionary<string, object?> { ["attributes"] = Attributes(p.Labels.Select(l => new KeyValuePair<string, string?>(l.Key, l.Value))) };
        if (p.Type != MetricType.Gauge) d["startTimeUnixNano"] = start;
        d["timeUnixNano"] = end;
        if (p.Type == MetricType.Histogram)
        {
            d["count"] = p.Count;
            d["sum"] = p.Value;
            d["bucketCounts"] = p.Counts.Cast<object?>().ToList();
            d["explicitBounds"] = p.Bounds.Cast<object?>().ToList();
        }
        else
        {
            d["asDouble"] = p.Value;
        }
        return d;
    }
}
