package sh.fita.android;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.Collections;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CopyOnWriteArrayList;

/**
 * What Fita wants from the app besides logs, errors and events: the device's traces and the session recording ({@code GET
 * /v1/app}), chosen there without a new version of the app in the store. The answer is good for 5 minutes, also across
 * launches; past that, the next span or the app coming back to the front asks again, and the last answer of this run
 * applies meanwhile. Without any, nothing is sent, and it is asked again, more and more slowly.
 */
final class AppSettings {
    private static final String FILE = "app";
    /** What is read from the answer, and saved. */
    private static final String[] PARTS = {"traces", "replay"};
    private static final long FRESH_MS = 5 * 60_000;
    private static final double MAX_BACKOFF = 60;
    private static final int MAX_BYTES = 64 * 1024;

    interface Listener {
        /** Is the answer still of use? Without consent, nobody asks. */
        boolean isWanted();

        /** Fita answered, now or in another launch. What is missing is off. */
        void answered(Map<?, ?> answer);

        /** Fita refused the key, or does not know the question: no use asking again in this run. */
        void refused();
    }

    private static final Map<String, Object> REFUSED = new HashMap<>();

    private final Config config;
    private final Transport transport;
    private final Store store;
    private final Guard guard;
    private final Device device;
    private final List<Listener> listeners = new CopyOnWriteArrayList<>();

    private final Object lock = new Object();
    private long answeredAt = -1; // System.currentTimeMillis
    private boolean read; // the answer of another launch
    private boolean busy; // waiting for an answer, or to try again
    private boolean stopped;
    private Map<?, ?> last; // the answer of this run

    AppSettings(Config config, Transport transport, Store store, Guard guard, Device device) {
        this.config = config;
        this.transport = transport;
        this.store = store;
        this.guard = guard;
        this.device = device;
    }

    /** The part of the answer called {@code name}; what cannot be read counts as empty. */
    static Map<?, ?> part(Object answer, String name) {
        Object part = answer instanceof Map ? ((Map<?, ?>) answer).get(name) : null;
        return part instanceof Map ? (Map<?, ?>) part : Collections.emptyMap();
    }

    /** A fraction from 0 to 1 in Fita's answer. What cannot be read counts as off. */
    static double rate(Object rate) {
        double value = rate instanceof Number ? ((Number) rate).doubleValue() : 0;
        return value >= 0 && value <= 1 ? value : 0;
    }

    /** One more that wants to know. It gets the last answer now, if there is one, and asks otherwise. */
    void listen(Listener listener) {
        Map<?, ?> known;
        boolean over;
        synchronized (lock) {
            listeners.add(listener);
            known = last;
            over = stopped;
        }
        if (known != null) listener.answered(known);
        else if (over) listener.refused();
        refresh();
    }

    private boolean isWanted() {
        for (Listener l : listeners) if (l.isWanted()) return true;
        return false;
    }

    private static boolean isFresh(long at) {
        long age = System.currentTimeMillis() - at;
        return at >= 0 && age >= 0 && age < FRESH_MS;
    }

    /** Asks on a thread of its own, unless the last answer is still good or a request is already on its way. */
    void refresh() {
        synchronized (lock) {
            if (stopped || busy || isFresh(answeredAt) || !isWanted()) return;
            busy = Threads.start(this::run, "fita-app") != null;
        }
    }

    /** Nobody asks anymore. */
    void stop() {
        synchronized (lock) {
            stopped = true;
            lock.notifyAll();
        }
    }

    private void run() {
        try {
            device.senderThread();
            if (!saved()) ask();
        } finally {
            synchronized (lock) {
                busy = false;
            }
        }
    }

    /** The answer of the last launch, if it is still good. */
    private boolean saved() {
        synchronized (lock) {
            if (read) return false;
            read = true;
        }
        Object file = store.readJson(FILE);
        if (!(file instanceof Map)) return false;
        Map<?, ?> saved = (Map<?, ?>) file;
        Object at = saved.get("at");
        if (!config.key.value.equals(saved.get("key")) || !config.host.equals(saved.get("host"))) return false;
        if (!(at instanceof Long) || !isFresh((Long) at)) return false;
        tell((Long) at, saved);
        return true;
    }

    private void tell(long at, Map<?, ?> answer) {
        synchronized (lock) {
            if (stopped) return;
            answeredAt = at;
            last = answer;
        }
        for (Listener l : listeners) l.answered(answer);
    }

    @SuppressWarnings("ReferenceEquality") // REFUSED is a mark, and not an answer
    private void ask() {
        double backoff = 0;
        while (isWanted()) {
            Map<?, ?> answer = guard.call("app", null, this::fetch);
            if (answer != null && answer != REFUSED) {
                long now = System.currentTimeMillis();
                save(now, answer);
                tell(now, answer);
                return;
            }
            if (answer == REFUSED) {
                stop();
                for (Listener l : listeners) l.refused();
                return;
            }
            backoff = Transport.nextBackoff(backoff, MAX_BACKOFF);
            if (!sleep((long) (backoff * 1000))) return;
        }
    }

    // false: turned off in the meantime
    private boolean sleep(long millis) {
        long until = Clock.after(millis);
        synchronized (lock) {
            while (!stopped) {
                long left = until - System.nanoTime();
                if (left <= 0) return true;
                try {
                    lock.wait(Clock.waitMillis(left));
                } catch (InterruptedException e) {
                    // the thread is ours: carry on
                }
            }
            return false;
        }
    }

    private Map<?, ?> fetch() {
        Transport.Response r;
        try {
            r = transport.get(config.host + "/v1/app?key=" + config.key.value, MAX_BYTES);
        } catch (IOException e) {
            return null;
        }
        if (r.status >= 200 && r.status < 300) {
            Object answer = Json.parseOrNull(r.body == null ? null : new String(r.body, StandardCharsets.UTF_8));
            return answer instanceof Map ? (Map<?, ?>) answer : Collections.emptyMap();
        }
        return Transport.isWorthRepeating(r.status) ? null : REFUSED;
    }

    // written like Fita's answer, so that both are read the same way
    private void save(long at, Map<?, ?> answer) {
        Map<String, Object> file = new LinkedHashMap<>();
        file.put("key", config.key.value);
        file.put("host", config.host);
        file.put("at", at);
        for (String name : PARTS) file.put(name, part(answer, name));
        store.write(FILE, Json.write(file));
    }
}
