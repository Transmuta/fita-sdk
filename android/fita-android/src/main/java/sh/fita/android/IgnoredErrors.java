package sh.fita.android;

import java.util.ArrayList;
import java.util.List;
import java.util.regex.Pattern;

/**
 * The errors that never go to Fita, by their type or message ({@code contract/ignore_errors.json}). A text matches when
 * it appears, with the same case, in the message or in {@code Type: message}; an expression, when it finds itself in
 * either. Only the error the app saw is compared, not its causes.
 */
final class IgnoredErrors {
    private final List<Object> patterns = new ArrayList<>();

    IgnoredErrors(List<Object> given, Guard guard) {
        for (Object p : given) {
            // an empty text would ignore every error
            if (p instanceof Pattern || (p instanceof String && !((String) p).isEmpty())) patterns.add(p);
            else if (p == null) guard.warn("init:ignoreErrors", "ignoreErrors takes texts and expressions: what is not one was left out.");
        }
    }

    boolean matches(Throwable error) {
        if (patterns.isEmpty()) return false;
        String message = Errors.message(error);
        return matches(Errors.typeName(error), message) || matches(error.getClass().getName(), message);
    }

    boolean matches(String type, String message) {
        String whole = type + ": " + message;
        for (Object p : patterns) {
            if (p instanceof String) {
                if (message.contains((String) p) || whole.contains((String) p)) return true;
                continue;
            }
            try {
                if (((Pattern) p).matcher(message).find() || ((Pattern) p).matcher(whole).find()) return true;
            } catch (RuntimeException | StackOverflowError e) {
                // an app expression that fails matches nothing
            }
        }
        return false;
    }
}
