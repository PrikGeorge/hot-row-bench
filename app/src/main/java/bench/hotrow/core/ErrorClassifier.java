package bench.hotrow.core;

import java.sql.SQLException;
import java.sql.SQLTransientConnectionException;
import java.util.IdentityHashMap;
import java.util.Map;

import bench.hotrow.bulkhead.BulkheadTimeoutException;
import org.springframework.dao.CannotAcquireLockException;
import org.springframework.dao.OptimisticLockingFailureException;
import org.springframework.dao.PessimisticLockingFailureException;
import org.springframework.dao.QueryTimeoutException;
import org.springframework.jdbc.CannotGetJdbcConnectionException;
import org.springframework.resilience.InvocationRejectedException;
import org.springframework.transaction.CannotCreateTransactionException;
import org.springframework.transaction.TransactionTimedOutException;

/**
 * Maps a technical failure to the contract outcome. Every 503 here means "the transaction
 * rolled back or never started", which the oracle relies on; anything not recognised is 500.
 *
 * <p>Order matters: SQLState is the most precise signal and is checked first over the whole
 * cause chain, then the Spring/JPA/Hibernate exception types. JPA/Hibernate types are matched
 * by class name so this class compiles and works in the "jdbc" profile without Hibernate.
 */
public final class ErrorClassifier {

    public record Classification(Outcome outcome, boolean checkViolation) {}

    private static final Classification POOL = new Classification(Outcome.POOL_TIMEOUT, false);
    private static final Classification LOCK = new Classification(Outcome.LOCK_TIMEOUT, false);
    private static final Classification TX = new Classification(Outcome.TX_TIMEOUT, false);
    private static final Classification RETRIES = new Classification(Outcome.RETRIES_EXHAUSTED, false);
    private static final Classification BULKHEAD = new Classification(Outcome.BULKHEAD_REJECTED, false);
    private static final Classification BULKHEAD_WAIT = new Classification(Outcome.BULKHEAD_TIMEOUT, false);
    private static final Classification CHECK = new Classification(Outcome.REJECTED, true);
    private static final Classification UNKNOWN = new Classification(Outcome.UNKNOWN, false);

    private ErrorClassifier() {}

    public static Classification classify(Throwable error) {
        // 1. Bulkhead rejection / wait timeout never reached the strategy.
        for (Throwable t : chain(error)) {
            if (t instanceof InvocationRejectedException) {
                return BULKHEAD;
            }
            if (t instanceof BulkheadTimeoutException) {
                return BULKHEAD_WAIT;
            }
        }
        // 2. SQLState / Hikari pool timeout anywhere in the chain.
        for (Throwable t : chain(error)) {
            if (t instanceof SQLTransientConnectionException) {
                return POOL; // HikariPool: "Connection is not available, request timed out after ...ms"
            }
            if (t instanceof SQLException se && se.getSQLState() != null) {
                switch (se.getSQLState()) {
                    case "23514": return CHECK;          // check_violation: balance >= 0 fired
                    case "55P03": return LOCK;           // lock_not_available (lock_timeout)
                    case "40P01": return LOCK;           // deadlock_detected
                    case "57014": return TX;             // query_canceled: statement_timeout (or setQueryTimeout if BENCH_TX_TIMEOUT_S > 0)
                    default: break;
                }
            }
        }
        // 3. Exception types.
        for (Throwable t : chain(error)) {
            if (t instanceof CannotCreateTransactionException || t instanceof CannotGetJdbcConnectionException) {
                return POOL;
            }
            if (t instanceof OptimisticLockingFailureException) {
                // Reaches the controller only after @Retryable gave up (it rethrows the last failure).
                return RETRIES;
            }
            if (t instanceof CannotAcquireLockException || t instanceof PessimisticLockingFailureException) {
                return LOCK;
            }
            if (t instanceof TransactionTimedOutException || t instanceof QueryTimeoutException) {
                return TX;
            }
            String name = t.getClass().getName();
            switch (name) {
                case "jakarta.persistence.OptimisticLockException",
                     "org.hibernate.StaleObjectStateException",
                     "org.hibernate.StaleStateException" -> { return RETRIES; }
                case "jakarta.persistence.LockTimeoutException",
                     "jakarta.persistence.PessimisticLockException",
                     "org.hibernate.PessimisticLockException",
                     "org.hibernate.exception.LockTimeoutException",
                     "org.hibernate.exception.LockAcquisitionException" -> { return LOCK; }
                case "jakarta.persistence.QueryTimeoutException",
                     "org.hibernate.QueryTimeoutException" -> { return TX; }
                default -> { }
            }
            // Hibernate checks the transaction deadline itself before statements/flush.
            if (name.equals("org.hibernate.TransactionException") && t.getMessage() != null
                    && t.getMessage().toLowerCase().contains("timeout expired")) {
                return TX;
            }
        }
        return UNKNOWN;
    }

    /** True if the chain carries an optimistic locking failure (the @Version conflict). */
    public static boolean isOptimisticConflict(Throwable error) {
        return classify(error).outcome() == Outcome.RETRIES_EXHAUSTED;
    }

    private static Iterable<Throwable> chain(Throwable error) {
        Map<Throwable, Boolean> seen = new IdentityHashMap<>();
        java.util.List<Throwable> list = new java.util.ArrayList<>();
        for (Throwable t = error; t != null && seen.put(t, Boolean.TRUE) == null; t = t.getCause()) {
            list.add(t);
            if (t instanceof SQLException se && se.getNextException() != null
                    && seen.put(se.getNextException(), Boolean.TRUE) == null) {
                list.add(se.getNextException());
            }
        }
        return list;
    }
}
