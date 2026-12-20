package sh.fita.android;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.regex.Pattern;

/**
 * What else to hide, and what to release.
 *
 * <p>Passwords, tokens, keys, {@code authorization} and cookies never leave the app, with no option to release
 * them. CPF, CNPJ and card are hidden by default: {@link #allow(String...)} releases an exact field name, and
 * {@link #patterns(boolean) patterns(false)} turns off the search by format in text.
 */
public final class RedactOptions {
    final List<String> fields = new ArrayList<>();
    final List<Pattern> fieldPatterns = new ArrayList<>();
    final List<String> allow = new ArrayList<>();
    boolean patterns = true;

    /** Nothing beyond the default. */
    public RedactOptions() {}

    /** Hides the fields whose name contains one of these (ignoring case, hyphens and underscores). */
    public RedactOptions fields(String... names) {
        if (names != null) fields.addAll(Arrays.asList(names));
        return this;
    }

    /** Hides the fields whose name matches one of these expressions. */
    public RedactOptions fields(Pattern... expressions) {
        if (expressions != null) fieldPatterns.addAll(Arrays.asList(expressions));
        return this;
    }

    /** Releases an exact name from those hidden by default (CPF, card…). Credentials cannot be released. */
    public RedactOptions allow(String... names) {
        if (names != null) allow.addAll(Arrays.asList(names));
        return this;
    }

    /** {@code false} turns off the search for CPF, CNPJ and card in text. Default: on. */
    public RedactOptions patterns(boolean on) {
        this.patterns = on;
        return this;
    }

    Redact.Policy policy() {
        return new Redact.Policy(fields, fieldPatterns, allow, patterns);
    }
}
