package bench.hotrow.jdbc;

import org.springframework.jdbc.core.simple.JdbcClient;

/** SQL shared by the JDBC strategies. */
final class WalletSql {

    private WalletSql() {}

    /** Plain read of wallet.balance, autocommit, no lock. */
    static Long balance(JdbcClient jdbc, long id) {
        return jdbc.sql("SELECT balance FROM wallet WHERE id = :id")
                .param("id", id)
                .query(Long.class)
                .optional()
                .orElse(null);
    }

    /**
     * Ledger-model balance: latest append-only snapshot + sum of the journal tail
     * ({@code xid >= upto_xid}). Index-only scan on ledger_wallet_xid_idx.
     */
    static final String LEDGER_BALANCE_SQL = """
            WITH s AS (SELECT upto_xid, balance FROM wallet_snapshot
                       WHERE wallet_id = :id ORDER BY upto_xid DESC LIMIT 1)
            SELECT (s.balance + COALESCE((SELECT sum(l.amount) FROM ledger l
                                          WHERE l.wallet_id = :id AND l.xid >= s.upto_xid), 0))::bigint
            FROM s""";

    static Long ledgerBalance(JdbcClient jdbc, long id) {
        return jdbc.sql(LEDGER_BALANCE_SQL)
                .param("id", id)
                .query(Long.class)
                .optional()
                .orElse(null);
    }

    static final String LEDGER_INSERT_SQL = "INSERT INTO ledger (wallet_id, amount) VALUES (:id, :amount)";
}
