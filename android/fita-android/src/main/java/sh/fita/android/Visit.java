package sh.fita.android;

import java.security.SecureRandom;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * The device (the Analytics visitor) and the current visit, and consent, which decides whether the two are
 * saved. Without it, the ids only exist in memory, and no event leaves.
 */
final class Visit {
    private static final String VISITOR = "visitor";
    private static final String SESSION = "session";
    /** After this long in the background, coming back is another visit. */
    private static final long IDLE_MS = 30L * 60 * 1000;
    private static final Pattern ID = Pattern.compile("[a-z0-9]{8,64}");
    private static final String ALPHABET = "abcdefghijklmnopqrstuvwxyz0123456789";
    private static final SecureRandom RANDOM = new SecureRandom();

    private final Store store;
    private volatile boolean consented;
    private volatile boolean outer; // of the outer SDK, which keeps it: nothing is saved here
    private volatile String visitorId = randomId();
    private volatile String sessionId = randomId();
    private volatile long started = System.currentTimeMillis();
    private volatile long lastSeen = started;

    Visit(Store store, boolean consented) {
        this.store = store;
        this.consented = consented;
    }

    /** A random id of 22 lowercase letters and digits, from the cryptographic generator. */
    private static String randomId() {
        StringBuilder sb = new StringBuilder(22);
        for (int i = 0; i < 22; i++) sb.append(ALPHABET.charAt(RANDOM.nextInt(ALPHABET.length())));
        return sb.toString();
    }

    String visitorId() {
        return visitorId;
    }

    String sessionId() {
        return sessionId;
    }

    /** When the visit began, in ms. */
    long started() {
        return started;
    }

    /** The outer SDK's visit ({@link FitaBridge#visit}); {@code null} without consent. */
    void replace(String visitor, String session, long since) {
        outer = true;
        if (visitor != null && session != null) {
            visitorId = visitor;
            sessionId = session;
            started = since;
        }
        consented = visitor != null && session != null;
        lastSeen = System.currentTimeMillis();
    }

    boolean consented() {
        return consented;
    }

    /** The user allowed it: the ids start being saved. {@code false} if they had already allowed it. */
    boolean grant() {
        if (consented) return false;
        consented = true;
        load();
        return true;
    }

    /** The user withdrew consent: the ids leave the device. */
    void withdraw() {
        consented = false;
        store.delete(VISITOR);
        store.delete(SESSION);
    }

    /** Reads the ids from last time from the device, or saves the current ones. */
    void load() {
        if (!consented) return;
        long now = System.currentTimeMillis();
        String saved = store.read(VISITOR);
        if (saved != null && ID.matcher(saved.trim()).matches()) visitorId = saved.trim();
        else store.write(VISITOR, visitorId);
        Object last = store.readJson(SESSION);
        if (last instanceof Map) continueLast((Map<?, ?>) last, now);
        lastSeen = now;
        save();
    }

    // the app closed and opened again soon after: it is the same visit
    private void continueLast(Map<?, ?> last, long now) {
        Object id = last.get("id");
        Object seen = last.get("last");
        if (!(id instanceof String) || !ID.matcher((String) id).matches() || !(seen instanceof Long) || idle((Long) seen, now)) return;
        sessionId = (String) id;
        started = last.get("started") instanceof Long ? (Long) last.get("started") : now;
    }

    // a clock that went backwards also ends the visit
    private static boolean idle(long seen, long now) {
        return now - seen > IDLE_MS || now < seen;
    }

    /** The app did something now. */
    void touch() {
        lastSeen = System.currentTimeMillis();
    }

    /** The app came back to the foreground at {@code now}. {@code true} if another visit starts. */
    boolean resume(long now) {
        boolean isOver = idle(lastSeen, now);
        if (outer && isOver) consented = false; // until the outer SDK says which one it is now
        boolean another = !outer && isOver;
        if (another) {
            sessionId = randomId();
            started = now;
        }
        lastSeen = now;
        return another;
    }

    /** Saves the visit, with the last time the app did something. */
    void save() {
        if (!consented || outer) return;
        Map<String, Object> s = new LinkedHashMap<>();
        s.put("id", sessionId);
        s.put("started", started);
        s.put("last", lastSeen);
        store.write(SESSION, Json.write(s));
    }
}
