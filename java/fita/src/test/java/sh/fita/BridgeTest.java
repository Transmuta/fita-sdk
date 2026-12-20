package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertThrows;

import java.lang.management.ManagementFactory;
import java.util.Map;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.Function;
import java.util.function.Supplier;
import javax.management.Attribute;
import javax.management.AttributeList;
import javax.management.AttributeNotFoundException;
import javax.management.MBeanServer;
import javax.management.ObjectName;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;

/** The link with the tracing package: a defect of it never keeps the body from running, nor makes it run twice. */
class BridgeTest {
    @AfterEach
    void tearDown() {
        Bridge.tracingBox().set(null);
    }

    static void link(String name, Function<Supplier<Object>, Object> f) {
        Bridge.tracingBox().set(Map.of(name, "capture".equals(name) ? (Supplier<Object>) () -> f : f));
    }

    @Test
    void theSendRunsOnceWhereverTheDefectIs() {
        AtomicInteger ran = new AtomicInteger();
        assertEquals(1, Bridge.<Integer>quiet(ran::incrementAndGet), "without tracing");
        link("suppress", body -> {
            throw new IllegalStateException("before");
        });
        assertEquals(2, Bridge.<Integer>quiet(ran::incrementAndGet));
        link("suppress", body -> null); // forgot to run
        assertEquals(3, Bridge.<Integer>quiet(ran::incrementAndGet));
        link("suppress", Supplier::get);
        IllegalStateException network = new IllegalStateException("network");
        assertSame(network, assertThrows(IllegalStateException.class, () -> Bridge.quiet(() -> {
            ran.incrementAndGet();
            throw network;
        })));
        assertEquals(4, ran.get());
    }

    @Test
    void theTaskRunsOnceWhereverTheDefectIsAndItsErrorPassesAsItCame() throws Exception {
        AtomicInteger ran = new AtomicInteger();
        link("capture", body -> {
            body.get();
            throw new IllegalStateException("after");
        });
        assertEquals(1, Bridge.within(Bridge.capture(), ran::incrementAndGet));
        link("capture", body -> {
            throw new IllegalStateException("before");
        });
        assertEquals(2, Bridge.within(Bridge.capture(), ran::incrementAndGet));
        link("capture", Supplier::get);
        Object context = Bridge.capture();
        AssertionError error = new AssertionError("from the app");
        assertSame(error, assertThrows(AssertionError.class, () -> Bridge.within(context, () -> {
            throw error;
        })));
        Throwable strange = new Throwable("neither Exception nor Error");
        assertSame(strange, assertThrows(java.lang.reflect.UndeclaredThrowableException.class,
                () -> Bridge.within(context, () -> CarryingExecutorTest.sneak(strange))).getCause());
    }

    @Test
    void theCaptureThatBreaksIsNoContext() {
        Bridge.tracingBox().set(Map.of("capture", (Supplier<Object>) () -> {
            throw new IllegalStateException("defect");
        }));
        assertNull(Bridge.capture());
    }

    /** Whoever opens a JMX console neither sees nor changes the boxes. */
    @Test
    void theMBeanIsReadOnlyAndOnlyByName() throws Exception {
        MBeanServer server = ManagementFactory.getPlatformMBeanServer();
        ObjectName name = new ObjectName(Bridge.NAME);
        Bridge.tracingBox();
        assertThrows(AttributeNotFoundException.class, () -> server.getAttribute(name, "Other"));
        assertThrows(AttributeNotFoundException.class, () -> server.setAttribute(name, new Attribute("Sink", "x")));
        assertEquals(0, server.getAttributes(name, new String[] {"Sink", "Tracing"}).size());
        assertEquals(0, server.setAttributes(name, new AttributeList(java.util.List.of(new Attribute("Sink", "x")))).size());
        assertNull(server.invoke(name, "anything", null, null));
    }
}
