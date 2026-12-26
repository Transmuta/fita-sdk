package sh.fita;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.function.Function;
import java.util.function.Supplier;

/**
 * The five send queues ({@link Lane}), one per type of data, each with its own URL, headers and body, and the
 * wait for all of them together. They are separate so that one does not delay another: with logs rejected,
 * errors keep going.
 */
final class Lanes {
    static final String LOGS = "logs";
    static final String ERRORS = "errors";
    static final String EVENTS = "events";
    static final String TRACES = "traces";
    static final String METRICS = "metrics";

    /** How many errors go at once: each one is a request of its own. */
    static final int ERRORS_AT_ONCE = 20;

    /** How long the end of the process waits for the requests, in total. */
    static final long EXIT_WAIT_MS = 2000;
    // for how long a wait that came to nothing still counts against the wait at the end of the process
    private static final long RECENT_NANOS = 10_000_000_000L;

    private final Guard guard;
    private final Transport transport;
    private final Map<String, Lane> lanes;

    // what the flushes waited in vain, with Fita not answering, and when the last one was
    private final Object waitLock = new Object();
    private long waitedInVain;
    private long waitedInVainAt = System.nanoTime();

    Lanes(Config c, Transport transport, Guard guard) {
        this.guard = guard;
        this.transport = transport;
        // the headers are built on each request: no object that stays in memory holds the key as text
        Supplier<Map<String, String>> bearer = () -> Transport.bearer(c.key, "application/json");
        Supplier<Map<String, String>> sentry = () -> Transport.sentry(c.key);
        Config.Batch b = c.batch;
        long buffer = c.bufferBytes;
        Map<String, Lane> out = new LinkedHashMap<>();
        out.put(LOGS, lane(LOGS, "logs", 1, b.items, b.bytes, buffer, b.interval,
                c.host + "/v1/logs", bearer, items -> wrap("[", items, "]")));
        out.put(ERRORS, lane(ERRORS, "errors", ERRORS_AT_ONCE, 1, 1024 * 1024, buffer / 4, 0.0,
                c.host + "/api/1/envelope/", sentry, items -> items.get(0)));
        out.put(EVENTS, lane(EVENTS, "events", 1, b.items, b.bytes, buffer / 4, b.interval,
                c.host + "/v1/events", bearer, items -> wrap("[", items, "]")));
        out.put(TRACES, lane(TRACES, "traces", 1, Math.min(100, b.items), b.bytes, buffer / 4, b.interval,
                c.host + "/v1/traces", bearer, items -> wrap("{\"resourceSpans\":[", items, "]}")));
        // each item is already a whole period, with up to 500 points
        out.put(METRICS, lane(METRICS, "metrics", 1, 20, b.bytes, buffer / 4, b.interval,
                c.host + "/v1/metrics", bearer, items -> wrap("{\"resourceMetrics\":[", items, "]}")));
        lanes = Collections.unmodifiableMap(out);
    }

    // what: the name of the data in the warnings
    private Lane lane(String name, String what, int parallel, int maxItems, int maxBytes, long maxBuffer, double interval, String url,
            Supplier<Map<String, String>> headers, Function<List<byte[]>, byte[]> body) {
        return new Lane(name, parallel, maxItems, maxBytes, maxBuffer, interval,
                items -> Bridge.quiet(() -> transport.send(url, headers.get(), body.apply(items))),
                (status, code) -> refused(guard, what, status, code),
                n -> guard.warn("dropped:" + what, "the " + what + " queue filled up (is Fita not answering?): " + n
                        + " items thrown away, the lowest level first."));
    }

    /** The warning that Fita rejected {@code what}, with what to check. */
    static void refused(Guard guard, String what, int status, String code) {
        String hint;
        if (status == 401) {
            hint = "the key was rejected; check FITA_KEY";
        } else if (status == 403) {
            hint = "rejected (" + code + "): the plan lacks the product, the workspace is stopped or the key is not for this";
        } else if (Transport.REDIRECT.equals(code)) {
            hint = "the host answered with a redirect (" + status + "), which the SDK does not follow; check FITA_HOST";
        } else {
            hint = "rejected (" + status + " " + code + ")";
        }
        guard.warn("refused:" + what + ":" + status, what + ": " + hint + ". What was rejected is not sent again.");
    }

    // the items are already in JSON: the body is just the bytes joined, without going through text
    private static byte[] wrap(String open, List<byte[]> items, String close) {
        byte[] start = open.getBytes(StandardCharsets.US_ASCII);
        byte[] end = close.getBytes(StandardCharsets.US_ASCII);
        int size = start.length + end.length + Math.max(0, items.size() - 1);
        for (byte[] i : items) size += i.length;
        byte[] out = new byte[size];
        System.arraycopy(start, 0, out, 0, start.length);
        int p = start.length;
        for (int k = 0; k < items.size(); k++) {
            if (k > 0) out[p++] = ',';
            byte[] item = items.get(k);
            System.arraycopy(item, 0, out, p, item.length);
            p += item.length;
        }
        System.arraycopy(end, 0, out, p, end.length);
        return out;
    }

    /** One more item in the queue {@code name}, already in JSON. The priority is that of {@link Lane#push}. */
    void push(String name, byte[] data, int priority) {
        lanes.get(name).push(data, priority);
    }

    /** Asks to send everything now, without waiting. */
    void requestFlush() {
        for (Lane lane : lanes.values()) lane.requestFlush();
    }

    /** Sends everything and waits until {@code deadline}, counting the wait from {@code started} to now. */
    boolean flush(long started, long deadline) {
        List<Lane> all = new ArrayList<>(lanes.values());
        // all of them start before the first one is waited for: there is a single deadline
        boolean[] threaded = new boolean[all.size()];
        for (int i = 0; i < all.size(); i++) threaded[i] = all.get(i).requestFlush();
        boolean ok = true;
        for (int i = 0; i < all.size(); i++) ok &= all.get(i).await(threaded[i], deadline);
        waited(ok, System.nanoTime() - started);
        return ok;
    }

    /**
     * How long the end of the process still waits: up to 2 s <b>in total</b>. An app that called {@code flush}
     * right before, with Fita not answering, has already waited its share, and the end does not wait again.
     */
    long exitWaitMs() {
        synchronized (waitLock) {
            if (System.nanoTime() - waitedInVainAt >= RECENT_NANOS) return EXIT_WAIT_MS;
            return Math.max(0, EXIT_WAIT_MS - waitedInVain / 1_000_000);
        }
    }

    private void waited(boolean ok, long nanos) {
        synchronized (waitLock) {
            long now = System.nanoTime();
            if (ok) waitedInVain = 0;
            else waitedInVain = nanos + (now - waitedInVainAt < RECENT_NANOS + nanos ? waitedInVain : 0);
            waitedInVainAt = now;
        }
    }

    /** No queue accepts anything else. */
    void close() {
        for (Lane lane : lanes.values()) lane.close();
    }
}
