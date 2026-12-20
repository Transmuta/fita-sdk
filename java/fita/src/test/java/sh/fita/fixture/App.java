package sh.fita.fixture;

import java.time.Duration;
import java.util.Map;
import sh.fita.Fita;
import sh.fita.FitaOptions;
import sh.fita.MetricType;

/** A fake app, run in a child JVM by the process tests. The mode comes in the argument. */
public final class App {
    private App() {}

    /** Each public call once, as an app makes it. */
    private static void api() {
        Fita.init(new FitaOptions().logLevel("debug").metrics("app").flagsInterval(Duration.ofSeconds(1)));
        Map<String, Object> fields = Map.of("order", 7);
        Fita.debug("d1");
        Fita.debug("d2", fields);
        Fita.info("i1");
        Fita.info("i2", fields);
        Fita.warn("w1");
        Fita.warn("w2", fields);
        Fita.error("e1");
        Fita.error("e2", fields);
        String plain = Fita.captureError(new IllegalStateException("without fields"));
        String withFields = Fita.captureError(new IllegalStateException("with fields"), fields);
        Fita.identify("u_1");
        Fita.identify("u_1", Map.of("email", "ana@example.com"));
        Fita.track("viewed");
        Fita.track("purchased", fields);
        Fita.metric("queue", 3);
        Fita.metric("queue", 4, Map.of("shop", "center"));
        Fita.metric("orders", 1, Map.of("shop", "center"), MetricType.COUNTER);
        Fita.metric("duration", 0.2, Map.of("shop", "center"), MetricType.HISTOGRAM, "s");
        boolean ready = Fita.ready() && Fita.ready(5000) && Fita.ready(Duration.ofSeconds(5)) && Fita.ready(null);
        boolean flag = Fita.withUser("u_2", () -> Fita.flag("new-flow", false));
        Fita.withUser("u_3", () -> Fita.info("with the user"));
        Fita.withUser("u_4", (Runnable) null);
        boolean flushed = Fita.flush() && Fita.flush(2000) && Fita.flush(Duration.ofDays(Long.MAX_VALUE / 86_400));
        boolean closed = Fita.close(Duration.ofSeconds(5)) && Fita.close(10) && Fita.close();
        Fita.info("after close");
        System.out.println(ready + " " + flag + " " + Fita.variant("new-flow", "x") + " " + flushed + " " + closed + " "
                + plain.length() + " " + withFields.length());
    }

    public static void main(String[] args) throws Exception {
        String mode = args[0];
        switch (mode) {
            case "crash":
                Fita.init();
                Fita.info("before the crash");
                throw new IllegalStateException("unhandled crash");
            case "thread-crash": {
                Fita.init();
                Thread t = new Thread(() -> {
                    throw new IllegalArgumentException("crashed in the thread");
                }, "worker");
                t.start();
                t.join();
                Fita.info("the process carried on");
                return;
            }
            case "app-handler":
                Fita.init();
                // an app that handles its own error decides how the process ends
                Thread.setDefaultUncaughtExceptionHandler((th, e) -> {
                    System.err.println("the app handled: " + e.getMessage());
                    Runtime.getRuntime().halt(3);
                });
                throw new IllegalStateException("handled by the app");
            case "exit":
                Fita.init();
                Fita.info("at the end of main", Map.of("order", 1));
                Fita.metric("orders", 1, null, MetricType.COUNTER);
                return;
            case "api":
                api();
                return;
            case "flush-exit":
                // a script that calls flush at the end, with Fita not answering: the end of the process does not wait again
                Fita.init();
                Fita.info("at the end of main");
                Fita.flush();
                System.out.println(System.currentTimeMillis());
                return;
            case "system-exit":
                Fita.init();
                Fita.info("before the exit");
                System.exit(7);
                return;
            case "sigterm":
                Fita.init();
                Fita.info("before the signal");
                System.out.println("ready");
                System.out.flush();
                Thread.sleep(60_000);
                return;
            default:
                throw new IllegalArgumentException(mode);
        }
    }
}
