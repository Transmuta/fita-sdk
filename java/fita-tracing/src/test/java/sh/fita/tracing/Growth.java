package sh.fita.tracing;

import static org.junit.jupiter.api.Assertions.assertTrue;

import java.lang.management.ManagementFactory;
import java.lang.management.ThreadMXBean;
import java.util.List;
import java.util.Map;
import java.util.function.Consumer;

/**
 * How the cost of a search is measured ({@code contract/driver_text.json}, {@code cost_growth}): by how the time grows
 * with the text, so that a slow machine passes and a quadratic rule does not. The time is this thread's, and not that of
 * what else the machine is doing.
 */
final class Growth {
    private static final ThreadMXBean CLOCK = ManagementFactory.getThreadMXBean();

    private final int part;
    private final double maxRatio;
    private final int tries;
    private final long maxMs;

    Growth(Map<String, Object> contract) {
        Map<?, ?> growth = (Map<?, ?>) contract.get("cost_growth");
        part = ((Number) growth.get("part")).intValue();
        maxRatio = ((Number) growth.get("max_ratio")).doubleValue();
        tries = ((Number) growth.get("tries")).intValue();
        maxMs = ((Number) growth.get("max_ms")).longValue();
    }

    /** A text in repeated pieces: {@code [text, times]}. */
    static String join(Object pieces) {
        return join(pieces, 1);
    }

    private static String join(Object pieces, int part) {
        StringBuilder out = new StringBuilder();
        for (Object item : (List<?>) pieces) {
            List<?> piece = (List<?>) item;
            out.append(((String) piece.get(0)).repeat(Math.max(1, ((Number) piece.get(1)).intValue() / part)));
        }
        return out.toString();
    }

    void check(String name, Object pieces, Consumer<String> run) {
        String whole = join(pieces);
        // the machine compiles the code on the way
        for (int i = 0; i < 3; i++) run.accept(whole);
        double ratio = ratio(whole, join(pieces, part), run);
        assertTrue(ratio <= maxRatio, name + ": " + ratio + " times longer, with " + part + " times more text");
    }

    void check(String piece, Consumer<String> run) {
        check(piece, List.of(List.of(piece, 32_000 / piece.length())), run);
    }

    /** How many times longer the whole text takes. */
    double ratio(String whole, String some, Consumer<String> run) {
        double best = Double.MAX_VALUE;
        for (int i = 0; i < tries && best > maxRatio; i++) {
            double few = time(some, run);
            double all = time(whole, run);
            assertTrue(all < maxMs * 1e6, all / 1e6 + " ms");
            best = Math.min(best, all / few);
        }
        return best;
    }

    /** The time of one run, as the best of some, each repeated until the clock can see it. */
    private double time(String text, Consumer<String> run) {
        double best = Double.MAX_VALUE;
        for (int i = 0; i < tries; i++) {
            long started = CLOCK.getCurrentThreadCpuTime();
            long took = 0;
            int runs = 0;
            while (took < 1_000_000) {
                run.accept(text);
                runs++;
                took = CLOCK.getCurrentThreadCpuTime() - started;
            }
            best = Math.min(best, (double) took / runs);
        }
        return best;
    }
}
