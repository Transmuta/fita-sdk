package sh.fita.android;

import android.app.Activity;
import android.content.Context;
import java.io.File;
import java.util.ArrayDeque;
import java.util.Deque;
import java.util.List;
import java.util.Map;

/**
 * A Fita client in the app, with contract 1 and the public key. {@link Fita} exposes the functions of a
 * single one; the tests create their own, with a fake {@link Platform} and {@link Transport}. Nothing here
 * touches the Android framework: what belongs to the device comes through {@link Platform}, the hooks
 * (screens, the unhandled error, the ANR) call the methods here, and {@link FirstDraw} sees the drawing.
 *
 * <p>Here are the life cycle ({@code init}, foreground and background, {@code flush} and {@code close}) and
 * the entry point of each call; the work is done by the parts {@code init} puts together ({@link Logs},
 * {@link Capture}, {@link Analytics}, {@link Flags}, {@link Tracing}, {@link Lanes}), with what is known about whoever is in
 * the app ({@link Scope}, {@link Visit}).
 *
 * <p>The rules that hold for everything here, the same as in the browser:
 *
 * <ul>
 *   <li><b>it never takes the app down.</b> Every public call swallows its own error ({@link Guard}), and an
 *       internal error becomes a warning in Logcat, at most once a minute for each topic. Offline, the app
 *       carries on as usual, and flags answer with the last saved response or the {@code fallback};
 *   <li><b>the secret key is rejected</b>: it gives access to the project's data and cannot be in an APK,
 *       which anyone can open;
 *   <li><b>consent:</b> with {@code consent("pending")}, no Analytics and nothing that identifies the device
 *       saved on it until {@code consent(true)}. Errors and logs always leave;
 *   <li><b>nothing leaves without going through redaction</b> ({@link Redact}), which runs after
 *       {@code beforeSend}.
 * </ul>
 */
final class Client {
    private final Device device;
    private final Guard guard;
    private final Transport transport;
    // what to undo on close, from last to first; the lock is the object itself
    private final Deque<Runnable> cleanups = new ArrayDeque<>();
    private boolean initialized;
    private volatile boolean closed;

    // Null while the SDK is off. It is the last thing init writes and the first each call reads: whoever sees
    // it also sees the parts.
    private volatile Config config;
    private File root;
    private Scope scope;
    private Visit visit;
    private Outbox outbox;
    private Logs logs;
    private Capture capture;
    private Analytics analytics;
    private Lanes lanes;
    private AppSettings settings;
    private Replays replays;
    private volatile Tracing tracing; // null: off in the code
    // this one still works after close, with the last response that arrived: it does not depend on config
    private volatile Flags flags;
    private volatile boolean closing;
    private volatile boolean countsScreens;
    private volatile FitaBridge.ScreenHost screenHost;

    Client(Platform platform, Transport transport) {
        this.device = new Device(platform);
        this.guard = new Guard(device);
        this.transport = transport;
    }

    // ----- turning on and off -----

    /** Turns the SDK on. {@code true} if it did, and then {@link Fita} installs the device hooks. */
    boolean init(FitaOptions options) {
        return guard.call("init", false, () -> start(options != null ? options : new FitaOptions()));
    }

    private synchronized boolean start(FitaOptions o) {
        if (initialized || closed) {
            guard.warn("init:twice", "Fita.init was called again; the first configuration stands.");
            return false;
        }
        initialized = true;
        Config c = Config.read(o, device, guard);
        if (c == null) return false;
        device.onDisk(() -> root = device.dir()); // Android looks at the disk to answer
        Store store = new Store(root);
        scope = new Scope(c, device, guard);
        visit = new Visit(store, c.consented);
        outbox = new Outbox(c, guard);
        lanes = new Lanes(c, root, transport, guard, device);
        logs = new Logs(c, outbox, lanes.logs, scope, guard);
        capture = new Capture(c, outbox, lanes.errors, scope, device);
        analytics = new Analytics(c, outbox, lanes.events, scope, visit);
        flags = new Flags(c, transport, guard, device, store, visit, scope, analytics);
        settings = new AppSettings(c, transport, store, guard, device);
        replays = new Replays(c, guard, device, store, lanes, scope, visit, settings);
        capture.onFailed(replays::failed);
        if (c.traces) tracing = new Tracing(settings, guard, device, outbox, lanes, scope, visit);
        config = c;
        device.onDisk(visit::load);
        lanes.start();
        if (tracing != null) settings.listen(tracing);
        if (!c.hybrid) {
            flags.load();
            Threads.start(() -> {
                Redact.warmUp(c.policy);
                if (!c.traces) lanes.closeSpans(); // what a version of the app that had them left
            }, "fita-warm-up");
        }
        return true;
    }

    /** What to turn off on {@code close} (the hooks {@link Fita} installed on the device). */
    void onClose(Runnable cleanup) {
        synchronized (cleanups) {
            cleanups.push(cleanup);
        }
    }

    boolean flush(long timeoutMs) {
        return guard.call("flush", false, () -> {
            if (config == null) return false;
            logs.sayDropped();
            long deadline = Clock.after(timeoutMs);
            if (tracing != null) tracing.settle(deadline);
            return lanes.flush(deadline);
        });
    }

    synchronized boolean close(long timeoutMs) {
        if (closed) return true;
        if (config != null) quietly(replays::close); // before the queues: it still has its last chunk
        boolean done = flush(timeoutMs);
        closed = true;
        if (config != null) {
            outbox.close();
            settings.stop();
            if (tracing != null) quietly(tracing::close);
            quietly(lanes::close);
            flags.close();
        }
        Runnable cleanup;
        while ((cleanup = nextCleanup()) != null) quietly(cleanup);
        config = null;
        return done;
    }

    private Runnable nextCleanup() {
        synchronized (cleanups) {
            return cleanups.poll();
        }
    }

    private static void quietly(Runnable step) {
        try {
            step.run();
        } catch (Throwable e) {
            // carry on turning off the rest
        }
    }

    // ----- what the device reports (the hooks) -----

    /** The app came to the foreground: the visit goes on (or another starts after 30 min) and the queue tries now. */
    void foreground() {
        run("foreground", () -> {
            if (visit.resume(System.currentTimeMillis())) analytics.forgetScreen();
            device.onDisk(visit::save);
            lanes.wake();
            settings.refresh();
            replays.changed();
            replays.foreground(true);
        });
    }

    /** The app went to the background: what is in memory goes to the device and is sent now, if possible. */
    void background() {
        run("background", () -> {
            visit.touch();
            logs.sayDropped();
            if (tracing != null) tracing.drawing.cancel();
            replays.foreground(false);
            device.onDisk(() -> {
                visit.save();
                lanes.persist();
            });
            lanes.wake();
        });
    }

    /** The app launch: {@code startMs} is the start-up time, when known (negative otherwise). */
    void appOpen(boolean cold, long startMs) {
        run("appOpen", () -> analytics.appOpen(cold, startMs));
    }

    /**
     * The error nobody handled, before the app closes: it goes to the queue, the queue goes to the device, and
     * the SDK waits up to 2 s for the first attempt to send it. What did not leave goes on the next launch.
     */
    void uncaught(Throwable error) {
        if (error == null) return;
        run("uncaught", () -> {
            capture.send(error, null, false, "UncaughtExceptionHandler");
            logs.sayDropped();
            device.onDisk(lanes::lastWords);
        });
    }

    /**
     * The app is closing with an error nobody handled. Android may hold the main thread for as long as the "keeps
     * stopping" dialog is on the screen, and that is not a hang.
     */
    void closing(boolean now) {
        closing = now;
    }

    /** The main thread blocked (the ANR watchdog): sent as an unhandled error, without closing the app. */
    void anr(Throwable error) {
        if (closing) return;
        run("anr", () -> capture.send(error, null, false, "ANR"));
    }

    // ----- the public calls -----

    // Every call, only with the SDK on: before init and after close, it does nothing.
    private void run(String name, Runnable body) {
        if (config != null) guard.run(name, body);
    }

    void log(String level, String message, Map<String, ?> fields) {
        run(level, () -> logs.write(level, message, fields));
    }

    String captureError(Throwable error, Map<String, ?> fields) {
        if (config == null) return null;
        return guard.call("captureError", null, () -> capture.send(error, fields, true, "generic"));
    }

    void identify(String id, Map<String, ?> traits) {
        run("identify", () -> {
            Person person = Person.of(id, traits);
            if (person == null) return;
            Person before = scope.identify(person);
            analytics.identify(person);
            if (!Person.sameFlags(before, person)) flags.reload();
        });
    }

    void track(String event, Map<String, ?> properties) {
        if (event == null || event.isEmpty()) return;
        run("track", () -> analytics.track(event, properties));
    }

    /** The screen the app says it is on. How long it took to appear is not known. */
    void screen(String name) {
        if (name == null || name.isEmpty()) return;
        run("screen", () -> count(Scope.path(name)));
    }

    /** The screen the SDK saw appear. */
    void appeared(String name) {
        run("screen", () -> {
            String path = Scope.path(name);
            count(path);
            if (tracing != null) tracing.drawing.named(path);
        });
    }

    private void count(String path) {
        scope.show(path);
        replays.screen();
        analytics.screen(path);
    }

    /** Do the {@code Activity}s count by themselves? */
    void countsScreens(boolean on) {
        countsScreens = on;
    }

    /** Hands the screens over to whoever knows what is inside each {@code Activity}. {@code false} if none is counted. */
    boolean onScreens(FitaBridge.ScreenHost host) {
        if (config == null || closed || !countsScreens) return false;
        screenHost = host;
        onClose(() -> screenHost = null);
        return true;
    }

    /** What to tell the host of the screens. */
    interface Tell {
        void to(FitaBridge.ScreenHost host);
    }

    /**
     * Tells the host of the screens, when there is one. {@code false} without one, or if it failed. {@code name}: the
     * screen that appeared, which an error carries from now on, even before the host decides which one to count.
     */
    boolean host(String name, Tell what) {
        FitaBridge.ScreenHost host = screenHost;
        if (host == null) return false;
        try {
            if (name != null) {
                run("screen", () -> {
                    scope.show(Scope.path(name));
                    replays.screen();
                });
            }
            what.to(host);
            return true;
        } catch (Throwable e) {
            return false; // never takes the app down
        }
    }

    boolean flag(String name, boolean fallback) {
        Flags f = flags;
        return f == null ? fallback : guard.call("flag", fallback, () -> f.on(name, fallback));
    }

    String variant(String name, String fallback) {
        Flags f = flags;
        return f == null ? fallback : guard.call("variant", fallback, () -> f.variant(name, fallback));
    }

    boolean ready(long timeoutMs) {
        Flags f = flags;
        return f != null && f.ready(timeoutMs);
    }

    void consent(boolean granted) {
        Config c = config;
        // in FitaBridge mode, Analytics belongs to the outer SDK
        if (c == null || c.hybrid) return;
        run("consent", () -> {
            if (!granted) {
                device.onDisk(() -> {
                    visit.withdraw();
                    flags.forget();
                });
                if (tracing != null) tracing.withdraw();
                replays.withdraw();
                return;
            }
            boolean[] now = new boolean[1];
            device.onDisk(() -> now[0] = visit.grant());
            settings.refresh();
            replays.changed();
            String screen = scope.screen();
            if (!now[0] || screen == null) return;
            // the screen the user is on counts: it appeared before the event was allowed to leave
            analytics.forgetScreen();
            analytics.screen(screen);
        });
    }

    // ----- the device's traces -----

    /** {@code null}: off in the code. How many go, Fita says. */
    Tracing tracing() {
        return tracing;
    }

    /** The app started, and the first drawing is over ({@link Tracing#started}). */
    void started(boolean cold, long from, long to, long now, Context app) {
        run("started", () -> tracing.started(cold, from, to, now, app));
    }

    /** Something brings a screen, since {@code from}. */
    void screenBegan(long from) {
        run("screenBegan", () -> {
            if (tracing != null && tracing.measures()) tracing.drawing.begin(from, scope.screen());
        });
    }

    /** The same, for what is inside an {@code Activity} that already appeared ({@link FitaBridge#screenBegan}). */
    void screenBegan(Activity activity, long from, int draws) {
        if (tracing == null || !FirstDraw.isLaidOut(activity)) return;
        screenBegan(from);
        watchDrawing(activity, draws);
    }

    /** Waits for the drawing of the screen that is on its way, if there is one. */
    void watchDrawing(Activity activity, int draws) {
        run("watchDrawing", () -> {
            Drawing.Wait wait = tracing == null ? null : tracing.drawing.watch();
            if (wait != null) FirstDraw.watch(activity, draws, now -> run("drawn", () -> tracing.drawing.drawn(wait, now)));
        });
    }

    /** A request is about to go out. {@code null}: nobody measures it. */
    FitaBridge.Call request(String method, String url) {
        Tracing t = config == null ? null : tracing;
        return t == null || !t.measures() ? null : guard.call("request", null, () -> t.request(method, url));
    }

    // ----- for the Fita packages that run on top of this one (FitaBridge) -----

    /**
     * Who the user is, the variants they saw and the screen, for the crash and the ANR to carry, without
     * sending any event.
     */
    void scope(String userId, Map<String, String> seen, String screenName) {
        run("scope", () -> {
            scope.replace(userId, seen, screenName);
            replays.screen();
        });
    }

    /** The outer SDK's visit. */
    void visit(String visitorId, String sessionId, long startedAt) {
        run("visit", () -> {
            visit.replace(visitorId, sessionId, startedAt);
            if (visitorId == null) replays.withdraw();
            settings.refresh();
            replays.changed();
        });
    }

    /** An error of the outer SDK's. */
    void failed(String message, String where) {
        run("failed", () -> replays.failedOutside(message, where));
    }

    /** Whoever takes the pictures of the session recording. */
    FitaBridge.ReplayLink onReplay(FitaBridge.ReplayListener listener) {
        if (config == null || closed) return null;
        return guard.call("replay", null, () -> {
            if (!replays.listen(listener)) return null;
            replays.screen();
            return replays;
        });
    }

    /** Would a log at this level leave? */
    boolean logs(String level) {
        Config c = config;
        Integer priority = Logs.LEVELS.get(level);
        return c != null && priority != null && priority >= c.minLevel;
    }

    /** The object an app logger is about to write in a text, without what never leaves. */
    Object clean(Object v) {
        Config c = config;
        if (c == null || v == null || !(v instanceof Map || v instanceof Iterable || v.getClass().isArray())) return v;
        return guard.call("clean", v, () -> Redact.redact(v, c.policy));
    }

    /** The folder of the crash records, or {@code null} with the SDK off or with nowhere to write. */
    File crashDir() {
        File dir = config != null ? Disk.sub(root, "native") : null;
        return dir != null && Disk.make(dir) ? dir : null;
    }

    /** Whoever wants to know, now and on each change, what a crash needs to carry. {@code false} with the SDK off. */
    boolean onScope(FitaBridge.ScopeListener listener) {
        if (config == null || closed) return false;
        onClose(() -> {
            scope.unlisten();
            listener.closed();
        });
        scope.listen(listener);
        return true;
    }

    /**
     * The crash from last time: it goes to the queue and to the device. {@code false} if the SDK is not on, and
     * then the record stays for the next launch.
     */
    boolean sendCrash(String id, Map<String, Object> exception, List<Map<String, Object>> images, double time,
            Map<String, Object> extra, String scopeJson) {
        if (config == null || closed) return false;
        guard.run("crash", () -> capture.sendNative(id, exception, images, time, extra, scopeJson));
        return true;
    }

    // ----- only the tests ask -----

    boolean isActive() {
        return config != null;
    }

    String visitor() {
        return visit.visitorId();
    }

    String session() {
        return visit.sessionId();
    }
}
