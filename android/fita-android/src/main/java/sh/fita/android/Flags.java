package sh.fita.android;

import java.math.BigInteger;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Collections;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * The user's flags: Fita's last response ({@code POST /v1/flags}), in memory and on the device, and the
 * decision right away, without the network. Fita is the one that decides, because the public key does not read
 * the rules.
 *
 * <p>A thread fetches them when asked (on {@code init} and on {@code identify}), and tries again when offline.
 * With Fita down, and after {@code close}, the last response that arrived applies.
 */
final class Flags {
    private static final String FILE = "flags";
    private static final long SAVED_TTL_MS = 24L * 60 * 60 * 1000;
    private static final long EXPOSURE_TTL_MS = 24L * 60 * 60 * 1000;
    private static final int MAX_EXPOSURES = 10_000;
    private static final int MAX_BYTES = 1024 * 1024;
    private static final double MAX_BACKOFF = 60;

    /** What Fita answered about a flag. The value is empty for a flag that only has a variant. */
    private static final class Answer {
        final String variant;
        final String value;

        Answer(String variant, String value) {
            this.variant = variant;
            this.value = value;
        }
    }

    private final Config config;
    private final Transport transport;
    private final Guard guard;
    private final Device device;
    private final Store store;
    private final Visit visit;
    private final Scope scope;
    private final Analytics analytics;

    private final Object lock = new Object();
    private volatile Map<String, Answer> answers = Collections.emptyMap();
    private boolean loaded; // there is a response for the current user
    private int wanted; // how many fetches were asked for so far
    private int done; // up to which of them is settled
    private boolean closed;
    private Thread thread;
    // when each user last saw each variant of each flag; the lock is the map itself
    private final Map<String, Long> exposures = new HashMap<>();

    Flags(Config config, Transport transport, Guard guard, Device device, Store store, Visit visit, Scope scope, Analytics analytics) {
        this.config = config;
        this.transport = transport;
        this.guard = guard;
        this.device = device;
        this.store = store;
        this.visit = visit;
        this.scope = scope;
        this.analytics = analytics;
    }

    // ----- the decision -----

    boolean on(String name, boolean fallback) {
        Answer a = decide(name);
        return a != null ? "on".equals(a.variant) : fallback;
    }

    /** The value of a configuration flag or, for the others, the variant. */
    String variant(String name, String fallback) {
        Answer a = decide(name);
        if (a == null) return fallback;
        return a.value.isEmpty() ? a.variant : a.value;
    }

    private Answer decide(String name) {
        Answer a = name == null ? null : answers.get(name);
        if (a == null) return null;
        scope.see(name, a.variant);
        if (visit.consented() && firstToday(name, a.variant)) analytics.exposure(name, a.variant);
        return a;
    }

    // the user whose variant changed counts in the new one too
    private boolean firstToday(String flag, String variant) {
        String key = flag + '\0' + personId() + '\0' + variant;
        long now = System.currentTimeMillis();
        synchronized (exposures) {
            Long last = exposures.get(key);
            if (last != null && now - last <= EXPOSURE_TTL_MS && now >= last) return false;
            if (exposures.size() > MAX_EXPOSURES) exposures.clear();
            exposures.put(key, now);
            return true;
        }
    }

    // ----- the wait -----

    /** Waits up to {@code timeoutMs} for the current user's response. {@code true} if it has arrived. */
    boolean ready(long timeoutMs) {
        long deadline = Clock.after(timeoutMs);
        synchronized (lock) {
            while (!loaded) {
                long left = deadline - System.nanoTime();
                if (closed || left <= 0) return false;
                try {
                    lock.wait(Clock.waitMillis(left));
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    return false;
                }
            }
            return true;
        }
    }

    // ----- whose they are -----

    private String personId() {
        Person p = scope.person();
        return p != null ? p.id : visit.visitorId();
    }

    // whose the flags are and what they were decided with: the same user on another plan may get others. The traits go
    // as a hash, because this is written on the device
    private String key() {
        Person p = scope.person();
        String whose = config.env + ":" + personId();
        return p == null ? whose : whose + ":" + hash(Json.write(Person.context(p, "")));
    }

    private static String hash(String text) {
        try {
            byte[] digest = MessageDigest.getInstance("SHA-256").digest(text.getBytes(StandardCharsets.UTF_8));
            return new BigInteger(1, digest).toString(16);
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException(e); // every Android has it
        }
    }

    /** Takes the current user's saved flags (up to 24 h old) and asks Fita for theirs. */
    void load() {
        ask(visit.consented() ? readSaved() : null, false);
    }

    /** The user changed, or what is known of them, and the response in memory no longer counts for {@link #ready}. */
    void reload() {
        ask(visit.consented() ? readSaved() : null, true);
    }

    private void ask(Map<String, Answer> saved, boolean changed) {
        synchronized (lock) {
            if (saved != null) {
                answers = saved;
                loaded = true;
            } else if (changed) {
                loaded = false;
            }
            wanted++;
            ensureThread();
            lock.notifyAll();
        }
    }

    /** Deletes the saved ones from the device. The ones in memory still apply. */
    void forget() {
        store.delete(FILE);
    }

    private Map<String, Answer> readSaved() {
        Object[] read = new Object[1];
        device.onDisk(() -> read[0] = store.readJson(FILE));
        if (!(read[0] instanceof Map)) return null;
        Map<?, ?> saved = (Map<?, ?>) read[0];
        if (!key().equals(saved.get("key")) || !(saved.get("at") instanceof Long)) return null;
        long age = System.currentTimeMillis() - (Long) saved.get("at");
        return age >= 0 && age < SAVED_TTL_MS ? read(saved.get("flags")) : null;
    }

    private void save(String key, Map<String, Answer> now) {
        Map<String, Object> flags = new LinkedHashMap<>();
        for (Map.Entry<String, Answer> e : now.entrySet()) {
            Map<String, Object> a = new LinkedHashMap<>();
            a.put("variant", e.getValue().variant);
            a.put("value", e.getValue().value);
            flags.put(e.getKey(), a);
        }
        Map<String, Object> saved = new LinkedHashMap<>();
        saved.put("key", key);
        saved.put("at", System.currentTimeMillis());
        saved.put("flags", flags);
        store.write(FILE, Json.write(saved));
        // the user withdrew consent during the write, and the file came back after it was deleted
        if (!visit.consented()) forget();
    }

    /** The {@code flags} of the response, or of what was saved. What does not have the expected shape is left out. */
    private static Map<String, Answer> read(Object raw) {
        Map<String, Answer> out = new HashMap<>();
        if (!(raw instanceof Map)) return out;
        for (Map.Entry<?, ?> e : ((Map<?, ?>) raw).entrySet()) {
            if (!(e.getKey() instanceof String) || !(e.getValue() instanceof Map)) continue;
            Object variant = ((Map<?, ?>) e.getValue()).get("variant");
            Object value = ((Map<?, ?>) e.getValue()).get("value");
            if (variant instanceof String) {
                out.put((String) e.getKey(), new Answer((String) variant, value instanceof String ? (String) value : ""));
            }
        }
        return out;
    }

    // ----- the fetch -----

    // Called with the lock. A thread that ended (someone interrupted it, memory ran out) comes back on the next
    // request. In FitaBridge mode, the outer SDK is the one that fetches.
    private void ensureThread() {
        if (closed || config.hybrid || (thread != null && thread.isAlive())) return;
        thread = Threads.start(this::run, "fita-flags");
    }

    private void run() {
        device.senderThread();
        double backoff = 0;
        while (true) {
            int asked = next(backoff);
            if (asked < 0) return;
            boolean settled = guard.call("flags", false, () -> fetch(asked));
            synchronized (lock) {
                if (settled && asked == wanted) done = asked;
            }
            backoff = settled ? 0 : Transport.nextBackoff(backoff, MAX_BACKOFF);
        }
    }

    /**
     * Waits for someone to ask, and for the end of the backoff after a failure. Returns the request number; -1
     * means stop.
     */
    private int next(double backoff) {
        synchronized (lock) {
            long until = System.nanoTime() + (long) (backoff * 1e9);
            int seen = wanted;
            while (!closed) {
                // the user changed: fetch now, without waiting for the rest
                long left = wanted != seen ? 0 : until - System.nanoTime();
                if (wanted != done && left <= 0) return wanted;
                try {
                    if (wanted == done) lock.wait();
                    else lock.wait(Clock.waitMillis(left));
                } catch (InterruptedException e) {
                    // the thread is ours: carry on
                }
            }
            return -1;
        }
    }

    /** One fetch. {@code true} if there is no point in repeating: the response arrived, or Fita rejected it. */
    private boolean fetch(int asked) {
        String key = key();
        Transport.Response r;
        try {
            r = transport.call(config.host + "/v1/flags", Transport.bearer(config.key), Json.writeBytes(question()), MAX_BYTES);
        } catch (Exception e) {
            return false;
        }
        if (r.status < 200 || r.status >= 300) return refused(r.status);
        if (r.body == null) return false;
        Object parsed;
        try {
            parsed = Json.parse(r.body, MAX_BYTES, 32);
        } catch (Json.ParseException e) {
            return false;
        }
        Map<String, Answer> now = read(parsed instanceof Map ? ((Map<?, ?>) parsed).get("flags") : null);
        // the user changed in the middle: the new fetch is the one that counts
        if (!current(asked, key)) return true;
        // on the device before anyone knows they arrived: an app that closes right then finds them on the next launch.
        // This is the SDK's own thread, and never the app's
        if (visit.consented()) save(key, now);
        synchronized (lock) {
            if (!current(asked, key)) return true;
            answers = now;
            loaded = true;
            lock.notifyAll();
        }
        return true;
    }

    private boolean current(int asked, String key) {
        synchronized (lock) {
            return asked == wanted && key.equals(key());
        }
    }

    private Map<String, Object> question() {
        Map<String, Object> payload = new LinkedHashMap<>();
        payload.put("env", config.env);
        payload.put("context", Person.context(scope.person(), visit.visitorId()));
        return payload;
    }

    /** Warns, if it is worth a warning. {@code true} if it is final, and {@code false} if the next one may work. */
    private boolean refused(int status) {
        if (status == 401 || status == 403) {
            guard.warn("flags", "the flags were rejected (" + status + "): check the public key and the plan.");
            return true;
        }
        if (status >= 300 && status < 400) {
            guard.warn("flags", "the host answered with a redirect (" + status + "), which the SDK does not follow; check the host");
            return true;
        }
        return status >= 400 && status < 500 && status != 408 && status != 429;
    }

    /** Nobody fetches anymore, and whoever was waiting stops waiting. The last response still applies. */
    void close() {
        synchronized (lock) {
            closed = true;
            lock.notifyAll();
        }
    }
}
