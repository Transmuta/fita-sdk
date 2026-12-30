package sh.fita.flutter;

/**
 * The rules of the app's start (docs/new-language.md, "The app's start"): which launch counts, when it began and when
 * it doesn't count. It knows nothing of Android: {@link FitaStartProvider} tells it what happened, always on the main
 * thread, in ms of a clock that never goes back.
 *
 * <ul>
 *   <li><b>cold:</b> the process was born to open a screen. From its birth to the first drawing of the content, once
 *       per process;
 *   <li><b>warm:</b> the process had already drawn the app, none of its activities was left, and one is created again.
 *       From that creation to the first drawing of its content;
 *   <li>everything else is no start: coming back to an activity that was still there, the recreation after a change of
 *       configuration, another activity on top, and the first activity of a process born for something else.
 * </ul>
 */
final class Starts {
    /** Past these, something else was in the way. */
    static final long MAX_COLD_MS = 60_000;
    static final long MAX_WARM_MS = 10_000;
    /** Between the end of the app's onCreate and its first activity: past this, the process was born for something else. */
    static final long MAX_GAP_MS = 2_000;

    interface Listener {
        void ended(boolean cold, long from, long to);
    }

    private enum Kind { NONE, COLD, WARM }

    private final long born;
    private final boolean bornForScreen;
    private final Listener listener;

    private long ready = -1;
    private boolean anyCreated;
    private boolean drawnOnce;
    private int alive;
    private int visible;
    // an activity went away to come back with another configuration
    private boolean recreating;

    // what is being measured
    private Kind kind = Kind.NONE;
    private long from;
    private boolean shown;
    // the first content of the app on the screen was Flutter's
    private boolean flutterFirst;
    private long emptySince;

    /** {@code bornForScreen}: the process had the importance of a screen when it was born. */
    Starts(long born, boolean bornForScreen, Listener listener) {
        this.born = born;
        this.bornForScreen = bornForScreen;
        this.listener = listener;
    }

    /** The app's onCreate is over: the main thread got to its first message. */
    void ready(long now) {
        if (ready < 0) ready = now;
    }

    void created(long now) {
        boolean first = !anyCreated;
        boolean alone = alive == 0;
        boolean recreated = recreating;
        anyCreated = true;
        recreating = false;
        alive++;
        if (recreated) return;
        if (kind != Kind.NONE) {
            // an activity that only forwarded to this one, without ever being shown, is part of the same start
            if (!shown && (!alone || now - emptySince <= MAX_GAP_MS)) return;
            // the person was already looking at another screen: the end no longer says how long the app took
            kind = Kind.NONE;
        }
        if (!alone) return;
        if (first) {
            if (bornForScreen && (ready < 0 || now - ready <= MAX_GAP_MS)) begin(Kind.COLD, born);
        } else if (drawnOnce) {
            begin(Kind.WARM, now);
        }
    }

    private void begin(Kind what, long at) {
        kind = what;
        from = at;
        shown = false;
        flutterFirst = false;
    }

    void started() {
        visible++;
    }

    void resumed() {
        shown = true;
    }

    /** {@code changing}: the activity goes away because the configuration changed, and comes back. */
    void stopped(boolean changing) {
        if (visible > 0) visible--;
        // the person left before the first drawing
        if (visible == 0 && !changing) kind = Kind.NONE;
    }

    void destroyed(long now, boolean changing) {
        if (alive > 0) alive--;
        if (changing) recreating = true;
        if (alive == 0) emptySince = now;
    }

    /** Whether what is first on the screen still matters. */
    boolean isMeasuring() {
        return kind != Kind.NONE;
    }

    /**
     * The first content of a resumed activity is about to be drawn. When it is not Flutter's, the person is looking at
     * another screen of the app, and Flutter's, however soon it comes, is not the end of the start.
     */
    void content(boolean isFlutter) {
        if (flutterFirst) return;
        if (isFlutter) flutterFirst = true;
        else kind = Kind.NONE;
    }

    /** The app was already on the screen when the SDK began to look: there is no telling when that was. */
    void drawnBefore() {
        drawnOnce = true;
        kind = Kind.NONE;
    }

    /** Flutter has a frame, and the window that shows it is about to be drawn: whatever comes next, the app has been drawn. */
    void appeared() {
        drawnOnce = true;
    }

    /** The first drawing with the app's content is over. */
    void drawn(long now) {
        drawnOnce = true;
        Kind ended = kind;
        kind = Kind.NONE;
        // without having seen what came first, there is no telling
        if (ended == Kind.NONE || !flutterFirst) return;
        long ms = now - from;
        if (ms >= 0 && ms <= (ended == Kind.COLD ? MAX_COLD_MS : MAX_WARM_MS)) listener.ended(ended == Kind.COLD, from, now);
    }
}
