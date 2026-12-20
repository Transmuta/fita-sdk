using System;
using System.Collections.Generic;
using System.Numerics;
using System.Threading;

namespace FitaSh;

/// <summary>The point of a series in a period. In a histogram, <c>Value</c> is the sum.</summary>
internal sealed record MetricPoint(string Name, MetricType Type, string Unit, IReadOnlyList<KeyValuePair<string, string>> Labels, double Value)
{
    /// <summary>How many calls.</summary>
    public long Count { get; init; }

    /// <summary>In a histogram, how many in each bucket; the last one is that of the calls above all the
    /// bounds.</summary>
    public long[] Counts { get; init; } = [];

    /// <summary>In a histogram, the upper bound of each bucket.</summary>
    public double[] Bounds { get; init; } = [];
}

/// <summary>A metric: the name, the type of the first call and the unit, which may arrive later.</summary>
internal sealed class Metric(string name, MetricType type)
{
    public readonly string Name = name;
    public readonly MetricType Type = type;
    public volatile string Unit = "";
    public int Known; // how many series with labels it has; under the general lock
}

/// <summary>
/// A metric with a combination of labels. The sum is split into stripes, and each call takes the lock of only
/// one (that of the processor the thread is on); closing the period puts the stripes together.
/// </summary>
/// <param name="metric">The metric.</param>
/// <param name="labels">The labels, already redacted and in order.</param>
/// <param name="counted">Whether it counts towards the limit.</param>
internal sealed class Series(Metric metric, IReadOnlyList<KeyValuePair<string, string>> labels, bool counted)
{
    // into how many stripes the sum is split (a power of 2, so that the remainder of the division is an &)
    private static readonly int Stripes = (int)BitOperations.RoundUpToPowerOf2((uint)Math.Clamp(Environment.ProcessorCount, 1, 8));

    private sealed class Stripe
    {
        public double Sum;
        public long Count;
        public long[]? Counts;
        public double[] Bounds = [];
    }

    public readonly Metric Metric = metric;
    public readonly bool Counted = counted;
    public volatile bool Gone; // forgotten: whoever still has it in the shortcut looks it up again
    private readonly Stripe?[] _stripes = metric.Type == MetricType.Gauge ? [] : new Stripe?[Stripes];
    private double _last;
    private volatile bool _touched;

    /// <summary>One call: a gauge keeps the last value; a counter and a histogram add up.</summary>
    public void Add(double value)
    {
        if (Metric.Type == MetricType.Gauge)
        {
            // the mark comes after the value: closing the period in between leaves this one for the next
            Volatile.Write(ref _last, value);
            if (!_touched) _touched = true;
            return;
        }
        var i = Thread.GetCurrentProcessorId() & (_stripes.Length - 1);
        var stripe = Volatile.Read(ref _stripes[i]);
        if (stripe is null)
        {
            var fresh = new Stripe();
            stripe = Interlocked.CompareExchange(ref _stripes[i], fresh, null) ?? fresh;
        }
        lock (stripe)
        {
            if (Metric.Type == MetricType.Histogram)
            {
                // the buckets are those of the unit in the first call of the period
                if (stripe.Count == 0)
                {
                    stripe.Bounds = Aggregator.Bounds(Metric.Unit);
                    stripe.Counts = new long[stripe.Bounds.Length + 1];
                }
                var n = 0;
                while (n < stripe.Bounds.Length && value > stripe.Bounds[n]) n++;
                stripe.Counts![n]++;
            }
            stripe.Sum += value;
            stripe.Count++;
        }
    }

    /// <summary>The point of the period, which starts over; nothing if the series had no calls.</summary>
    public bool Take(List<MetricPoint> points)
    {
        if (Metric.Type == MetricType.Gauge)
        {
            if (!_touched) return false;
            _touched = false;
            points.Add(new MetricPoint(Metric.Name, Metric.Type, Metric.Unit, labels, Volatile.Read(ref _last)));
            return true;
        }
        var first = points.Count;
        for (var i = 0; i < _stripes.Length; i++)
        {
            if (Volatile.Read(ref _stripes[i]) is not { } stripe) continue;
            MetricPoint part;
            lock (stripe)
            {
                if (stripe.Count == 0) continue;
                part = new MetricPoint(Metric.Name, Metric.Type, Metric.Unit, labels, stripe.Sum)
                {
                    Count = stripe.Count,
                    Counts = stripe.Counts ?? [],
                    Bounds = stripe.Bounds,
                };
                stripe.Sum = 0;
                stripe.Count = 0;
                stripe.Counts = null;
            }
            Merge(points, first, part);
        }
        return points.Count > first;
    }

    // There is more than one point only if the unit was given in the middle of the period: each with its own
    // buckets.
    private static void Merge(List<MetricPoint> points, int first, MetricPoint part)
    {
        for (var i = first; i < points.Count; i++)
        {
            var whole = points[i];
            if (!ReferenceEquals(whole.Bounds, part.Bounds) && whole.Type == MetricType.Histogram) continue;
            for (var n = 0; n < whole.Counts.Length; n++) whole.Counts[n] += part.Counts[n];
            points[i] = whole with { Value = whole.Value + part.Value, Count = whole.Count + part.Count };
            return;
        }
        points.Add(part);
    }
}
