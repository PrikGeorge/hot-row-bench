-- Pre-roll of bench.sh run (--preroll): fresh planner statistics a few seconds into the load.
--   psql -f db/ops/preroll-analyze.sql
-- Only what autovacuum analyzes by itself: the plain tables and the leaf partitions of ledger.
-- Never the partitioned parent. Autovacuum does not analyze a partitioned table, and the reset
-- analyzes it empty, which leaves pg_statistic untouched; statistics written for the parent
-- here would therefore survive every later reset and change the plans of all later runs
-- (seen on 2026-12-07: the rollup statement took 200 ms instead of 25-40 ms from then on).
\set ON_ERROR_STOP 1
ANALYZE wallet, wallet_snapshot, ledger_rollup_state;
SELECT format('ANALYZE %s', i.inhrelid::regclass)
FROM pg_inherits i
WHERE i.inhparent = 'public.ledger'::regclass
ORDER BY 1
\gexec
