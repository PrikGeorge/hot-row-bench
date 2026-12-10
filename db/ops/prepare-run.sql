-- Same starting point for every run (bench.sh run / calibrate):
--   psql -v hot_initial=... -v cold_initial=... -v cold_count=... -f db/ops/prepare-run.sql
-- Fresh data, fresh statistics, clean visibility map, no pending checkpoint,
-- all cumulative counters zeroed. Each statement runs in its own transaction
-- (VACUUM cannot run inside one).
\set ON_ERROR_STOP 1
SELECT bench.reset(:hot_initial, :cold_initial, :cold_count);
VACUUM (ANALYZE) wallet, ledger, wallet_snapshot, ledger_rollup_state;
-- The partitioned parent ledger has no statistics of its own in this stand: autovacuum never
-- analyzes a partitioned table, and the ANALYZE above sees it empty, which leaves pg_statistic
-- untouched. Enforce that state: inherited statistics written by a manual ANALYZE of a
-- non-empty ledger would otherwise survive every reset and change the plans of all later runs.
DO $$
DECLARE a record;
BEGIN
    FOR a IN SELECT attname FROM pg_attribute
             WHERE attrelid = 'public.ledger'::regclass AND attnum > 0 AND NOT attisdropped
    LOOP
        PERFORM pg_clear_attribute_stats('public', 'ledger', a.attname::text, true);
    END LOOP;
END $$;
CHECKPOINT;
SELECT pg_stat_statements_reset();
SELECT pg_stat_reset();
SELECT pg_stat_reset_shared('io');
SELECT pg_stat_reset_shared('wal');
SELECT pg_stat_reset_shared('bgwriter');
SELECT pg_stat_reset_shared('checkpointer');
SELECT pg_stat_reset_slru();
SET pg_stat_statements.track = none;
SELECT id, balance FROM wallet WHERE id IN (1, 2) ORDER BY id;
