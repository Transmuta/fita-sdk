package sh.fita.tracing;

import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

/** A tracing warning on stderr, once per topic. Never throws. */
final class Warn {
    private Warn() {}

    private static final Map<String, Boolean> SAID = new ConcurrentHashMap<>();

    static void once(String topic, String message) {
        if (SAID.putIfAbsent(topic, Boolean.TRUE) != null) return;
        try {
            System.err.println("[fita] " + message);
        } catch (Throwable e) {
            // not even the warning takes the app down
        }
    }
}
