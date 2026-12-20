package sh.fita.tracing;

import io.opentelemetry.sdk.trace.data.SpanData;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * The wait of unsampled traces. The spans of each one stay here until the decision: if any had an error, the
 * whole trace is sent, what was waiting right away and the rest as it ends; if the root span of this process
 * ends with no error at all, it leaves memory without being sent. The wait is capped, the same in every
 * language; past that, the trace (which has had no error yet, or it would already have been sent) is left out,
 * with a warning.
 */
final class TailBuffer {
    static final int MAX_SPANS_PER_TRACE = 1000;
    static final int MAX_PENDING = 1000;
    static final int MAX_HELD = 50_000;
    static final int MAX_WAIT_SECONDS = 60;
    static final int MAX_DECIDED = 10_000;

    /** The spans of a trace that is still waiting for the decision (that has had no error yet). */
    private static final class Pending {
        final List<SpanData> spans = new ArrayList<>();
        final long since = System.nanoTime();
    }

    private final int maxSpans;
    private final int maxPending;
    private final int maxHeld;
    private final long maxWaitNanos;

    private final Object lock = new Object();
    // in order of arrival: the oldest is the first to go when a cap is reached
    private final Map<String, Pending> pending = new LinkedHashMap<>();
    private int held;
    // the decision on the latest traces, for a span that ends after it
    private final Map<String, Boolean> decided = new LinkedHashMap<String, Boolean>(256, 0.75f, false) {
        private static final long serialVersionUID = 1L;

        @Override
        protected boolean removeEldestEntry(Map.Entry<String, Boolean> eldest) {
            return size() > MAX_DECIDED;
        }
    };

    TailBuffer() {
        this(MAX_SPANS_PER_TRACE, MAX_PENDING, MAX_HELD, MAX_WAIT_SECONDS * 1000L);
    }

    /** With other caps, for the tests. */
    TailBuffer(int maxSpans, int maxPending, int maxHeld, long maxWaitMillis) {
        this.maxSpans = maxSpans;
        this.maxPending = maxPending;
        this.maxHeld = maxHeld;
        this.maxWaitNanos = maxWaitMillis * 1_000_000L;
    }

    /** Holds a span of an unsampled trace until it is known whether there was an error; returns what can be sent now. */
    List<SpanData> hold(SpanData span, boolean isRoot) {
        String traceId = span.getTraceId();
        boolean error = Sampling.failed(span);
        List<SpanData> out = new ArrayList<>();
        synchronized (lock) {
            expire();
            Boolean done = decided.get(traceId);
            if (done != null) {
                // a span that ended after the decision (the root, the error or a cap): follow the decision
                if (done) out.add(span);
                return out;
            }
            Pending p = pending.get(traceId);
            if (p == null) {
                p = new Pending();
                pending.put(traceId, p);
                if (pending.size() > maxPending) {
                    decide(pending.keySet().iterator().next(), false, out);
                    Warn.once("tail:pending", "more than " + maxPending + " traces waiting for the end at the same time: "
                            + "the oldest are left out (they were not sampled).");
                }
            }
            p.spans.add(span);
            held++;
            if (error) {
                // the first error decides: what was waiting is sent right away, and what ends later follows
                decide(traceId, true, out);
            } else if (isRoot) {
                decide(traceId, false, out);
            } else if (p.spans.size() > maxSpans) {
                decide(traceId, false, out);
                Warn.once("tail:spans", "a trace went past " + maxSpans + " spans before ending: "
                        + "it is left out (it was not sampled).");
            }
            if (held > maxHeld) {
                while (held > maxHeld && !pending.isEmpty()) decide(pending.keySet().iterator().next(), false, out);
                Warn.once("tail:held", "more than " + maxHeld + " spans held waiting for their traces to end: "
                        + "the oldest traces are left out (they were not sampled).");
            }
        }
        return out;
    }

    private void decide(String traceId, boolean keep, List<SpanData> out) {
        Pending p = pending.remove(traceId);
        if (p != null) held -= p.spans.size();
        decided.put(traceId, keep);
        if (keep && p != null) out.addAll(p.spans);
    }

    /** A trace past the deadline is left out (it has had no error yet, or it would already have been sent). */
    private void expire() {
        if (pending.isEmpty()) return;
        long now = System.nanoTime();
        List<String> old = new ArrayList<>();
        for (Map.Entry<String, Pending> e : pending.entrySet()) {
            if (now - e.getValue().since < maxWaitNanos) break;
            old.add(e.getKey());
        }
        if (old.isEmpty()) return;
        for (String id : old) decide(id, false, null);
        Warn.once("tail:wait", "a trace waited for its end for more than " + maxWaitNanos / 1_000_000_000L + " s: it is "
                + "left out (it was not sampled).");
    }

    /** Forgets everything, without sending. */
    void clear() {
        synchronized (lock) {
            pending.clear();
            decided.clear();
            held = 0;
        }
    }
}
