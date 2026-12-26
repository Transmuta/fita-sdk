package sh.fita;

import java.util.LinkedHashMap;
import java.util.Map;

/** The Analytics items: who the user is, what they did and which variant they saw. */
final class Analytics {
    private final Outbox outbox;
    private final People people;
    private final Config config;
    private final Guard guard;

    Analytics(Config config, Outbox outbox, People people, Guard guard) {
        this.config = config;
        this.guard = guard;
        this.outbox = outbox;
        this.people = people;
    }

    /** {@code traits}: see {@link Person#traits}. Inside the user's {@code withUser}, flags use them. */
    void identify(String id, Map<String, ?> traits) {
        String known = Person.id(id);
        if (known == null) {
            guard.warn("identify", "identify needs the user's id: nothing was sent.");
            return;
        }
        Map<String, Object> own = Person.traits(traits);
        Scope person = people.current();
        if (person != null && known.equals(person.id())) person.know(own);
        Map<String, Object> e = item("identify");
        e.put("traits", Person.kept(own, config.keepProperties));
        putPerson(e, known);
        outbox.event(e, 2);
    }

    void track(String event, Map<String, ?> properties) {
        if (event == null || event.isEmpty()) return;
        Map<String, Object> e = item("event");
        e.put("name", Text.cut(event, 200));
        e.put("properties", Fields.copy(properties));
        // the page is the route's template, never the address, and none outside a request
        RequestContext request = people.request();
        String route = request == null ? null : request.route();
        if (route != null) e.put("path", route);
        Scope person = people.current();
        if (person != null) {
            putPerson(e, person.id());
        } else {
            e.put("visitor_id", "server");
            e.put("session_id", "server");
        }
        outbox.event(e, 2);
    }

    /** The user saw this variant of this flag. */
    void exposure(String flag, String variant, String person) {
        Map<String, Object> e = item("exposure");
        e.put("flag", flag);
        e.put("variant", variant);
        putPerson(e, person);
        outbox.event(e, 1);
    }

    private static Map<String, Object> item(String type) {
        Map<String, Object> e = new LinkedHashMap<>();
        e.put("type", type);
        return e;
    }

    // The user in server-side Analytics: the device is the user itself, and the session is the server.
    private static void putPerson(Map<String, Object> e, String id) {
        e.put("person_id", Text.cut(id, 128));
        e.put("visitor_id", Text.cut(id, 64));
        e.put("session_id", "server");
    }
}
