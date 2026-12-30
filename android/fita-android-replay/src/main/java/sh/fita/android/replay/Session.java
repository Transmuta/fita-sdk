package sh.fita.android.replay;

import android.app.Activity;
import android.app.Application;
import android.view.Window;
import java.util.List;
import java.util.Map;
import sh.fita.android.FitaBridge;

/** The recording while the app is open: what the SDK says goes to the {@link Recorder}, and the {@link Camera} is on only when there is something to record. */
final class Session implements FitaBridge.ReplayListener {
    private final Application app;
    private volatile Recorder recorder;
    private volatile Camera camera;
    private volatile Inbox inbox;
    private volatile String first = ""; // the screen and the visit may come before the rest is ready
    private volatile Runnable firstVisit;

    Session(Application app) {
        this.app = app;
    }

    void start(FitaBridge.ReplayLink link, List<String> ignored) {
        Recorder r = new Recorder(link, this::later, Wanted.patterns(ignored));
        Camera c = new Camera(app, r, FitaReplay.chosen(), FitaReplay.slop(app), () -> {
            r.stop();
            link.warn("weight", "the session recording weighed too much on this device, and stopped for this visit.");
        });
        recorder = r;
        inbox = new Inbox(what -> c.worker().post(what));
        camera = c;
        app.registerActivityLifecycleCallbacks(c.windows());
        if (!first.isEmpty()) screen(first);
        Runnable visit = firstVisit;
        if (visit != null) visit.run();
    }

    private void turn() {
        Camera c = camera;
        if (c != null) c.turn();
    }

    private void later(long millis) {
        Camera c = camera;
        if (c != null) c.worker().postDelayed(() -> recorder.tick(System.currentTimeMillis()), millis);
    }

    void show(Activity activity) {
        Camera c = camera;
        if (c != null) c.windows().show(activity);
    }

    void follow(Window window) {
        Camera c = camera;
        if (c != null) c.follow(window);
    }

    @Override
    public void visit(String visitorId, String sessionId, long startedAt, Map<String, Object> wanted) {
        Inbox in = inbox;
        firstVisit = () -> visit(visitorId, sessionId, startedAt, wanted);
        if (in == null) return;
        turn(); // before the rest: a picture on its way is of the visit that ends
        Runnable what = () -> recorder.visit(visitorId, sessionId, startedAt, wanted, Math.random());
        if (visitorId == null) in.now(what); // nothing stays, not even for a while
        else in.add(what);
    }

    @Override
    public void screen(String path) {
        first = path;
        Inbox in = inbox;
        if (in == null) return;
        long now = System.currentTimeMillis();
        turn(); // before the rest: a picture on its way is of the screen that goes
        in.add(() -> recorder.screen(path, now));
    }

    @Override
    public void error(String message, String where) {
        Inbox in = inbox;
        long now = System.currentTimeMillis();
        if (in != null) in.now(() -> recorder.error(message, where, now));
    }

    @Override
    public void foreground(boolean now) {
        Inbox in = inbox;
        if (in != null && !now) in.now(() -> recorder.close());
    }

    @Override
    public void closed() {
        Camera c = camera;
        Inbox in = inbox;
        camera = null;
        inbox = null;
        FitaReplay.ended(this);
        if (in != null) in.now(() -> recorder.close());
        if (c == null) return;
        FitaReplay.onMain(() -> {
            app.unregisterActivityLifecycleCallbacks(c.windows());
            c.close();
        });
    }
}
