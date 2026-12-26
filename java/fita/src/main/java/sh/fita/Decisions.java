package sh.fita;

import java.util.Collection;
import java.util.HashMap;
import java.util.Map;
import java.util.TreeMap;

/**
 * The answer of a flag for the current user, right away and from memory, and what it leaves behind: the variant
 * on the user and on the trace, and the exposure in Analytics, once per flag, user and variant every 24 h.
 */
final class Decisions {
    private static final long EXPOSURE_NANOS = 24 * 3_600 * 1_000_000_000L;
    private static final int MAX_EXPOSURES = 50_000;

    private final FlagRules rules;
    private final Cohorts cohorts;
    private final People people;
    private final Analytics analytics;
    private final Guard guard;
    private final Map<String, Long> exposures = new HashMap<>(); // it is its own lock
    private volatile boolean closed;

    Decisions(FlagRules rules, Cohorts cohorts, People people, Analytics analytics, Guard guard) {
        this.guard = guard;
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
        Cohorts.Answer cohort = Flags.citesCohort(flag) ? cohorts.answer(context) : Cohorts.NOT_NEEDED;
        Map<String, String> decision = decide(flag, context, cohort);
        String variant = decision.get("variant");
        if (person != null) person.saw(name, variant);
        Bridge.onFlag(name, variant);
        // an answer that is about to change does not count: the experiment would keep the user in the wrong variant
        if (person != null && cohort != null && !closed && firstToday(name, person.id(), variant)) {
            analytics.exposure(name, variant, person.id());
        }
        return decision;
    }

    // cohort: null while Fita has not said the user's
    private static Map<String, String> decide(Map<String, Object> flag, Map<String, Object> context, Cohorts.Answer cohort) {
        Map<String, String> said = cohort == null ? null : cohort.decision(flag.get("key"));
        return said != null ? said : Flags.evaluate(flag, context);
    }

    private Map<String, Object> context(Scope person) {
        RequestContext request = people.request();
        return Person.context(person == null ? null : person.user(), request == null ? null : request.device);
    }

    /**
     * Every flag decided for the user, as the browser takes them ({@code bootstrap}), without counting exposure.
     * {@code browser}: only those Fita marks for the browser; a Fita that does not say which ones gives none.
     */
    Map<String, Map<String, String>> all(boolean browser) {
        Map<String, Map<String, String>> out = new TreeMap<>();
        Collection<Map<String, Object>> flags = rules.all();
        if (browser && !flags.isEmpty() && flags.stream().noneMatch(f -> f.containsKey("client_side"))) {
            guard.warn("getBrowserFlags", "this Fita does not say which flags the browser may see: getBrowserFlags() gives none, "
                    + "so no flag meant for the server shows in the page.");
            return out;
        }
        Map<String, Object> context = context(people.current());
        for (Map<String, Object> flag : flags) {
            if (browser && !Boolean.TRUE.equals(flag.get("client_side"))) continue;
            Cohorts.Answer cohort = Flags.citesCohort(flag) ? cohorts.answer(context) : null;
            out.put((String) flag.get("key"), decide(flag, context, cohort));
        }
        return out;
    }

    private boolean firstToday(String flag, String person, String variant) {
        String key = flag + '\0' + person + '\0' + variant;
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
