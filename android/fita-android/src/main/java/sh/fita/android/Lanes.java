package sh.fita.android;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * The send queues ({@link Lane}), each with its own folder, address, header and body, and what is done with all
 * of them together. They are separate so that one does not delay another: with the logs rejected, errors keep
 * going. The spans' one is closed, and what is on the device is not even read, until Fita says that it wants them.
 */
final class Lanes {
    /** How long the error that closes the app waits for the first attempt to send it. */
    static final long CRASH_WAIT_MS = 2000;

    /** How many errors go at once from a device ({@code contract/sending.json}). */
    static final int ERRORS_AT_ONCE = 4;

    private static final int MB = 1024 * 1024;
    /** What the spans take, apart from the app's {@code bufferBytes}: they never take the place of an error. */
    private static final int SPANS_BYTES = MB / 2;
    /** What the recording may take in memory; on the device, what the app's {@code bufferBytes} has left. */
    private static final int REPLAYS_BYTES = MB;
    /** At most 20 of the recording's chunks in a minute, from what was kept offline ({@code contract/device_replay.json}). */
    private static final int REPLAYS_GAP_MS = 3000;
    /** They are in no hurry. */
    private static final int SPANS_MS = 5000;
    /** So that what is around the spans always fits in Fita's 64 KB, with 60 KB of them. */
    private static final int MAX_RESOURCE = 300;

    final Lane errors;
    final Lane logs;
    final Lane events;
    private final Lane spans;
    private final Lane replays;
    private final Lane[] all;
    private volatile boolean replaysOpen;
    private volatile boolean wifiOnly;
    private volatile Runnable replaysRefused = () -> {};
    private volatile boolean spansOpen;
    private volatile Runnable spansRefused = () -> {};

    private final Transport transport;
    private final Guard guard;
    private final Device device;

    /** {@code root}: the SDK's folder on the device, or {@code null}. */
    Lanes(Config c, File root, Transport transport, Guard guard, Device device) {
        this.transport = transport;
        this.guard = guard;
        this.device = device;
        Map<String, String> bearer = Transport.bearer(c.key);
        long buffer = c.bufferBytes;
        // an error goes alone and right away, and logs and events, together: what the app asked in batch, up to what
        // Fita takes in a request with the public key. Error by error, a burst would take longer than the app lives.
        errors = lane("errors", "errors", root, new Lane.Limits(1, MB, MB, buffer / 5, 0, ERRORS_AT_ONCE), items -> items.get(0),
                c.host + "/api/1/envelope/", Transport.sentry(c.key));
        logs = lane("logs", "logs", root, new Lane.Limits(c.batch.items, c.batch.bytes, MB, buffer * 3 / 5, c.batch.intervalMs, 1), Lanes::array,
                c.host + "/v1/logs", bearer);
        events = lane("events", "events", root, new Lane.Limits(c.batch.items, c.batch.bytes, MB / 2, buffer / 5, c.batch.intervalMs, 1), Lanes::array,
                c.host + "/v1/events", bearer);
        byte[] before = resource(c).getBytes(StandardCharsets.UTF_8);
        spans = lane("spans", "traces", root,
                new Lane.Limits(c.batch.items, c.batch.bytes, SPANS_BYTES / 2, SPANS_BYTES, Math.max(c.batch.intervalMs, SPANS_MS), 1),
                items -> joined(before, items, "]}]}]}".getBytes(StandardCharsets.UTF_8)), c.host + "/v1/traces", bearer);
        replays = new Lane("replay", new LaneDir(Disk.sub(root, "replay")), new Lane.Limits(1, MB, REPLAYS_BYTES, buffer, 0, 1),
                items -> items.get(0), body -> wifiOnly && !device.isOnWifi() ? Transport.RETRY : transport.send(c.host + "/v1/replay", bearer, body),
                new Refusals(), device);
        replays.after(errors, logs, events);
        replays.slowly(REPLAYS_GAP_MS);
        all = new Lane[] {errors, logs, events};
    }

    /** The beginning of the spans' request: the app, up to where they go ({@code envelope} in {@code contract/device_spans.json}). */
    private static String resource(Config c) {
        Map<String, Object> app = new LinkedHashMap<>();
        app.put("fita.device", "app");
        app.put("service.name", Text.cut(c.service, MAX_RESOURCE));
        if (c.release != null) app.put("service.version", Text.cut(c.release, MAX_RESOURCE));
        app.put("deployment.environment.name", Text.cut(c.env, MAX_RESOURCE));
        app.put("os.name", "Android");
        return "{\"resourceSpans\":[{\"resource\":{\"attributes\":" + Json.write(Span.pairs(app)) + "},\"scopeSpans\":[{\"spans\":[";
    }

    // what: the name of the data in the warnings
    private Lane lane(String name, String what, File root, Lane.Limits limits, Lane.Joiner joiner, String url, Map<String, String> headers) {
        return new Lane(name, new LaneDir(Disk.sub(root, name)), limits, joiner,
                body -> transport.send(url, headers, body), new Warnings(what, guard), device);
    }

    // ----- the spans -----

    /** What to do when the project does not take them. */
    void onSpansRefused(Runnable what) {
        spansRefused = what;
    }

    /** Fita wants them: the ones that were not sent last time go too. */
    void openSpans() {
        if (spansOpen) return;
        spansOpen = true;
        spans.start();
    }

    /** Fita does not want them: none stays on the device. */
    void closeSpans() {
        spansOpen = false;
        dropSpans();
    }

    /** Throws away the ones that did not leave, also from the device. */
    void dropSpans() {
        spans.clear();
    }

    void sendSpan(Outbox outbox, Span span, Tracer.Ids ids) {
        outbox.send(spans, "span", span.data(), span.error ? 3 : 1, clean -> span.otlp(clean, ids.trace, ids.span));
    }

    // ----- the session recording -----

    /** What to do when Fita does not take it. */
    void onReplaysRefused(Runnable what) {
        replaysRefused = what;
    }

    /** There is something to record. {@code onWifi}: what is ready waits on the device for Wi-Fi. */
    void openReplays(boolean onWifi) {
        wifiOnly = onWifi;
        if (replaysOpen) return;
        replaysOpen = true;
        replays.start();
    }

    /** Throws away what did not leave, also from the device. */
    void dropReplays() {
        replays.clear();
    }

    void sendReplay(byte[] chunk) {
        if (replaysOpen) replays.push(chunk, 1);
    }

    /** The answers of the recording ({@code answers} in {@code contract/device_replay.json}). */
    private final class Refusals implements Lane.Watcher {
        @Override
        public void refused(int status, String code) {
            // a chunk that Fita did not understand, or of a screen that it does not record, is only thrown away
            if (status == 400 || status == 413 || "replay_page_off".equals(code)) return;
            if (!"replay_off".equals(code)) {
                guard.warn("refused:replay:" + status, "the session recording was rejected (" + status + " " + code + "), and stops until the app opens again.");
            }
            replaysRefused.run();
        }

        @Override
        public void dropped(int count) {
            // the oldest go when the device has no more room for them: it is what is expected offline
        }
    }

    /** What the app gets to know, in Logcat, about what did not leave. */
    private final class Warnings implements Lane.Watcher {
        private final String what;
        private final Guard guard;

        Warnings(String what, Guard guard) {
            this.what = what;
            this.guard = guard;
        }

        @Override
        public void refused(int status, String code) {
            if (status == 403 && "traces".equals(what)) {
                spansRefused.run();
                if ("public_key".equals(code)) return; // turned off in Fita: that is no mistake of the app's
            }
            String hint;
            if (status == 401) {
                hint = "the key was rejected; check the project's public key";
            } else if (status == 403) {
                hint = "rejected (" + code + "): the plan does not include the product, the workspace is suspended, or the project "
                        + "does not accept logs from the app (in the project's settings)";
            } else if (Transport.REDIRECT.equals(code)) {
                hint = "the host answered with a redirect (" + status + "), which the SDK does not follow; check the host";
            } else {
                hint = "rejected (" + status + " " + code + ")";
            }
            guard.warn("refused:" + what + ":" + status, what + ": " + hint + ". What was rejected is not sent again.");
        }

        @Override
        public void dropped(int count) {
            guard.warn("dropped:" + what, "the " + what + " queue is full (offline for a long time?): " + count
                    + " items thrown away, the lowest level first.");
        }
    }

    // the items are already in JSON: the list is just the bytes joined, without going through text
    private static byte[] array(List<byte[]> items) {
        return joined(new byte[] {'['}, items, new byte[] {']'});
    }

    private static byte[] joined(byte[] before, List<byte[]> items, byte[] after) {
        int size = before.length + after.length + items.size();
        for (byte[] i : items) size += i.length;
        ByteArrayOutputStream out = new ByteArrayOutputStream(size);
        out.write(before, 0, before.length);
        for (int k = 0; k < items.size(); k++) {
            if (k > 0) out.write(',');
            out.write(items.get(k), 0, items.get(k).length);
        }
        out.write(after, 0, after.length);
        return out.toByteArray();
    }

    /** Starts them, except the one of the spans. They begin with what was left on the device from last time. */
    void start() {
        for (Lane lane : all) lane.start();
    }

    /** Tries to send everything now. */
    void wake() {
        for (Lane lane : all) lane.wake();
        if (spansOpen) spans.wake();
        if (replaysOpen) replays.wake();
    }

    /** Saves on the device, now, what is in memory. */
    void persist() {
        for (Lane lane : all) lane.persistNow();
        if (spansOpen) spans.persistNow();
        if (replaysOpen) replays.persistNow();
    }

    /**
     * The app is about to close because of an error that is already in the queue: saves everything on the
     * device, and waits up to 2 s for the first attempt to send the error.
     */
    void lastWords() {
        logs.persistNow();
        events.persistNow();
        if (spansOpen) spans.persistNow();
        if (replaysOpen) replays.persistNow();
        errors.sendSoon(Clock.after(CRASH_WAIT_MS));
    }

    /** Sends everything and waits until {@code deadline} (on the {@code System.nanoTime} clock). {@code true} if everything left. */
    boolean flush(long deadline) {
        boolean ok = true;
        for (Lane lane : all) ok &= lane.flush(deadline);
        if (spansOpen) ok &= spans.flush(deadline);
        return ok;
    }

    /** None accepts anything else, and what did not leave stays on the device. */
    void close() {
        for (Lane lane : all) lane.close();
        if (spansOpen) spans.close();
        if (replaysOpen) replays.close();
    }
}
