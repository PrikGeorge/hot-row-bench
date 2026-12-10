package bench.hotrow.jdbc;

import java.util.List;

import bench.hotrow.core.BalanceStrategy;
import bench.hotrow.core.OpResult;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.context.annotation.Profile;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Component;

/**
 * Append-only journal. Credits are a single autocommit INSERT: no shared row, no lock, group
 * commit works. Debits must be serialized per wallet to keep balance >= 0: one autocommit
 * {@code SELECT bench.ledger_debit(:id, :d)} (db/init/01-schema.sql) takes
 * {@code pg_advisory_xact_lock(wallet_id)}, then in a SEPARATE statement (new snapshot taken after
 * the lock) computes snapshot + tail and INSERTs only if enough. One round trip: the advisory
 * lock is held for the server-side execution plus the commit, like the row lock of the atomic
 * UPDATE - not across client round trips.
 *
 * <p>The advisory-lock wait is bounded by BENCH_LOCK_TIMEOUT_MS (session lock_timeout), the call
 * by BENCH_STATEMENT_TIMEOUT_MS (session statement_timeout), see
 * {@link bench.hotrow.core.SessionTimeouts}. No Spring transaction.
 */
@Component
@Profile("ledger")
public class LedgerStrategy implements BalanceStrategy {

    private static final Logger log = LoggerFactory.getLogger(LedgerStrategy.class);

    static final String DEBIT_SQL = "SELECT bench.ledger_debit(:id, :d)";

    private final JdbcClient jdbc;

    public LedgerStrategy(JdbcClient jdbc) {
        this.jdbc = jdbc;
        log.info("bench: ledger debits via autocommit {}", DEBIT_SQL);
    }

    @Override
    public OpResult change(long id, long amount) {
        if (amount >= 0) {
            jdbc.sql(WalletSql.LEDGER_INSERT_SQL).param("id", id).param("amount", amount).update();
            return OpResult.applied(null); // nobody computed the balance: that is the point of the journal
        }
        List<Long> rows = jdbc.sql(DEBIT_SQL)
                .param("id", id)
                .param("d", amount)
                .query((rs, n) -> {
                    long v = rs.getLong(1);
                    return rs.wasNull() ? null : v;
                })
                .list();
        Long newBalance = rows.isEmpty() ? null : rows.getFirst();
        if (newBalance == null) {
            return OpResult.insufficientFunds(); // (or no snapshot for the wallet: impossible after bench.reset)
        }
        return OpResult.applied(newBalance); // exact: computed under the per-wallet lock
    }

    @Override
    public Long balance(long id) {
        return WalletSql.ledgerBalance(jdbc, id);
    }
}
