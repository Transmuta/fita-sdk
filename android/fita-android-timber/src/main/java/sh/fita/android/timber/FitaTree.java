package sh.fita.android.timber;

import android.util.Log;
import java.util.LinkedHashMap;
import java.util.Map;
import sh.fita.android.Fita;
import sh.fita.android.FitaBridge;
import timber.log.Timber;

/**
 * The app's Timber going to Fita: {@code Timber.plant(new FitaTree())} (in Kotlin,
 * {@code Timber.plant(FitaTree())}), after {@code Fita.init}.
 *
 * <p>Each {@code Timber.d/i/w/e} becomes a Fita log at the matching level ({@code VERBOSE} and {@code DEBUG}
 * are {@code debug}; {@code ERROR} and {@code ASSERT}, {@code error}), with the tag in {@code logger} and the
 * error, when there is one, in {@code error} (the type, the message, the stack and the causes, without variable
 * values). The SDK's minimum level applies: in {@code production}, from {@code info} up. Redaction runs as in every
 * log, and on each map, list or array among the arguments before it becomes text.
 */
public class FitaTree extends Timber.Tree {
    /** A tree that sends to Fita. */
    public FitaTree() {}

    // before Timber writes the text: one nobody will see is not written
    @Override
    protected boolean isLoggable(String tag, int priority) {
        return FitaBridge.logs(level(priority)) && super.isLoggable(tag, priority);
    }

    @Override
    protected String formatMessage(String message, Object[] args) {
        Object[] clean = new Object[args.length];
        for (int i = 0; i < args.length; i++) clean[i] = FitaBridge.clean(args[i]);
        return super.formatMessage(message, clean);
    }

    private static String level(int priority) {
        if (priority >= Log.ERROR) return "error";
        if (priority == Log.WARN) return "warn";
        return priority == Log.INFO ? "info" : "debug";
    }

    @Override
    protected void log(int priority, String tag, String message, Throwable t) {
        try {
            Map<String, Object> fields = new LinkedHashMap<>();
            fields.put("logger", tag != null && !tag.isEmpty() ? tag : "timber");
            String text = message == null ? "" : message;
            if (t != null) {
                fields.put("error", t);
                // Timber appends the stack to the end of the message; it already goes, without repeating, in
                // the error field
                int at = text.indexOf("\n" + t.getClass().getName());
                if (at >= 0) text = text.substring(0, at);
                else if (text.startsWith(t.getClass().getName())) text = t.getMessage() != null ? t.getMessage() : firstLine(text);
            }
            switch (level(priority)) {
                case "error":
                    Fita.error(text, fields);
                    break;
                case "warn":
                    Fita.warn(text, fields);
                    break;
                case "info":
                    Fita.info(text, fields);
                    break;
                default:
                    Fita.debug(text, fields);
            }
        } catch (Throwable e) {
            // a defect here never reaches the app
        }
    }

    private static String firstLine(String text) {
        int end = text.indexOf('\n');
        return end < 0 ? text : text.substring(0, end);
    }
}
