package sh.fita.android;

import android.content.Context;
import java.util.Map;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * The device's traces, put together: what is measured in the app (its start, the screens and the requests), who decides
 * what goes ({@link Tracer}) and what Fita says about how much ({@link AppSettings}). Off in Fita, which is the default,
 * nothing is measured.
 *
 * <p>Whoever ends something only takes note of when: the span is built, cleaned and written on another thread.
 */
final class Tracing implements AppSettings.Listener {
    private final Guard guard;
    private final Device device;
    private final Outbox outbox;
    private final Lanes lanes;
    private final Scope scope;
    private final Visit visit;
    private final Tracer tracer;
    private final AppSettings settings;
    private final Worker worker;
    /** Only on the main thread. */
    final Drawing drawing = new Drawing(this::screen);

    Tracing(AppSettings settings, Guard guard, Device device, Outbox outbox, Lanes lanes, Scope scope, Visit visit) {
        this.guard = guard;
        this.device = device;
        this.outbox = outbox;
        this.lanes = lanes;
        this.scope = scope;
        this.visit = visit;
        tracer = new Tracer(visit, this::send);
        this.settings = settings;
        worker = new Worker("fita-traces", device);
        lanes.onSpansRefused(this::refused);
    }

    boolean measures() {
        return tracer.measures();
    }

    /** The user said no: what waited to be sent leaves the device. */
    void withdraw() {
        device.onDisk(lanes::dropSpans); // on the thread of whoever called
        later(() -> {
            tracer.drop();
            lanes.dropSpans(); // one that was being written
        });
    }

    // ----- what happens in the app -----

    /** The app started, in ms of {@code SystemClock.elapsedRealtime}. {@code app}: to ask the system why. */
    void started(boolean cold, long from, long to, long now, Context app) {
        if (!measures()) return;
        long at = System.currentTimeMillis() - (now - from);
        String session = visit.sessionId();
        later(() -> {
            if (cold && FitaStartProvider.startedForSomethingElse(app)) return;
            tracer.finish(new Tracer.Ids(), Span.start(cold, at, nanos(to - from), session));
        });
    }

    private void screen(String name, long from, long to) {
        if (!measures()) return;
        long at = System.currentTimeMillis() - (to - from);
        String session = visit.sessionId();
        later(() -> tracer.finish(new Tracer.Ids(), Span.screen(name, at, nanos(to - from), session)));
    }

    private static long nanos(long millis) {
        return millis * 1_000_000;
    }

    /** A request is about to go out. */
    FitaBridge.Call request(String method, String url) {
        return new Request(method, url);
    }

    private final class Request implements FitaBridge.Call {
        private final Tracer.Ids ids = new Tracer.Ids();
        private final String screen = scope.screen();
        private final long at = System.currentTimeMillis();
        private final long from = System.nanoTime();
        private final String method;
        private final String url;
        private final AtomicBoolean ended = new AtomicBoolean();

        Request(String method, String url) {
            this.method = method;
            this.url = url;
        }

        @Override
        public String traceparent() {
            return "00-" + ids.trace + "-" + ids.span + "-01";
        }

        @Override
        public void answered(int status) {
            end(status, null, false);
        }

        @Override
        public void failed(Throwable error, boolean aborted) {
            end(0, error, aborted);
        }

        private void end(int status, Throwable error, boolean aborted) {
            long took = System.nanoTime() - from;
            if (!ended.compareAndSet(false, true) || !measures()) return;
            guard.run("request", () -> {
                // now, and not later: the network may be back by then
                String failure = status > 0 ? null : aborted ? Failure.ABORT : Failure.of(error, device);
                String session = visit.sessionId();
                later(() -> tracer.finish(ids, Span.request(method, url, screen, status, failure, at, took, session)));
            });
        }
    }

    // ----- sending -----

    private void later(Runnable what) {
        worker.run(() -> guard.run("traces", what));
    }

    private void send(Tracer.Ids ids, Span span) {
        lanes.sendSpan(outbox, span, ids);
        settings.refresh(); // an answer past its 5 minutes is asked for again
    }

    // ----- what Fita says -----

    @Override
    public boolean isWanted() {
        return visit.consented();
    }

    @Override
    public void answered(Map<?, ?> answer) {
        double rate = AppSettings.rate(AppSettings.part(answer, "traces").get("sample_rate"));
        later(() -> {
            if (rate > 0) lanes.openSpans();
            else lanes.closeSpans();
            tracer.rate(rate);
        });
    }

    @Override
    public void refused() {
        tracer.stop();
        later(() -> {
            tracer.drop();
            lanes.closeSpans();
        });
    }

    /** What already happened gets to the queue, or {@code deadline} does. */
    void settle(long deadline) {
        worker.settle(deadline);
    }

    void close() {
        tracer.stop();
        worker.close();
    }
}
