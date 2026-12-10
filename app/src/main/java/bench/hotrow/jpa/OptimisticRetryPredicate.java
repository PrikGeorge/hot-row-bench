package bench.hotrow.jpa;

import java.lang.reflect.Method;

import bench.hotrow.core.BenchSettings;
import bench.hotrow.core.ErrorClassifier;
import bench.hotrow.core.Outcome;
import org.springframework.resilience.retry.MethodRetryPredicate;

/**
 * What {@code @Retryable} of {@link OptimisticStrategy} retries.
 *
 * <ul>
 *   <li>Always: the {@code @Version} conflict (OptimisticLockingFailureException, or the JPA /
 *       Hibernate stale-state exception anywhere in the cause chain).</li>
 *   <li>With BENCH_RETRY_ON_LOCK_TIMEOUT=true also the lock wait: lock_timeout (SQLState 55P03,
 *       PessimisticLockingFailureException / CannotAcquireLockException). The losing
 *       {@code UPDATE ... WHERE version = ?} under READ COMMITTED waits for the row lock of the
 *       winner, and the winner always changes the version, so the waiter has almost certainly
 *       lost already; with a short BENCH_LOCK_TIMEOUT_MS (20-50 ms) it is cheaper to give up the
 *       wait and retry with a fresh read.</li>
 * </ul>
 * The decision uses {@link ErrorClassifier}, i.e. the same cause-chain rules as the HTTP
 * outcome. The flag is static because the retry interceptor instantiates this class itself.
 */
public class OptimisticRetryPredicate implements MethodRetryPredicate {

    @Override
    public boolean shouldRetry(Method method, Throwable error) {
        Outcome outcome = ErrorClassifier.classify(error).outcome();
        return outcome == Outcome.RETRIES_EXHAUSTED
                || (outcome == Outcome.LOCK_TIMEOUT && BenchSettings.retryOnLockTimeoutFlag());
    }
}
