package sh.fita;

import java.util.LinkedHashMap;
import java.util.Map;

/** The Analytics items: who the user is, what they did and which variant they saw. */
final class Analytics {
    private final Outbox outbox;
    private final People people;

    Analytics(Outbox outbox, People people) {
        this.outbox = outbox;
        this.people = people;
    }

    /** {@code traits}: the e-mail, the name and the company. Inside the user's {@code withUser}, flags use them. */
    void identify(String id, Map<String, ?> traits) {
        if (id == null || id.isEmpty()) return;
        Map<String, Object> own = Fields.copy(traits);
        Scope person = people.current();
        if (person != null && id.equals(person.id())) {
            for (String k : new String[] {"email", "name", "company"}) {
                Object v = own.get(k);
                if (v instanceof String && !((String) v).isEmpty()) person.user.put(k, (String) v);
            }
        }
        // the name is not sent: Fita does not ask for it
        Map<String, Object> sent = new LinkedHashMap<>();
        for (String k : new String[] {"email", "company"}) if (own.get(k) != null) sent.put(k, own.get(k));
        Map<String, Object> e = item("identify");
        e.put("traits", sent);
        putPerson(e, id);
        outbox.event(e, 2);
    }

    void track(String event, Map<String, ?> properties) {
        if (event == null || event.isEmpty()) return;
        Map<String, Object> e = item("event");
        e.put("name", Text.cut(event, 200));
        e.put("properties", Fields.copy(properties));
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
