package sh.fita.android;

/**
 * The send batch of {@link FitaOptions#batch(BatchOptions)}: the SDK collects logs and events, and sends them at once,
 * on whichever comes first. The default (1 s, 100 items or 60 KB) is what Fita takes in a request with the public key,
 * and so it is also the cap: the interval goes from 0.1 s to 60 s, the items from 1 to 100 and the bytes from 1 KB to
 * 60 KB. A value outside that becomes the limit, with a warning. Until the batch closes, its items are only in memory.
 *
 * <pre>{@code
 * Fita.init(this, new FitaOptions().key("fita_br_pub_…").batch(new BatchOptions().intervalMillis(5000)));
 * }</pre>
 */
public final class BatchOptions {
    static final int MAX_ITEMS = 100;
    static final int MAX_BYTES = 60 * 1024;
    private static final int INTERVAL = 1000;

    Long intervalMillis;
    Long maxItems;
    Long maxBytes;

    /** The default batch. */
    public BatchOptions() {}

    /** How often the batch is sent, in milliseconds. Default: 1000. */
    public BatchOptions intervalMillis(long millis) {
        this.intervalMillis = millis;
        return this;
    }

    /** How many items close a batch. Default (and cap): 100. */
    public BatchOptions maxItems(int items) {
        this.maxItems = (long) items;
        return this;
    }

    /** How many bytes close a batch. Default (and cap): 60 KB. */
    public BatchOptions maxBytes(long bytes) {
        this.maxBytes = bytes;
        return this;
    }

    /** The batch, already within the limits. */
    static final class Batch {
        final int intervalMs;
        final int items;
        final int bytes;

        Batch(BatchOptions o, Guard guard) {
            BatchOptions given = o != null ? o : new BatchOptions();
            intervalMs = within("intervalMillis", given.intervalMillis, INTERVAL, 100, 60_000, guard);
            items = within("maxItems", given.maxItems, MAX_ITEMS, 1, MAX_ITEMS, guard);
            bytes = within("maxBytes", given.maxBytes, MAX_BYTES, 1024, MAX_BYTES, guard);
        }

        private static int within(String name, Long asked, int byDefault, int min, int max, Guard guard) {
            if (asked == null) return byDefault;
            int kept = (int) Math.max(min, Math.min(max, asked));
            if (kept != asked) guard.warn("init:batch:" + name, "batch." + name + " goes from " + min + " to " + max + ": using " + kept + ".");
            return kept;
        }
    }
}
