package sh.fita;

import java.time.Duration;

/**
 * The send batch of {@link FitaOptions#batch(BatchOptions)}: the SDK collects items and sends them at once,
 * on whichever comes first. The default (1 s, 500 items or 1 MB) is also the cap: the interval goes from
 * 0.1 s to 60 s, the items from 1 to 500 and the bytes from 1 KB to 1 MB. A value outside that becomes the
 * limit, with a warning.
 *
 * <pre>{@code
 * Fita.init(new FitaOptions().batch(new BatchOptions().interval(Duration.ofSeconds(5))));
 * }</pre>
 */
public final class BatchOptions {
    Duration interval;
    Integer maxItems;
    Long maxBytes;

    /** The default batch. */
    public BatchOptions() {}

    /** How often the batch is sent. Default: 1 s. */
    public BatchOptions interval(Duration interval) {
        this.interval = interval;
        return this;
    }

    /** How many items close a batch. Default (and cap): 500. */
    public BatchOptions maxItems(int maxItems) {
        this.maxItems = maxItems;
        return this;
    }

    /** How many bytes close a batch. Default (and cap): 1 MB. */
    public BatchOptions maxBytes(long maxBytes) {
        this.maxBytes = maxBytes;
        return this;
    }
}
