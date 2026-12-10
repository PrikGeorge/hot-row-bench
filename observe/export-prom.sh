#!/usr/bin/env bash
# Export the key Prometheus series of one run window to JSON files.
#
#   observe/export-prom.sh <start_epoch> <end_epoch> <out_dir> [prom_url]
#
#   start_epoch, end_epoch  Unix seconds (UTC) of the run window
#   out_dir                 e.g. results/<run>/prometheus (created if missing)
#   prom_url                default http://localhost:9090 (from the host);
#                           http://prometheus:9090 inside the compose network
#
# For every expression below it writes <out_dir>/<name>.json: the raw
# /api/v1/query_range response (resultType "matrix", one entry per label set).
# Step is 5 s (the scrape interval); if the window is longer than Prometheus'
# 11 000 points per series, the step is widened and recorded in _meta.json.
# _index.tsv lists name, number of series, status and the PromQL expression.
#
# The expressions are the ones of the Grafana dashboard "Hot row bench"
# (monitoring/grafana/dashboards/hot-row.json) with a fixed 30 s rate window,
# plus a 10 s variant of the hot p99, and without strategy/instance filters
# (one strategy per run).
#
# Never fails the run: if Prometheus (or curl) is unavailable it prints a
# warning and exits 0; a failing query is reported and skipped.
# Works in Git Bash on Windows and on Linux (bash + curl only).

set -u

# Git Bash: do not rewrite PromQL arguments that happen to look like POSIX
# paths. curl there is a native Windows binary, so it never gets a file path
# argument: responses are written through shell redirection.
export MSYS_NO_PATHCONV=1
export MSYS2_ARG_CONV_EXCL='*'

if [ $# -lt 3 ]; then
    echo "usage: $0 <start_epoch> <end_epoch> <out_dir> [prom_url=http://localhost:9090]" >&2
    exit 2
fi

START=$1
END=$2
OUT=$3
PROM=${4:-http://localhost:9090}
PROM=${PROM%/}

case "$START$END" in
    *[!0-9]*|'')
        echo "export-prom: start/end must be integer Unix seconds, got '$START' '$END'" >&2
        exit 2 ;;
esac
if [ "$END" -le "$START" ]; then
    echo "export-prom: end ($END) must be greater than start ($START)" >&2
    exit 2
fi

if ! command -v curl >/dev/null 2>&1; then
    echo "export-prom: WARNING curl not found, Prometheus export skipped" >&2
    exit 0
fi

if ! curl -sf --max-time 5 "$PROM/-/ready" >/dev/null 2>&1; then
    echo "export-prom: WARNING Prometheus at $PROM is not reachable, export skipped" >&2
    exit 0
fi

STEP=5
SPAN=$((END - START))
if [ $((SPAN / STEP)) -gt 11000 ]; then
    STEP=$(( (SPAN + 10999) / 11000 ))
fi

if ! mkdir -p "$OUT"; then
    echo "export-prom: WARNING cannot create $OUT, export skipped" >&2
    exit 0
fi

INDEX="$OUT/_index.tsv"
printf 'name\tseries\tstatus\texpr\n' > "$INDEX"
OK=0
FAILED=0

# q <name> <promql>
q() {
    local name=${1:-} expr=${2:-} file rc series status
    if [ -z "$name" ] || [ -z "$expr" ]; then
        echo "export-prom: WARNING malformed query entry '$name' skipped" >&2
        return 0
    fi
    file="$OUT/$name.json"
    curl -sS --max-time 60 \
        --data-urlencode "query=$expr" \
        --data-urlencode "start=$START" \
        --data-urlencode "end=$END" \
        --data-urlencode "step=$STEP" \
        "$PROM/api/v1/query_range" > "$file" 2>/dev/null
    rc=$?
    # Prometheus answers {"status":"success",...} or {"status":"error","error":...}.
    if [ $rc -eq 0 ] && grep -q '"status":"success"' "$file" 2>/dev/null; then
        series=$(grep -o '"metric":' "$file" | wc -l | tr -d ' ')
        status=ok
        OK=$((OK + 1))
    else
        series=0
        status="error_curl_${rc}"
        FAILED=$((FAILED + 1))
        echo "export-prom: WARNING $name failed (curl exit $rc): $(head -c 300 "$file" 2>/dev/null)" >&2
    fi
    printf '%s\t%s\t%s\t%s\n' "$name" "$series" "$status" "$expr" >> "$INDEX"
}

R='[30s]'

# --- operations and outcomes (server) --------------------------------------
q ops_applied_by_kind            "sum by (kind) (rate(bench_ops_total{outcome=\"applied\"}$R))"
q ops_all_by_kind                "sum by (kind) (rate(bench_ops_total$R))"
q ops_by_kind_outcome            "sum by (kind, outcome) (rate(bench_ops_total$R))"
q ops_by_instance_kind_outcome   "sum by (instance, kind, outcome) (rate(bench_ops_total$R))"
q error_ratio_by_kind            "(sum by (kind) (rate(bench_ops_total{outcome!~\"applied|rejected\"}$R)) or sum by (kind) (rate(bench_ops_total$R)) * 0) / sum by (kind) (rate(bench_ops_total$R))"
q check_violations_by_kind       "sum by (kind) (increase(bench_check_violations_total$R))"
q http_by_uri_status             "sum by (method, uri, status) (rate(http_server_requests_seconds_count{uri=~\"/wallets.*\"}$R))"

# --- server latency ---------------------------------------------------------
for op in change balance; do
    q "op_${op}_p50_by_kind"     "histogram_quantile(0.5, sum by (le, kind) (rate(bench_op_seconds_bucket{op=\"$op\"}$R)))"
    q "op_${op}_p99_by_kind"     "histogram_quantile(0.99, sum by (le, kind) (rate(bench_op_seconds_bucket{op=\"$op\"}$R)))"
    q "op_${op}_p999_by_kind"    "histogram_quantile(0.999, sum by (le, kind) (rate(bench_op_seconds_bucket{op=\"$op\"}$R)))"
done
q op_change_p99_by_kind_10s      "histogram_quantile(0.99, sum by (le, kind) (rate(bench_op_seconds_bucket{op=\"change\"}[10s])))"
q op_change_p99_by_instance_kind "histogram_quantile(0.99, sum by (le, instance, kind) (rate(bench_op_seconds_bucket{op=\"change\"}$R)))"
q op_mean_by_kind_op             "sum by (kind, op) (rate(bench_op_seconds_sum$R)) / sum by (kind, op) (rate(bench_op_seconds_count$R))"
q op_max_by_kind_op              "max by (kind, op) (bench_op_seconds_max)"

# --- client latency (k6 remote write) --------------------------------------
# Windowed quantiles need K6_PROMETHEUS_RW_TREND_AS_NATIVE_HISTOGRAM=true;
# the *_cumulative series are trend stats computed since the start of the test.
q k6_p50_by_scenario             "histogram_quantile(0.5, sum by (scenario) (rate(k6_http_req_duration_seconds$R)))"
q k6_p99_by_scenario             "histogram_quantile(0.99, sum by (scenario) (rate(k6_http_req_duration_seconds$R)))"
q k6_p999_by_scenario            "histogram_quantile(0.999, sum by (scenario) (rate(k6_http_req_duration_seconds$R)))"
q k6_p99_cumulative_by_scenario  "max by (scenario) (k6_http_req_duration_p99)"
q k6_p999_cumulative_by_scenario "max by (scenario) (k6_http_req_duration_p999)"
q k6_reqs_by_scenario_status     "sum by (scenario, status) (rate(k6_http_reqs_total$R))"
q k6_dropped_iterations_by_scenario "sum by (scenario) (rate(k6_dropped_iterations_total$R))"
q k6_vus                         "sum(k6_vus)"

# --- Hikari -----------------------------------------------------------------
q hikari_pending_by_instance     "sum by (instance) (hikaricp_connections_pending)"
q hikari_active_by_instance      "sum by (instance) (hikaricp_connections_active)"
q hikari_acquire_p99_by_instance "histogram_quantile(0.99, sum by (le, instance) (rate(hikaricp_connections_acquire_seconds_bucket$R)))"
q hikari_acquire_mean_by_instance "sum by (instance) (rate(hikaricp_connections_acquire_seconds_sum$R)) / sum by (instance) (rate(hikaricp_connections_acquire_seconds_count$R))"
q hikari_acquire_max_by_instance "max by (instance) (hikaricp_connections_acquire_seconds_max)"
q hikari_timeouts_by_instance    "sum by (instance) (rate(hikaricp_connections_timeout_total$R))"

# --- bulkhead (BENCH_BULKHEAD) ----------------------------------------------
q bulkhead_waiting_by_instance   "sum by (instance) (bench_bulkhead_waiting)"
q bulkhead_wait_p99_by_instance  "histogram_quantile(0.99, sum by (le, instance) (rate(bench_bulkhead_wait_seconds_bucket$R)))"
q bulkhead_wait_mean_by_instance "sum by (instance) (rate(bench_bulkhead_wait_seconds_sum$R)) / sum by (instance) (rate(bench_bulkhead_wait_seconds_count$R))"
q bulkhead_refused_by_outcome    "sum by (outcome) (rate(bench_ops_total{outcome=~\"bulkhead_rejected|bulkhead_timeout\"}$R))"

# --- @Version ---------------------------------------------------------------
# attempts per finished operation: the denominator is applied + rejected (200 + 409), otherwise
# the ratio explodes when the balance sits at zero and only 409s are left
q optimistic_attempts_per_finished_by_kind "sum by (kind) (rate(bench_optimistic_attempts_total$R)) / sum by (kind) (rate(bench_ops_total{outcome=~\"applied|rejected\"}$R))"
q optimistic_attempts_by_kind_result "sum by (kind, result) (rate(bench_optimistic_attempts_total$R))"
q optimistic_conflicts_by_kind   "sum by (kind) (rate(bench_optimistic_conflicts_total$R))"
q optimistic_retries_exhausted_by_kind "sum by (kind) (rate(bench_ops_total{outcome=\"retries_exhausted\"}$R))"

# --- ledger -----------------------------------------------------------------
q ledger_tail_rows               "max by (instance) (bench_ledger_tail_rows)"
q ledger_rollup_lag_xids         "max by (instance) (bench_ledger_rollup_lag_xids)"
q ledger_rollup_mean_seconds     "sum by (instance) (rate(bench_ledger_rollup_seconds_sum$R)) / sum by (instance) (rate(bench_ledger_rollup_seconds_count$R))"
q ledger_rollup_max_seconds      "max by (instance) (bench_ledger_rollup_seconds_max)"
q ledger_probe_buffers           "max(hotrow_probe_ledger_shared_hit + hotrow_probe_ledger_shared_read)"
q ledger_probe_heap_fetches      "max(hotrow_probe_ledger_heap_fetches)"
q ledger_probe_tail_rows         "max(hotrow_probe_ledger_tail_rows)"
q ledger_probe_exec_seconds      "max(hotrow_probe_ledger_exec_seconds)"
q ledger_inserts_rate            "sum by (relation) (rate(hotrow_table_n_tup_ins{relation=~\"ledger|wallet_snapshot\"}$R))"

# --- PostgreSQL ---------------------------------------------------------------
q pg_xact_commit_rate            "sum(rate(hotrow_db_xact_commit$R))"
q pg_xact_rollback_rate          "sum(rate(hotrow_db_xact_rollback$R))"
q pg_wait_sessions_by_event      "sum by (backend, state, wait_event_type, wait_event) (hotrow_wait_sessions)"
q pg_sessions_by_state           "sum by (backend, state) (hotrow_sessions_count)"
q pg_xmin_age_by_holder          "max by (holder) (hotrow_xmin_age_xids)"
q pg_xmin_oldest_xact_seconds    "max by (holder) (hotrow_xmin_oldest_xact_seconds)"
q pg_wallet_hot_update_share     "sum(rate(hotrow_table_n_tup_hot_upd{relation=\"wallet\"}$R)) / sum(rate(hotrow_table_n_tup_upd{relation=\"wallet\"}$R))"
q pg_wallet_newpage_update_share "sum(rate(hotrow_table_n_tup_newpage_upd{relation=\"wallet\"}$R)) / sum(rate(hotrow_table_n_tup_upd{relation=\"wallet\"}$R))"
q pg_wallet_updates_rate         "sum(rate(hotrow_table_n_tup_upd{relation=\"wallet\"}$R))"
q pg_table_dead_tuples           "max by (relation) (hotrow_table_n_dead_tup)"
q pg_table_autovacuum_count      "max by (relation) (hotrow_table_autovacuum_count)"
q pg_vacuum_running              "max by (relation, phase) (hotrow_vacuum_running)"
q pg_relation_size_bytes         "max by (relation) (hotrow_relation_size_bytes)"
q pg_probe_wallet_buffers        "max(hotrow_probe_wallet_shared_hit + hotrow_probe_wallet_shared_read)"
q pg_probe_wallet_exec_seconds   "max(hotrow_probe_wallet_exec_seconds)"
q pg_stmt_calls_rate             "sum by (queryid, query) (rate(hotrow_stmt_calls$R))"
q pg_stmt_buffers_per_call       "(sum by (queryid, query) (rate(hotrow_stmt_shared_blks_hit$R) + rate(hotrow_stmt_shared_blks_read$R)) / sum by (queryid, query) (rate(hotrow_stmt_calls$R))) and sum by (queryid, query) (rate(hotrow_stmt_calls$R)) > 0"
q pg_stmt_exec_seconds_per_call  "(sum by (queryid, query) (rate(hotrow_stmt_exec_seconds$R)) / sum by (queryid, query) (rate(hotrow_stmt_calls$R))) and sum by (queryid, query) (rate(hotrow_stmt_calls$R)) > 0"
q pg_stmt_wal_bytes_per_call     "(sum by (queryid, query) (rate(hotrow_stmt_wal_bytes$R)) / sum by (queryid, query) (rate(hotrow_stmt_calls$R))) and sum by (queryid, query) (rate(hotrow_stmt_calls$R)) > 0"
q pg_wal_bytes_rate              "sum(rate(hotrow_wal_bytes$R))"
q pg_wal_records_rate            "sum(rate(hotrow_wal_records$R))"
q pg_wal_fpi_rate                "sum(rate(hotrow_wal_fpi$R))"
q pg_wal_fsync_rate              "sum by (backend_type) (rate(hotrow_wal_io_fsyncs$R))"
q pg_wal_fsync_mean_seconds      "sum by (backend_type) (rate(hotrow_wal_io_fsync_seconds$R)) / sum by (backend_type) (rate(hotrow_wal_io_fsyncs$R))"

# --- JVM --------------------------------------------------------------------
q jvm_cpu_cores_by_instance      "sum by (instance) (rate(process_cpu_time_ns_total$R)) / 1e9 or sum by (instance) (process_cpu_usage * system_cpu_count)"
q jvm_gc_pause_share_by_instance "sum by (instance) (rate(jvm_gc_pause_seconds_sum$R))"
q jvm_gc_pause_max_by_instance   "max by (instance) (jvm_gc_pause_seconds_max)"
q jvm_heap_used_by_instance      "sum by (instance) (jvm_memory_used_bytes{area=\"heap\"})"

# --- scrape health ----------------------------------------------------------
q up                             "up"

cat > "$OUT/_meta.json" <<EOF
{
  "prometheus": "$PROM",
  "start": $START,
  "end": $END,
  "step_seconds": $STEP,
  "rate_window": "30s",
  "exported_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "queries_ok": $OK,
  "queries_failed": $FAILED
}
EOF

echo "export-prom: $OK queries exported to $OUT (step ${STEP}s), $FAILED failed" >&2
exit 0
