package sh.fita;

import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.Collection;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/**
 * The flag rules in memory, fetched periodically ({@code GET /v1/flags/rules}, with {@code If-None-Match}).
 * With Fita down, and after {@code close}, the last ones that arrived apply.
 */
final class FlagRules {
    private static final int MAX_BYTES = 4 * 1024 * 1024;
    private static final int MAX_DEPTH = 64;
    private static final Long SCHEMA = 1L;
    private static final long REFUSED_MS = 5 * 60_000L;
    private static final long BROKEN_MS = 30_000;

    private final Config config;
    private final Transport transport;
    private final Guard guard;
    private final CountDownLatch stop;
    private final CountDownLatch loaded = new CountDownLatch(1);
    private volatile Map<String, Map<String, Object>> rules = Collections.emptyMap();
    // only the thread that fetches touches these two
    private String etag;
    private double backoff;

    /** {@code stop}: opened by {@code close}. */
    FlagRules(Config config, Transport transport, Guard guard, CountDownLatch stop) {
        this.config = config;
        this.transport = transport;
        this.guard = guard;
        this.stop = stop;
    }

    void start() {
        Threads.repeat("fita-flags", stop, 0, () -> guard.call("flags", BROKEN_MS, this::fetch));
    }

    /** The flag {@code name}, or {@code null} without its rules. */
    Map<String, Object> get(String name) {
        return rules.get(name);
    }

    /** Every flag. */
    Collection<Map<String, Object>> all() {
        return rules.values();
    }

    /** Waits for the rules for up to {@code timeoutMs}. {@code true} if they have arrived. */
    boolean ready(long timeoutMs) {
        if (loaded.getCount() == 0) return true;
        // in development nobody fetches, and after close nobody fetches anymore
        if (config.dryRun || stop.getCount() == 0) return false;
        try {
            return loaded.await(Math.max(0, timeoutMs), TimeUnit.MILLISECONDS);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return false;
        }
    }

    /** Fetches the rules, and says in how many milliseconds to fetch again. */
    private long fetch() {
        try {
            Map<String, String> headers = Transport.bearer(config.key, null);
            if (etag != null) headers.put("if-none-match", etag);
            String url = config.host + "/v1/flags/rules?env="
                    + URLEncoder.encode(config.env, StandardCharsets.UTF_8).replace("+", "%20");
            Transport.Response r = transport.quietCall(url, headers, null, MAX_BYTES);
            if (r.status == 401 || r.status == 403) {
                Lanes.refused(guard, "flags", r.status, "flags");
                return REFUSED_MS;
            }
            if (r.status != 304) {
                Map<String, Map<String, Object>> read = read(r.json(MAX_BYTES, MAX_DEPTH));
                if (read == null) {
                    // the last rules stay, and without the ETag, so that the next answer comes whole and not a 304 that
                    // keeps these out
                    guard.warn("flags:schema", "flags: Fita sent the rules in a newer shape than this SDK knows (schema). The flags "
                            + "keep the last rules this SDK understood, or the app's fallback; update the SDK.");
                    return interval();
                }
                rules = read;
                etag = r.etag;
            }
            backoff = 0;
            loaded.countDown();
            return interval();
        } catch (Throwable e) {
            backoff = Transport.nextBackoff(backoff);
            return (long) (backoff * 1000);
        }
    }

    // ±10%, so the processes of one deploy do not all ask together
    private long interval() {
        return (long) (config.flagsInterval * (0.9 + Math.random() * 0.2) * 1000);
    }

    /**
     * The rules in the body, by the flag's name, or {@code null} when its shape is not the one this SDK was written for
     * ({@code contract/flag_rules.json}): evaluating rules it does not understand could give the wrong variant.
     */
    static Map<String, Map<String, Object>> read(Object body) {
        if (!(body instanceof Map)) return null;
        Map<?, ?> known = (Map<?, ?>) body;
        if (known.containsKey("schema") && !SCHEMA.equals(known.get("schema"))) return null;
        Object flags = known.get("flags");
        Map<String, Map<String, Object>> out = new HashMap<>();
        if (!(flags instanceof List)) return out;
        for (Object f : (List<?>) flags) {
            if (!Flags.isFlagRules(f)) continue;
            @SuppressWarnings("unchecked") // JSON only has text keys
            Map<String, Object> flag = (Map<String, Object>) f;
            out.put((String) flag.get("key"), flag);
        }
        return out;
    }
}
