package sh.fita;

import java.lang.ref.ReferenceQueue;
import java.lang.ref.WeakReference;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

/** Errors: builds the event in Sentry's format ({@link Errors}) and makes sure the same error is not sent twice. */
final class Capture {
    private static final int MAX_CHAIN = 32;

    private final Config config;
    private final Outbox outbox;
    private final People people;
    private final Sent sent = new Sent();

    Capture(Config config, Outbox outbox, People people) {
        this.config = config;
        this.outbox = outbox;
        this.people = people;
    }

    /**
     * Sends the error and returns the event id. One that was already sent is not sent again by the automatic
     * path ({@code handled} false), which then gives {@code null}; the app's {@code captureError} always sends.
     */
    String send(Throwable error, Map<String, ?> fields, boolean handled, String mechanism) {
        if (!handled && sent.anyOf(error)) return null;
        sent.add(error);
        String id = Errors.eventId();
        Map<String, Object> event = event(id, error, fields, handled, mechanism);
        Bridge.onError(error);
        outbox.send(Lanes.ERRORS, "error", event, 3, Errors::envelope);
        return id;
    }

    private Map<String, Object> event(String id, Throwable error, Map<String, ?> fields, boolean handled, String mechanism) {
        Scope person = people.current();
        List<Map<String, Object>> values = Errors.exceptionValues(error);
        Map<String, Object> how = new LinkedHashMap<>();
        how.put("type", mechanism);
        how.put("handled", handled);
        values.get(values.size() - 1).put("mechanism", how);

        Map<String, Object> tags = new LinkedHashMap<>();
        tags.put("service", config.service);
        if (person != null) person.putFlags(tags);

        Map<String, Object> event = new LinkedHashMap<>();
        event.put("event_id", id);
        event.put("timestamp", System.currentTimeMillis() / 1000.0);
        event.put("platform", "java");
        event.put("level", "error");
        event.put("environment", config.env);
        event.put("server_name", config.serverName);
        event.put("exception", map("values", values));
        event.put("tags", tags);
        event.put("extra", Fields.copy(fields));
        event.put("contexts", contexts());
        event.put("sdk", Version.sdk());
        if (config.release != null) event.put("release", config.release);
        if (person != null) {
            Map<String, Object> user = map("id", person.id());
            String email = person.user.get("email");
            if (email != null) user.put("email", email);
            event.put("user", user);
        }
        return event;
    }

    private static Map<String, Object> contexts() {
        Map<String, Object> runtime = map("name", property("java.vm.name", "Java"));
        runtime.put("version", property("java.version", ""));
        Map<String, Object> out = map("runtime", runtime);
        out.put("os", map("name", property("os.name", "")));
        Map<String, Object> trace = new LinkedHashMap<>();
        Bridge.putSpan(trace);
        if (!trace.isEmpty()) out.put("trace", trace);
        return out;
    }

    private static Map<String, Object> map(String key, Object value) {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put(key, value);
        return out;
    }

    private static String property(String name, String fallback) {
        try {
            return System.getProperty(name, fallback);
        } catch (SecurityException e) {
            return fallback;
        }
    }

    /**
     * The errors that already went to Fita: the same one, seen again by the framework's handler, by the request
     * filter or by the unhandled path, is not sent again. It compares the object itself, not its {@code equals}
     * (two equal errors are two errors, and {@code equals} is app code), and does not keep it in memory.
     */
    private static final class Sent {
        private final ReferenceQueue<Throwable> gone = new ReferenceQueue<>();
        private final Set<Ref> refs = ConcurrentHashMap.newKeySet();

        private static final class Ref extends WeakReference<Throwable> {
            private final int hash;

            Ref(Throwable error, ReferenceQueue<Throwable> queue) {
                super(error, queue);
                hash = System.identityHashCode(error);
            }

            @Override
            public int hashCode() {
                return hash;
            }

            @Override
            @SuppressWarnings("ReferenceEquality") // the same object, on purpose
            public boolean equals(Object other) {
                if (this == other) return true; // one already collected still finds itself, to be removed
                Throwable mine = get();
                return mine != null && other instanceof Ref && mine == ((Ref) other).get();
            }
        }

        void add(Throwable error) {
            for (Object old = gone.poll(); old != null; old = gone.poll()) refs.remove(old);
            refs.add(new Ref(error, gone));
        }

        /** Was the error, or one of its causes, already sent? */
        boolean anyOf(Throwable error) {
            for (Throwable t : Errors.chain(error, MAX_CHAIN)) if (refs.contains(new Ref(t, null))) return true;
            return false;
        }
    }
}
