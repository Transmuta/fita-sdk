package sh.fita.android.replay;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Deque;
import java.util.Iterator;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;
import sh.fita.android.FitaBridge;

/**
 * One visit being recorded, cut into chunks ({@code contract/device_replay.json}). It decides once per visit: all of it
 * goes, or it waits in memory, the last minute only, for an error, or nothing is kept at all.
 *
 * <p>Whoever calls holds no thread for long: the pictures arrive ready. All of it is under one lock.
 */
final class Recorder {
    /** What to do in a while, by whoever has a thread for it. */
    interface Alarm {
        void in(long millis);
    }

    static final long CHUNK_MS = 10_000;
    private static final int CHUNK_BYTES = 128 * 1024;
    private static final int MAX_FRAMES = 60;
    private static final int MAX_NUMBER = 1999;
    private static final long VISIT_MS = 60 * 60_000L;
    private static final int PER_MINUTE = 28; // Fita takes 30
    private static final long HELD_MS = 60_000;
    private static final int HELD_BYTES = 1024 * 1024;
    /** A picture this close to a screen that is never recorded may already be of it. */
    private static final long NEAR_MS = 1000;
    private static final int RAGE_POINTS = 30;
    private static final int MAX_EARLY = 20;

    private static final String ALL = "all";
    private static final String ON_ERROR = "on_error";
    private static final String NONE = "none";

    private static final class Chunk {
        final List<Map<String, Object>> events = new ArrayList<>();
        final int view;
        final String path;
        final long began;
        long ended;
        int bytes;
        int frames;
        boolean saysScreen;

        Chunk(int view, String path, long began) {
            this.view = view;
            this.path = path;
            this.began = began;
        }
    }

    private static final class Touch {
        final long at;
        final int x;
        final int y;

        Touch(long at, int x, int y) {
            this.at = at;
            this.x = x;
            this.y = y;
        }
    }

    private final FitaBridge.ReplayLink link;
    private final Alarm alarm;
    private final List<Pattern> ignoredByCode;

    private Wanted wanted;
    private String mode = NONE;
    private String visitor;
    private String session;
    private long startedAt;
    private int seq;
    private int view = -1;
    private String path;
    private boolean isRecorded;
    private long notBefore; // the picture of a screen that is never recorded may still be on its way out
    private Chunk open;
    private boolean opened; // did this view have its first chunk?
    private String picture; // the last one, for a chunk that has to begin with it
    private int width;
    private int height;
    private final Deque<Chunk> held = new ArrayDeque<>();
    private final Deque<Long> sent = new ArrayDeque<>();
    private final List<Map<String, Object>> early = new ArrayList<>();
    private final Deque<Touch> touches = new ArrayDeque<>();

    Recorder(FitaBridge.ReplayLink link, Alarm alarm, List<Pattern> ignoredByCode) {
        this.link = link;
        this.alarm = alarm;
        this.ignoredByCode = ignoredByCode;
    }

    /** The visit may be another, or nothing may be recorded anymore ({@code nextVisitor} is {@code null}). */
    synchronized void visit(String nextVisitor, String nextSession, long started, Map<String, Object> replay, double draw) {
        if (nextVisitor == null) {
            forget();
            session = null;
            return;
        }
        if (nextSession.equals(session)) return; // a change in Fita is for the next visit
        close();
        forget();
        visitor = nextVisitor;
        session = nextSession;
        startedAt = started;
        wanted = Wanted.read(replay);
        seq = 0;
        view = -1;
        if (wanted == null) return;
        Map<String, Object> last = link.saved();
        if (nextSession.equals(last.get("session"))) {
            seq = number(last.get("seq"));
            view = number(last.get("view"));
            mode = ALL.equals(last.get("mode")) || ON_ERROR.equals(last.get("mode")) ? (String) last.get("mode") : NONE;
        } else {
            mode = draw < wanted.sampleRate ? ALL : wanted.onError >= 1 || (draw - wanted.sampleRate) / (1 - wanted.sampleRate) < wanted.onError ? ON_ERROR : NONE;
        }
        save();
        if (!mode.equals(NONE)) link.open(wanted.wifiOnly);
        if (path != null) enter(path);
    }

    private static int number(Object value) {
        return value instanceof Number ? ((Number) value).intValue() : 0;
    }

    private void save() {
        link.save(Events.map("session", session, "seq", seq, "view", view, "mode", mode));
    }

    /** Nothing of the visit stays. */
    private void forget() {
        mode = NONE;
        open = null;
        opened = false;
        picture = null;
        held.clear();
        early.clear();
        touches.clear();
    }

    /** Is a picture of the screen of any use now? */
    synchronized boolean isOn(long now) {
        return !mode.equals(NONE) && isRecorded && now >= notBefore && now - startedAt < VISIT_MS && seq <= MAX_NUMBER && view <= MAX_NUMBER;
    }

    /** The recording ends here for this visit: it was too much for the device. */
    synchronized void stop() {
        close();
        forget();
        if (session != null) save();
    }

    /** The screen in front. */
    synchronized void screen(String next, long now) {
        if (next.isEmpty() || next.equals(path)) return;
        boolean was = path == null || isRecorded;
        path = next;
        boolean will = !mode.equals(NONE) && isAllowed(next);
        if (was && !will) trim(now - NEAR_MS);
        close();
        if (!was && will) notBefore = now + NEAR_MS;
        enter(next);
    }

    private void enter(String next) {
        if (mode.equals(NONE)) return;
        view++;
        isRecorded = isAllowed(next);
        opened = false;
        picture = null;
        early.clear();
        touches.clear();
    }

    private boolean isAllowed(String screen) {
        return wanted.has(screen) && !Wanted.matches(ignoredByCode, screen);
    }

    // what happened after `from` was already of the next screen
    private void trim(long from) {
        if (open == null) return;
        for (Iterator<Map<String, Object>> it = open.events.iterator(); it.hasNext(); ) if ((Long) it.next().get("timestamp") > from) it.remove();
        // without the page there is nothing to swap the picture of
        if (open.events.isEmpty() || (open.events.size() < 3 && !opened)) open = null;
    }

    /** Is there no picture yet of this screen? Then one goes even if it is like the last one. */
    synchronized boolean isBlank() {
        return !opened;
    }

    /** One more picture, as a {@code data:} address, of a screen with this size in dp. */
    synchronized void frame(String next, int w, int h, long at) {
        if (!isOn(at)) return;
        boolean turned = picture != null && (w != width || h != height);
        if (turned) close();
        boolean first = !opened;
        width = w;
        height = h;
        if (first || turned) {
            Chunk c = chunk(at);
            page(c, next, at);
            if (first) {
                c.events.add(Events.screen(at + 2, path));
                c.saysScreen = true;
                for (Map<String, Object> e : early) {
                    e.put("timestamp", Math.max((Long) e.get("timestamp"), at + 2));
                    c.events.add(e);
                }
                early.clear();
            }
            opened = true;
        } else {
            chunk(at).events.add(Events.frame(at, next));
        }
        picture = next;
        Chunk c = chunk(at);
        c.bytes += next.length() * 3 / 4;
        c.frames++;
        if (c.bytes >= CHUNK_BYTES || c.frames >= MAX_FRAMES) close();
    }

    private void page(Chunk c, String image, long at) {
        c.events.add(Events.size(at, width, height));
        c.events.add(Events.snapshot(at + 1, image));
    }

    // what waits for an error may lose its beginning: there, each chunk begins with the page
    private Chunk chunk(long at) {
        if (open != null && at - open.began >= CHUNK_MS) close();
        if (open == null) {
            open = new Chunk(view, path, at);
            alarm.in(CHUNK_MS);
            if (mode.equals(ON_ERROR) && opened && picture != null) {
                page(open, picture, at);
                open.bytes = picture.length() * 3 / 4;
            }
        }
        return open;
    }

    /** Closes the chunk that is past its time. */
    synchronized void tick(long now) {
        if (open == null) return;
        long left = open.began + CHUNK_MS - now;
        if (left <= 0) close();
        else alarm.in(left);
    }

    /** The finger came down here and up again, in dp. */
    synchronized void touch(int x, int y, int w, int h, long at) {
        if (!isOn(at)) return;
        while (!touches.isEmpty() && at - touches.peekFirst().at > 1000) touches.removeFirst();
        int times = 1;
        for (Touch t : touches) if (Math.hypot(t.x - x, t.y - y) <= RAGE_POINTS) times++;
        touches.addLast(new Touch(at, x, y));
        happened(Events.touch(at, x, y, w, h, times), at);
    }

    private void happened(Map<String, Object> event, long at) {
        if (opened) chunk(at).events.add(event);
        else if (early.size() < MAX_EARLY) early.add(event);
    }

    /** An error is on its way to Fita: it closes the chunk, and what waited for one goes. */
    synchronized void error(String message, String where, long at) {
        if (mode.equals(NONE)) return;
        if (isOn(at)) happened(Events.error(at, message, where), at);
        close();
        if (!mode.equals(ON_ERROR)) return;
        mode = ALL;
        int last = -1;
        for (Chunk c : held) {
            // the one that said which screen it is may have been let go
            if (c.view != last && !c.saysScreen) c.events.add(2, Events.screen(c.began + 2, c.path));
            last = c.view;
            send(c);
        }
        held.clear();
        save();
    }

    /** What there is goes to the queue. */
    synchronized void close() {
        Chunk c = open;
        open = null;
        if (c == null || c.events.isEmpty()) return;
        c.ended = (Long) c.events.get(c.events.size() - 1).get("timestamp");
        if (mode.equals(ALL)) {
            send(c);
            save();
            return;
        }
        held.addLast(c);
        int bytes = 0;
        for (Chunk each : held) bytes += each.bytes;
        while (held.size() > 1 && (c.ended - held.peekFirst().ended > HELD_MS || bytes > HELD_BYTES)) bytes -= held.removeFirst().bytes;
    }

    private void send(Chunk c) {
        while (!sent.isEmpty() && c.ended - sent.peekFirst() > 60_000) sent.removeFirst();
        if (seq > MAX_NUMBER || c.view > MAX_NUMBER) return;
        if (sent.size() >= PER_MINUTE) {
            // it is lost, maybe with the page of its screen: what comes next begins with a new one
            if (c.view == view) opened = false;
            return;
        }
        sent.addLast(c.ended);
        link.send(Events.map("session_id", session, "visitor_id", visitor, "person_id", link.personId(), "env", link.env(), "device", "app",
                "os", "Android", "seq", seq++, "view", c.view, "started_at", startedAt, "path", c.path, "events", c.events));
    }

    /** Only the tests ask. */
    synchronized List<Object> waiting() {
        return held.isEmpty() ? Collections.emptyList() : new ArrayList<Object>(held);
    }
}
