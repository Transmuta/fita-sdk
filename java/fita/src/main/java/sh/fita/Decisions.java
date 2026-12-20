package sh.fita;

import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * The answer of a flag for the current user, right away and from memory, and what it leaves behind: the variant
 * on the user and on the trace, and the exposure in Analytics, once per user every 24 h.
 */
final class Decisions {
    private static final long EXPOSURE_NANOS = 24 * 3_600 * 1_000_000_000L;
    private static final int MAX_EXPOSURES = 50_000;

    private final FlagRules rules;
    private final Cohorts cohorts;
    private final People people;
    private final Analytics analytics;
    private final Map<String, Long> exposures = new HashMap<>(); // it is its own lock
    private volatile boolean closed;

    Decisions(FlagRules rules, Cohorts cohorts, People people, Analytics analytics) {
        this.rules = rules;
        this.cohorts = cohorts;
        this.people = people;
        this.analytics = analytics;
    }

    /** Stops counting exposures. Flags keep answering, with the last rules. */
    void close() {
        closed = true;
    }

    boolean flag(String name, boolean fallback) {
        Map<String, Object> flag = rules.get(name);
        return flag == null ? fallback : "on".equals(decide(name, flag).get("variant"));
    }

    /** The variant or, for a configuration flag, the value. */
    String variant(String name, String fallback) {
        Map<String, Object> flag = rules.get(name);
        if (flag == null) return fallback;
        return decide(name, flag).get("config".equals(flag.get("kind")) ? "value" : "variant");
    }

    private Map<String, String> decide(String name, Map<String, Object> flag) {
        Scope person = people.current();
        Map<String, Object> context = context(person);
        Map<String, String> decision = Flags.citesCohort(flag) ? cohorts.decision(flag.get("key"), context) : null;
        if (decision == null) decision = Flags.evaluate(flag, context);
        String variant = decision.get("variant");
        if (person != null) person.flags.put(name, variant);
        Bridge.onFlag(name, variant);
        if (person != null && !closed && firstToday(name, person.id())) analytics.exposure(name, variant, person.id());
        return decision;
    }

    private static Map<String, Object> context(Scope person) {
        Map<String, Object> out = new LinkedHashMap<>();
        if (person == null) return out;
        out.put("id", person.id());
        for (String trait : new String[] {"email", "company"}) {
            String value = person.user.get(trait);
            if (value != null) out.put(trait, value);
        }
        return out;
    }

    private boolean firstToday(String flag, String person) {
        String key = flag + '\0' + person;
        long now = System.nanoTime();
        synchronized (exposures) {
            Long last = exposures.get(key);
            if (last != null && now - last <= EXPOSURE_NANOS) return false;
            if (exposures.size() > MAX_EXPOSURES) exposures.clear();
            exposures.put(key, now);
            return true;
        }
    }
}
