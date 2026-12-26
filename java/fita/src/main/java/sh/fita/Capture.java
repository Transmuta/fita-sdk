package sh.fita;

import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Errors: builds the event in Sentry's format ({@link Errors}). Each error goes out only once, whether it comes from the
 * framework's handler, the unhandled one or {@code captureError}.
 */
final class Capture {
    private static final int MAX_ROUTE = 2000;

    private final Config config;
    private final Outbox outbox;
    private final People people;
    // the id of the event of each error that already went
    private final IdentityMemory<String> sent = new IdentityMemory<>();

    Capture(Config config, Outbox outbox, People people) {
        this.config = config;
        this.outbox = outbox;
        this.people = people;
    }

    /** How the error arrived: who caught it, and the request it broke (the method and the route's template), if any. */
    static final class How {
        final String mechanism;
        final boolean handled;
        final String method;
        final String route;

        How(String mechanism, boolean handled, String method, String route) {
            this.mechanism = mechanism == null ? "generic" : mechanism;
            this.handled = handled;
            this.method = method;
            this.route = route;
        }
    }

    /**
     * Sends the error and returns the event id. One that was already sent is not sent again: the id is the earlier one.
     * On the automatic path, one whose cause was already sent is not either (the app reported it, and threw it again
     * inside another). One the app chose to ignore gives {@code null}.
     */
    String send(Throwable error, Map<String, ?> fields, How how) {
        String before = error == null ? null : how.handled ? sent.get(error) : sent.ofChain(error);
        if (before != null) return before;
        if (error != null && config.ignored.matches(error)) return null;
        String id = Errors.eventId();
        Map<String, Object> event = event(id, error, fields, how);
        if (error != null) {
            sent.put(error, id);
            Bridge.onError(error);
        }
        outbox.send(Lanes.ERRORS, "error", event, 3, Errors::envelope);
        return id;
    }

    private Map<String, Object> event(String id, Throwable error, Map<String, ?> fields, How how) {
        // the framework's handler runs outside withUser: there, what the error brought from inside is used. The request
        // is the one the error left, the closest to where it happened
        People.Origin origin = people.originOf(error);
        Scope person = people.current();
        if (person == null && origin != null && origin.state.person != null && origin.state.person.id() != null) person = origin.state.person;
        RequestContext request = origin != null && origin.state.request != null ? origin.state.request : people.request();

        List<Map<String, Object>> values = Errors.exceptionValues(error);
        Map<String, Object> mechanism = new LinkedHashMap<>();
        mechanism.put("type", how.mechanism);
        mechanism.put("handled", how.handled);
        values.get(values.size() - 1).put("mechanism", mechanism);

        Map<String, Object> tags = new LinkedHashMap<>();
        tags.put("service", config.service);
        if (person != null) person.putFlags(tags);

        Map<String, Object> extra = new LinkedHashMap<>();
        if (request != null) extra.putAll(request.fields);
        if (error != null) ErrorDetails.of(error).forEach((name, value) -> extra.put("error." + name, value));
        extra.putAll(Fields.copy(fields));

        Map<String, Object> event = new LinkedHashMap<>();
        event.put("event_id", id);
        event.put("timestamp", System.currentTimeMillis() / 1000.0);
        event.put("platform", "java");
        event.put("level", "error");
        event.put("environment", config.env);
        event.put("server_name", config.serverName);
        event.put("exception", map("values", values));
        event.put("tags", tags);
        event.put("extra", extra);
        event.put("contexts", contexts(origin));
        event.put("sdk", Version.sdk());
        List<Map<String, Object>> steps = config.breadcrumbs && request != null ? request.trail.values() : List.of();
        if (!steps.isEmpty()) event.put("breadcrumbs", map("values", steps));
        if (config.release != null) event.put("release", config.release);
        if (how.method != null || how.route != null) {
            Map<String, Object> asked = new LinkedHashMap<>();
            if (how.method != null) asked.put("method", Text.cut(how.method, 16));
            if (how.route != null) asked.put("url", Text.cut(how.route, MAX_ROUTE));
            event.put("request", asked);
        }
        if (person != null) {
            Map<String, Object> user = map("id", person.id());
            Object email = person.user().get("email");
            if (email != null) user.put("email", email);
            event.put("user", user);
        }
        return event;
    }

    private static Map<String, Object> contexts(People.Origin origin) {
        Map<String, Object> runtime = map("name", property("java.vm.name", "Java"));
        runtime.put("version", property("java.version", ""));
        Map<String, Object> out = map("runtime", runtime);
        out.put("os", map("name", property("os.name", "")));
        Map<String, Object> trace = new LinkedHashMap<>();
        Bridge.putSpan(trace);
        if (trace.isEmpty() && origin != null) trace.putAll(origin.span);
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
}
