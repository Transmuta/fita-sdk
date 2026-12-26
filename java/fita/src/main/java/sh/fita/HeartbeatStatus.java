package sh.fita;

/** How the job went, in {@link Fita#heartbeat(String, HeartbeatStatus)}. */
public enum HeartbeatStatus {
    /** The job ran. */
    OK,
    /** The job failed: Fita alerts right away, without waiting for the next one that does not come. */
    ERROR
}
