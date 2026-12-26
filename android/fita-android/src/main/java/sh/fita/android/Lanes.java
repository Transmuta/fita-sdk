package sh.fita.android;

import java.io.File;
import java.util.List;
import java.util.Map;

/**
 * The three send queues ({@link Lane}), each with its own folder, address, header and body, and what is done
 * with all of them together. They are separate so that one does not delay another: with the logs rejected,
 * errors keep going.
 */
final class Lanes {
    /** How long the error that closes the app waits for the first attempt to send it. */
    static final long CRASH_WAIT_MS = 2000;

    /** How many errors go at once from a device ({@code contract/sending.json}). */
    static final int ERRORS_AT_ONCE = 4;

    private static final int MB = 1024 * 1024;

    final Lane errors;
    final Lane logs;
    final Lane events;
    private final Lane[] all;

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
        all = new Lane[] {errors, logs, events};
    }

    // what: the name of the data in the warnings
    private Lane lane(String name, String what, File root, Lane.Limits limits, Lane.Joiner joiner, String url, Map<String, String> headers) {
        return new Lane(name, new LaneDir(Disk.sub(root, name)), limits, joiner,
                body -> transport.send(url, headers, body), new Warnings(what, guard), device);
    }

    /** What the app gets to know, in Logcat, about what did not leave. */
    private static final class Warnings implements Lane.Watcher {
        private final String what;
        private final Guard guard;

        Warnings(String what, Guard guard) {
            this.what = what;
            this.guard = guard;
        }

        @Override
        public void refused(int status, String code) {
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
        int size = 2 + Math.max(0, items.size() - 1);
        for (byte[] i : items) size += i.length;
        byte[] out = new byte[size];
        int p = 0;
        out[p++] = '[';
        for (int k = 0; k < items.size(); k++) {
            if (k > 0) out[p++] = ',';
            byte[] item = items.get(k);
            System.arraycopy(item, 0, out, p, item.length);
            p += item.length;
        }
        out[p] = ']';
        return out;
    }

    /** Starts all three, which begin with what was left on the device from last time. */
    void start() {
        for (Lane lane : all) lane.start();
    }

    /** Tries to send everything now. */
    void wake() {
        for (Lane lane : all) lane.wake();
    }

    /** Saves on the device, now, what is in memory. */
    void persist() {
        for (Lane lane : all) lane.persistNow();
    }

    /**
     * The app is about to close because of an error that is already in the queue: saves everything on the
     * device, and waits up to 2 s for the first attempt to send the error.
     */
    void lastWords() {
        logs.persistNow();
        events.persistNow();
        errors.sendSoon(Clock.after(CRASH_WAIT_MS));
    }

    /** Sends everything and waits, with a single deadline. {@code true} if everything left. */
    boolean flush(long timeoutMs) {
        long deadline = Clock.after(timeoutMs);
        boolean ok = true;
        for (Lane lane : all) ok &= lane.flush(deadline);
        return ok;
    }

    /** None accepts anything else, and what did not leave stays on the device. */
    void close() {
        for (Lane lane : all) lane.close();
    }
}
