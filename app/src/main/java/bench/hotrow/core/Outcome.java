package bench.hotrow.core;

/** Outcome of one operation: HTTP code, body error code and the {@code outcome} metric tag. */
public enum Outcome {
    APPLIED("applied", 200, null),
    REJECTED("rejected", 409, "insufficient_funds"),
    POOL_TIMEOUT("pool_timeout", 503, "pool_timeout"),
    LOCK_TIMEOUT("lock_timeout", 503, "lock_timeout"),
    RETRIES_EXHAUSTED("retries_exhausted", 503, "retries_exhausted"),
    BULKHEAD_REJECTED("bulkhead_rejected", 503, "bulkhead_rejected"),
    /** BENCH_BULKHEAD=queue: no permit within BENCH_BULKHEAD_WAIT_MS; the strategy was never called. */
    BULKHEAD_TIMEOUT("bulkhead_timeout", 503, "bulkhead_timeout"),
    /** SQLState 57014: statement_timeout (the historical name is kept for the metric tag). */
    TX_TIMEOUT("tx_timeout", 503, "tx_timeout"),
    UNKNOWN("unknown", 500, "unknown"),
    /** Not part of the load profile (k6 only uses existing ids); kept out of pre-registered metrics. */
    NOT_FOUND("not_found", 404, "not_found");

    private final String tag;
    private final int status;
    private final String error;

    Outcome(String tag, int status, String error) {
        this.tag = tag;
        this.status = status;
        this.error = error;
    }

    public String tag() { return tag; }
    public int status() { return status; }
    public String error() { return error; }
}
