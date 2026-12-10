package bench.hotrow.jdbc;

import bench.hotrow.core.BalanceStrategy;
import bench.hotrow.core.OpResult;
import org.springframework.context.annotation.Profile;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Component;

/**
 * Atomic conditional UPDATE: one statement = one transaction, no read in Java.
 *
 * <p>No {@code @Transactional} on purpose, so the pool must be auto-commit=true ("jdbc"
 * profile). With auto-commit=false the UPDATE would run in an implicit transaction and Hikari
 * would roll it back when the connection is returned: the operation silently disappears.
 * RETURNING old/new (PostgreSQL 18) gives the audit pair in the same command.
 */
@Component
@Profile("atomic")
public class AtomicStrategy implements BalanceStrategy {

    static final String UPDATE_SQL = """
            UPDATE wallet SET balance = balance + :d, updated_at = now()
            WHERE id = :id AND balance + :d >= 0
            RETURNING old.balance AS old_balance, new.balance AS new_balance""";

    private final JdbcClient jdbc;

    public AtomicStrategy(JdbcClient jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public OpResult change(long id, long amount) {
        return jdbc.sql(UPDATE_SQL)
                .param("d", amount)
                .param("id", id)
                .query((rs, n) -> rs.getLong("new_balance"))
                .optional()
                .map(OpResult::applied)
                // 0 rows: insufficient funds (or no such wallet - the single statement cannot tell)
                .orElseGet(OpResult::insufficientFunds);
    }

    @Override
    public Long balance(long id) {
        return WalletSql.balance(jdbc, id);
    }
}
