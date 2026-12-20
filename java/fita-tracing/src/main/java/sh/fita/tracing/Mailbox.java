package sh.fita.tracing;

import java.lang.management.ManagementFactory;
import java.util.concurrent.atomic.AtomicReference;
import javax.management.Attribute;
import javax.management.AttributeList;
import javax.management.AttributeNotFoundException;
import javax.management.DynamicMBean;
import javax.management.InstanceAlreadyExistsException;
import javax.management.MBeanInfo;
import javax.management.MBeanServer;
import javax.management.ObjectName;

/**
 * The meeting point with the main package ({@code sh.fita:fita}): two boxes in a platform MBean
 * ({@code sh.fita:type=Bridge}), each with a map of standard library functions. The main package has the
 * same class; whoever gets there first registers the MBean, and the other uses what it found.
 *
 * <p>It is not a static field of the main package because, as an extension of the OpenTelemetry javaagent,
 * this package runs in the agent's class loader, which cannot see the app's classes. The only classes the two
 * sides have in common are the standard library's.
 *
 * <p>What goes in each box is in the main package's {@code Bridge}: only add to it.
 */
final class Mailbox {
    private Mailbox() {}

    static final String NAME = "sh.fita:type=Bridge";

    private static volatile AtomicReference<Object> tracing;
    private static volatile AtomicReference<Object> sink;

    static AtomicReference<Object> tracing() {
        if (tracing == null) resolve();
        return tracing;
    }

    static AtomicReference<Object> sink() {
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
                    server.registerMBean(new Box(), name);
                } catch (InstanceAlreadyExistsException e) {
                    // the main package got here first
                }
            }
            t = (AtomicReference<Object>) server.getAttribute(name, "Tracing");
            s = (AtomicReference<Object>) server.getAttribute(name, "Sink");
        } catch (Throwable e) {
            Warn.once("jmx", "tracing did not find the Fita SDK: the JDK is missing the java.management module.");
        }
        sink = s != null ? s : new AtomicReference<>();
        tracing = t != null ? t : new AtomicReference<>();
    }

    /** The boxes, in an MBean that shows no attribute to anyone who lists it. */
    static final class Box implements DynamicMBean {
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
            return new MBeanInfo(Box.class.getName(), "The meeting point of the Fita packages.", null, null, null, null);
        }
    }
}
