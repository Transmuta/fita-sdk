package sh.fita;

import java.lang.management.ManagementFactory;
import java.util.Map;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.BiConsumer;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Supplier;
import javax.management.Attribute;
import javax.management.AttributeList;
import javax.management.AttributeNotFoundException;
import javax.management.DynamicMBean;
import javax.management.InstanceAlreadyExistsException;
import javax.management.MBeanInfo;
import javax.management.MBeanServer;
import javax.management.ObjectName;

/**
 * The meeting point of the main package and the tracing one ({@code sh.fita:fita-tracing}).
 *
 * <p>The main package does not know about OpenTelemetry. The two sides talk through two boxes, each with
 * a map of standard library functions ({@code Supplier}, {@code Consumer}…): in {@code Tracing}, the
 * tracing package says which span is active and what to put on it; in {@code Sink}, the client provides
 * the queue, the redaction and what the service is. Without tracing, {@code Tracing} stays empty and each
 * call from the client does nothing.
 *
 * <p>The boxes live in a platform MBean ({@code sh.fita:type=Bridge}), and not in a static field,
 * because with the OpenTelemetry javaagent Fita's processor runs in the agent's class loader, which
 * cannot see the app's classes: only the standard library ones are the same on both sides. The MBean
 * shows no attribute to anyone who lists it (a JMX console sees nothing).
 *
 * <p>The names and signatures here are a contract with the published tracing package: only add to them.
 *
 * <ul>
 *   <li>{@code Tracing}: {@code current} ({@code Supplier<String[]>}, the trace_id and the span_id),
 *       {@code onFlag} ({@code BiConsumer<String,String>}), {@code onUser} ({@code Consumer<String>}),
 *       {@code onError} ({@code Consumer<Throwable>}), {@code suppress}
 *       ({@code Function<Supplier<Object>,Object>}, runs outside tracing), {@code flush}
 *       ({@code Runnable}), {@code capture} ({@code Supplier<Function<Supplier<Object>,Object>>}, the
 *       current context, which runs a body inside it on another thread) and {@code span}
 *       ({@code Function<Object[],Object[]>}: of a name and a {@code Map} of attributes, a new span, as what runs a
 *       body inside it, like that of {@code capture}, and the {@code Consumer<Throwable>} that ends it);
 *   <li>{@code Sink}: {@code sendSpans} ({@code Consumer<Map<String,Object>>}, an OTLP resourceSpans,
 *       already redacted), {@code clean} ({@code Function<Map<String,Object>,Map<String,Object>>}),
 *       {@code resource} ({@code Supplier<Map<String,String>>}, the service, the environment and the
 *       release) and {@code sampleRate} ({@code Supplier<Double>}, the rate from init or from
 *       {@code FITA_SAMPLE_RATE}, or NaN), {@code isRoutine} ({@code BiPredicate<String,String>}, of the method and
 *       the path), {@code inRoutine} ({@code Supplier<Boolean>}, is the request of this thread routine?),
 *       {@code isTarget} ({@code Predicate<String>}, does the {@code traceparent} go to this URL?),
 *       {@code cleanUrl} ({@code UnaryOperator<String>}) and {@code cleanPath} ({@code BinaryOperator<String>}, of the
 *       host and the path) for an outgoing call, {@code aroundSecrets}
 *       ({@code BiFunction<String,UnaryOperator<String>,String>}, what the function leaves of a query, with each secret in
 *       it seen whole and as {@code ?}), and {@code step} ({@code Supplier<Consumer<Object[]>>}, called when
 *       an outgoing call starts, which gives who to tell the method, the URL and the status when it ends, or
 *       {@code null}).
 * </ul>
 */
final class Bridge {
    private Bridge() {}

    static final String NAME = "sh.fita:type=Bridge";

    private static volatile AtomicReference<Object> tracing;
    private static volatile AtomicReference<Object> sink;

    static AtomicReference<Object> tracingBox() {
        if (tracing == null) resolve();
        return tracing;
    }

    static AtomicReference<Object> sinkBox() {
        if (sink == null) resolve();
        return sink;
    }

    @SuppressWarnings("unchecked")
    private static synchronized void resolve() {
        if (tracing != null) return;
        AtomicReference<Object> t = null;
        AtomicReference<Object> s = null;
        try {
            MBeanServer server = ManagementFactory.getPlatformMBeanServer();
            ObjectName name = new ObjectName(NAME);
            if (!server.isRegistered(name)) {
                try {
                    server.registerMBean(new Mailbox(), name);
                } catch (InstanceAlreadyExistsException e) {
                    // the tracing package got here first
                }
            }
            t = (AtomicReference<Object>) server.getAttribute(name, "Tracing");
            s = (AtomicReference<Object>) server.getAttribute(name, "Sink");
        } catch (Throwable e) {
            // no JMX (a jlink image without java.management): the boxes stay in this class loader only
        }
        sink = s != null ? s : new AtomicReference<>();
        tracing = t != null ? t : new AtomicReference<>();
    }

    // ----- the client side: call the tracing package without letting a defect of it reach the app -----

    private static Object fn(String name) {
        Object box = tracingBox().get();
        return box instanceof Map ? ((Map<?, ?>) box).get(name) : null;
    }

    /** Puts the {@code trace_id} and the {@code span_id} of the active span in {@code out}, if there is one. */
    static void putSpan(Map<String, Object> out) {
        String[] span = current();
        if (span == null) return;
        out.put("trace_id", span[0]);
        out.put("span_id", span[1]);
    }

    @SuppressWarnings("unchecked")
    private static String[] current() {
        try {
            Object f = fn("current");
            if (!(f instanceof Supplier)) return null;
            Object ids = ((Supplier<Object>) f).get();
            if (ids instanceof String[] && ((String[]) ids).length == 2) return (String[]) ids;
        } catch (Throwable e) {
            // tracing never takes the app down
        }
        return null;
    }

    @SuppressWarnings("unchecked")
    static void onFlag(String name, String variant) {
        try {
            Object f = fn("onFlag");
            if (f instanceof BiConsumer) ((BiConsumer<String, String>) f).accept(name, variant);
        } catch (Throwable e) {
            // same here
        }
    }

    @SuppressWarnings("unchecked")
    static void onUser(String id) {
        try {
            Object f = fn("onUser");
            if (f instanceof Consumer) ((Consumer<String>) f).accept(id);
        } catch (Throwable e) {
            // same here
        }
    }

    @SuppressWarnings("unchecked")
    static void onError(Throwable error) {
        try {
            Object f = fn("onError");
            if (f instanceof Consumer) ((Consumer<Throwable>) f).accept(error);
        } catch (Throwable e) {
            // same here
        }
    }

    static void flushTracing() {
        try {
            Object f = fn("flush");
            if (f instanceof Runnable) ((Runnable) f).run();
        } catch (Throwable e) {
            // same here
        }
    }

    /**
     * The current trace context, to carry to another thread ({@code Fita.wrap}): a function that runs a body
     * inside it, or {@code null} without tracing.
     */
    @SuppressWarnings("unchecked")
    static Object capture() {
        try {
            Object f = fn("capture");
            if (f instanceof Supplier) return ((Supplier<Object>) f).get();
        } catch (Throwable e) {
            // without the context, the task runs without it
        }
        return null;
    }

    /** A span opened by {@code Fita.span}. */
    static final class OpenSpan {
        /** What {@link #within} runs a body in. */
        final Object context;
        private final Consumer<Throwable> end;

        OpenSpan(Object context, Consumer<Throwable> end) {
            this.context = context;
            this.end = end;
        }

        /** Ends it, with the error that came out of the body, or {@code null}. */
        void end(Throwable error) {
            try {
                end.accept(error);
            } catch (Throwable e) {
                // tracing never takes the app down
            }
        }
    }

    /** A new span, or {@code null} without tracing. */
    @SuppressWarnings("unchecked")
    static OpenSpan span(String name, Map<String, Object> attributes) {
        try {
            Object f = fn("span");
            if (!(f instanceof Function)) return null;
            Object[] opened = ((Function<Object[], Object[]>) f).apply(new Object[] {name, attributes});
            return opened == null ? null : new OpenSpan(opened[0], (Consumer<Throwable>) opened[1]);
        } catch (Throwable e) {
            return null; // the body runs without it
        }
    }

    /** Runs {@code body} inside the context from {@link #capture}. An error from the body passes through as it came. */
    @SuppressWarnings("unchecked")
    static <T> T within(Object context, java.util.concurrent.Callable<T> body) throws Exception {
        if (!(context instanceof Function)) return body.call();
        Object[] box = new Object[1];
        Throwable[] thrown = new Throwable[1];
        boolean[] ran = {false};
        try {
            Object unused = ((Function<Supplier<Object>, Object>) context).apply(() -> {
                ran[0] = true;
                try {
                    box[0] = body.call();
                } catch (Throwable t) {
                    thrown[0] = t;
                }
                return box[0];
            });
        } catch (Throwable e) {
            // the tracing package failed before the body: run without the context; after it, leave it at that
            if (!ran[0]) return body.call();
        }
        if (thrown[0] instanceof Exception) throw (Exception) thrown[0];
        if (thrown[0] instanceof Error) throw (Error) thrown[0];
        if (thrown[0] != null) throw new java.lang.reflect.UndeclaredThrowableException(thrown[0]);
        return (T) box[0];
    }

    /** Runs the SDK's own request outside tracing: without this, each request would become a span. */
    @SuppressWarnings("unchecked")
    static <T> T quiet(Supplier<T> body) {
        Object f;
        try {
            f = fn("suppress");
        } catch (Throwable e) {
            f = null;
        }
        if (!(f instanceof Function)) return body.get();
        Object[] box = new Object[1];
        boolean[] ran = {false};
        try {
            Object unused = ((Function<Supplier<Object>, Object>) f).apply(() -> {
                ran[0] = true;
                box[0] = body.get();
                return box[0];
            });
        } catch (Throwable e) {
            if (ran[0]) throw e;
        }
        return ran[0] ? (T) box[0] : body.get();
    }

    /** The boxes, in an MBean that shows no attribute to anyone who lists it. */
    static final class Mailbox implements DynamicMBean {
        private final AtomicReference<Object> tracing = new AtomicReference<>();
        private final AtomicReference<Object> sink = new AtomicReference<>();

        @Override
        public Object getAttribute(String attribute) throws AttributeNotFoundException {
            if ("Tracing".equals(attribute)) return tracing;
            if ("Sink".equals(attribute)) return sink;
            throw new AttributeNotFoundException(attribute);
        }

        @Override
        public void setAttribute(Attribute attribute) throws AttributeNotFoundException {
            throw new AttributeNotFoundException(attribute.getName());
        }

        @Override
        public AttributeList getAttributes(String[] attributes) {
            return new AttributeList();
        }

        @Override
        public AttributeList setAttributes(AttributeList attributes) {
            return new AttributeList();
        }

        @Override
        public Object invoke(String actionName, Object[] params, String[] signature) {
            return null;
        }

        @Override
        public MBeanInfo getMBeanInfo() {
            return new MBeanInfo(Mailbox.class.getName(), "The meeting point of the Fita packages.", null, null, null, null);
        }
    }
}
