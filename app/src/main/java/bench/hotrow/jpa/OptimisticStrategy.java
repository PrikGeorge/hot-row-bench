package bench.hotrow.jpa;

import bench.hotrow.core.BalanceStrategy;
import bench.hotrow.core.BenchMetrics;
import bench.hotrow.core.BenchSettings;
import bench.hotrow.core.ErrorClassifier;
import bench.hotrow.core.OpResult;
import bench.hotrow.core.Outcome;
import org.springframework.context.annotation.Profile;
import org.springframework.resilience.annotation.Retryable;
import org.springframework.stereotype.Service;

/**
 * {@code @Version} + Spring Framework 7 {@code @Retryable}. The retry proxy lives on this bean,
 * the transaction proxy on {@link OptimisticTxService}: every retry is a brand-new transaction
 * (two beans, not two annotations on one method - otherwise the retry would run inside a
 * transaction already marked rollback-only).
 *
 * <p>maxRetries counts retries only: BENCH_RETRY_MAX_RETRIES=5 means up to 6 attempts. Delays are
 * in milliseconds (Spring's default delay is 1000 ms - a trap for this workload). What is retried
 * is decided by {@link OptimisticRetryPredicate}: the {@code @Version} conflict always, the
 * lock_timeout of the losing UPDATE only with BENCH_RETRY_ON_LOCK_TIMEOUT=true. After the
 * last attempt the interceptor rethrows the last failure: a conflict becomes 503
 * retries_exhausted, a lock wait 503 lock_timeout.
 *
 * <p>Every attempt (this method runs once per attempt, inside the retry proxy) is counted by its
 * result in {@code bench_optimistic_attempts_total{kind,result}}.
 */
@Service
@Profile("optimistic")
public class OptimisticStrategy implements BalanceStrategy {

    private final OptimisticTxService tx;
    private final JpaBalanceReader reader;
    private final BenchMetrics metrics;
    private final BenchSettings settings;

    public OptimisticStrategy(OptimisticTxService tx, JpaBalanceReader reader, BenchMetrics metrics, BenchSettings settings) {
        this.tx = tx;
        this.reader = reader;
        this.metrics = metrics;
        this.settings = settings;
    }

    @Override
    @Retryable(predicate = OptimisticRetryPredicate.class,
            maxRetriesString = "${bench.retry.max-retries}",
            delayString = "${bench.retry.delay-ms}",
            jitterString = "${bench.retry.jitter-ms}",
            multiplierString = "${bench.retry.multiplier}",
            maxDelayString = "${bench.retry.max-delay-ms}")
    public OpResult change(long id, long amount) {
        String kind = settings.kind(id);
        OpResult result;
        try {
            result = tx.applyOnce(id, amount);
        } catch (RuntimeException e) {
            Outcome outcome = ErrorClassifier.classify(e).outcome();
            String attempt = switch (outcome) {
                case RETRIES_EXHAUSTED -> "conflict"; // the cause chain carries the @Version failure
                case LOCK_TIMEOUT -> "lock_timeout";
                default -> "other";
            };
            metrics.optimisticAttempts(kind, attempt).increment();
            if (outcome == Outcome.RETRIES_EXHAUSTED) {
                metrics.optimisticConflicts(kind).increment();
            }
            throw e; // unchanged: the retry interceptor decides
        }
        metrics.optimisticAttempts(kind, switch (result.status()) {
            case APPLIED -> "applied";
            case INSUFFICIENT_FUNDS -> "rejected";
            case NOT_FOUND -> "other";
        }).increment();
        return result;
    }

    @Override
    public Long balance(long id) {
        return reader.balance(id);
    }
}
