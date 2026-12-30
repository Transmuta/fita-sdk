package sh.fita.android;

import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * The core's side of the session recording: which visit it is, what Fita wants of it, and the queue of what is ready to
 * go. Whoever takes the pictures is {@code sh.fita:fita-android-replay}, through {@link FitaBridge#onReplay}; without that
 * package, nothing here does anything.
 */
final class Replays implements AppSettings.Listener, FitaBridge.ReplayLink {
    /** Where the numbers of the visit's chunks are kept, for the app that closes and opens in the same visit. */
    private static final String FILE = "recording";

    private final Config config;
    private final Guard guard;
    private final Device device;
    private final Store store;
    private final Lanes lanes;
    private final Scope scope;
    private final Visit visit;
    private final AppSettings settings;
    private volatile FitaBridge.ReplayListener listener;
    private volatile Map<?, ?> wanted; // null: Fita did not answer yet
    private volatile boolean over;

    Replays(Config config, Guard guard, Device device, Store store, Lanes lanes, Scope scope, Visit visit, AppSettings settings) {
        this.config = config;
        this.guard = guard;
        this.device = device;
        this.store = store;
        this.lanes = lanes;
        this.scope = scope;
        this.visit = visit;
        this.settings = settings;
        lanes.onReplaysRefused(this::refused);
    }

    /** Someone will take the pictures. {@code false}: nobody would send them. */
    boolean listen(FitaBridge.ReplayListener next) {
        if (config.dryRun) {
            guard.warn("replay:development", "in development nothing is sent, and so nothing is recorded.");
            return false;
        }
        if (listener != null) return false;
        listener = next;
        settings.listen(this);
        return true;
    }

    /** The visit, the consent or what Fita wants may have changed. */
    void changed() {
        Map<?, ?> now = wanted;
        boolean known = now != null && visit.consented() && !over;
        tell(l -> l.visit(known ? visit.visitorId() : null, visit.sessionId(), visit.started(), known ? strings(now) : Collections.emptyMap()));
    }

    private static Map<String, Object> strings(Map<?, ?> map) {
        Map<String, Object> out = new LinkedHashMap<>();
        for (Map.Entry<?, ?> e : map.entrySet()) out.put(String.valueOf(e.getKey()), e.getValue());
        return out;
    }

    /** The screen in front, with its name as it goes to Fita. */
    void screen() {
        tell(l -> l.screen(SpanAddress.screen(scope.screen())));
    }

    void foreground(boolean now) {
        tell(l -> l.foreground(now));
    }

    /** An error that is on its way to Fita, already without what never leaves the app. */
    void failed(Map<String, Object> event) {
        if (listener == null) return;
        Object exception = event.get("exception");
        Object values = exception instanceof Map ? ((Map<?, ?>) exception).get("values") : null;
        if (!(values instanceof List) || ((List<?>) values).isEmpty()) return;
        List<?> all = (List<?>) values;
        Object last = all.get(all.size() - 1);
        if (!(last instanceof Map)) return;
        Map<?, ?> error = (Map<?, ?>) last;
        String text = text(error.get("value"));
        failed(text.isEmpty() ? text(error.get("type")) : text(error.get("type")) + ": " + text, place(error.get("stacktrace")));
    }

    private void failed(String message, String where) {
        tell(l -> l.error(Text.cut(message, 500), Text.cut(where, 300)));
    }

    /** One of the outer SDK's, which nobody here has cleaned. */
    void failedOutside(String message, String where) {
        failed(Redact.redactText(text(message), config.policy), text(where));
    }

    private static String text(Object value) {
        return value instanceof String ? (String) value : "";
    }

    // CartViewModel.kt:42, of the app's own frame closest to the error
    private static String place(Object stack) {
        Object frames = stack instanceof Map ? ((Map<?, ?>) stack).get("frames") : null;
        if (!(frames instanceof List)) return "";
        List<Object> newest = new ArrayList<>((List<?>) frames);
        Collections.reverse(newest);
        for (Object f : newest) {
            if (!(f instanceof Map) || !Boolean.TRUE.equals(((Map<?, ?>) f).get("in_app"))) continue;
            Object line = ((Map<?, ?>) f).get("lineno");
            return text(((Map<?, ?>) f).get("filename")) + (line == null ? "" : ":" + line);
        }
        return "";
    }

    /** The user withdrew consent: nothing stays, on the device or in memory. */
    void withdraw() {
        changed();
        forget();
    }

    private void forget() {
        device.onDisk(() -> {
            store.delete(FILE);
            lanes.dropReplays();
        });
    }

    private interface Tell {
        void to(FitaBridge.ReplayListener listener);
    }

    private void tell(Tell what) {
        FitaBridge.ReplayListener l = listener;
        if (l == null) return;
        try {
            what.to(l);
        } catch (Throwable e) {
            guard.warn("replay", "the session recording failed, the app carries on: " + Text.of(e));
        }
    }

    // ----- what Fita says -----

    @Override
    public boolean isWanted() {
        return listener != null && !over && visit.consented();
    }

    @Override
    public void answered(Map<?, ?> answer) {
        wanted = AppSettings.part(answer, "replay");
        changed();
    }

    /** Fita does not take it: nothing else is recorded in this run, and what was waiting is deleted. */
    @Override
    public void refused() {
        over = true;
        changed();
        forget();
    }

    // ----- what the recording asks -----

    @Override
    public void open(boolean wifiOnly) {
        lanes.openReplays(wifiOnly);
    }

    @Override
    public void send(Map<String, Object> chunk) {
        if (!over && visit.consented()) lanes.sendReplay(Json.writeBytes(chunk));
    }

    @Override
    public String personId() {
        Person p = scope.person();
        return p == null ? "" : p.id;
    }

    @Override
    public String env() {
        return config.env;
    }

    @Override
    public Map<String, Object> saved() {
        Object[] file = new Object[1];
        device.onDisk(() -> file[0] = store.readJson(FILE));
        return file[0] instanceof Map ? strings((Map<?, ?>) file[0]) : Collections.emptyMap();
    }

    @Override
    public void save(Map<String, Object> state) {
        if (visit.consented() && !over) device.onDisk(() -> store.write(FILE, Json.write(state)));
    }

    @Override
    public void warn(String topic, String message) {
        guard.warn("replay:" + topic, message);
    }

    void close() {
        FitaBridge.ReplayListener l = listener;
        listener = null;
        try {
            if (l != null) l.closed(); // it still sends what it has
        } finally {
            over = true;
        }
    }
}
