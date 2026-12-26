package sh.fita.tracing;

import java.util.Map;
import java.util.function.BiPredicate;
import java.util.function.BinaryOperator;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Predicate;
import java.util.function.Supplier;
import java.util.function.UnaryOperator;

/**
 * The questions tracing asks the main package (the {@code Sink} box of {@link Mailbox}), which has the options and the
 * request of each thread. Before {@code Fita.init}, or with a main package from before the question, the answer is the
 * one that hides more, or nothing. No defect there gets here.
 */
@SuppressWarnings("unchecked")
final class MainPackage {
    private MainPackage() {}

    private static <T> T ask(String name, T fallback, Function<Object, T> question) {
        try {
            Object box = Mailbox.sink().get();
            Object f = box instanceof Map ? ((Map<?, ?>) box).get(name) : null;
            return f == null ? fallback : question.apply(f);
        } catch (Throwable e) {
            return fallback;
        }
    }

    /** Is this request routine: the health probe, a static file? */
    static boolean isRoutine(String method, String path) {
        return path != null && ask("isRoutine", false, f -> ((BiPredicate<String, String>) f).test(method, path));
    }

    /** Is this thread in a routine request? */
    static boolean inRoutine() {
        return ask("inRoutine", false, f -> ((Supplier<Boolean>) f).get());
    }

    /** Does the {@code traceparent} go to this address? */
    static boolean isTarget(String url) {
        return url != null && ask("isTarget", false, f -> ((Predicate<String>) f).test(url));
    }

    /** The address of an outgoing call without what can be a secret in its path. */
    static String cleanUrl(String url) {
        return ask("cleanUrl", url, f -> ((UnaryOperator<String>) f).apply(url));
    }

    /** The path of a call to {@code host}, the same way. */
    static String cleanPath(String host, String path) {
        return ask("cleanPath", path, f -> ((BinaryOperator<String>) f).apply(host, path));
    }

    /** An outgoing call starts: who to tell when it ends, or {@code null}. */
    static Consumer<Object[]> step() {
        return ask("step", null, f -> ((Supplier<Consumer<Object[]>>) f).get());
    }
}
