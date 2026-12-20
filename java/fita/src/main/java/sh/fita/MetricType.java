package sh.fita;

/** The type of a metric in {@link Fita#metric(String, Number, java.util.Map, MetricType)}. */
public enum MetricType {
    /** The default: the last value of the minute, like the size of a queue. */
    GAUGE,
    /** The sum of the calls, like the orders placed. */
    COUNTER,
    /** How the values are spread, for the p95 of a duration. */
    HISTOGRAM
}
