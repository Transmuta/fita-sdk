package sh.fita.android;

import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.List;

/**
 * Which spans of the device go ({@code sending} in {@code contract/device_spans.json}), decided at the end of each one:
 * with consent, the ones drawn by the trace's id and, always, the failed request. Until Fita says how much to send, the
 * first ones wait in memory.
 *
 * <p>All on the thread of {@link Worker}, except {@link #measures} and {@link #stop}.
 */
final class Tracer {
    /** Fita knows by it that the server's entry span is a root: without it, the request leaves the Requests list. */
    private static final String MARK = "f17af17a";
    /** How many wait in memory for Fita's answer. */
    static final int MAX_HELD = 30;
    private static final char[] HEX = "0123456789abcdef".toCharArray();
    private static final SecureRandom RANDOM = new SecureRandom();

    /** Each span is a trace of its own. */
    static final class Ids {
        final String trace;
        final String span;

        Ids() {
            byte[] bytes = new byte[20];
            RANDOM.nextBytes(bytes);
            // none can be all zeros
            bytes[0] |= 1;
            bytes[19] |= 1;
            trace = hex(bytes, 0, 16);
            span = MARK + hex(bytes, 16, 20);
        }

        Ids(String trace, String span) {
            this.trace = trace;
            this.span = span;
        }

        private static String hex(byte[] bytes, int from, int to) {
            StringBuilder out = new StringBuilder((to - from) * 2);
            for (int i = from; i < to; i++) out.append(HEX[(bytes[i] >> 4) & 15]).append(HEX[bytes[i] & 15]);
            return out.toString();
        }
    }

    interface Sender {
        void send(Ids ids, Span span);
    }

    private static final class Held {
        final Ids ids;
        final Span span;

        Held(Ids ids, Span span) {
            this.ids = ids;
            this.span = span;
        }
    }

    private final Visit visit;
    private final Sender sender;
    private volatile double rate = -1; // the fraction, from Fita; negative while it has not answered
    private volatile boolean stopped;
    private final List<Held> held = new ArrayList<>();

    Tracer(Visit visit, Sender sender) {
        this.visit = visit;
        this.sender = sender;
    }

    /** Is what happens now worth measuring? Without consent, off, or with a rate of 0, no. */
    boolean measures() {
        return !stopped && visit.consented() && rate != 0;
    }

    /** Fita answered how much to send: what was waiting goes or is thrown away. */
    void rate(double now) {
        rate = now;
        List<Held> waiting = new ArrayList<>(held);
        held.clear();
        for (Held h : waiting) finish(h.ids, h.span);
    }

    /** Off until the app is opened again. */
    void stop() {
        stopped = true;
    }

    /** Throws away what was waiting. */
    void drop() {
        held.clear();
    }

    /** {@code span}: null when what happened is not one. */
    void finish(Ids ids, Span span) {
        if (span == null || !measures()) return;
        double now = rate;
        if (now < 0) {
            if (held.size() < MAX_HELD) held.add(new Held(ids, span));
        } else if (span.error || sampled(ids.trace, now)) {
            sender.send(ids, span);
        }
    }

    /** The cut of {@code contract/traces.json}: the last 52 bits of the id, as a fraction. */
    static boolean sampled(String trace, double rate) {
        return rate >= 1 || Long.parseLong(trace.substring(trace.length() - 13), 16) / (double) (1L << 52) < rate;
    }
}
