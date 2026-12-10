-- Physical structure of the hot row and its table / index at one point in time.
-- Usage (bench.sh runs it before the run, right before releasing a held
-- horizon and at the end):
--   psql -X -v hot_id=1 -v cold_id=7921 -f observe/structure.sql
-- Read-only; takes no locks beyond AccessShare. The full heap walk for the
-- versions of the hot key reads every page of wallet once (a few seconds on a
-- bloated table): it is a checkpoint measurement, not a sampler.
\set ON_ERROR_STOP 0
\pset pager off
\pset footer off
-- keep the observer out of pg_stat_statements (stmts.csv is about the apps)
SET pg_stat_statements.track = none;
\if :{?hot_id}
\else
  \set hot_id 1
\endif
\if :{?cold_id}
\else
  \set cold_id 7921
\endif

\echo '### taken at'
SELECT now() AS ts, txid_current_if_assigned() AS my_xid,
       pg_snapshot_xmin(pg_current_snapshot()) AS snapshot_xmin,
       (SELECT max(age(backend_xmin)) FROM pg_stat_activity WHERE pid <> pg_backend_pid()) AS max_xmin_age_others;

\echo '### sizes'
SELECT 'wallet' AS rel, pg_relation_size('wallet') AS heap_bytes,
       pg_relation_size('wallet') / current_setting('block_size')::int AS heap_pages,
       pg_relation_size('wallet_pkey') AS pkey_bytes,
       pg_relation_size('wallet_pkey') / current_setting('block_size')::int AS pkey_pages,
       pg_total_relation_size('wallet') AS total_bytes
UNION ALL
SELECT 'ledger', sum(pg_relation_size(relid))::bigint,
       (sum(pg_relation_size(relid)) / current_setting('block_size')::int)::bigint,
       NULL, NULL, sum(pg_total_relation_size(relid))::bigint
FROM pg_partition_tree('ledger') WHERE isleaf
UNION ALL
SELECT 'wallet_snapshot', pg_relation_size('wallet_snapshot'),
       pg_relation_size('wallet_snapshot') / current_setting('block_size')::int,
       pg_relation_size('wallet_snapshot_pkey'), pg_relation_size('wallet_snapshot_pkey') / current_setting('block_size')::int,
       pg_total_relation_size('wallet_snapshot');

\echo '### pg_stat_user_tables (wallet)'
SELECT n_tup_upd, n_tup_hot_upd, n_tup_newpage_upd,
       round(100.0 * n_tup_hot_upd / nullif(n_tup_upd, 0), 2) AS hot_upd_pct,
       n_live_tup, n_dead_tup, autovacuum_count, last_autovacuum, last_autoanalyze
FROM pg_stat_user_tables WHERE relname = 'wallet';

\echo '### wallet_pkey TIDs per key (hot vs. a popular cold key)'
SELECT :hot_id AS hot_id, bench.wallet_pkey_tids(:hot_id) AS hot_tids,
       :cold_id AS cold_id, bench.wallet_pkey_tids(:cold_id) AS cold_tids;

\echo '### pgstattuple(wallet)'
SELECT * FROM pgstattuple('wallet');

\echo '### pgstatindex(wallet_pkey)'
SELECT * FROM pgstatindex('wallet_pkey');

\echo '### live version of the hot row'
SELECT ctid, (ctid::text::point)[0]::bigint AS blkno, (ctid::text::point)[1]::int AS lp, balance, version, updated_at
FROM wallet WHERE id = :hot_id;

\echo '### line pointers on the page of the live hot row'
-- lp_flags: 0 unused, 1 normal, 2 redirect (HOT chain root), 3 dead.
-- heap_only = HEAP_ONLY_TUPLE (t_infomask2 & 0x8000): member of a HOT chain.
WITH blk AS (SELECT (ctid::text::point)[0]::bigint AS b FROM wallet WHERE id = :hot_id),
key AS (SELECT decode(string_agg(substr(h, i, 2), '' ORDER BY i DESC), 'hex') AS le
        FROM (SELECT encode(int8send(:hot_id::bigint), 'hex') AS h) s, generate_series(1, 15, 2) AS i),
items AS (SELECT p.* FROM blk, heap_page_items(get_raw_page('wallet', blk.b::int)) p)
SELECT (SELECT b FROM blk) AS blkno,
       count(*) AS line_pointers,
       count(*) FILTER (WHERE lp_flags = 0) AS lp_unused,
       count(*) FILTER (WHERE lp_flags = 1) AS lp_normal,
       count(*) FILTER (WHERE lp_flags = 2) AS lp_redirect,
       count(*) FILTER (WHERE lp_flags = 3) AS lp_dead,
       count(*) FILTER (WHERE lp_flags = 1 AND substr(t_data, 1, 8) = (SELECT le FROM key)) AS hot_key_versions_on_page,
       count(*) FILTER (WHERE lp_flags = 1 AND (t_infomask2 & 32768) <> 0) AS heap_only_tuples,
       (SELECT upper - lower FROM page_header(get_raw_page('wallet', (SELECT b FROM blk)::int))) AS free_bytes
FROM items;

\echo '### all versions of the hot key in the heap (full walk of wallet)'
WITH key AS (SELECT decode(string_agg(substr(h, i, 2), '' ORDER BY i DESC), 'hex') AS le
             FROM (SELECT encode(int8send(:hot_id::bigint), 'hex') AS h) s, generate_series(1, 15, 2) AS i),
pages AS (SELECT generate_series(0, pg_relation_size('wallet') / current_setting('block_size')::int - 1) AS b),
v AS (
    SELECT pages.b, p.t_infomask2
    FROM pages, LATERAL heap_page_items(get_raw_page('wallet', pages.b::int)) p, key
    WHERE p.lp_flags = 1 AND substr(p.t_data, 1, 8) = key.le
)
SELECT count(*) AS hot_key_tuples,
       count(*) FILTER (WHERE (t_infomask2 & 32768) <> 0) AS heap_only,
       count(DISTINCT b) AS pages_with_hot_key,
       min(b) AS first_page, max(b) AS last_page
FROM v;

\echo '### ledger tail of the hot wallet'
SELECT * FROM bench.probe_ledger_tail(:hot_id);
SELECT bench.ledger_balance(:hot_id) AS ledger_balance_hot,
       (SELECT balance FROM wallet WHERE id = :hot_id) AS wallet_balance_hot;
