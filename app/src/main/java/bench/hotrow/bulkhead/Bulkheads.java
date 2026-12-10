package bench.hotrow.bulkhead;

import java.util.concurrent.Semaphore;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.Supplier;

import bench.hotrow.core.BenchMetrics;
import bench.hotrow.core.BenchSettings;
import io.micrometer.core.instrument.Timer;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.resilience.annotation.ConcurrencyLimit;
import org.springframework.resilience.annotation.ConcurrencyLimit.ThrottlePolicy;
import org.springframework.stereotype.Component;

/**
 * Bulkhead for operations on the hot wallet. It wraps the strategy call from the outside,
 * i.e. outside {@code @Retryable} and outside the transaction: a waiting/rejected request holds
 * neither a connection nor a lock. In production this would be a limit per key; on the bench the
 * hot key is known up front.
 *
 * <p>Modes (BENCH_BULKHEAD):
 * <ul>
 *   <li>{@code reject} - Spring 7 {@code @ConcurrencyLimit(policy = REJECT)}: over the limit fails
 *       fast with InvocationRejectedException, 503 {@code bulkhead_rejected}.</li>
 *   <li>{@code queue} - fair FIFO queue: {@code Semaphore(limit, true).tryAcquire(BENCH_BULKHEAD_WAIT_MS)},
 *       no permit in time = 503 {@code bulkhead_timeout}. The wait is bounded like the pool wait.</li>
 *   <li>{@code block} - Spring 7 {@code @ConcurrencyLimit(policy = BLOCK)}: kept as the anti-example.
 *       Spring 7.1 waits in {@code Condition.await()} without a timeout on a non-fair lock, so
 *       above the ceiling the queue in the JVM grows without bound and requests outlive the
 *       client timeout.</li>
 * </ul>
 * BENCH_BULKHEAD_SCOPE=debits limits only debits ({@code amount < 0}), e.g. for the ledger where
 * only debits are serialized. For {@code optimistic} the permit is held for the whole retry loop
 * including backoff sleeps (the bulkhead sits outside {@code @Retryable}).
 *
 * <p>Metrics: {@code bench_bulkhead_waiting{kind}} (waiting now) and
 * {@code bench_bulkhead_wait_seconds{kind}} (time to a permit, or to giving up).
 */
@Component
public class Bulkheads {

    private static final Logger log = LoggerFactory.getLogger(Bulkheads.class);

    private final BenchSettings settings;
    private final BenchMetrics metrics;
    private final BlockingBulkhead blocking;
    private final RejectingBulkhead rejecting;
    private final Semaphore queue;
    private final long waitMs;

    public Bulkheads(BenchSettings settings, BenchMetrics metrics, BlockingBulkhead blocking, RejectingBulkhead rejecting) {
        this.settings = settings;
        this.metrics = metrics;
        this.blocking = blocking;
        this.rejecting = rejecting;
        this.queue = new Semaphore(settings.bulkheadLimit(), true);
        this.waitMs = settings.bulkheadWaitMs();
        if (!settings.bulkhead().equals("off")) {
            log.info("bench: bulkhead mode={} limit={} scope={}{} on wallet {}", settings.bulkhead(),
                    settings.bulkheadLimit(), settings.bulkheadScope(),
                    settings.bulkhead().equals("queue") ? " wait=" + waitMs + "ms" : "", settings.hotWalletId());
        }
    }

    public <T> T call(long walletId, long amount, Supplier<T> action) {
        String mode = settings.bulkhead();
        if (mode.equals("off") || walletId != settings.hotWalletId()
                || (settings.bulkheadScope().equals("debits") && amount >= 0)) {
            return action.get();
        }
        String kind = settings.kind(walletId);
        AtomicInteger waiting = metrics.bulkheadWaiting(kind);
        Timer waitTimer = metrics.bulkheadWaitTimer(kind);
        long start = System.nanoTime();
        waiting.incrementAndGet();
        boolean[] entered = {false};
        // Called once a permit is granted: from here on the request is no longer waiting.
        Supplier<T> admitted = () -> {
            entered[0] = true;
            waiting.decrementAndGet();
            waitTimer.record(System.nanoTime() - start, TimeUnit.NANOSECONDS);
            return action.get();
        };
        try {
            return switch (mode) {
                case "queue" -> queued(admitted);
                case "block" -> blocking.call(admitted);
                case "reject" -> rejecting.call(admitted);
                default -> throw new IllegalStateException("bulkhead mode " + mode);
            };
        } finally {
            if (!entered[0]) { // rejected or timed out before getting a permit
                waiting.decrementAndGet();
                waitTimer.record(System.nanoTime() - start, TimeUnit.NANOSECONDS);
            }
        }
    }

    private <T> T queued(Supplier<T> action) {
        boolean acquired;
        try {
            acquired = queue.tryAcquire(waitMs, TimeUnit.MILLISECONDS);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new BulkheadTimeoutException("interrupted while waiting for a bulkhead permit");
        }
        if (!acquired) {
            throw new BulkheadTimeoutException("no bulkhead permit within " + waitMs + " ms");
        }
        try {
            return action.get();
        } finally {
            queue.release();
        }
    }

    /** Spring BLOCK: waits for a permit without a timeout (anti-example, see class doc). */
    @Component
    public static class BlockingBulkhead {
        @ConcurrencyLimit(limitString = "${bench.bulkhead.limit}", policy = ThrottlePolicy.BLOCK)
        public <T> T call(Supplier<T> action) {
            return action.get();
        }
    }

    /** Spring REJECT: fails fast with InvocationRejectedException (503 bulkhead_rejected). */
    @Component
    public static class RejectingBulkhead {
        @ConcurrencyLimit(limitString = "${bench.bulkhead.limit}", policy = ThrottlePolicy.REJECT)
        public <T> T call(Supplier<T> action) {
            return action.get();
        }
    }
}
