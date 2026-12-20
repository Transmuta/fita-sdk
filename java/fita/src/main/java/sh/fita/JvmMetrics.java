package sh.fita;

import java.lang.management.GarbageCollectorMXBean;
import java.lang.management.ManagementFactory;
import java.lang.management.MemoryMXBean;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import javax.management.NotificationEmitter;
import javax.management.NotificationListener;
import javax.management.openmbean.CompositeData;

/**
 * The process metrics, with OpenTelemetry's names: memory, CPU, threads and GC collections. Only what
 * Java already measures, read once per send.
 *
 * <p>The machine's ({@code system.*}) are left out: inside a container, the process sees the host's CPU and
 * memory. The collector is what sends those. The memory the system accounts to the process
 * ({@code process.memory.usage}) is not given by Java: on Linux it comes from {@code /proc}, and on other
 * systems it is left out.
 */
final class JvmMetrics {
    /** Whoever stores each number. */
    interface Recorder {
        void record(String name, Number value, Map<String, String> labels, MetricType type, String unit);
    }

    // the notification type (GarbageCollectionNotificationInfo), by name: the class is from jdk.management, which
    // a hand-built JVM may not have
    private static final String GC = "com.sun.management.gc.notification";
    private static final Path STATUS = Paths.get("/proc/self/status");

    private final Recorder out;
    private final List<Runnable> cleanups = new ArrayList<>();
    private Duration cpu;
    private long at;

    JvmMetrics(Recorder out) {
        this.out = out;
        cpu = cpuTime();
        at = System.nanoTime();
        NotificationListener listener = (notification, handback) -> {
            try {
                if (!GC.equals(notification.getType())) return;
                CompositeData data = (CompositeData) notification.getUserData();
                long ms = (Long) ((CompositeData) data.get("gcInfo")).get("duration");
                out.record("jvm.gc.duration", ms / 1000.0, Map.of("jvm.gc.name", (String) data.get("gcName")), MetricType.HISTOGRAM, "s");
            } catch (Throwable e) {
                // another format, in another JVM: without this measurement
            }
        };
        for (GarbageCollectorMXBean bean : ManagementFactory.getGarbageCollectorMXBeans()) {
            if (!(bean instanceof NotificationEmitter)) continue;
            NotificationEmitter emitter = (NotificationEmitter) bean;
            emitter.addNotificationListener(listener, null, null);
            cleanups.add(() -> {
                try {
                    emitter.removeNotificationListener(listener);
                } catch (javax.management.ListenerNotFoundException e) {
                    // already removed
                }
            });
        }
    }

    /** Stores the current numbers. */
    void read() {
        Duration used = cpuTime();
        long now = System.nanoTime();
        if (used != null && cpu != null && now > at) {
            double share = (double) used.minus(cpu).toNanos() / (now - at) / Runtime.getRuntime().availableProcessors();
            out.record("process.cpu.utilization", Math.max(0, Math.min(1, share)), null, MetricType.GAUGE, "1");
        }
        cpu = used;
        at = now;

        long rss = residentBytes();
        if (rss > 0) out.record("process.memory.usage", rss, null, MetricType.GAUGE, "By");
        MemoryMXBean memory = ManagementFactory.getMemoryMXBean();
        out.record("jvm.memory.used", memory.getHeapMemoryUsage().getUsed(), Map.of("jvm.memory.type", "heap"), MetricType.GAUGE, "By");
        out.record("jvm.memory.used", memory.getNonHeapMemoryUsage().getUsed(), Map.of("jvm.memory.type", "non_heap"), MetricType.GAUGE, "By");
        out.record("jvm.thread.count", ManagementFactory.getThreadMXBean().getThreadCount(), null, MetricType.GAUGE, null);
    }

    void stop() {
        for (Runnable r : cleanups) r.run();
    }

    private static Duration cpuTime() {
        try {
            return ProcessHandle.current().info().totalCpuDuration().orElse(null);
        } catch (RuntimeException e) {
            return null;
        }
    }

    /** The resident memory ({@code VmRSS}), in bytes; 0 if the system does not say it there. */
    private static long residentBytes() {
        try {
            if (!Files.isReadable(STATUS)) return 0;
            for (String line : Files.readAllLines(STATUS, StandardCharsets.ISO_8859_1)) {
                if (line.startsWith("VmRSS:")) return Long.parseLong(line.replaceAll("[^0-9]", "")) * 1024;
            }
        } catch (java.io.IOException | RuntimeException e) {
            // without the number
        }
        return 0;
    }
}
