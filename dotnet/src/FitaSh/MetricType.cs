namespace FitaSh;

/// <summary>The type of a <c>Fita.Metric</c> metric.</summary>
public enum MetricType
{
    /// <summary>The default: the last value of the minute, such as the size of a queue.</summary>
    Gauge,

    /// <summary>The sum of the calls, such as the orders placed.</summary>
    Counter,

    /// <summary>How the values spread out, for the p95 of a duration.</summary>
    Histogram,
}
