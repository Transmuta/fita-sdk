package sh.fita.android;

import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;
import java.util.TimeZone;
import java.util.concurrent.TimeUnit;

/** The SDK's times and deadlines. */
final class Clock {
    private Clock() {}

    /** The time in ISO 8601, with milliseconds. {@code java.time} only exists on Android from API 26 on. */
    static String iso(long millis) {
        SimpleDateFormat f = new SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.ROOT);
        f.setTimeZone(TimeZone.getTimeZone("UTC"));
        return f.format(new Date(millis));
    }

    /**
     * {@code millis} from now, on the {@code System.nanoTime} clock. Whoever waits looks only at the difference
     * ({@code deadline - System.nanoTime()}), so a huge timeout works too: the sum wraps around the
     * {@code long}, and the difference wraps back with it.
     */
    static long after(long millis) {
        return System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(Math.max(0, millis));
    }

    /** One slice of a {@code wait}, which counts in milliseconds and takes zero as forever. */
    static long waitMillis(long nanos) {
        return Math.max(1, nanos / 1_000_000);
    }
}
