package bench.hotrow.jpa;

import java.time.Instant;
import java.util.List;
import java.util.Map;

import bench.hotrow.core.BalanceStrategy;
import bench.hotrow.core.BenchSettings;
import bench.hotrow.core.OpResult;
import jakarta.persistence.EntityManager;
import jakarta.persistence.LockModeType;
import jakarta.persistence.PersistenceContext;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.transaction.annotation.Transactional;

/**
 * Pessimistic locking: read the row with a row lock, check in Java, change the managed entity,
 * let dirty checking flush the UPDATE at commit.
 *
 * <p>Three lock statements (one bean per profile, see {@link PessimisticConfig}):
 * <ul>
 *   <li>{@code pessimistic}: {@code em.find(..., PESSIMISTIC_WRITE)} - what {@code @Lock(PESSIMISTIC_WRITE)}
 *       does. Hibernate 7.4 renders it on PostgreSQL as {@code for no key update}
 *       ({@code PostgreSQLDialect.getForUpdateString()}).</li>
 *   <li>{@code pessimistic-nokey}: native {@code SELECT ... FOR NO KEY UPDATE}.</li>
 *   <li>{@code pessimistic-forupdate}: native {@code SELECT ... FOR UPDATE} (the strongest row lock;
 *       conflicts with FOR KEY SHARE from FK checks).</li>
 * </ul>
 *
 * <p>Lock timeout (BENCH_LOCK_TIMEOUT_MODE):
 * <ul>
 *   <li>{@code hint}: {@code jakarta.persistence.lock.timeout}. Hibernate 7.4 applies it on PostgreSQL
 *       through {@code LockTimeoutHandler}: {@code select current_setting('lock_timeout')},
 *       {@code set local lock_timeout = N}, the locking SELECT, {@code set local lock_timeout = <baseline>}
 *       - three extra round trips per operation. Native queries ignore the hint, so for the native
 *       variants "hint" falls back to set-local.</li>
 *   <li>{@code set-local}: {@code set_config('lock_timeout', 'Nms', true)} (= SET LOCAL) as the first
 *       statement of the transaction: one extra round trip, no lock held yet.</li>
 *   <li>{@code session}: lock_timeout set once per pooled connection (pgJDBC startup option,
 *       {@link bench.hotrow.core.SessionTimeouts}): zero extra round trips.</li>
 * </ul>
 * The whole operation is bounded by the session statement_timeout like every other strategy;
 * a Spring transaction timeout exists only if BENCH_TX_TIMEOUT_S &gt; 0.
 */
public class PessimisticStrategy implements BalanceStrategy {

    private static final Logger log = LoggerFactory.getLogger(PessimisticStrategy.class);

    public enum LockSql { JPA_PESSIMISTIC_WRITE, NATIVE_FOR_NO_KEY_UPDATE, NATIVE_FOR_UPDATE }

    private static final String LOCK_TIMEOUT_HINT = "jakarta.persistence.lock.timeout";

    private final LockSql lockSql;
    private final JpaBalanceReader reader;
    private final String effectiveMode;
    private final int lockTimeoutMs;
    private final String lockTimeoutValue;
    private final Map<String, Object> lockHints;

    @PersistenceContext
    private EntityManager em;

    public PessimisticStrategy(LockSql lockSql, BenchSettings settings, JpaBalanceReader reader) {
        this.lockSql = lockSql;
        this.reader = reader;
        this.lockTimeoutMs = settings.lockTimeoutMs();
        this.lockTimeoutValue = lockTimeoutMs + "ms";
        this.lockHints = Map.of(LOCK_TIMEOUT_HINT, lockTimeoutMs);
        String mode = settings.lockTimeoutMode();
        if (mode.equals("hint") && lockSql != LockSql.JPA_PESSIMISTIC_WRITE) {
            mode = "set-local"; // Hibernate does not apply lock hints to native queries
        }
        this.effectiveMode = mode;
        log.info("bench: pessimistic lock statement={} lockTimeout={}ms mode={}", lockSql, lockTimeoutMs, effectiveMode);
    }

    /**
     * The whole critical section: lock -> check -> modify. Nothing else runs inside the
     * transaction; the UPDATE goes out as a flush on commit.
     */
    @Override
    @Transactional
    public OpResult change(long id, long amount) {
        if (effectiveMode.equals("set-local")) {
            em.createNativeQuery("select set_config('lock_timeout', :v, true)")
                    .setParameter("v", lockTimeoutValue)
                    .getSingleResult();
        }
        PlainWallet wallet = lock(id);
        if (wallet == null) {
            return OpResult.notFound();
        }
        long newBalance = wallet.getBalance() + amount;
        if (newBalance < 0) {
            return OpResult.insufficientFunds(); // nothing dirty: COMMIT only releases the lock
        }
        wallet.setBalance(newBalance);
        wallet.setUpdatedAt(Instant.now());
        return OpResult.applied(newBalance);
    }

    private PlainWallet lock(long id) {
        return switch (lockSql) {
            case JPA_PESSIMISTIC_WRITE -> effectiveMode.equals("hint")
                    ? em.find(PlainWallet.class, id, LockModeType.PESSIMISTIC_WRITE, lockHints)
                    : em.find(PlainWallet.class, id, LockModeType.PESSIMISTIC_WRITE);
            case NATIVE_FOR_NO_KEY_UPDATE -> nativeLock(
                    "SELECT id, balance, updated_at FROM wallet WHERE id = :id FOR NO KEY UPDATE", id);
            case NATIVE_FOR_UPDATE -> nativeLock(
                    "SELECT id, balance, updated_at FROM wallet WHERE id = :id FOR UPDATE", id);
        };
    }

    @SuppressWarnings("unchecked")
    private PlainWallet nativeLock(String sql, long id) {
        // Entity result => the instance is managed, dirty checking works as with em.find.
        List<PlainWallet> rows = em.createNativeQuery(sql, PlainWallet.class)
                .setParameter("id", id)
                .getResultList();
        return rows.isEmpty() ? null : rows.getFirst();
    }

    @Override
    public Long balance(long id) {
        return reader.balance(id);
    }
}
