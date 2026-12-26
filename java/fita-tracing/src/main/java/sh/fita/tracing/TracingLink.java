package sh.fita.tracing;

import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanContext;
import io.opentelemetry.api.trace.StatusCode;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import io.opentelemetry.sdk.trace.ReadWriteSpan;
import java.util.Collections;
import java.util.HashMap;
import java.util.Map;
import java.util.function.BiConsumer;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Supplier;

/**
 * What the main package asks of tracing (the {@code Tracing} box of {@link Mailbox}): which span is active,
 * putting the flag, the user and the error on it, and running a request outside tracing. The names and the types
 * are the contract with the {@code Bridge} there, which swallows the error of any of them.
 */
final class TracingLink {
    // the SDK's own requests run with this marker: the span born from one (with the javaagent, the HttpClient
    // becomes a span) is not delivered, and never becomes another request
    private static final ThreadLocal<int[]> QUIET = ThreadLocal.withInitial(() -> new int[1]);

    private final Map<String, Object> functions;
    private volatile boolean linked;
    private Object previous;

    /** {@code root}: the root span of a trace in this process, by {@code trace_id}; {@code flush}: delivers what waits. */
    TracingLink(Function<String, ReadWriteSpan> root, Runnable flush) {
        Map<String, Object> f = new HashMap<>();
        f.put("current", (Supplier<String[]>) TracingLink::current);
        f.put("onFlag", (BiConsumer<String, String>) (name, variant) -> mark(root, "flag." + name, variant));
        f.put("onUser", (Consumer<String>) id -> mark(root, "enduser.id", id));
        f.put("onError", (Consumer<Throwable>) TracingLink::onError);
        f.put("suppress", (Function<Supplier<Object>, Object>) TracingLink::suppress);
        f.put("flush", flush);
        f.put("span", (Function<Object[], Object[]>) AppSpans::open);
        f.put("capture", (Supplier<Function<Supplier<Object>, Object>>) TracingLink::capture);
        functions = Collections.unmodifiableMap(f);
    }

    /** Puts the functions in the box, keeping the ones there (those of the processor the app built, if this is an extra). */
    void link() {
        if (linked) return; // every span goes through here: no lock after the first time
        synchronized (this) {
            if (linked) return;
            linked = true;
            previous = Mailbox.tracing().getAndSet(functions);
        }
    }

    /** Puts back the previous link, if this one still stands. */
    synchronized void unlink() {
        if (linked) Mailbox.tracing().compareAndSet(functions, previous);
    }

    /** Is the thread inside one of the SDK's own requests? */
    static boolean quiet() {
        return QUIET.get()[0] > 0;
    }

    private static String[] current() {
        SpanContext sc = Span.current().getSpanContext();
        return sc.isValid() ? new String[] {sc.getTraceId(), sc.getSpanId()} : null;
    }

    // on the active span and on the request's root span
    private static void mark(Function<String, ReadWriteSpan> roots, String key, String value) {
        Span s = Span.current();
        if (!s.isRecording()) return;
        s.setAttribute(key, value);
        SpanContext sc = s.getSpanContext();
        ReadWriteSpan root = roots.apply(sc.getTraceId());
        if (root != null && !root.getSpanContext().getSpanId().equals(sc.getSpanId()) && !root.hasEnded()) {
            root.setAttribute(key, value);
        }
    }

    private static void onError(Throwable error) {
        fail(Span.current(), error);
    }

    /** Marks the span with the error. */
    static void fail(Span s, Throwable error) {
        if (!s.isRecording()) return;
        String message = null;
        try {
            message = error.getMessage();
            // a Java stack only has class, method, file and line; the message goes through redaction when sent
            s.recordException(error);
        } catch (Throwable e) {
            // the app's error cannot be read: the span is still marked as an error, and the trace is sent
        }
        s.setStatus(StatusCode.ERROR, message == null ? error.getClass().getName() : message);
    }

    /** The current context, for {@code Fita.wrap} to carry to another thread. */
    private static Function<Supplier<Object>, Object> capture() {
        Context context = Context.current();
        return body -> {
            try (Scope s = context.makeCurrent()) {
                return body.get();
            }
        };
    }

    private static Object suppress(Supplier<Object> body) {
        int[] depth = QUIET.get();
        depth[0]++;
        try (Scope s = Context.root().makeCurrent()) {
            return body.get();
        } finally {
            depth[0]--;
        }
    }
}
