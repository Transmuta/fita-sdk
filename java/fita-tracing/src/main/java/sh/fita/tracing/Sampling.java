package sh.fita.tracing;

import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.api.trace.StatusCode;
import io.opentelemetry.sdk.trace.data.EventData;
import io.opentelemetry.sdk.trace.data.SpanData;
import java.util.Map;
import java.util.function.Supplier;

/**
 * The rules of trace sampling, the same in every language: the rate, the cut by {@code trace_id} and what an
 * error is (a trace with an error is always sent).
 */
final class Sampling {
    private Sampling() {}

    private static final String STATUS = "http.response.status_code";
    private static final String OLD_STATUS = "http.status_code";
    private static final String ERROR_TYPE = "error.type";
    private static final String EXCEPTION = "exception";
    private static final double TWO_52 = 4_503_599_627_370_496.0;

    /** The rate asked for in {@link FitaTracing#start(double)}; {@code NaN} = not asked for. */
    static volatile double started = Double.NaN;

    /** The rate within 0 and 1; what is not a number is 1. */
    static double clamp(double r) {
        if (!Double.isFinite(r)) return 1.0;
        return Math.min(1.0, Math.max(0.0, r));
    }

    /** The rate: FITA_SAMPLE_RATE, the one from init (through the Sink box), the one from FitaTracing.start, or 1. */
    static double rate() {
        String fromEnv = null;
        try {
            fromEnv = System.getenv("FITA_SAMPLE_RATE");
        } catch (SecurityException e) {
            // without the environment
        }
        return rate(fromEnv);
    }

    /** The rate, with the {@code FITA_SAMPLE_RATE} given here ({@code null}, without it). */
    @SuppressWarnings("unchecked")
    static double rate(String fromEnv) {
        if (fromEnv != null && !fromEnv.trim().isEmpty()) {
            try {
                double r = Double.parseDouble(fromEnv.trim());
                if (Double.isFinite(r)) return clamp(r);
            } catch (NumberFormatException e) {
                // a wrong text is left out (the main package warns), and the one from init applies
            }
        }
        try {
            Object box = Mailbox.sink().get();
            Object f = box instanceof Map ? ((Map<String, Object>) box).get("sampleRate") : null;
            if (f instanceof Supplier) {
                Object r = ((Supplier<Object>) f).get();
                if (r instanceof Double && !((Double) r).isNaN()) return clamp((Double) r);
            }
        } catch (Throwable e) {
            // without the rate from init
        }
        double fromStart = started;
        return Double.isNaN(fromStart) ? 1.0 : fromStart;
    }

    /**
     * Sampled by {@code trace_id}, with the cut that is the same in every language
     * ({@code contract/traces.json}): the last 13 hexadecimal digits (52 bits) become the number n, and the
     * trace is sampled if n &lt; rate × 2^52. Two services with the same rate decide the same.
     */
    static boolean sampled(String traceId, double rate) {
        if (rate >= 1.0) return true;
        if (!(rate > 0.0) || traceId == null || traceId.length() < 13) return false;
        try {
            long n = Long.parseLong(traceId.substring(traceId.length() - 13), 16);
            // n fits exactly in a double (52 bits)
            return n >= 0 && n < rate * TWO_52;
        } catch (NumberFormatException e) {
            return false;
        }
    }

    /** Did the span have an error: the status, {@code error.type}, the {@code exception} event or a server 5xx? */
    static boolean failed(SpanData span) {
        if (span.getStatus().getStatusCode() == StatusCode.ERROR) return true;
        Map<AttributeKey<?>, Object> attributes = span.getAttributes().asMap();
        Object status = null;
        Object oldStatus = null;
        for (Map.Entry<AttributeKey<?>, Object> e : attributes.entrySet()) {
            String key = e.getKey().getKey();
            if (ERROR_TYPE.equals(key)) return true;
            if (STATUS.equals(key)) status = e.getValue();
            else if (OLD_STATUS.equals(key)) oldStatus = e.getValue();
        }
        for (EventData event : span.getEvents()) if (EXCEPTION.equals(event.getName())) return true;
        if (span.getKind() != SpanKind.SERVER) return false;
        return code(status != null ? status : oldStatus) >= 500;
    }

    private static long code(Object value) {
        if (value instanceof Number) return ((Number) value).longValue();
        if (value instanceof String) {
            try {
                return (long) Double.parseDouble(((String) value).trim());
            } catch (NumberFormatException e) {
                return 0;
            }
        }
        return 0;
    }
}
