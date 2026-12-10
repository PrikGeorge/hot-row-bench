package bench.hotrow.bulkhead;

/**
 * BENCH_BULKHEAD=queue: no permit within BENCH_BULKHEAD_WAIT_MS. The strategy was never called,
 * so the operation is guaranteed not applied: 503 {@code bulkhead_timeout}.
 */
public class BulkheadTimeoutException extends RuntimeException {

    public BulkheadTimeoutException(String message) {
        super(message, null, false, false); // no stack trace: this is a flow-control outcome
    }
}
