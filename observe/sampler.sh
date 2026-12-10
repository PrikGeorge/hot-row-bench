#!/usr/bin/env bash
# Postgres observers for one run. Runs inside the pgtools container:
#   docker compose run -d --rm --name <name> pgtools /observe/sampler.sh /results/<run>/samples <seconds>
#
# Four psql loops (\watch), each appends CSV rows; the header is written once:
#   wait_events.csv  every 0.1 s  pg_stat_activity grouped by backend_type/state/wait event
#   stmts.csv        every 10 s   pg_stat_statements for statements on wallet / ledger (cumulative)
#   tables.csv       every 10 s   pg_stat_user_tables + sizes + VACUUM progress
#                                 + pg_stat_checkpointer (same values on every row of a ts)
#   probe.csv        every 30 s   bench.probe_wallet(1), bench.probe_ledger_tail(1)
# Stops after <seconds> or on SIGTERM / SIGINT (docker stop), flushing what it has.
set -uo pipefail

OUT="${1:?usage: sampler.sh <out_dir> <seconds> [hot_id]}"
SECS="${2:?usage: sampler.sh <out_dir> <seconds> [hot_id]}"
HOT_ID="${3:-${BENCH_HOT_WALLET_ID:-1}}"
mkdir -p "$OUT"

# Our own sessions are tagged and excluded from wait_events.
export PGAPPNAME=bench-sampler
export PGCONNECT_TIMEOUT=10

pids=()
stop() {
    trap - TERM INT
    for p in "${pids[@]}"; do kill -TERM "$p" 2>/dev/null; done
    wait 2>/dev/null
    echo "sampler: stopped ($(date -u +%FT%TZ))"
    exit 0
}
trap stop TERM INT

# count = floor(SECS / interval) + 1 (the first sample is taken at t = 0)
count_for() { awk -v s="$SECS" -v i="$1" 'BEGIN { print int(s / i + 1e-9) + 1 }'; }

# loop <name> <interval_s> <header> <sql>
loop() {
    local name="$1" interval="$2" header="$3" sql="$4" file="$OUT/$1.csv"
    [ -s "$file" ] || printf '%s\n' "$header" > "$file"
    local n
    n="$(count_for "$interval")"
    # psql output in csv + tuples_only: no header, no \watch title, one row per line.
    # PGOPTIONS keeps the observers from waiting on locks or running away.
    PGOPTIONS="-c lock_timeout=1000 -c statement_timeout=20000" \
    psql -X -q -v ON_ERROR_STOP=0 --csv -t >> "$file" 2>> "$OUT/sampler-errors.log" <<SQL &
SET application_name = 'bench-sampler-$name';
SET pg_stat_statements.track = none;
$sql
\\watch i=$interval c=$n
SQL
    pids+=("$!")
}

TS="to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.MS')"

loop wait_events 0.1 \
  "ts,backend_type,state,wait_event_type,wait_event,sessions,max_xmin_age" \
  "SELECT $TS,
       backend_type,
       coalesce(state, ''),
       coalesce(wait_event_type, CASE WHEN state = 'active' THEN 'CPU' ELSE '' END),
       coalesce(wait_event, CASE WHEN state = 'active' THEN 'CPU' ELSE '' END),
       count(*),
       coalesce(max(age(backend_xmin)), 0)
FROM pg_stat_activity
WHERE pid <> pg_backend_pid()
  AND coalesce(application_name, '') NOT LIKE 'bench-sampler%'
  AND coalesce(application_name, '') <> 'postgres_exporter'
  AND backend_type IN ('client backend', 'autovacuum worker', 'walwriter', 'checkpointer',
                       'background writer', 'io worker', 'autovacuum launcher', 'walsender')
GROUP BY 2, 3, 4, 5
ORDER BY 2, 3, 4, 5"

loop stmts 10 \
  "ts,queryid,toplevel,calls,total_exec_time_ms,rows,shared_blks_hit,shared_blks_read,shared_blks_dirtied,shared_blks_written,wal_records,wal_fpi,wal_bytes,query" \
  "SELECT $TS, queryid, toplevel, calls, round(total_exec_time::numeric, 3), rows,
       shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,
       wal_records, wal_fpi, wal_bytes,
       left(regexp_replace(query, '\s+', ' ', 'g'), 300)
FROM pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
  AND (query ~* '\m(wallet|ledger|wallet_snapshot|ledger_rollup_state)\M'
       OR query ~* 'pg_advisory_xact_lock'
       OR query ~* 'bench\.ledger_debit')
  AND query !~* '(pg_stat|bench\.(probe_|reset|wallet_pkey|ensure|ledger_balance)|EXPLAIN|pg_relation_size|pgstat|heap_page_items|bt_page_items)'
ORDER BY queryid, toplevel"

loop tables 10 \
  "ts,rel,n_tup_ins,n_tup_upd,n_tup_hot_upd,n_tup_newpage_upd,n_tup_del,n_live_tup,n_dead_tup,autovacuum_count,vacuum_count,last_autovacuum,heap_bytes,index_bytes,pkey_bytes,total_bytes,vacuum_phase,vacuum_heap_blks_total,vacuum_heap_blks_scanned,vacuum_heap_blks_vacuumed,vacuum_index_vacuum_count,vacuum_dead_tuple_bytes,ckpt_num_timed,ckpt_num_requested,ckpt_num_done,ckpt_write_time_ms,ckpt_sync_time_ms,ckpt_buffers_written" \
  "WITH rels(rel) AS (VALUES ('wallet'), ('ledger'), ('wallet_snapshot'), ('ledger_rollup_state')),
members AS (
    SELECT r.rel, t.relid
    FROM rels r
    CROSS JOIN LATERAL (
        -- pg_partition_tree() returns nothing useful for a plain table
        SELECT p.relid FROM pg_partition_tree(r.rel::regclass) p WHERE p.isleaf
        UNION
        SELECT c.oid FROM pg_class c WHERE c.oid = r.rel::regclass AND c.relkind = 'r'
    ) t
),
st AS (
    SELECT m.rel,
           sum(s.n_tup_ins) AS n_tup_ins, sum(s.n_tup_upd) AS n_tup_upd,
           sum(s.n_tup_hot_upd) AS n_tup_hot_upd, sum(s.n_tup_newpage_upd) AS n_tup_newpage_upd,
           sum(s.n_tup_del) AS n_tup_del, sum(s.n_live_tup) AS n_live_tup, sum(s.n_dead_tup) AS n_dead_tup,
           sum(s.autovacuum_count) AS autovacuum_count, sum(s.vacuum_count) AS vacuum_count,
           max(s.last_autovacuum) AS last_autovacuum,
           sum(pg_relation_size(m.relid)) AS heap_bytes,
           sum(pg_indexes_size(m.relid)) AS index_bytes,
           sum(pg_total_relation_size(m.relid)) AS total_bytes
    FROM members m JOIN pg_stat_user_tables s ON s.relid = m.relid
    GROUP BY m.rel
),
pk AS (
    SELECT r.rel, coalesce(sum(pg_relation_size(i.indexrelid)), 0) AS pkey_bytes
    FROM rels r JOIN members m ON m.rel = r.rel
    LEFT JOIN pg_index i ON i.indrelid = m.relid AND i.indisprimary
    GROUP BY r.rel
),
vac AS (
    SELECT m.rel, max(p.phase) AS phase, sum(p.heap_blks_total) AS heap_blks_total,
           sum(p.heap_blks_scanned) AS heap_blks_scanned, sum(p.heap_blks_vacuumed) AS heap_blks_vacuumed,
           sum(p.index_vacuum_count) AS index_vacuum_count, sum(p.dead_tuple_bytes) AS dead_tuple_bytes
    FROM members m JOIN pg_stat_progress_vacuum p ON p.relid = m.relid
    GROUP BY m.rel
)
SELECT $TS, st.rel, n_tup_ins, n_tup_upd, n_tup_hot_upd, n_tup_newpage_upd, n_tup_del,
       n_live_tup, n_dead_tup, autovacuum_count, vacuum_count,
       coalesce(to_char(last_autovacuum AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS'), ''),
       heap_bytes, index_bytes, pk.pkey_bytes, total_bytes,
       coalesce(vac.phase, ''), coalesce(vac.heap_blks_total, 0), coalesce(vac.heap_blks_scanned, 0),
       coalesce(vac.heap_blks_vacuumed, 0), coalesce(vac.index_vacuum_count, 0), coalesce(vac.dead_tuple_bytes, 0),
       ck.num_timed, ck.num_requested, ck.num_done, round(ck.write_time::numeric, 1), round(ck.sync_time::numeric, 1),
       ck.buffers_written
FROM st JOIN pk USING (rel) LEFT JOIN vac USING (rel) CROSS JOIN pg_stat_checkpointer ck
ORDER BY st.rel"

loop probe 30 \
  "ts,wallet_shared_hit,wallet_shared_read,wallet_exec_ms,ledger_shared_hit,ledger_shared_read,ledger_heap_fetches,ledger_tail_rows,ledger_exec_ms" \
  "SELECT $TS, w.shared_hit, w.shared_read, w.exec_ms,
       l.shared_hit, l.shared_read, l.heap_fetches, l.tail_rows, l.exec_ms
FROM bench.probe_wallet($HOT_ID) w, bench.probe_ledger_tail($HOT_ID) l"

echo "sampler: started ${#pids[@]} loops for ${SECS}s into $OUT ($(date -u +%FT%TZ))"
wait
echo "sampler: finished ($(date -u +%FT%TZ))"
