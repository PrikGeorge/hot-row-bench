package bench.hotrow.jdbc;

import bench.hotrow.core.BalanceStrategy;
import bench.hotrow.core.OpResult;
import org.springframework.context.annotation.Profile;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Component;

/**
 * Journal with a running balance in the head row: ONE autocommit statement that does the atomic
 * conditional UPDATE of wallet and appends the journal row only if the UPDATE matched.
 *
 * <p>This is the strongest form for the "running balance" camp: one round trip, no explicit
 * transaction, the row lock is held only for the execution of this statement plus the commit
 * flush. 0 rows returned = insufficient funds, and then nothing was inserted (the INSERT reads
 * from the UPDATE's RETURNING).
 */
@Component
@Profile("ledger-running")
public class LedgerRunningStrategy implements BalanceStrategy {

    private static final String CHANGE_SQL = """
            WITH u AS (
                UPDATE wallet SET balance = balance + :d, updated_at = now()
                WHERE id = :id AND balance + :d >= 0
                RETURNING new.balance AS balance
            ), j AS (
                INSERT INTO ledger (wallet_id, amount) SELECT :id, :d FROM u
            )
            SELECT balance FROM u""";

    private final JdbcClient jdbc;

    public LedgerRunningStrategy(JdbcClient jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public OpResult change(long id, long amount) {
        return jdbc.sql(CHANGE_SQL)
                .param("d", amount)
                .param("id", id)
                .query(Long.class)
                .optional()
                .map(OpResult::applied)
                .orElseGet(OpResult::insufficientFunds);
    }

    @Override
    public Long balance(long id) {
        return WalletSql.balance(jdbc, id);
    }
}
