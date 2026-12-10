package bench.hotrow.jdbc;

import java.util.concurrent.atomic.AtomicLong;

import bench.hotrow.core.BenchMetrics;
import bench.hotrow.core.BenchSettings;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.Timer;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.context.annotation.Profile;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

/**
 * Rollup of the journal into append-only snapshots: one worker (BENCH_ROLLUP_ENABLED=true only
 * in app1), one statement per tick, INSERT of new wallet_snapshot rows, never UPDATE.
 *
 * <h2>Why the boundary is pg_snapshot_xmin, not max(id)</h2>
 * Identity values are handed out at INSERT time, visibility at COMMIT time. A row with a
 * smaller id can commit after a row with a larger id, so "everything up to max(id)" would
 * permanently skip such late commits (the oracle catches it). {@code x = pg_snapshot_xmin(
 * pg_current_snapshot())} of the rollup statement's own snapshot is the oldest transaction still
 * running when the statement started: every xid below x has finished, and every committed one is
 * visible to this very statement. So any window {@code [a, x)} is complete and closed: nothing can
 * be added to it later. Rows with {@code xid >= x} stay in the tail and the balance query
 * ({@code xid >= upto_xid}) still counts them.
 *
 * <h2>Selective rollup</h2>
 * Candidates are the wallets with rows in the global window {@code [last_x, x)} (ledger_xid_idx).
 * For each candidate the tail is counted and summed from ITS OWN latest {@code upto_xid} up to x
 * (ledger_wallet_xid_idx, index-only), and a snapshot {@code (upto_xid = x, balance = snapshot +
 * tail)} is written only if the tail has at least BENCH_ROLLUP_MIN_ROWS rows. {@code last_x}
 * always advances to x. Correctness: a wallet that is not rolled up keeps its old snapshot, and
 * its rows (old or from this window) are still {@code xid >= upto_xid}, i.e. still in the tail
 * that every balance query sums; nothing is lost, the tail is just not shortened yet. When such a
 * wallet gets rows in a later window, it is a candidate again and its tail is counted from its
 * own upto_xid, so the rows of skipped windows are included. Rows {@code < x} are finished and
 * visible (see above), so the new snapshot is exact. A wallet without any snapshot is rolled up
 * from 0 (LEFT JOIN LATERAL + COALESCE). Cold wallets with a tail of a couple of rows no longer
 * cost the journal hundreds of snapshot INSERTs per second.
 */
@Component
@Profile("ledger")
public class LedgerRollup {

    private static final Logger log = LoggerFactory.getLogger(LedgerRollup.class);

    static final String ROLLUP_SQL = """
            WITH b AS (
                SELECT pg_snapshot_xmin(pg_current_snapshot()) AS x,
                       (SELECT last_x FROM ledger_rollup_state WHERE id = 1) AS last_x
            ), c AS (
                SELECT DISTINCT l.wallet_id
                FROM ledger l, b
                WHERE l.xid >= b.last_x AND l.xid < b.x
            ), t AS (
                SELECT c.wallet_id, s.balance AS snap_balance, tl.n, tl.delta
                FROM c CROSS JOIN b
                LEFT JOIN LATERAL (SELECT ws.upto_xid, ws.balance FROM wallet_snapshot ws
                                   WHERE ws.wallet_id = c.wallet_id
                                   ORDER BY ws.upto_xid DESC LIMIT 1) s ON true
                CROSS JOIN LATERAL (SELECT count(*) AS n, COALESCE(sum(l.amount), 0) AS delta
                                    FROM ledger l
                                    WHERE l.wallet_id = c.wallet_id
                                      AND l.xid >= COALESCE(s.upto_xid, '0'::xid8)
                                      AND l.xid < b.x) tl
            ), ins AS (
                INSERT INTO wallet_snapshot (wallet_id, upto_xid, balance)
                SELECT t.wallet_id, b.x, COALESCE(t.snap_balance, 0) + t.delta
                FROM t CROSS JOIN b
                WHERE b.x > b.last_x AND t.n >= :minRows
                RETURNING 1
            )
            UPDATE ledger_rollup_state
            SET last_x = (SELECT x FROM b), rolled_at = now(), rolled_wallets = (SELECT count(*) FROM ins)
            WHERE id = 1 AND (SELECT x > last_x FROM b)""";

    static final String TAIL_ROWS_SQL = """
            SELECT count(*) FROM ledger l
            WHERE l.wallet_id = :id
              AND l.xid >= (SELECT upto_xid FROM wallet_snapshot WHERE wallet_id = :id
                            ORDER BY upto_xid DESC LIMIT 1)""";

    static final String LAG_SQL = """
            SELECT pg_snapshot_xmax(pg_current_snapshot())::text::bigint - last_x::text::bigint
            FROM ledger_rollup_state WHERE id = 1""";

    private final JdbcClient jdbc;
    private final boolean enabled;
    private final long minRows;
    private final long hotWalletId;
    private final Timer rollupTimer;
    private final AtomicLong tailRows = new AtomicLong();
    private final AtomicLong lagXids = new AtomicLong();

    public LedgerRollup(JdbcClient jdbc, BenchSettings settings, BenchMetrics metrics,
                        @Value("${bench.rollup.enabled}") boolean enabled,
                        @Value("${bench.rollup.interval-ms}") long intervalMs,
                        @Value("${bench.rollup.min-rows}") long minRows) {
        if (minRows < 1) {
            throw new IllegalStateException("BENCH_ROLLUP_MIN_ROWS must be >= 1, got " + minRows);
        }
        this.jdbc = jdbc;
        this.enabled = enabled;
        this.minRows = minRows;
        this.hotWalletId = settings.hotWalletId();
        if (enabled) {
            this.rollupTimer = Timer.builder("bench.ledger.rollup")
                    .description("Duration of one rollup statement").register(metrics.registry());
            Gauge.builder("bench.ledger.tail.rows", tailRows, AtomicLong::get)
                    .description("Journal rows of the hot wallet after its latest snapshot").register(metrics.registry());
            Gauge.builder("bench.ledger.rollup.lag.xids", lagXids, AtomicLong::get)
                    .description("pg_snapshot_xmax(current) - last rollup boundary").register(metrics.registry());
            log.info("bench: ledger rollup enabled, every {} ms, snapshot only when the tail has >= {} rows",
                    intervalMs, minRows);
        } else {
            this.rollupTimer = null;
            log.info("bench: ledger rollup disabled in this instance");
        }
    }

    @Scheduled(fixedDelayString = "${bench.rollup.interval-ms}", initialDelayString = "${bench.rollup.interval-ms}")
    public void tick() {
        if (!enabled) {
            return;
        }
        try {
            Timer.Sample sample = Timer.start();
            int updated = jdbc.sql(ROLLUP_SQL).param("minRows", minRows).update();
            long nanos = sample.stop(rollupTimer);
            if (log.isDebugEnabled()) {
                log.debug("rollup: advanced={} in {} ms", updated == 1, nanos / 1_000_000);
            }
        } catch (RuntimeException e) {
            // never die: the next tick retries the same (still open) window
            log.warn("rollup failed, will retry on the next tick: {}", e.toString());
        }
        try {
            tailRows.set(jdbc.sql(TAIL_ROWS_SQL).param("id", hotWalletId).query(Long.class).optional().orElse(0L));
            lagXids.set(jdbc.sql(LAG_SQL).query(Long.class).optional().orElse(0L));
        } catch (RuntimeException e) {
            log.warn("rollup gauges failed: {}", e.toString());
        }
    }
}
