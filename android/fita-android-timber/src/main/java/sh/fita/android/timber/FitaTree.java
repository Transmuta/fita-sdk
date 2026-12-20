package sh.fita.android.timber;

import android.util.Log;
import java.util.LinkedHashMap;
import java.util.Map;
import sh.fita.android.Fita;
import timber.log.Timber;

/**
 * The app's Timber going to Fita: {@code Timber.plant(new FitaTree())} (in Kotlin,
 * {@code Timber.plant(FitaTree())}), after {@code Fita.init}.
 *
 * <p>Each {@code Timber.d/i/w/e} becomes a Fita log at the matching level ({@code VERBOSE} and {@code DEBUG}
 * are {@code debug}; {@code ERROR} and {@code ASSERT}, {@code error}), with the tag in {@code logger} and the
 * error, when there is one, in {@code error} (the type, the message and the stack, without variable values).
 * The SDK's minimum level applies: in {@code production}, from {@code info} up. Redaction runs as in every log.
 */
public class FitaTree extends Timber.Tree {
    /** A tree that sends to Fita. */
    public FitaTree() {}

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
                else if (text.startsWith(t.getClass().getName())) text = String.valueOf(t.getMessage());
            }
            if (priority >= Log.ERROR) Fita.error(text, fields);
            else if (priority == Log.WARN) Fita.warn(text, fields);
            else if (priority == Log.INFO) Fita.info(text, fields);
            else Fita.debug(text, fields);
        } catch (Throwable e) {
            // a defect here never reaches the app
        }
    }
}
