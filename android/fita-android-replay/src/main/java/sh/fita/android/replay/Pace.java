package sh.fita.android.replay;

import java.util.Arrays;

/**
 * How often to take a picture: one per second, and fewer when that weighs on the device. What it costs is measured here,
 * on this device and with this app's screens; past a limit, the recording stops by itself.
 */
final class Pace {
    static final long USUAL_MS = 1000;
    static final long SLOWEST_MS = 6000;
    private static final long CALM_MS = 3000;
    /**
     * Of the main thread, 4 ms in each second; of the other one, 17 ms. What is not counted here (storing, packing and
     * sending) takes about as much again: on a real phone, it all came to 23 ms.
     */
    private static final int MAIN_SHARE = 250;
    private static final int WORK_SHARE = 60;
    private static final double MAIN_LIMIT_MS = 25;
    private static final double WORK_LIMIT_MS = 200;
    private static final int ENOUGH = 5; // the first ones, with the code still cold, say little

    private double main;
    private double work;
    private final double[] lately = new double[ENOUGH]; // of the main thread, the last ones
    private int pictures;
    private int over; // in a row
    private boolean calm;
    private boolean paused;

    /** What one picture took, in ms of the main thread and of the other. */
    synchronized void took(double onMain, double onWork) {
        if (pictures++ == 0) return; // the first one also pays for loading the code
        lately[(pictures - 2) % ENOUGH] = onMain;
        double part = pictures < ENOUGH ? 1.0 / (pictures - 1) : 0.2;
        // the thread may have waited for something else: however long, one alone doesn't take the mean past the limit
        main += (Math.min(onMain, MAIN_LIMIT_MS * 2) - main) * part;
        work += (Math.min(onWork, WORK_LIMIT_MS * 2) - work) * part;
        over = main > MAIN_LIMIT_MS || work > WORK_LIMIT_MS ? over + 1 : 0;
    }

    /** Is the battery saver on, or the device warm ({@code calm})? Is it hot ({@code pause})? */
    synchronized void device(boolean calm, boolean pause) {
        this.calm = calm;
        this.paused = pause;
    }

    synchronized long interval() {
        double wait = Math.max(main * MAIN_SHARE, work * WORK_SHARE);
        return Math.min(SLOWEST_MS, Math.max(calm ? CALM_MS : USUAL_MS, (long) wait));
    }

    synchronized boolean isPaused() {
        return paused;
    }

    /** Is it too much for this device, even at the slowest? One hiccup is not: it takes several pictures in a row. */
    synchronized boolean isOver() {
        return over >= ENOUGH;
    }

    /**
     * Is one more look at the screen, for a touch, still cheap? By the middle one of the last pictures: a hiccup doesn't
     * lose the touches after it. Fewer than three have no middle one: with the code still cold, it would be the first
     * screen that loses its touches.
     */
    synchronized boolean isLight() {
        int count = Math.min(ENOUGH, pictures - 1);
        if (count < 3) return true;
        double[] sorted = Arrays.copyOf(lately, count);
        Arrays.sort(sorted);
        return sorted[count / 2] * MAIN_SHARE <= USUAL_MS * 2;
    }
}
