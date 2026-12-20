using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text;
using System.Threading;

namespace FitaSh;

/// <summary>What is on: everything, only the metrics from <c>Fita.Metric</c>, or nothing.</summary>
internal enum MetricsMode
{
    /// <summary>The app's, the process's and the requests'.</summary>
    All,

    /// <summary>Only the ones from <c>Fita.Metric</c>.</summary>
    App,

    /// <summary>None.</summary>
    Off,
}

/// <summary>The limits of the process.</summary>
/// <param name="Names">How many metric names.</param>
/// <param name="SeriesPerMetric">How many label combinations per metric.</param>
/// <param name="Series">How many combinations in total.</param>
internal sealed record MetricLimits(int Names = 1000, int SeriesPerMetric = 500, int Series = 2000);

/// <summary>
/// The SDK's metrics (<c>contract/metrics.json</c>): <c>Fita.Metric</c> and the automatic ones add up here,
/// in the process, and every minute one point per series goes out, instead of one per call.
/// </summary>
/// <remarks>
/// <para><b>The sum goes as a delta</b> (what happened in the period), not as the total since the process
/// started: with several processes of the same service on the same machine, their totals would fight over the
/// same series.</para>
/// <para><b>The limit on series is per process.</b> A label that changes on every request would make one
/// series per call: past the limit, the count adds up in a single series, with <c>otel.metric.overflow</c>,
/// and the SDK warns about which metric it is.</para>
/// <para><b>Many threads at the same time.</b> A call to a known series takes no global lock: it reads a
/// <c>ConcurrentDictionary</c>, which has no lock on reads, and adds to one of the stripes of the series, the
/// one for the processor the thread is on, under the lock of that stripe only. The general lock only comes in
/// to create a series and to close the period. Closing it resets each stripe under its own lock, and no call
/// is lost.</para>
/// </remarks>
internal sealed class Aggregator(Policy policy, Action<string, string> warn, MetricLimits? limits = null, Func<DateTimeOffset>? clock = null)
{
    /// <summary>The period: how often one point per series goes out.</summary>
    public static readonly TimeSpan Interval = TimeSpan.FromSeconds(60);

    /// <summary>For how long an idle series still counts towards the limit.</summary>
    public static readonly TimeSpan Forget = TimeSpan.FromHours(24);

    public const int MaxLabels = 20;
    public const int MaxName = 200;
    public const int MaxLabelName = 100;
    public const int MaxLabelValue = 200;
    private const int MaxUnit = 63;

    // how many different calls the redaction shortcut remembers in a period, and the size of each one
    private const int MaxSeen = 5000;
    private const int MaxShortcut = 4096;

    // The buckets, by unit: the same in every language, because Fita adds up the series bucket by bucket.
    private static readonly double[] Seconds = [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10];
    private static readonly double[] Bytes = [1024, 4096, 16384, 65536, 262144, 1048576, 4194304, 16777216, 67108864, 268435456, 1073741824];
    private static readonly double[] Others = [0, 5, 10, 25, 50, 75, 100, 250, 500, 750, 1000, 2500, 5000, 7500, 10000];

    private static readonly KeyValuePair<string, string>[] Overflow = [new("otel.metric.overflow", "true")];
    private static readonly HashSet<string> Methods =
        new(StringComparer.Ordinal) { "GET", "HEAD", "POST", "PUT", "DELETE", "CONNECT", "OPTIONS", "TRACE", "PATCH" };

    /// <summary>The upper bounds of the buckets of a histogram.</summary>
    public static double[] Bounds(string unit) => unit switch
    {
        "s" => Seconds,
        "By" => Bytes,
        _ => Others,
    };

    // the call that is left out (the name or the gauge over the limit), so the shortcut remembers it too
    private static readonly Series Refused = new(new Metric("", MetricType.Gauge), [], false);

    private readonly MetricLimits _limits = limits ?? new MetricLimits();
    private readonly Func<DateTimeOffset> _clock = clock ?? (() => DateTimeOffset.UtcNow);
    private readonly object _lock = new();
    private readonly ConcurrentDictionary<string, Metric> _metrics = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, Series> _series = new(StringComparer.Ordinal);

    // the call as it came -> its series, so that one that repeats is not redacted again
    private readonly ConcurrentDictionary<string, Series> _seen = new(StringComparer.Ordinal);
    private int _seenCount; // ConcurrentDictionary's Count takes all of its locks
    private int _known;
    private DateTimeOffset _knownSince = (clock ?? (() => DateTimeOffset.UtcNow))();

    /// <summary>One call. One that cannot be counted (no name, no number, over the limit) is left out, with a
    /// warning.</summary>
    public void Record(string? name, double value, object? labels = null, MetricType? type = null, string? unit = null)
    {
        if (string.IsNullOrWhiteSpace(name)) return;
        if (!double.IsFinite(value))
        {
            warn("metric:value", "metric \"" + Utf16.Cut(name, 60) + "\" came without a number, and was not sent.");
            return;
        }
        var raw = Labels(labels);
        var shortcut = Key(name, raw);
        if (!_seen.TryGetValue(shortcut, out var series) || series.Gone)
        {
            series = Find(name, raw, type);
            if (shortcut.Length <= MaxShortcut && Volatile.Read(ref _seenCount) < MaxSeen)
            {
                if (_seen.TryAdd(shortcut, series)) Interlocked.Increment(ref _seenCount);
                else _seen[shortcut] = series;
            }
        }
        if (ReferenceEquals(series, Refused)) return;
        var metric = series.Metric;
        if (type is { } asked && asked != metric.Type)
        {
            warn("metric:type:" + metric.Name, "metric \"" + metric.Name + "\" is a " + metric.Type + ", and a call asked for " + asked + ": using " + metric.Type + ".");
        }
        if (!string.IsNullOrEmpty(unit) && metric.Unit.Length == 0)
        {
            lock (metric)
            {
                if (metric.Unit.Length == 0) metric.Unit = Utf16.Cut(unit, MaxUnit);
            }
        }
        if (value < 0 && metric.Type != MetricType.Gauge)
        {
            warn("metric:negative:" + metric.Name, "metric \"" + metric.Name + "\" (" + metric.Type + ") does not accept negative values: the call was not sent.");
            return;
        }
        series.Add(value);
    }

    /// <summary>The points of the period, one per series, and the period starts over.</summary>
    public List<MetricPoint> Drain()
    {
        var points = new List<MetricPoint>();
        lock (_lock)
        {
            var now = _clock();
            // Every 24 h, an idle series leaves the count and the memory, and makes room; one still in use
            // stays.
            var forget = now - _knownSince >= Forget;
            if (forget) _knownSince = now;
            foreach (var (key, series) in _series)
            {
                if (series.Take(points) || !forget) continue;
                _series.TryRemove(key, out _);
                series.Gone = true;
                if (!series.Counted) continue;
                series.Metric.Known--;
                _known--;
            }
            _seen.Clear();
            Volatile.Write(ref _seenCount, 0);
        }
        return points;
    }

    // the series of a call, already redacted and within the limits, or Refused
    private Series Find(string rawName, List<Label> raw, MetricType? type)
    {
        var name = Utf16.Cut(Redact.Text(rawName.Trim(), policy), MaxName);
        if (!_metrics.TryGetValue(name, out var metric))
        {
            lock (_lock)
            {
                if (!_metrics.TryGetValue(name, out metric) && _metrics.Count < _limits.Names)
                {
                    metric = new Metric(name, type ?? MetricType.Gauge);
                    _metrics[name] = metric;
                }
            }
            if (metric is null)
            {
                warn("metric:names", "more than " + _limits.Names + " metric names in this process: \"" + Utf16.Cut(name, 60) + "\" was not sent. What changes on every call cannot go in the name.");
                return Refused;
            }
        }
        var labels = Clean(raw);
        var key = Key(name, labels);
        if (_series.TryGetValue(key, out var series)) return series;
        lock (_lock)
        {
            if (_series.TryGetValue(key, out series)) return series;
            var counted = labels.Count > 0;
            if (!counted || (metric.Known < _limits.SeriesPerMetric && _known < _limits.Series))
            {
                if (counted)
                {
                    metric.Known++;
                    _known++;
                }
                series = new Series(metric, labels, counted);
                _series[key] = series;
                return series;
            }
        }
        var gauge = metric.Type == MetricType.Gauge;
        warn("metric:series:" + name, "metric \"" + name + "\" went over the limit of label combinations in this process: "
            + (gauge ? "new ones are not sent" : "new ones add up in a single series") + ". Remove the label that changes on every request.");
        return gauge ? Refused : _series.GetOrAdd(Key(name, Overflow), static (_, m) => new Series(m, Overflow, false), metric);
    }

    // ----- the labels -----

    // a label as it came, already as text: the number goes through the search for documents too
    private readonly record struct Label(string Name, string Value);

    private static List<Label> Labels(object? labels)
    {
        var list = new List<Label>();
        foreach (var (name, value) in Redact.Fields(labels, Redact.MaxKeys))
        {
            if (name.Length == 0) continue;
            // a label is text, a number, true or false, or the name of an enum; null, a list and an object
            // are left out
            switch (value)
            {
                case string s:
                    list.Add(new Label(name, s));
                    break;
                case char c:
                    list.Add(new Label(name, c.ToString()));
                    break;
                case bool b:
                    list.Add(new Label(name, b ? "true" : "false"));
                    break;
                case double or float or decimal:
                    // 3.0 is the same label as 3, as in the other languages
                    list.Add(new Label(name, JsNumber.Format(Convert.ToDouble(value, CultureInfo.InvariantCulture))));
                    break;
                case int or long or short or sbyte or byte or ushort or uint or ulong:
                    list.Add(new Label(name, Convert.ToString(value, CultureInfo.InvariantCulture)!));
                    break;
                case Enum e:
                    list.Add(new Label(name, e.ToString()));
                    break;
            }
        }
        return list;
    }

    private List<KeyValuePair<string, string>> Clean(List<Label> raw)
    {
        var sorted = new SortedDictionary<string, string>(StringComparer.Ordinal);
        foreach (var label in raw)
        {
            var value = policy.IsSecretName(label.Name) ? Redact.Redacted : Redact.Text(label.Value, policy);
            sorted[Utf16.Cut(Redact.Text(label.Name, policy), MaxLabelName)] = Utf16.Cut(value, MaxLabelValue);
        }
        return sorted.Take(MaxLabels).ToList();
    }

    // The call with the size of each piece, so that two different ones never give the same text.
    private static string Key(string name, List<Label> labels)
    {
        if (labels.Count == 0) return name;
        var key = new StringBuilder(name, 128);
        foreach (var label in labels) Append(key, label.Name, label.Value);
        return key.ToString();
    }

    private static string Key(string name, IReadOnlyList<KeyValuePair<string, string>> labels)
    {
        if (labels.Count == 0) return name;
        var key = new StringBuilder(name, 128);
        foreach (var (label, value) in labels) Append(key, label, value);
        return key.ToString();
    }

    private static void Append(StringBuilder key, string name, string value) =>
        key.Append('\0').Append(name.Length).Append('=').Append(name).Append(value.Length).Append(':').Append(value);

    // ----- what is turned on -----

    /// <summary>What is on: <c>FITA_METRICS</c> wins over the option, and the public key does not send
    /// metrics.</summary>
    public static MetricsMode Mode(string? option, string? fromEnvironment, bool publicKey, Action<string> warn)
    {
        if (publicKey) return MetricsMode.Off;
        foreach (var value in new[] { fromEnvironment, option })
        {
            if (string.IsNullOrWhiteSpace(value)) continue;
            switch (value.Trim().ToLowerInvariant())
            {
                case "all" or "true":
                    return MetricsMode.All;
                case "app":
                    return MetricsMode.App;
                case "off" or "false":
                    return MetricsMode.Off;
            }
            warn("Metrics \"" + value + "\" does not exist: use all, app (only the ones from Fita.Metric) or off.");
        }
        return MetricsMode.All;
    }

    // ----- the requests -----

    /// <summary>The labels of <c>http.server.request.duration</c>: the route is the template; without it, the
    /// URL is not sent.</summary>
    public static Dictionary<string, object?> RequestLabels(string? method, string? route, int? status)
    {
        var verb = method?.ToUpperInvariant() ?? "";
        var labels = new Dictionary<string, object?>(3, StringComparer.Ordinal) { ["http.request.method"] = Methods.Contains(verb) ? verb : "_OTHER" };
        if (!string.IsNullOrEmpty(route)) labels["http.route"] = route;
        if (status is { } code) labels["http.response.status_code"] = code.ToString(CultureInfo.InvariantCulture);
        return labels;
    }
}
