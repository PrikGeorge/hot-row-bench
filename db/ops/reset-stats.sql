-- Cumulative counters only (bench.sh run --preroll, after the pre-roll):
--   psql -f db/ops/reset-stats.sql
-- The data and the planner statistics stay as the pre-roll left them; the measured window
-- starts from zeroed counters, as after db/ops/prepare-run.sql (the same list as there).
\set ON_ERROR_STOP 1
SELECT pg_stat_statements_reset();
SELECT pg_stat_reset();
SELECT pg_stat_reset_shared('io');
SELECT pg_stat_reset_shared('wal');
SELECT pg_stat_reset_shared('bgwriter');
SELECT pg_stat_reset_shared('checkpointer');
SELECT pg_stat_reset_slru();
