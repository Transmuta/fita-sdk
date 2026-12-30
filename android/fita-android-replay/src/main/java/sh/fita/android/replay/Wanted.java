package sh.fita.android.replay;

import java.util.ArrayList;
import java.util.Collection;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * What Fita wants recorded ({@code settings} and {@code screens} in {@code contract/device_replay.json}). What cannot be
 * read counts as off.
 */
final class Wanted {
    final double sampleRate;
    final double onError;
    final boolean wifiOnly;
    private final List<Pattern> screens;
    private final List<Pattern> ignored;

    private Wanted(Map<String, Object> replay) {
        sampleRate = rate(replay.get("sample_rate"));
        onError = rate(replay.get("on_error"));
        wifiOnly = Boolean.TRUE.equals(replay.get("wifi_only"));
        screens = patterns(replay.get("screens"));
        ignored = patterns(replay.get("ignore_screens"));
    }

    /** {@code null}: nothing is to be recorded. */
    static Wanted read(Map<String, Object> replay) {
        if (!Boolean.TRUE.equals(replay.get("enabled"))) return null;
        Wanted w = new Wanted(replay);
        return w.sampleRate > 0 || w.onError > 0 ? w : null;
    }

    /** Is this screen one to record? The ones never to record win. */
    boolean has(String screen) {
        return !matches(ignored, screen) && (screens.isEmpty() || matches(screens, screen));
    }

    private static double rate(Object value) {
        double rate = value instanceof Number ? ((Number) value).doubleValue() : 0;
        return rate >= 0 && rate <= 1 ? rate : 0;
    }

    static boolean matches(List<Pattern> patterns, String screen) {
        for (Pattern p : patterns) if (p.matcher(screen).matches()) return true;
        return false;
    }

    /** In each one, {@code *} is any stretch, slashes too. */
    static List<Pattern> patterns(Object names) {
        List<Pattern> out = new ArrayList<>();
        if (!(names instanceof Collection)) return out;
        for (Object name : (Collection<?>) names) {
            if (!(name instanceof String) || ((String) name).trim().isEmpty()) continue;
            StringBuilder p = new StringBuilder();
            for (String piece : ((String) name).trim().split("\\*", -1)) p.append(p.length() == 0 ? "" : ".*").append(Pattern.quote(piece));
            out.add(Pattern.compile(p.toString(), Pattern.DOTALL));
        }
        return out;
    }
}
