package sh.fita.android;

import java.util.List;
import java.util.Map;

/**
 * How the cost of a search is measured ({@code contract/driver_text.json}, {@code cost_growth}): by how the time grows
 * with the text, so that a slow machine passes and a quadratic rule does not.
 */
final class Growth {
    /** What is measured, over one text. */
    interface Rule {
        void run(String text);
    }

    // so that the compiler of the JVM, or of the device, has already gone over the rule
    private static final int WARM_UP = 3;
    // a run is repeated until the clock sees it
    private static final long VISIBLE = 1_000_000;

    private final int part;
    private final double maxRatio;
    private final int tries;
    private final long maxMillis;

    /** How many times longer the whole text took, in the best try, and the milliseconds of one run of it. */
    double ratio;
    double millis;

    Growth(Map<String, Object> limits) {
        part = ((Number) limits.get("part")).intValue();
        maxRatio = ((Number) limits.get("max_ratio")).doubleValue();
        tries = ((Number) limits.get("tries")).intValue();
        maxMillis = ((Number) limits.get("max_ms")).longValue();
    }

    /** Does the time of {@code rule} grow with the text, and no faster? */
    boolean isLinear(List<Object> pieces, Rule rule) {
        String whole = build(pieces, 1);
        String few = build(pieces, part);
        for (int i = 0; i < WARM_UP; i++) {
            timeOf(rule, few);
            rule.run(whole);
        }
        ratio = Double.POSITIVE_INFINITY;
        for (int i = 0; i < tries && ratio > maxRatio; i++) {
            double small = timeOf(rule, few);
            millis = timeOf(rule, whole);
            if (millis >= maxMillis) return false;
            ratio = Math.min(ratio, millis / small);
        }
        return ratio <= maxRatio;
    }

    /** The milliseconds of one run, in the best of the tries. */
    private double timeOf(Rule rule, String text) {
        double best = Double.POSITIVE_INFINITY;
        for (int i = 0; i < tries; i++) {
            int runs = 0;
            long took = 0;
            for (long start = System.nanoTime(); took < VISIBLE; took = System.nanoTime() - start) {
                rule.run(text);
                runs++;
            }
            best = Math.min(best, took / 1e6 / runs);
        }
        return best;
    }

    /** A text written as repeated pieces, {@code [[text, times], ...]}, with the times divided by {@code by}, and never less than 1. */
    static String build(List<Object> pieces, int by) {
        StringBuilder sb = new StringBuilder();
        for (Object p : pieces) {
            List<?> piece = (List<?>) p;
            for (long i = Math.max(1, ((Number) piece.get(1)).longValue() / by); i > 0; i--) sb.append((String) piece.get(0));
        }
        return sb.toString();
    }
}
