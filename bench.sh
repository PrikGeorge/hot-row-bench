#!/usr/bin/env bash
# Hot-row bench driver. Works from Git Bash on Windows and from Linux / WSL.
#
#   ./bench.sh up [--monitoring]            postgres (+ prometheus, grafana, exporter), build the app image
#   ./bench.sh down [--volumes]
#   ./bench.sh calibrate [seconds]          pg_test_fsync + pgbench: C = max over -c 1..200, C_pess_*
#   ./bench.sh run <strategy> <hot_rate> <debit_share> [options]
#                                           hot_rate: ops/s (300) or a share of C (0.5C)
#   ./bench.sh sweep <strategy> [hot_rates] [debit_shares] [run options]
#                                           default rates: 0.1 .. 2.0 x C of the last calibration
#   ./bench.sh campaign [campaign options] [run options]
#                                           repeats x shuffled strategies x points, C before/after, summary
#   ./bench.sh grid <strategy> <hot_rate> <debit> NAME=v1,v2 [NAME=...] [run options]
#                                           cartesian product of BENCH_* / compose variables
#   ./bench.sh summarize <campaign-dir | run-dir ...> [--out DIR]   median [min-max] table (CSV + md)
#   ./bench.sh sqllog <strategy>            the SQL each strategy really sends
#   ./bench.sh smoke                        30 s run of every strategy + oracle (409 path on), table
#   ./bench.sh report <results-dir>
#
# run options:
#   --duration 10m  --cold-rate N  --read-rate N  --amount N  --hot-initial N (default 10^12)
#   --hold-mode snapshot|xid  --hold-at 5m  --hold-for 10m     hold the xmin horizon
#        (aliases --hold-xmin-at / --hold-xmin-for; without --duration the run lasts
#         hold_at + hold_for + max(hold_for, 5m))
#   --bulkhead off|block|reject|queue  --bulkhead-limit N  --retry-max N  --retry-delay N  --pool-size N
#   --env KEY=VALUE  (any BENCH_* / compose variable, repeatable)
#   --c-ref N  (C for "0.5C" rates and the C share in the name; default: last calibration)
#   --tag X  --no-warmup  --warmup-seconds N  --warmup-fraction F  --max-vus N  --read-max-vus N
#   --preroll 60s   after the reset run the full target load for this long before the measured
#        window (not measured; ANALYZE 5 s in; the oracle counts from the balances after it)
#   --no-recreate   keep the running apps (debugging; BASE_URLS may point elsewhere)
# campaign options:
#   --repeats N (3)  --strategies a,b,..  --fractions 0.25,0.5,..  --debits 0.05,0.5  --seed N
#   --no-calibrate  --calib-seconds N (60)  --name X  --dry-run
# Environment: PIN=1 PIN_FILE=<compose file> adds a CPU pinning layout (cpuset per service)
#   for this machine. C_REF=N overrides the calibration.
set -euo pipefail
export MSYS_NO_PATHCONV=1          # Git Bash: keep /results/... /scripts/... as is
export MSYS2_ARG_CONV_EXCL='*'

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# docker.exe on Windows needs C:/... paths; pwd -W exists only in MSYS bash.
HERE_NATIVE="$( (cd "$HERE" && pwd -W) 2>/dev/null || printf '%s' "$HERE")"
PROJECT="${COMPOSE_PROJECT_NAME:-$(basename "$HERE" | tr '[:upper:]' '[:lower:]')}"
COMPOSE_ARGS=(-f "$HERE_NATIVE/docker-compose.yml")
# PIN_FILE: pinning layout of this machine (a compose file that sets cpuset per service)
if [ "${PIN:-0}" = 1 ]; then
    PIN_FILE="${PIN_FILE:-docker-compose.pin.yml}"
    [ -f "$HERE/$PIN_FILE" ] || { echo "PIN=1: no $PIN_FILE in $HERE" >&2; exit 1; }
    COMPOSE_ARGS+=(-f "$HERE_NATIVE/$PIN_FILE")
fi

STRATEGIES=(pessimistic pessimistic-nokey pessimistic-forupdate optimistic atomic ledger ledger-running)
APP_SERVICES=(app1 app2 app3 app4)
APP_PORTS=(18081 18082 18083 18084)
HOT_ID="${BENCH_HOT_WALLET_ID:-1}"
COLD_COUNT="${COLD_COUNT:-100000}"
COLD_INITIAL="${COLD_INITIAL:-1000000000}"          # 10^9
HOT_INITIAL_DEFAULT=1000000000000                    # 10^12: the balance check never refuses
ZIPF_S_DEFAULT=0.7
ZIPF_STRIDE_DEFAULT=7919
PGDATA_DIR=/var/lib/postgresql/18/docker
SUMMARIZE_IMAGE="${SUMMARIZE_IMAGE:-python:3.13-alpine}"
SWEEP_FRACTIONS_DEFAULT="0.1 0.25 0.5 0.7 0.8 0.9 1.0 1.2 1.5 2.0"
# SLO and resource flags
APP_THROTTLE_LIMIT_PCT=1        # APP_THROTTLED: throttled_usec > 1 % of the window
K6_BUSY_LIMIT_PCT=70            # K6_BUSY: mean CPU of k6 > 70 % of K6_CPUS

# Bind mounts on Linux keep host ownership: run tool containers as the caller.
USER_ARGS=()
case "$(uname -s)" in
    Linux) USER_ARGS=(--user "$(id -u):$(id -g)") ;;
esac

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
RDIR=""   # results dir of the current run (host path), for log()
log() {
    local line
    line="$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"
    printf '%s\n' "$line" >&2
    if [ -n "$RDIR" ] && [ -d "$RDIR" ]; then printf '%s\n' "$line" >> "$RDIR/events.log"; fi
}
die() { log "ERROR: $*"; exit 1; }
dc() { docker compose "${COMPOSE_ARGS[@]}" "$@"; }
pg() { dc exec -T postgres psql -X -q -U bench -d bench -v ON_ERROR_STOP=1 "$@"; }
pgval() { pg -At -c "$1"; }

# 10m / 90s / 1h / 600 -> seconds
dur_s() {
    local d="$1"
    case "$d" in
        *h) echo $(( ${d%h} * 3600 )) ;;
        *m) echo $(( ${d%m} * 60 )) ;;
        *s) echo $(( ${d%s} )) ;;
        *)  echo $(( d )) ;;
    esac
}

is_strategy() { local s; for s in "${STRATEGIES[@]}"; do [ "$s" = "$1" ] && return 0; done; return 1; }

# value of KEY in a KEY=VALUE file (last one wins), "" if absent; strips printf %q escaping
kv() {
    [ -f "$1" ] || return 0
    sed -n "s/^$2=//p" "$1" | tail -1 | sed -e "s/^\\\$'//" -e "s/'\$//" -e 's/\\\(.\)/\1/g'
}

wait_pg() {
    local i
    for ((i = 0; i < 120; i++)); do
        if dc exec -T postgres pg_isready -q -U bench -d bench 2>/dev/null; then
            # init scripts finish before the final server start; check the schema too
            if [ "$(pgval "SELECT to_regprocedure('bench.reset(bigint,bigint,integer)') IS NOT NULL" 2>/dev/null)" = t ]; then
                return 0
            fi
        fi
        sleep 1
    done
    die "postgres is not ready after 120 s"
}

ensure_pg() {
    dc up -d postgres >/dev/null 2>&1 || dc up -d postgres
    wait_pg
}

# Re-apply the bench.* functions from db/init (idempotent CREATE OR REPLACE):
# the init script runs only on an empty volume, fixes must still reach it.
apply_functions() {
    local f="$HERE/db/init/01-schema.sql"
    if grep -q '^CREATE OR REPLACE FUNCTION bench.ensure_ledger_partitions' "$f"; then
        sed -n '/^CREATE OR REPLACE FUNCTION bench.ensure_ledger_partitions/,$p' "$f" | pg -o /dev/null
        log "bench.* functions re-applied from db/init/01-schema.sql"
    fi
}

monitoring_up() {
    [ -n "$(dc --profile monitoring ps -q --status running prometheus 2>/dev/null)" ]
}

# Recreate app1..app4 with the exported BENCH_* environment and wait for health.
recreate_apps() {
    local strategy="$1" p i ok s
    export BENCH_STRATEGY="$strategy"
    log "recreating app1..app4 with BENCH_STRATEGY=$strategy"
    dc up -d --force-recreate --no-deps "${APP_SERVICES[@]}"
    for p in "${APP_PORTS[@]}"; do
        ok=0
        for ((i = 0; i < ${APP_HEALTH_TIMEOUT_S:-240}; i++)); do
            if curl -fsS -m 2 "http://127.0.0.1:$p/actuator/health" 2>/dev/null | grep -q '"UP"'; then ok=1; break; fi
            sleep 1
        done
        [ "$ok" = 1 ] || die "app on port $p is not healthy (docker compose logs app$(( p - 18080 )))"
    done
    # The metrics carry the strategy tag: refuse to measure the wrong participant.
    for p in "${APP_PORTS[@]}"; do
        s="$(curl -fsS -m 5 "http://127.0.0.1:$p/actuator/prometheus" 2>/dev/null \
             | grep -o 'strategy="[^"]*"' | sort -u | tr '\n' ' ' || true)"
        if [ -n "$s" ] && [ "$s" != "strategy=\"$strategy\" " ]; then
            die "app on port $p reports $s, expected strategy=\"$strategy\""
        fi
    done
    log "apps healthy"
}

image_info() {
    docker image inspect --format '{{.Id}} {{json .RepoDigests}}' "$1" 2>/dev/null || echo "absent"
}

# Latest calibration with a usable C for the given fsync mode (on|off): results dir or "".
latest_calibration() {
    local want="${1:-on}" d best=""
    for d in "$HERE"/results/calibration-*; do
        [ -f "$d/summary.txt" ] || continue
        case "$want:$d" in
            off:*-fsyncoff) ;;
            off:*) continue ;;
            *:*-fsyncoff) continue ;;
        esac
        grep -qE '^C = [0-9]' "$d/summary.txt" || continue
        best="$d"
    done
    printf '%s' "$best"
}
calib_value() { # <calibration dir> <key: C | C64 | C200 | C_pess_nokey | C_pess_forupdate>
    sed -nE "s/^$2 = ([0-9]+).*/\\1/p" "$1/summary.txt" 2>/dev/null | head -1
}

# "300" -> 300; "0.5C" -> round(0.5 x C)
resolve_rate() { # <spec> <C or "">
    local spec="$1" c="${2:-}" f
    case "$spec" in
        *C|*c)
            f="${spec%[Cc]}"
            [[ "$f" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "bad rate '$spec'"
            [ -n "$c" ] || die "rate '$spec' is a share of C, but there is no calibration (./bench.sh calibrate, or --c-ref N / C_REF=N)"
            awk -v f="$f" -v c="$c" 'BEGIN { printf "%d", f * c + 0.5 }' ;;
        *)
            [[ "$spec" =~ ^[0-9]+$ ]] || die "hot_rate must be an integer or a share of C like 0.5C (got '$spec')"
            printf '%s' "$spec" ;;
    esac
}

# Expected fsync mode of the server (before it is (re)started by compose)
fsync_mode() { case "${PG_FSYNC:-on}" in off|false|0) echo off ;; *) echo on ;; esac; }
# C of the latest calibration for the current fsync mode, unless C_REF is set
# C_BASE=loaded (default): C_loaded of that calibration (the hot row under the cold
# background, pilot-notes section 4), falling back to C; C_BASE=isolated: C.
default_c() {
    local d v=""
    if [ -n "${C_REF:-}" ]; then printf '%s' "$C_REF"; return; fi
    d="$(latest_calibration "$(fsync_mode)")"
    [ -n "$d" ] || return 0
    if [ "${C_BASE:-loaded}" = loaded ]; then
        v="$(calib_value "$d" C_loaded)"
        [ -n "$v" ] || log "WARN: no C_loaded in ${d#"$HERE"/}: shares of C are taken from the isolated C"
    fi
    [ -n "$v" ] || v="$(calib_value "$d" C)"
    printf '%s' "$v"
    return 0
}

# Zipf(s) over N ranks: share of rank 1 (same CDF as load/hot-row.js)
zipf_p1() { awk -v s="$1" -v n="$2" 'BEGIN { h = 0; for (k = 1; k <= n; k++) h += 1 / k ^ s; printf "%.6f", 1 / h }'; }

# ---------------------------------------------------------------------------
# up / down
# ---------------------------------------------------------------------------
cmd_up() {
    local monitoring=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --monitoring) monitoring=1 ;;
            *) die "up: unknown option $1" ;;
        esac
        shift
    done
    ensure_pg
    apply_functions
    if [ "$monitoring" = 1 ]; then
        dc --profile monitoring up -d prometheus postgres-exporter grafana
        log "monitoring: prometheus http://localhost:9090, grafana http://localhost:3000"
    fi
    if [ "${BENCH_SKIP_BUILD:-0}" = 1 ] && docker image inspect hot-row-bench-app:latest >/dev/null 2>&1; then
        # the image was built elsewhere and loaded with docker load: same artefact everywhere
        log "BENCH_SKIP_BUILD=1: keeping hot-row-bench-app:latest ($(image_info hot-row-bench-app:latest | cut -c1-19))"
    elif [ -f "$HERE/app/Dockerfile" ]; then
        log "building hot-row-bench-app:latest"
        dc build app1
    else
        log "WARN: app/Dockerfile not found, app image not built"
    fi
    dc --profile tools pull -q k6 >/dev/null 2>&1 || true
    docker image inspect "$SUMMARIZE_IMAGE" >/dev/null 2>&1 || docker pull -q "$SUMMARIZE_IMAGE" >/dev/null 2>&1 || true
    log "up: done"
}

cmd_down() {
    local vol=()
    if [ "${1:-}" = "--volumes" ]; then vol=(-v); fi
    dc --profile tools --profile monitoring down --remove-orphans ${vol[@]+"${vol[@]}"}
}

# ---------------------------------------------------------------------------
# calibrate
# ---------------------------------------------------------------------------
cmd_calibrate() {
    local secs="${1:-60}" ts dir fs sfx="" c
    ensure_pg
    fs="$(pgval 'SHOW fsync')"
    [ "$fs" = off ] && sfx="-fsyncoff"
    ts="$(date +%Y%m%d-%H%M%S)"
    dir="$HERE/results/calibration-$ts$sfx"
    mkdir -p "$dir"; RDIR="$dir"
    log "calibrate: ${secs}s per pgbench run into results/calibration-$ts$sfx (fsync=$fs)"
    # C is the ceiling of Postgres alone: nobody else may touch the hot row.
    # The apps are recreated by every run anyway (CALIB_STOP_APPS=0 keeps them).
    if [ "${CALIB_STOP_APPS:-1}" = 1 ]; then
        log "stopping app1..app4 for the calibration"
        dc stop "${APP_SERVICES[@]}" >/dev/null 2>&1 || true
    fi
    local foreign
    foreign="$(pgval "SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND state <> 'idle' AND coalesce(application_name, '') <> 'postgres_exporter'")"
    [ "$foreign" = 0 ] || log "WARN: $foreign other non-idle client sessions: the ceiling may be understated (see settings.txt)"
    {
        echo "# other client sessions at start:"
        pg -c "SELECT application_name, client_addr, state, count(*) FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() GROUP BY 1, 2, 3 ORDER BY 1"
        echo "# $(date -u +%FT%TZ)"
        pgval "SELECT version()"
        pg -c "SELECT name, setting, unit FROM pg_settings WHERE name IN ('synchronous_commit','wal_sync_method','fsync','full_page_writes','data_checksums','checkpoint_timeout','max_wal_size','wal_level','shared_buffers','commit_delay','commit_siblings','max_connections','wal_buffers','io_method','huge_pages') ORDER BY name"
        echo "docker: $(docker info --format 'NCPU={{.NCPU}} MemTotal={{.MemTotal}} OS={{.OperatingSystem}} Kernel={{.KernelVersion}} Server={{.ServerVersion}}')"
        echo "PIN=${PIN:-0} PG_FSYNC=${PG_FSYNC:-on}"
        echo "apps running during calibration: $(dc ps -q --status running "${APP_SERVICES[@]}" 2>/dev/null | wc -l | tr -d ' ')"
        echo "postgres image: $(image_info postgres:18.7)"
    } > "$dir/settings.txt" 2>&1

    log "pg_test_fsync on the PGDATA volume ($PGDATA_DIR)"
    dc exec -T -u postgres postgres pg_test_fsync -s "${FSYNC_SECS:-5}" -f "$PGDATA_DIR/pg_test_fsync.tmp" \
        > "$dir/pg_test_fsync.txt" 2>&1 || log "WARN: pg_test_fsync failed (see pg_test_fsync.txt)"

    local maxconn reserved
    maxconn="$(pgval 'SHOW max_connections')"
    reserved="$(pgval "SELECT current_setting('superuser_reserved_connections')::int + current_setting('reserved_connections')::int")"
    run_pgbench() { # <label> <script> <clients>
        local label="$1" script="$2" c="$3" j used f
        j=$(( c < 8 ? c : 8 ))
        f="$dir/pgbench-$label-c$c"
        used="$(pgval "SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend'")"
        if [ $(( c + used + reserved + 1 )) -gt "$maxconn" ]; then
            log "WARN: pgbench $label -c $c skipped: $used sessions + $c > max_connections $maxconn - $reserved reserved"
            echo "skipped: $used sessions + $c clients > max_connections $maxconn" > "$f.txt"
            return 0
        fi
        pg -o /dev/null -v hot_initial="$HOT_INITIAL_DEFAULT" -v cold_initial="$COLD_INITIAL" \
           -v cold_count="$COLD_COUNT" < "$HERE/db/ops/prepare-run.sql"
        log "pgbench $label -c $c -j $j -T $secs"
        dc run --rm -T --no-deps ${USER_ARGS[@]+"${USER_ARGS[@]}"} pgtools \
            -c "pgbench -n -M prepared -f $script -c $c -j $j -T $secs -P 5" \
            > "$f.txt" 2>&1 || log "WARN: pgbench $label -c $c failed"
        # pgbench backends flush their table stats on exit
        sleep 1
        pgval "SELECT 'n_tup_upd=' || n_tup_upd || ' n_tup_hot_upd=' || n_tup_hot_upd || ' n_tup_newpage_upd=' || n_tup_newpage_upd
               || ' hot_pct=' || coalesce(round(100.0 * n_tup_hot_upd / nullif(n_tup_upd, 0), 2)::text, '-')
               || ' newpage_pct=' || coalesce(round(100.0 * n_tup_newpage_upd / nullif(n_tup_upd, 0), 2)::text, '-')
               FROM pg_stat_user_tables WHERE relname = 'wallet'" > "$f.stats" 2>&1 || true
    }
    local hot_clients="${CALIB_CLIENTS:-1 4 8 16 32 64 200}" pess_clients="${CALIB_PESS_CLIENTS:-8 64}"
    for c in $hot_clients; do run_pgbench hot /calib/update.sql "$c"; done
    run_pgbench cold /calib/update-cold.sql 64
    for c in $pess_clients; do
        run_pgbench pess-nokey /calib/pessimistic-nokey.sql "$c"
        run_pgbench pess-forupdate /calib/pessimistic-forupdate.sql "$c"
    done

    # C_loaded (pilot-notes, section 4): the same hot-row statement while a rate-limited
    # background of cold-row updates (the runs' cold writes) shares the WAL flush.
    # Under load a commit waits for other transactions' WAL, the row lock is held
    # until then, so the hot row gives less than C. Shares of C in runs are taken
    # from C_loaded by default (C_BASE=loaded).
    local bg_rate="${CALIB_BG_RATE:-3800}" bg_clients="${CALIB_BG_CLIENTS:-64}"
    run_loaded() { # <label> <script> <clients>
        local label="$1" script="$2" c="$3" j used f bgpid
        j=$(( c < 8 ? c : 8 ))
        f="$dir/pgbench-$label-bg-c$c"
        used="$(pgval "SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend'")"
        if [ $(( c + bg_clients + used + reserved + 1 )) -gt "$maxconn" ]; then
            log "WARN: loaded pgbench $label -c $c skipped: not enough connections"
            echo "skipped: $used sessions + $c + $bg_clients clients > max_connections $maxconn" > "$f.txt"
            return 0
        fi
        pg -o /dev/null -v hot_initial="$HOT_INITIAL_DEFAULT" -v cold_initial="$COLD_INITIAL" \
           -v cold_count="$COLD_COUNT" < "$HERE/db/ops/prepare-run.sql"
        log "pgbench $label -c $c -T $secs under cold background ${bg_rate}/s (-c $bg_clients)"
        dc run --rm -T --no-deps ${USER_ARGS[@]+"${USER_ARGS[@]}"} pgtools \
            -c "pgbench -n -M prepared -f /calib/update-cold.sql -c $bg_clients -j 8 -R $bg_rate -T $(( secs + 15 )) -P 5" \
            > "$f.bg.txt" 2>&1 &
        bgpid=$!
        sleep 8
        dc run --rm -T --no-deps ${USER_ARGS[@]+"${USER_ARGS[@]}"} pgtools \
            -c "pgbench -n -M prepared -f $script -c $c -j $j -T $secs -P 5" \
            > "$f.txt" 2>&1 || log "WARN: loaded pgbench $label -c $c failed"
        wait "$bgpid" || log "WARN: background pgbench for $label -c $c failed"
    }
    local loaded_clients="${CALIB_LOADED_CLIENTS:-1 4 8 16 64}" loaded_pess_clients="${CALIB_LOADED_PESS_CLIENTS:-8}"
    if [ "${CALIB_LOADED:-1}" = 1 ]; then
        for c in $loaded_clients; do run_loaded hot /calib/update.sql "$c"; done
        for c in $loaded_pess_clients; do run_loaded pess-nokey /calib/pessimistic-nokey.sql "$c"; done
    fi

    tps_of() { sed -nE 's/^tps = ([0-9.]+).*/\1/p' "$1" 2>/dev/null | tail -1; }
    best_of() { # <label> <clients...> -> "tps c" of the max
        local label="$1" c t best="" bc=""; shift
        for c in "$@"; do
            t="$(tps_of "$dir/pgbench-$label-c$c.txt")"
            [ -n "$t" ] || continue
            if [ -z "$best" ] || awk -v a="$t" -v b="$best" 'BEGIN { exit !(a > b) }'; then best="$t"; bc="$c"; fi
        done
        [ -n "$best" ] && printf '%.0f %s' "$best" "$bc"
        return 0
    }
    local row label cl t lat st cmax cmaxc pn pf
    {
        echo "calibration $(date -u +%FT%TZ), ${secs}s per run, synchronous_commit=$(pgval 'SHOW synchronous_commit'), fsync=$fs"
        echo "fsync (pg_test_fsync, open_datasync/fdatasync 8kB single write, ops/sec):"
        grep -E '^\s+(open_datasync|fdatasync|fsync|fsync_writethrough|open_sync)\s' "$dir/pg_test_fsync.txt" | head -5 | sed 's/^/  /' || true
        printf '%-15s %-8s %12s %12s %9s %11s\n' run clients tps latency_ms hot_pct newpage_upd
        for row in $(for c in $hot_clients; do echo "hot:$c"; done) cold:64 \
                   $(for c in $pess_clients; do echo "pess-nokey:$c pess-forupdate:$c"; done); do
            label="${row%%:*}"; cl="${row#*:}"
            t="$(tps_of "$dir/pgbench-$label-c$cl.txt")"
            lat="$(sed -nE 's/^latency average = ([0-9.]+) ms/\1/p' "$dir/pgbench-$label-c$cl.txt" 2>/dev/null | tail -1)"
            st="$(cat "$dir/pgbench-$label-c$cl.stats" 2>/dev/null || true)"
            printf '%-15s %-8s %12s %12s %9s %11s\n' "$label" "$cl" "${t:-?}" "${lat:-?}" \
                "$(sed -nE 's/.*hot_pct=([^ ]+).*/\1/p' <<< "$st")" "$(sed -nE 's/.*n_tup_newpage_upd=([0-9]+).*/\1/p' <<< "$st")"
        done
        # shellcheck disable=SC2086
        read -r cmax cmaxc <<< "$(best_of hot $hot_clients)"
        echo "C = ${cmax:-?} tps (max over hot -c $hot_clients, at -c ${cmaxc:-?})"
        t="$(tps_of "$dir/pgbench-hot-c64.txt")";  echo "C64 = $( [ -n "$t" ] && printf '%.0f' "$t" || echo '?') tps"
        t="$(tps_of "$dir/pgbench-hot-c200.txt")"; echo "C200 = $( [ -n "$t" ] && printf '%.0f' "$t" || echo '?') tps"
        # shellcheck disable=SC2086
        pn="$(best_of pess-nokey $pess_clients)"; pf="$(best_of pess-forupdate $pess_clients)"
        echo "C_pess_nokey = ${pn%% *} tps (BEGIN; SELECT ... FOR NO KEY UPDATE; UPDATE; END; max over -c $pess_clients, at -c ${pn##* })"
        echo "C_pess_forupdate = ${pf%% *} tps (BEGIN; SELECT ... FOR UPDATE; UPDATE; END; max over -c $pess_clients, at -c ${pf##* })"
        if [ "${CALIB_LOADED:-1}" = 1 ]; then
            echo "under cold background: update-cold.sql -R ${bg_rate}/s -c $bg_clients (latency of the background includes rate-limit schedule lag)"
            printf '%-15s %-8s %12s %12s %12s %14s\n' run clients tps latency_ms bg_tps bg_latency_ms
            for row in $(for c in $loaded_clients; do echo "hot:$c"; done) $(for c in $loaded_pess_clients; do echo "pess-nokey:$c"; done); do
                label="${row%%:*}"; cl="${row#*:}"
                t="$(tps_of "$dir/pgbench-$label-bg-c$cl.txt")"
                lat="$(sed -nE 's/^latency average = ([0-9.]+) ms/\1/p' "$dir/pgbench-$label-bg-c$cl.txt" 2>/dev/null | tail -1)"
                printf '%-15s %-8s %12s %12s %12s %14s\n' "$label+bg" "$cl" "${t:-?}" "${lat:-?}" \
                    "$(tps_of "$dir/pgbench-$label-bg-c$cl.bg.txt")" \
                    "$(sed -nE 's/^latency average = ([0-9.]+) ms/\1/p' "$dir/pgbench-$label-bg-c$cl.bg.txt" 2>/dev/null | tail -1)"
            done
            # shellcheck disable=SC2086
            read -r cmax cmaxc <<< "$(best_of hot-bg $loaded_clients)"
            echo "C_loaded = ${cmax:-?} tps (max over hot -c $loaded_clients under cold background ${bg_rate}/s, at -c ${cmaxc:-?})"
            # shellcheck disable=SC2086
            pn="$(best_of pess-nokey-bg $loaded_pess_clients)"
            echo "C_pess_loaded = ${pn%% *} tps (pessimistic-nokey under cold background ${bg_rate}/s, max over -c $loaded_pess_clients, at -c ${pn##* })"
        fi
    } > "$dir/summary.txt"
    cat "$dir/summary.txt"
    # leave the data in a clean state for the next run
    pgval "SELECT bench.reset($HOT_INITIAL_DEFAULT, $COLD_INITIAL, $COLD_COUNT)" >/dev/null
}

# ---------------------------------------------------------------------------
# run: observers
# ---------------------------------------------------------------------------
STATS_PID=""; RES_PID=""; HOLD_PID=""; SAMPLER_NAME=""

stop_observers() {
    if [ -n "$HOLD_PID" ]; then
        kill "$HOLD_PID" 2>/dev/null || true
        pgval "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name = 'bench-xmin-holder'" \
            >/dev/null 2>&1 || true
        wait "$HOLD_PID" 2>/dev/null || true
        HOLD_PID=""
    fi
    if [ -n "$SAMPLER_NAME" ]; then
        docker stop -t 15 "$SAMPLER_NAME" >/dev/null 2>&1 || true
        SAMPLER_NAME=""
    fi
    local p
    for p in "$STATS_PID" "$RES_PID"; do
        [ -n "$p" ] || continue
        kill "$p" 2>/dev/null || true
        wait "$p" 2>/dev/null || true
    done
    STATS_PID=""; RES_PID=""
}

stats_loop() { # <csv>   docker stats of every project container (k6 CPU: K6_BUSY)
    local f="$1" ts
    echo "ts,name,cpu_pct,mem_usage,mem_pct,net_io,block_io,pids" > "$f"
    while :; do
        ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        docker stats --no-stream --format '{{.Name}},{{.CPUPerc}},{{.MemUsage}},{{.MemPerc}},{{.NetIO}},{{.BlockIO}},{{.PIDs}}' 2>/dev/null \
            | grep "^${PROJECT}-" | sed "s/^/$ts,/" >> "$f" || true
        sleep 0.2
    done
}

# cgroup cpu.stat of one container, normalized to v2 names (v1: throttled_time ns, cpuacct.usage ns)
cpustat_one() { # <service> <container id> <ts> <epoch>
    docker exec "$2" sh -c 'if [ -r /sys/fs/cgroup/cpu.stat ]; then cat /sys/fs/cgroup/cpu.stat;
        else cat /sys/fs/cgroup/cpu/cpu.stat; echo "usage_ns $(cat /sys/fs/cgroup/cpuacct/cpuacct.usage)"; fi' 2>/dev/null \
    | awk -v s="$1" -v ts="$3" -v ep="$4" '{ v[$1] = $2 }
        END {
            if (!("nr_periods" in v)) exit
            u = ("usage_usec" in v) ? v["usage_usec"] : v["usage_ns"] / 1000
            t = ("throttled_usec" in v) ? v["throttled_usec"] : v["throttled_time"] / 1000
            printf "%s,%s,%s,%.0f,%s,%s,%.0f\n", ts, ep, s, u, v["nr_periods"], v["nr_throttled"], t
        }'
}

pool_one() { # <instance> <port> <ts> <epoch>   Hikari gauges of one app
    curl -fsS -m 2 "http://127.0.0.1:$2/actuator/prometheus" 2>/dev/null \
    | awk -v i="$1" -v ts="$3" -v ep="$4" '
        /^hikaricp_connections_(pending|active|idle|max)\{/ { n = $1; sub(/\{.*/, "", n); sub(/^hikaricp_connections_/, "", n); v[n] += $NF }
        END { if ("pending" in v) printf "%s,%s,%s,%d,%d,%d,%d\n", ts, ep, i, v["pending"], v["active"], v["idle"], v["max"] }'
}

# Every ~2 s: cpu.stat of app1..4 and postgres, Hikari pending/active of app1..4.
res_loop() { # <samples dir>
    local dir="$1" s id ts ep i ids=()
    for s in "${APP_SERVICES[@]}" postgres; do
        id="$(dc ps -q "$s" 2>/dev/null | head -1)"
        ids+=("$s=$id")
    done
    echo "ts,epoch,container,usage_usec,nr_periods,nr_throttled,throttled_usec" > "$dir/cpu_stat.csv"
    echo "ts,epoch,instance,pending,active,idle,max" > "$dir/app_pool.csv"
    local t_ms rest
    while :; do
        ts="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"; ep="$(date +%s.%3N)"; t_ms="$(date +%s%3N)"
        for s in "${ids[@]}"; do
            [ -n "${s#*=}" ] || continue
            cpustat_one "${s%%=*}" "${s#*=}" "$ts" "$ep" >> "$dir/cpu_stat.csv" &
        done
        for ((i = 0; i < ${#APP_PORTS[@]}; i++)); do
            pool_one "${APP_SERVICES[i]}" "${APP_PORTS[i]}" "$ts" "$ep" >> "$dir/app_pool.csv" &
        done
        wait
        # one sample every ~2 s (docker exec itself takes a few hundred ms on Docker Desktop)
        rest=$(( 2000 - ($(date +%s%3N) - t_ms) ))
        if [ "$rest" -gt 0 ]; then sleep "$(awk -v r="$rest" 'BEGIN { printf "%.3f", r / 1000 }')"; fi
    done
}

structure_snapshot() { # <file>
    pg -v ON_ERROR_STOP=0 -v hot_id="$HOT_ID" < "$HERE/observe/structure.sql" > "$1" 2>&1 \
        || log "WARN: structure snapshot $1 had errors"
}

# Hold the xmin horizon, runs in background.
#   snapshot: REPEATABLE READ reader (a report, pg_dump, hot_standby_feedback)
#   xid:      long WRITING transaction: holds the horizon AND the ledger rollup boundary
# The "peak" structure snapshot is taken right after the release (not under the hold).
hold_horizon() { # <mode> <at_s> <for_s>
    set +e
    local mode="$1" at="$2" for_s="$3" sql
    sleep "$at"
    if [ "$mode" = xid ]; then
        sql="$(printf 'BEGIN;\nSELECT pg_current_xact_id();\nSELECT pg_sleep(%s);\nCOMMIT;\n' "$for_s")"
        log "horizon hold (xid): BEGIN; pg_current_xact_id(); pg_sleep(${for_s})"
    else
        sql="$(printf 'BEGIN ISOLATION LEVEL REPEATABLE READ;\nSELECT count(*) FROM wallet;\nSELECT pg_sleep(%s);\nCOMMIT;\n' "$for_s")"
        log "horizon hold (snapshot): BEGIN ISOLATION LEVEL REPEATABLE READ for ${for_s}s"
    fi
    printf '%s\n' "$sql" | dc exec -T -e PGAPPNAME=bench-xmin-holder postgres psql -X -q -U bench -d bench >/dev/null 2>&1
    log "horizon hold: COMMIT (horizon released)"
    log "structure-peak: snapshot start"
    structure_snapshot "$RDIR/structure-peak.txt"
    log "structure-peak: snapshot end"
}

# %q only when needed: in Git Bash's C locale %q escapes UTF-8 bytes as octal (\202),
# which kv() does not decode, so plain values (including Cyrillic verdicts) are written raw.
write_param() {
    case "$2" in
        '' | *[[:space:]\'\"\\\$\`\;\&\|\<\>\(\)\*\?]*) printf '%s=%q\n' "$1" "$2" ;;
        *) printf '%s=%s\n' "$1" "$2" ;;
    esac >> "$RDIR/params.env"
}

# Wait (<= 30 s) until the apps have no statement / transaction in flight.
wait_apps_quiet() {
    local i n quiet=0
    for ((i = 0; i < 60; i++)); do
        n="$(pgval "SELECT count(*) FROM pg_stat_activity
                    WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND datname = current_database()
                      AND coalesce(application_name, '') NOT LIKE 'bench-%'
                      AND coalesce(application_name, '') NOT IN ('postgres_exporter', 'psql', 'pgbench')
                      AND state IN ('active', 'idle in transaction', 'idle in transaction (aborted)')" 2>/dev/null || echo 1)"
        if [ "$n" = 0 ]; then quiet=$((quiet + 1)); [ "$quiet" -ge 2 ] && return 0; else quiet=0; fi
        sleep 0.5
    done
    log "WARN: app sessions still busy after 30 s ($n)"
}

# bench_* of every app (no histogram buckets); "# unavailable" marks a failed scrape
app_scrape() { # <file>
    local i
    : > "$1"
    for ((i = 0; i < ${#APP_PORTS[@]}; i++)); do
        curl -fsS -m 5 "http://127.0.0.1:${APP_PORTS[i]}/actuator/prometheus" 2>/dev/null \
            | grep '^bench_' | grep -v '_bucket{' >> "$1" \
            || echo "# unavailable ${APP_SERVICES[i]} port ${APP_PORTS[i]}" >> "$1"
    done
}

# Delta after - before, summed over the instances -> app-counters.txt / .env
app_counters_delta() { # <before> <after> <txt> <env>
    awk -v envf="$4" '
    function lab(k, n) {
        if (match(k, "[{,]" n "=\"[^\"]*\"")) return substr(k, RSTART + length(n) + 3, RLENGTH - length(n) - 4)
        return ""
    }
    function up(s) { return toupper(s) }
    FILENAME == ARGV[1] { if ($0 ~ /^# unavailable/) bad = 1; else if ($0 !~ /^#/ && NF >= 2) { v = $NF; k = substr($0, 1, length($0) - length(v) - 1); b[k] = v + 0 } next }
    $0 ~ /^# unavailable/ { bad = 1; next }
    $0 ~ /^#/ || NF < 2 { next }
    {
        v = $NF + 0; k = substr($0, 1, length($0) - length($NF) - 1)
        name = k; sub(/\{.*/, "", name)
        d = v - ((k in b) ? b[k] : 0)
        kind = lab(k, "kind"); if (kind != "") kinds[kind] = 1
        if (name == "bench_ops_total") { o = lab(k, "outcome"); ops[kind, o] += d; outs[o] = 1 }
        else if (name == "bench_optimistic_attempts_total") { r = lab(k, "result"); att[kind, r] += d; res[r] = 1; atot[kind] += d }
        else if (name == "bench_optimistic_conflicts_total") conf[kind] += d
        else if (name == "bench_check_violations_total") chk[kind] += d
        else if (name == "bench_bulkhead_wait_seconds_count") bwc[kind] += d
        else if (name == "bench_bulkhead_wait_seconds_sum") bws[kind] += d
        else if (name == "bench_op_seconds_count") { op = lab(k, "op"); opc[kind, op] += d; ops_seen[op] = 1 }
        else if (name == "bench_op_seconds_sum") { op = lab(k, "op"); opsum[kind, op] += d }
        else if (name == "bench_ledger_rollup_seconds_count") rc += d
        else if (name == "bench_ledger_rollup_seconds_sum") rs += d
        if (name ~ /(_total|_count|_sum)$/ && d != 0) raw[++nraw] = sprintf("  %s %.6g", k, d)
    }
    END {
        nout = split("applied rejected pool_timeout lock_timeout retries_exhausted bulkhead_rejected bulkhead_timeout tx_timeout unknown", O, " ")
        for (i = 1; i <= nout; i++) known[O[i]] = 1
        for (o in outs) if (!(o in known)) O[++nout] = o
        print "app counters: delta after - before the main load, all instances summed (bench_* from /actuator/prometheus)"
        if (bad) print "WARNING: some instance could not be scraped (see app-counters-before/after.txt): the delta is partial"
        print ""
        print "outcomes (bench_ops_total):"
        hdr = sprintf("  %-5s", "kind"); for (i = 1; i <= nout; i++) hdr = hdr sprintf(" %12s", O[i]); print hdr
        split("hot cold", K, " ")
        for (j = 1; j <= 2; j++) {
            line = sprintf("  %-5s", K[j]); for (i = 1; i <= nout; i++) line = line sprintf(" %12d", ops[K[j], O[i]]); print line
            for (i = 1; i <= nout; i++) printf "APP_OPS_%s_%s=%d\n", up(K[j]), up(O[i]), ops[K[j], O[i]] > envf
            printf "APP_CHECK_VIOLATIONS_%s=%d\n", up(K[j]), chk[K[j]] > envf
            printf "APP_CONFLICTS_%s=%d\n", up(K[j]), conf[K[j]] > envf
            printf "APP_ATTEMPTS_%s=%d\n", up(K[j]), atot[K[j]] > envf
            split("applied rejected conflict lock_timeout other", R, " ")
            for (r = 1; r <= 5; r++) printf "APP_ATTEMPTS_%s_%s=%d\n", up(K[j]), up(R[r]), att[K[j], R[r]] > envf
            printf "APP_BULKHEAD_WAIT_COUNT_%s=%d\nAPP_BULKHEAD_WAIT_MEAN_MS_%s=%.3f\n", up(K[j]), bwc[K[j]], up(K[j]), \
                (bwc[K[j]] > 0 ? 1000 * bws[K[j]] / bwc[K[j]] : 0) > envf
        }
        print ""
        printf "check violations (bench_check_violations_total, must be 0): hot %d, cold %d\n", chk["hot"], chk["cold"]
        print ""
        print "@Version attempts (bench_optimistic_attempts_total by result):"
        printf "  %-5s %10s %10s %10s %12s %10s %10s %14s %10s\n", "kind", "applied", "rejected", "conflict", "lock_timeout", "other", "total", "per_completed", "conflicts"
        for (j = 1; j <= 2; j++) {
            k = K[j]; done_ = att[k, "applied"] + att[k, "rejected"]
            printf "  %-5s %10d %10d %10d %12d %10d %10d %14s %10d\n", k, att[k, "applied"], att[k, "rejected"], att[k, "conflict"], \
                att[k, "lock_timeout"], att[k, "other"], atot[k], (done_ > 0 ? sprintf("%.3f", atot[k] / done_) : "-"), conf[k]
            printf "APP_ATTEMPTS_PER_COMPLETED_%s=%s\n", up(k), (done_ > 0 ? sprintf("%.4f", atot[k] / done_) : "") > envf
        }
        print "  (attempts per completed operation = attempts / (applied + rejected))"
        print ""
        printf "bulkhead wait (bench_bulkhead_wait_seconds): hot %d waits, mean %.2f ms; cold %d waits, mean %.2f ms\n", \
            bwc["hot"], (bwc["hot"] > 0 ? 1000 * bws["hot"] / bwc["hot"] : 0), bwc["cold"], (bwc["cold"] > 0 ? 1000 * bws["cold"] / bwc["cold"] : 0)
        if (rc > 0) printf "ledger rollup: %d runs, mean %.2f ms\n", rc, 1000 * rs / rc
        print ""
        print "server-side time (bench_op_seconds):"
        for (j = 1; j <= 2; j++) for (op in ops_seen)
            if (opc[K[j], op] > 0) printf "  %-5s %-8s count %10d  mean %8.2f ms\n", K[j], op, opc[K[j], op], 1000 * opsum[K[j], op] / opc[K[j], op]
        print ""
        print "raw non-zero deltas per instance:"
        for (i = 1; i <= nraw; i++) print raw[i]
        printf "APP_COUNTERS_OK=%d\n", (bad ? 0 : 1) > envf
    }' "$1" "$2" > "$3"
}

# Resource flags of the main load window and Hikari queue trend -> KEY=VALUE
resource_flags() { # <samples dir> <t_start> <t_end> <k6 cpus>
    local s="$1" t0="$2" t1="$3" kcpus="$4"
    [ -f "$s/cpu_stat.csv" ] && awk -F, -v t0="$t0" -v t1="$t1" -v lim="$APP_THROTTLE_LIMIT_PCT" '
        NR > 1 && $2 >= t0 && $2 <= t1 + 3 {
            c = $3; if (!(c in f)) { f[c] = 1; e0[c] = $2; u0[c] = $4; t0_[c] = $7; n0[c] = $6 }
            e1[c] = $2; u1[c] = $4; tt1[c] = $7; n1[c] = $6
        }
        END {
            appmax = -1
            for (c in f) {
                dt = e1[c] - e0[c]; if (dt <= 0) continue
                thr = 100 * (tt1[c] - t0_[c]) / (dt * 1e6); cores = (u1[c] - u0[c]) / (dt * 1e6)
                C = toupper(c)
                printf "CPU_%s_THROTTLED_PCT=%.3f\nCPU_%s_NR_THROTTLED=%d\nCPU_%s_CORES=%.3f\n", C, thr, C, n1[c] - n0[c], C, cores
                if (c ~ /^app/ && thr > appmax) appmax = thr
            }
            if (appmax >= 0) printf "APP_THROTTLED_PCT_MAX=%.3f\nAPP_THROTTLED=%d\n", appmax, (appmax > lim ? 1 : 0)
        }' "$s/cpu_stat.csv"
    [ -f "$s/docker_stats.csv" ] && awk -F, -v k="${PROJECT}-k6-" -v cpus="$kcpus" -v lim="$K6_BUSY_LIMIT_PCT" '
        NR > 1 && index($2, k) == 1 && $2 !~ /warmup/ { v = $3; sub(/%/, "", v); v += 0; n++; sum += v; if (v > mx) mx = v }
        END {
            if (n == 0) exit
            mean = sum / n
            printf "K6_CPU_PCT_MEAN=%.1f\nK6_CPU_PCT_MAX=%.1f\nK6_CPUS=%s\nK6_BUSY=%d\n", mean, mx, cpus, (mean > lim * cpus ? 1 : 0)
        }' "$s/docker_stats.csv"
    [ -f "$s/app_pool.csv" ] && awk -F, -v t0="$t0" -v t1="$t1" '
        function med(lo, hi,    m, i, j, t, s) {   # median of the samples lo..hi
            m = 0; for (i = lo; i <= hi; i++) s[++m] = p[ord[i]]
            for (i = 2; i <= m; i++) { t = s[i]; for (j = i - 1; j >= 1 && s[j] > t; j--) s[j + 1] = s[j]; s[j + 1] = t }
            return (m % 2) ? s[(m + 1) / 2] : (s[m / 2] + s[m / 2 + 1]) / 2
        }
        NR > 1 && $2 >= t0 && $2 <= t1 { if (!($1 in p)) { ord[++n] = $1 } p[$1] += $4; a[$1] += $5 }
        END {
            if (n < 3) exit
            third = int(n / 3); if (third < 1) third = 1
            for (i = 1; i <= n; i++) { v = p[ord[i]]; if (v > mx) mx = v; if (i <= third) f += v; if (i > n - third) l += v }
            f /= third; l /= third
            # The rule compares the MEDIANS of the thirds (HIKARI_PENDING_RULE=median, since 2026-12-08;
            # tools/poolcheck.py is the same rule for runs made earlier). With the means one stall of a
            # second, a single sample with hundreds of waiters, failed a run whose queue was empty in
            # every other sample. The means are still printed for reference.
            fm = med(1, third); lm = med(n - third + 1, n)
            lim = 1.1 * fm; if (lim < 4) lim = 4
            # "not growing" AND not saturated from the start: a queue that is constantly
            # thousands deep does not grow either, but it is not OK (sum over all instances).
            if (lim > 50) lim = 50
            printf "HIKARI_PENDING_MAX=%d\nHIKARI_PENDING_FIRST_THIRD=%.1f\nHIKARI_PENDING_LAST_THIRD=%.1f\n", mx, f, l
            printf "HIKARI_PENDING_FIRST_THIRD_MED=%.1f\nHIKARI_PENDING_LAST_THIRD_MED=%.1f\nHIKARI_PENDING_RULE=median\nHIKARI_PENDING_OK=%d\n", fm, lm, (lm <= lim ? 1 : 0)
        }' "$s/app_pool.csv"
    return 0
}

# Verdict by the SLO: p99 of successful answers <= 200 ms per kind x op,
# errors < 0.1 % of the offered load per scenario, Hikari pending not growing, oracle PASS.
verdict_of() { # <run dir>
    local d="$1" oe p99 err hk
    oe="$(kv "$d/params.env" ORACLE_EXIT)"
    case "$oe" in
        0) ;;
        1) echo "ломается"; return ;;
        *) echo "нет данных"; return ;;
    esac
    p99="$(kv "$d/oracle.env" K6_SLO_P99_OK)"; err="$(kv "$d/oracle.env" K6_SLO_ERR_OK)"; hk="$(kv "$d/oracle.env" HIKARI_PENDING_OK)"
    if [ -z "$p99" ] || [ -z "$err" ]; then echo "PASS (SLO n/a)"; return; fi
    # ломается: errors (incl. dropped iterations) >= 1 % of the offered load in any scenario,
    # or the Hikari queue grows / stays saturated; деградирует: only latency or 0.1-1 % errors.
    local errmax; errmax="$(kv "$d/oracle.env" K6_ERR_SHARE_MAX)"
    if awk -v e="${errmax:-0}" 'BEGIN { exit !(e >= 0.01) }' || [ "$hk" = 0 ]; then echo "ломается"; return; fi
    if [ "$p99" = 1 ] && [ "$err" = 1 ]; then echo "работает"; else echo "деградирует"; fi
}

# One line per run for sweep / grid / smoke / campaign tables
row_header() { printf '%-22s %6s %6s %6s %-12s %9s %9s %9s %9s %-14s %s\n' strategy hot C_frac debit verdict "hot_ok/s" "hot_p99" "hot_err%" "hot_409" flags results; }
run_row() { # <run dir> [rc]
    local d="$1" rc="${2:-}" o p flags=""
    o="$d/oracle.env"; p="$d/params.env"
    [ "$(kv "$o" GENERATOR_LIMITED)" = 1 ] && flags+="GEN_LIM,"
    [ "$(kv "$o" APP_THROTTLED)" = 1 ] && flags+="THROTTLED,"
    [ "$(kv "$o" K6_BUSY)" = 1 ] && flags+="K6_BUSY,"
    flags="${flags%,}"
    printf '%-22s %6s %6s %6s %-12s %9s %9s %9s %9s %-14s %s\n' \
        "$(kv "$p" STRATEGY)" "$(kv "$p" HOT_RATE)" "$(kv "$p" C_FRACTION)" "$(kv "$p" DEBIT_SHARE)" \
        "$(verdict_of "$d")${rc:+($rc)}" \
        "$(awk -v n="$(kv "$o" K6_HOT_CHANGE_200)" -v s="$(kv "$o" K6_DURATION_S)" 'BEGIN { if (s > 0) printf "%.1f", n / s; else printf "-" }')" \
        "$(kv "$o" K6_HOT_CHANGE_OK_P99_MS)" \
        "$(awk -v x="$(kv "$o" K6_ERR_SHARE_HOT_OPS)" 'BEGIN { if (x != "") printf "%.3f", 100 * x; else printf "-" }')" \
        "$(kv "$o" K6_HOT_CHANGE_409)" "${flags:--}" "${d#"$HERE"/}"
}

# ---------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------
cmd_run() {
    [ $# -ge 3 ] || die "usage: run <strategy> <hot_rate|0.5C> <debit_share> [options]"
    local strategy="$1" hot_spec="$2" debit="$3"; shift 3
    is_strategy "$strategy" || die "unknown strategy '$strategy' (${STRATEGIES[*]})"
    awk -v d="$debit" 'BEGIN { exit !(d >= 0 && d <= 1) }' || die "debit_share must be in [0, 1]"

    local duration="" cold="" reads=1000 amount="${AMOUNT:-100}" hold_at="" hold_for="" hold_mode="" tag=""
    local warmup=1 warmup_s="${WARMUP_SECONDS:-120}" warmup_frac="${WARMUP_FRACTION:-0.5}"
    local max_vus="${MAX_VUS:-2000}" read_max_vus="${READ_MAX_VUS:-1000}" kv_ recreate=1
    local hot_initial="" c_ref="${C_REF:-}" preroll="" preroll_s=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --duration) duration="$2"; shift ;;
            --cold-rate) cold="$2"; shift ;;
            --read-rate) reads="$2"; shift ;;
            --amount) amount="$2"; shift ;;
            --hot-initial) hot_initial="$2"; shift ;;
            --hold-mode) hold_mode="$2"; shift ;;
            --hold-at|--hold-xmin-at) hold_at="$2"; shift ;;
            --hold-for|--hold-xmin-for) hold_for="$2"; shift ;;
            --bulkhead) export BENCH_BULKHEAD="$2"; shift ;;
            --bulkhead-limit) export BENCH_BULKHEAD_LIMIT="$2"; shift ;;
            --retry-max) export BENCH_RETRY_MAX_RETRIES="$2"; shift ;;
            --retry-delay) export BENCH_RETRY_DELAY_MS="$2"; shift ;;
            --pool-size) export BENCH_POOL_SIZE="$2"; shift ;;
            --env) kv_="$2"; [[ "$kv_" == *=* ]] || die "--env needs KEY=VALUE"; export "${kv_?}"; shift ;;
            --c-ref) c_ref="$2"; shift ;;
            --tag) tag="$2"; shift ;;
            --no-warmup) warmup=0 ;;
            --no-recreate) recreate=0 ;;
            --warmup-seconds) warmup_s="$2"; shift ;;
            --warmup-fraction) warmup_frac="$2"; shift ;;
            --preroll) preroll="$2"; shift ;;
            --max-vus) max_vus="$2"; shift ;;
            --read-max-vus) read_max_vus="$2"; shift ;;
            *) die "run: unknown option $1" ;;
        esac
        shift
    done
    local c_base=explicit
    if [ -z "$c_ref" ]; then c_ref="$(default_c)"; c_base="${C_BASE:-loaded}"; fi
    local hot
    hot="$(resolve_rate "$hot_spec" "$c_ref")"
    [ -n "$cold" ] || cold=$(( hot < 4000 ? 4000 - hot : 0 ))
    [ -z "$hot_initial" ] || [[ "$hot_initial" =~ ^[0-9]+$ ]] || die "--hot-initial must be a non-negative integer"
    local hot_initial_mode=explicit
    if [ -z "$hot_initial" ]; then hot_initial="$HOT_INITIAL_DEFAULT"; hot_initial_mode=default; fi

    local dur hold_at_s="" hold_for_s="" hold_sfx=""
    if [ -n "$hold_at$hold_for$hold_mode" ]; then
        hold_mode="${hold_mode:-snapshot}"
        case "$hold_mode" in snapshot) hold_sfx="-xmin" ;; xid) hold_sfx="-xid" ;; *) die "--hold-mode snapshot|xid" ;; esac
        hold_at_s="$(dur_s "${hold_at:-5m}")"; hold_for_s="$(dur_s "${hold_for:-10m}")"
    fi
    if [ -n "$duration" ]; then
        dur="$(dur_s "$duration")"
    elif [ -n "$hold_at_s" ]; then
        # hold + a recovery phase at least as long as the hold (and >= 5 min)
        dur=$(( hold_at_s + hold_for_s + (hold_for_s > 300 ? hold_for_s : 300) ))
        duration="${dur}s"
    else
        duration=10m; dur=600
    fi
    if [ -n "$hold_at_s" ] && [ $(( hold_at_s + hold_for_s )) -ge "$dur" ]; then
        log "WARN: the horizon is held until ${hold_at_s}+${hold_for_s}s, past the end of a ${dur}s run (no recovery phase)"
    fi
    if [ -n "${BENCH_BULKHEAD:-}" ]; then
        case "$BENCH_BULKHEAD" in off|block|reject|queue) ;; *) die "--bulkhead off|block|reject|queue" ;; esac
    fi
    if [ -n "$preroll" ]; then preroll_s="$(dur_s "$preroll")"; fi

    local prom=0 fs fsync_sfx="" c_frac=""
    ensure_pg
    fs="$(pgval 'SHOW fsync')"
    [ "$fs" = off ] && fsync_sfx="-fsyncoff"
    if [ -n "$c_ref" ] && [ "$c_ref" -gt 0 ] 2>/dev/null; then
        c_frac="$(awk -v h="$hot" -v c="$c_ref" 'BEGIN { printf "%.2f", h / c }')"
    fi

    local ts name cdir
    ts="$(date +%Y%m%d-%H%M%S)"
    name="${ts}-${strategy}-h${hot}${c_frac:+-c$c_frac}-d${debit}${hold_sfx}${fsync_sfx}${tag:+-$tag}"
    RDIR="$HERE/results/$name"; cdir="/results/$name"
    mkdir -p "$RDIR/samples"
    if [ -n "${BENCH_RUN_DIR_OUT:-}" ]; then printf '%s\n' "$RDIR" > "$BENCH_RUN_DIR_OUT"; fi
    trap 'stop_observers' EXIT
    trap 'log "interrupted"; stop_observers; exit 130' INT TERM
    log "run $name: strategy=$strategy hot=${hot}/s (C=${c_ref:-?}, ${c_frac:-?} C) debit=$debit cold=${cold}/s reads=${reads}/s duration=${dur}s hot_initial=$hot_initial hold=${hold_mode:-none} ${hold_at_s:-}+${hold_for_s:-} fsync=$fs"

    # BENCH_MONITORING=require (for unattended queues of runs): a run without Prometheus
    # loses the series the hold tables are built from, so start it instead of skipping.
    if [ "${BENCH_MONITORING:-auto}" = require ] && ! monitoring_up; then
        log "monitoring is not running: starting prometheus, postgres-exporter, grafana"
        dc --profile monitoring up -d prometheus postgres-exporter grafana >/dev/null 2>&1 \
            || log "WARN: monitoring did not start"
    fi
    if monitoring_up; then prom=1; fi
    if [ "$recreate" = 1 ]; then recreate_apps "$strategy"; else log "WARN: --no-recreate: apps not recreated, strategy not verified"; fi

    local zipf_s="${ZIPF_S:-$ZIPF_S_DEFAULT}" zipf_stride="${ZIPF_STRIDE:-$ZIPF_STRIDE_DEFAULT}"
    local k6_env=(-e "BASE_URLS=${BASE_URLS:-http://app1:8080,http://app2:8080,http://app3:8080,http://app4:8080}"
                  -e "AMOUNT=$amount" -e "MAX_VUS=$max_vus" -e "READ_MAX_VUS=$read_max_vus"
                  -e "ZIPF_S=$zipf_s" -e "ZIPF_STRIDE=$zipf_stride" -e "COLD_COUNT=$COLD_COUNT" -e "HOT_ID=$HOT_ID"
                  -e "DEBIT_SHARE=$debit")
    local k6_name="${PROJECT}-k6-${ts}"

    # --- warm-up: cold ops and reads at WARMUP_FRACTION of the target, hot off;
    #     the same for every participant, then a full reset ------------------------------
    local wc wr
    wc="$(awk -v r="$cold" -v f="$warmup_frac" 'BEGIN { printf "%d", r * f + 0.5 }')"
    wr="$(awk -v r="$reads" -v f="$warmup_frac" 'BEGIN { printf "%d", r * f + 0.5 }')"
    if [ "$warmup" = 1 ] && [ $(( wc + wr )) -eq 0 ]; then
        log "WARN: warm-up skipped: cold and read rates are 0"; warmup=0
    fi
    if [ "$warmup" = 1 ]; then
        pgval "SELECT bench.reset($HOT_INITIAL_DEFAULT, $COLD_INITIAL, $COLD_COUNT)" >/dev/null
        log "warm-up ${warmup_s}s: hot off, cold ${wc}/s reads ${wr}/s (${warmup_frac} of the target)"
        dc run --rm -T --no-deps --name "${k6_name}-warmup" ${USER_ARGS[@]+"${USER_ARGS[@]}"} \
            "${k6_env[@]}" -e WARMUP=1 -e "DURATION=${warmup_s}s" \
            -e "HOT_RATE=0" -e "COLD_RATE=$wc" -e "READ_RATE=$wr" \
            k6 run --quiet --no-usage-report --log-output "file=$cdir/k6-warmup.log" /scripts/hot-row.js \
            > "$RDIR/k6-warmup.txt" 2>&1 || log "WARN: warm-up k6 exited with $?"
        cat "$RDIR/k6-warmup.txt" >&2
    fi

    # --- fresh data and counters ---------------------------------------------
    log "reset: hot_initial=$hot_initial cold_initial=$COLD_INITIAL x $COLD_COUNT; VACUUM (ANALYZE), CHECKPOINT, stats reset"
    pg -o /dev/null -v hot_initial="$hot_initial" -v cold_initial="$COLD_INITIAL" -v cold_count="$COLD_COUNT" \
        < "$HERE/db/ops/prepare-run.sql"
    printf 'HOT_ID=%s\nHOT_INITIAL=%s\nCOLD_INITIAL=%s\nCOLD_COUNT=%s\n' \
        "$HOT_ID" "$hot_initial" "$COLD_INITIAL" "$COLD_COUNT" > "$RDIR/initial.env"

    # --- pre-roll (opt-in, --preroll): the full target load right after the reset, not measured.
    #     The first seconds after a reset are not a steady state. Every backend replans on freshly
    #     truncated tables: the journal's balance query gets a plan for an empty table and keeps it
    #     until the first autoanalyze (~45 s; a debit takes 2-9 ms instead of 0.4 ms meanwhile),
    #     and at 5000 ops/s on the hot row the first second piles up a queue the run never
    #     forgives (dropped iterations). The pre-roll takes that out of the measured window;
    #     ANALYZE a few seconds in makes the replanning happen at a known moment. It covers what
    #     autovacuum analyzes by itself (plain tables and the leaf partitions of ledger), never the
    #     partitioned parent: see db/ops/preroll-analyze.sql. The oracle then
    #     counts from the balances read after the pre-roll (initial.env HOT_START, COLD_SUM_START),
    #     and the cumulative counters are zeroed again (the data and planner statistics stay).
    local preroll_analyze_at="${PREROLL_ANALYZE_AT_S:-5}"
    if [ "$preroll_s" -gt 0 ]; then
        local an_pid
        log "pre-roll ${preroll_s}s: hot ${hot}/s cold ${cold}/s reads ${reads}/s, ANALYZE (leaf partitions) at ${preroll_analyze_at}s; not measured"
        ( sleep "$preroll_analyze_at"
          pg -o /dev/null < "$HERE/db/ops/preroll-analyze.sql" ) &
        an_pid=$!
        dc run --rm -T --no-deps --name "${k6_name}-preroll" ${USER_ARGS[@]+"${USER_ARGS[@]}"} \
            "${k6_env[@]}" -e WARMUP=1 -e "DURATION=${preroll_s}s" \
            -e "HOT_RATE=$hot" -e "COLD_RATE=$cold" -e "READ_RATE=$reads" \
            k6 run --quiet --no-usage-report --log-output "file=$cdir/k6-preroll.log" /scripts/hot-row.js \
            > "$RDIR/k6-preroll.txt" 2>&1 || log "WARN: pre-roll k6 exited with $?"
        cat "$RDIR/k6-preroll.txt" >&2
        wait "$an_pid" || log "WARN: ANALYZE in the pre-roll failed"
        wait_apps_quiet
        dc run --rm -T --no-deps ${USER_ARGS[@]+"${USER_ARGS[@]}"} pgtools /db/ops/oracle.sh --start "$cdir" "$strategy" \
            || die "pre-roll: could not read the start balances"
        pg -o /dev/null < "$HERE/db/ops/reset-stats.sql"
    fi

    # --- params.env -----------------------------------------
    local p1 top_rps
    p1="$(zipf_p1 "$zipf_s" "$COLD_COUNT")"
    top_rps="$(awk -v p="$p1" -v c="$cold" -v r="$reads" 'BEGIN { printf "%.2f", c * p + r * 0.5 * p }')"
    : > "$RDIR/params.env"
    write_param RUN_NAME "$name"; write_param STRATEGY "$strategy"
    write_param HOT_RATE "$hot"; write_param HOT_RATE_SPEC "$hot_spec"; write_param C_REF "$c_ref"; write_param C_BASE "$c_base"; write_param C_FRACTION "$c_frac"
    write_param DEBIT_SHARE "$debit"; write_param COLD_RATE "$cold"
    write_param READ_RATE "$reads"; write_param AMOUNT "$amount"; write_param DURATION "$duration"
    write_param DURATION_S "$dur"; write_param HOLD_MODE "$hold_mode"; write_param HOLD_AT_S "$hold_at_s"; write_param HOLD_FOR_S "$hold_for_s"
    write_param WARMUP "$warmup"; write_param WARMUP_S "$warmup_s"; write_param WARMUP_FRACTION "$warmup_frac"
    write_param WARMUP_COLD_RATE "$wc"; write_param WARMUP_READ_RATE "$wr"; write_param WARMUP_HOT_RATE 0
    write_param WARMUP_CRITERION "fixed ${warmup_s}s at ${warmup_frac} of cold+reads, hot off, then bench.reset + VACUUM + CHECKPOINT + stats reset"
    if [ "$preroll_s" -gt 0 ]; then
        write_param PREROLL_S "$preroll_s"; write_param PREROLL_ANALYZE_AT_S "$preroll_analyze_at"
        write_param PREROLL_CRITERION "after the reset: ${preroll_s}s at the full target rates (hot ${hot}/s, cold ${cold}/s, reads ${reads}/s), ANALYZE of the plain tables and the leaf partitions of ledger at ${preroll_analyze_at}s, then the start balances for the oracle and a reset of the cumulative counters; not measured"
    fi
    write_param PERCENTILE_WINDOW "whole main k6 window: DURATION_S from the first iteration, incl. hold and recovery"
    write_param MAX_VUS "$max_vus"; write_param READ_MAX_VUS "$read_max_vus"; write_param PRE_ALLOCATED_VUS MAX_VUS
    write_param ZIPF_S "$zipf_s"; write_param ZIPF_STRIDE "$zipf_stride"
    write_param COLD_TOP_KEY_ID "$(( 2 + (zipf_stride % COLD_COUNT) ))"; write_param COLD_TOP_KEY_P1 "$p1"
    write_param COLD_TOP_KEY_RPS "$top_rps"
    write_param HOT_ID "$HOT_ID"; write_param HOT_INITIAL "$hot_initial"; write_param HOT_INITIAL_MODE "$hot_initial_mode"
    write_param COLD_INITIAL "$COLD_INITIAL"; write_param COLD_COUNT "$COLD_COUNT"; write_param TAG "$tag"
    write_param GRID_VARS "${GRID_VARS:-}"; write_param CAMPAIGN "${CAMPAIGN:-}"
    write_param PIN "${PIN:-0}"; write_param MONITORING "$prom"; write_param PG_FSYNC_ENV "${PG_FSYNC:-on}"
    local v
    while IFS= read -r v; do write_param "${v%%=*}" "${v#*=}"; done \
        < <(env | grep -E '^(BENCH_|APP_|PG_CPUS|PG_MEM|K6_CPUS|K6_MEM|PGTOOLS_CPUS)' | grep -v '^BENCH_RUN_DIR_OUT=' | sort)
    write_param IMAGE_APP "$(image_info hot-row-bench-app:latest)"
    write_param IMAGE_POSTGRES "$(image_info postgres:18.7)"
    write_param IMAGE_K6 "$(image_info grafana/k6:2.4.0)"
    write_metadata
    write_param DOCKER_HOST_INFO "$(docker info --format 'NCPU={{.NCPU}} MemTotal={{.MemTotal}} OS={{.OperatingSystem}} Kernel={{.KernelVersion}} Server={{.ServerVersion}}' 2>/dev/null)"

    # --- observers --------------------------------------------------------------
    structure_snapshot "$RDIR/structure-before.txt"
    app_scrape "$RDIR/app-counters-before.txt"
    SAMPLER_NAME="${PROJECT}-sampler-${ts}"
    dc run -d --rm --no-deps --name "$SAMPLER_NAME" ${USER_ARGS[@]+"${USER_ARGS[@]}"} \
        -e "BENCH_HOT_WALLET_ID=$HOT_ID" pgtools /observe/sampler.sh "$cdir/samples" "$(( dur + 120 ))" >/dev/null
    stats_loop "$RDIR/samples/docker_stats.csv" &
    STATS_PID=$!
    res_loop "$RDIR/samples" &
    RES_PID=$!
    if [ -n "$hold_at_s" ]; then
        hold_horizon "$hold_mode" "$hold_at_s" "$hold_for_s" &
        HOLD_PID=$!
    fi

    # --- main load ---------------------------------------------------------------
    local k6_out=() k6_rc t_start t_end
    if [ "$prom" = 1 ]; then k6_out=(-o experimental-prometheus-rw); fi
    t_start="$(date +%s)"
    write_param T_START "$t_start"
    log "k6 start (${dur}s)"
    set +e
    dc run --rm -T --no-deps --name "$k6_name" ${USER_ARGS[@]+"${USER_ARGS[@]}"} "${k6_env[@]}" \
        -e "DURATION=${dur}s" -e "HOT_RATE=$hot" -e "COLD_RATE=$cold" -e "READ_RATE=$reads" \
        -e "RUN_TAG=$name" -e "SUMMARY_FILE=$cdir/k6-summary.json" -e "ORACLE_FILE=$cdir/oracle.env" \
        k6 run --quiet --no-usage-report --log-output "file=$cdir/k6.log" --tag "testid=$name" \
        ${k6_out[@]+"${k6_out[@]}"} /scripts/hot-row.js 2>&1 | tee "$RDIR/k6-stdout.txt"
    k6_rc=${PIPESTATUS[0]}
    set -e
    t_end="$(date +%s)"
    write_param T_END "$t_end"; write_param K6_EXIT "$k6_rc"
    log "k6 end, exit $k6_rc (99 = an SLO threshold was crossed, not an error)"

    if [ -n "$HOLD_PID" ] && kill -0 "$HOLD_PID" 2>/dev/null; then
        log "the horizon hold outlived the load: releasing it now"
    fi
    stop_observers

    # --- app counters after the load, resource flags ----------------
    wait_apps_quiet
    app_scrape "$RDIR/app-counters-after.txt"
    app_counters_delta "$RDIR/app-counters-before.txt" "$RDIR/app-counters-after.txt" \
        "$RDIR/app-counters.txt" "$RDIR/app-counters.env"
    resource_flags "$RDIR/samples" "$t_start" "$t_end" "${K6_CPUS:-4}" > "$RDIR/resources.env"
    if [ -f "$RDIR/oracle.env" ]; then
        { echo "# bench.sh: resource flags of the main window (resources.env)"; cat "$RDIR/resources.env"; } >> "$RDIR/oracle.env"
    fi
    structure_snapshot "$RDIR/structure-end.txt"

    # --- oracle -----------------------------------------------------------------
    local oracle_rc
    set +e
    dc run --rm -T --no-deps ${USER_ARGS[@]+"${USER_ARGS[@]}"} pgtools /db/ops/oracle.sh "$cdir" "$strategy"
    oracle_rc=$?
    set -e
    write_param ORACLE_EXIT "$oracle_rc"
    write_param VERDICT "$(verdict_of "$RDIR")"

    # --- Prometheus export (monitoring executor's script) -------------------------
    if [ "$prom" = 1 ] && [ -f "$HERE/observe/export-prom.sh" ]; then
        log "exporting Prometheus series for [$t_start, $t_end]"
        bash "$HERE/observe/export-prom.sh" "$t_start" "$t_end" "$RDIR/prometheus" || log "WARN: export-prom.sh failed"
    fi

    log "results: results/$name (oracle exit $oracle_rc, verdict $(kv "$RDIR/params.env" VERDICT))"
    trap - EXIT INT TERM
    return "$oracle_rc"
}

# Reproducibility metadata: file hashes, git, every relevant PG setting.
write_metadata() {
    local top here_l top_l
    sha() { (cd "$HERE" && sha256sum "$@" 2>/dev/null | awk '{ print $1 }'); }
    write_param SHA256_BENCH_SH "$(sha bench.sh)"
    write_param SHA256_HOT_ROW_JS "$(sha load/hot-row.js)"
    write_param SHA256_SCHEMA_SQL "$(sha db/init/01-schema.sql)"
    write_param SHA256_COMPOSE "$(sha docker-compose.yml)"
    write_param SHA256_APP_SRC "$(cd "$HERE" && find app/src -type f \( -name '*.java' -o -name 'application.yml' \) 2>/dev/null \
        | LC_ALL=C sort | xargs sha256sum 2>/dev/null | sha256sum | awk '{ print $1 }')"
    write_param APP_SRC_FILES "$(cd "$HERE" && find app/src -type f \( -name '*.java' -o -name 'application.yml' \) 2>/dev/null | wc -l | tr -d ' ')"
    # GIT_REV only if the bench directory is its own repository (not a parent's revision)
    top="$(git -C "$HERE_NATIVE" rev-parse --show-toplevel 2>/dev/null || true)"
    here_l="$(printf '%s' "$HERE_NATIVE" | tr '[:upper:]\\' '[:lower:]/')"; top_l="$(printf '%s' "$top" | tr '[:upper:]\\' '[:lower:]/')"
    if [ -n "$top" ] && [ "$top_l" = "$here_l" ]; then
        write_param GIT_REV "$(git -C "$HERE_NATIVE" rev-parse HEAD 2>/dev/null || echo none)"
        write_param GIT_DIRTY "$(git -C "$HERE_NATIVE" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
    else
        write_param GIT_REV NOT_A_REPO
        write_param GIT_DIRTY ""
    fi
    write_param PG_VERSION "$(pgval 'SHOW server_version')"
    local line
    while IFS= read -r line; do
        [ -n "$line" ] && write_param "PG_${line%%=*}" "${line#*=}"
    done < <(pgval "SELECT upper(name) || '=' || current_setting(name) FROM pg_settings WHERE name IN (
        'fsync','synchronous_commit','full_page_writes','wal_sync_method','wal_level','wal_compression','wal_buffers',
        'commit_delay','commit_siblings','checkpoint_timeout','checkpoint_completion_target','max_wal_size','min_wal_size',
        'data_checksums','io_method','io_workers','shared_buffers','effective_io_concurrency','max_connections','huge_pages',
        'autovacuum','autovacuum_naptime','autovacuum_vacuum_scale_factor','autovacuum_vacuum_threshold',
        'autovacuum_vacuum_cost_limit','autovacuum_vacuum_cost_delay','deadlock_timeout','log_lock_waits',
        'log_min_error_statement','log_autovacuum_min_duration','jit','track_io_timing','track_wal_io_timing',
        'default_transaction_isolation','statement_timeout','lock_timeout') ORDER BY name")
    pg -c "SELECT name, setting, unit, source FROM pg_settings WHERE source NOT IN ('default', 'override') OR name IN ('fsync','data_checksums','io_method','wal_sync_method') ORDER BY name" \
        > "$RDIR/pg_settings.txt" 2>&1 || true
}

# ---------------------------------------------------------------------------
# sweep / grid / campaign / smoke / summarize / report
# ---------------------------------------------------------------------------
# run in a subshell, record its dir; prints "<rc> <dir>"
run_one() {
    local out rc d
    out="$(mktemp)"
    set +e
    ( BENCH_RUN_DIR_OUT="$out" cmd_run "$@" ) >&2
    rc=$?
    set -e
    d="$(cat "$out" 2>/dev/null)"; rm -f "$out"
    printf '%s %s\n' "$rc" "$d"
}

cmd_sweep() {
    [ $# -ge 1 ] || die "usage: sweep <strategy> [hot_rates|fractions C] [debit_shares] [run options]"
    local strategy="$1"; shift
    local rates="" shares="0.05 0.5 1.0" c
    if [ $# -gt 0 ] && [[ "$1" != --* ]]; then rates="${1//,/ }"; shift; fi
    if [ $# -gt 0 ] && [[ "$1" != --* ]]; then shares="${1//,/ }"; shift; fi
    c="$(default_c)"
    if [ -z "$rates" ]; then
        if [ -n "$c" ]; then
            rates="$(for f in $SWEEP_FRACTIONS_DEFAULT; do printf '%sC ' "$f"; done)"
            log "sweep: C=$c from $(latest_calibration "$(fsync_mode)" | sed "s|^$HERE/||")${C_REF:+ (C_REF)}: rates ${rates}"
        elif [ "$(fsync_mode)" = off ]; then
            rates="100 500 1000 2500 5000"
            log "WARN: PG_FSYNC=off and no -fsyncoff calibration: absolute rates $rates"
        else
            die "sweep: no calibration (run ./bench.sh calibrate first, or pass rates / C_REF=N)"
        fi
    fi
    local h d r rows=() worst=0
    for d in $shares; do
        for h in $rates; do
            r="$(run_one "$strategy" "$h" "$d" ${c:+--c-ref "$c"} "$@")"
            rows+=("$(run_row "${r#* }" "${r%% *}")")
            [ "${r%% *}" = 0 ] || worst=1
        done
    done
    echo; row_header; printf '%s\n' "${rows[@]}"
    return "$worst"
}

# grid <strategy> <hot> <debit> NAME=v1,v2 [NAME=...] [run options]  
cmd_grid() {
    [ $# -ge 4 ] || die "usage: grid <strategy> <hot_rate|0.5C> <debit> NAME=v1,v2 [NAME=v1,v2 ...] [run options] [--dry-run]"
    local strategy="$1" hot="$2" debit="$3"; shift 3
    local dims=() combos=("") new c v name vals dry=0 opts=()
    while [ $# -gt 0 ] && [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*=.+ ]]; do dims+=("$1"); shift; done
    [ "${#dims[@]}" -gt 0 ] || die "grid: give at least one NAME=v1,v2"
    while [ $# -gt 0 ]; do
        if [ "$1" = --dry-run ]; then dry=1; else opts+=("$1"); fi
        shift
    done
    local dim
    for dim in "${dims[@]}"; do
        name="${dim%%=*}"; vals="${dim#*=}"
        local vs=()
        IFS=, read -r -a vs <<< "$vals"
        new=()
        for c in "${combos[@]}"; do for v in "${vs[@]}"; do new+=("${c:+$c }$name=$v"); done; done
        combos=("${new[@]}")
    done
    log "grid: ${#combos[@]} runs of $strategy hot=$hot debit=$debit"
    local rows=() worst=0 r t kv_ gtag
    for c in "${combos[@]}"; do
        gtag="$(printf '%s' "$c" | sed -E 's/BENCH_//g; s/[^A-Za-z0-9.]+/-/g' | tr '[:upper:]' '[:lower:]')"
        if [ "$dry" = 1 ]; then echo "would run: $c  ./bench.sh run $strategy $hot $debit --tag g-$gtag ${opts[*]-}"; continue; fi
        r="$(
            for kv_ in $c; do export "${kv_?}"; done
            export GRID_VARS="$c"
            run_one "$strategy" "$hot" "$debit" --tag "g-$gtag" ${opts[@]+"${opts[@]}"}
        )"
        t="$(run_row "${r#* }" "${r%% *}")"
        rows+=("$(printf '%-40s %s' "$c" "$t")")
        [ "${r%% *}" = 0 ] || worst=1
    done
    [ "$dry" = 1 ] && return 0
    echo; printf '%-40s ' vars; row_header; printf '%s\n' "${rows[@]}"
    return "$worst"
}

# Fisher-Yates with bash RANDOM seeded by the caller -> $SHUFFLED. Runs in the current
# shell on purpose: bash >= 5.1 reseeds RANDOM in subshells, $(...) would lose the seed.
SHUFFLED=""
shuffle_words() {
    local a=("$@") i j t
    for ((i = ${#a[@]} - 1; i > 0; i--)); do
        j=$(( RANDOM % (i + 1) )); t="${a[i]}"; a[i]="${a[j]}"; a[j]="$t"
    done
    SHUFFLED="${a[*]}"
}

# campaign: repeats x shuffled strategies x points, C before and after, summary
cmd_campaign() {
    local repeats=3 strategies="${STRATEGIES[*]}" fractions="0.25 0.5 0.8 1.0 1.2" debits="0.05 0.5"
    local seed="" calib=1 calib_s=60 cname="" dry=0 opts=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --repeats) repeats="$2"; shift ;;
            --strategies) strategies="${2//,/ }"; shift ;;
            --fractions) fractions="${2//,/ }"; shift ;;
            --debits) debits="${2//,/ }"; shift ;;
            --seed) seed="$2"; shift ;;
            --no-calibrate) calib=0 ;;
            --calib-seconds) calib_s="$2"; shift ;;
            --name) cname="$2"; shift ;;
            --dry-run) dry=1 ;;
            *) opts+=("$1") ;;
        esac
        shift
    done
    local s
    for s in $strategies; do is_strategy "$s" || die "unknown strategy '$s'"; done
    [[ "$repeats" =~ ^[1-9][0-9]*$ ]] || die "--repeats must be a positive integer"
    [ -n "$seed" ] || seed="$(( $(date +%s) % 32768 ))"
    [[ "$seed" =~ ^[0-9]+$ ]] || die "--seed must be an integer"
    local ts cdir man n_s n_f n_d n_runs dur_guess=600 o
    for ((o = 0; o < ${#opts[@]}; o++)); do [ "${opts[o]}" = --duration ] && dur_guess="$(dur_s "${opts[o + 1]}")"; done
    n_s=$(wc -w <<< "$strategies"); n_f=$(wc -w <<< "$fractions"); n_d=$(wc -w <<< "$debits")
    n_runs=$(( repeats * n_s * n_f * n_d ))
    ts="$(date +%Y%m%d-%H%M%S)"
    log "campaign: $n_runs runs ($repeats repeats x $n_s strategies x $n_f points x $n_d debit shares), seed $seed;" \
        "about $(( n_runs * (dur_guess + 180) / 3600 )) h at ${dur_guess}s per run + warm-up"
    if [ "$dry" = 1 ]; then
        local r
        for ((r = 1; r <= repeats; r++)); do
            RANDOM=$(( seed + r ))
            # shellcheck disable=SC2086
            shuffle_words $strategies
            echo "repeat $r: $SHUFFLED"
        done
        return 0
    fi
    cdir="$HERE/results/campaign-$ts${cname:+-$cname}"
    mkdir -p "$cdir"; man="$cdir/manifest.tsv"
    local c_before="" c_after="" cal_before="" cal_after=""
    if [ "$calib" = 1 ]; then
        log "campaign: calibration before"
        ( cmd_calibrate "$calib_s" ) || log "WARN: calibration before failed"
        cal_before="$(latest_calibration "$(fsync_mode)")"; c_before="$(calib_value "$cal_before" C)"
    else
        c_before="$(default_c)"; cal_before="$(latest_calibration "$(fsync_mode)")"
    fi
    [ -n "$c_before" ] || die "campaign: no C (calibration failed or missing)"
    {
        echo "# campaign=campaign-$ts${cname:+-$cname}"
        echo "# started=$(date -u +%FT%TZ)"
        echo "# seed=$seed  (RANDOM=seed+repeat before each shuffle; bash $BASH_VERSION)"
        echo "# repeats=$repeats"
        echo "# strategies=$strategies"
        echo "# fractions=$fractions"
        echo "# debits=$debits"
        echo "# run_options=${opts[*]-}"
        echo "# c_ref=$c_before"
        echo "# calibration_before=${cal_before#"$HERE"/} C=$c_before"
        printf 'repeat\torder\tstrategy\tfraction\tdebit\trc\tverdict\trun_dir\n'
    } > "$man"
    local r order f d res run_dir rc
    for ((r = 1; r <= repeats; r++)); do
        RANDOM=$(( seed + r ))
        # shellcheck disable=SC2086
        shuffle_words $strategies
        order="$SHUFFLED"
        echo "# repeat $r order: $order" >> "$man"
        log "campaign repeat $r/$repeats: $order"
        for s in $order; do
            for d in $debits; do
                for f in $fractions; do
                    res="$(CAMPAIGN="campaign-$ts" run_one "$s" "${f}C" "$d" --c-ref "$c_before" --tag "k${ts#*-}r$r" ${opts[@]+"${opts[@]}"})"
                    rc="${res%% *}"; run_dir="${res#* }"
                    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$r" "$order" "$s" "$f" "$d" "$rc" \
                        "$( [ -n "$run_dir" ] && verdict_of "$run_dir" || echo '-')" "$(basename "${run_dir:-none}")" >> "$man"
                done
            done
        done
    done
    if [ "$calib" = 1 ]; then
        log "campaign: calibration after"
        ( cmd_calibrate "$calib_s" ) || log "WARN: calibration after failed"
        cal_after="$(latest_calibration "$(fsync_mode)")"; c_after="$(calib_value "$cal_after" C)"
        echo "# calibration_after=${cal_after#"$HERE"/} C=$c_after drift=$(awk -v a="$c_after" -v b="$c_before" 'BEGIN { if (b > 0 && a != "") printf "%+.1f%%", 100 * (a - b) / b; else printf "?" }')" >> "$man"
    fi
    echo "# finished=$(date -u +%FT%TZ)" >> "$man"
    cmd_summarize "$cdir"
}

# summarize <campaign dir | run dirs ...> [--out DIR]: tools/summarize.py in python:3.13-alpine
cmd_summarize() {
    local out="" args=() p rel
    while [ $# -gt 0 ]; do
        case "$1" in
            --out) out="$2"; shift ;;
            *)
                p="$1"
                [ -e "$p" ] || p="$HERE/results/$1"
                [ -e "$p" ] || die "summarize: no such dir $1"
                p="$(cd "$p" && pwd)"
                rel="${p#"$HERE"/results}"
                [ "$rel" != "$p" ] || die "summarize: $1 is not under results/"
                args+=("/results${rel}") ;;
        esac
        shift
    done
    [ "${#args[@]}" -gt 0 ] || die "usage: summarize <campaign-dir | run-dir ...> [--out DIR]"
    if [ -z "$out" ]; then
        # a campaign is summarized into its own directory
        if [ "${#args[@]}" = 1 ] && [ -f "$HERE${args[0]}/manifest.tsv" ]; then out="${args[0]}"
        else out="/results/summary-$(date +%Y%m%d-%H%M%S)"; fi
    else
        p="$(mkdir -p "$out" && cd "$out" && pwd)"; rel="${p#"$HERE"/results}"
        [ "$rel" != "$p" ] || die "summarize: --out must be under results/"
        out="/results${rel}"
    fi
    docker run --rm ${USER_ARGS[@]+"${USER_ARGS[@]}"} -v "$HERE_NATIVE/results:/results" -v "$HERE_NATIVE/tools:/tools:ro" \
        "$SUMMARIZE_IMAGE" python -I /tools/summarize.py --out "$out" "${args[@]}"
}

cmd_smoke() {
    local s r rows=() worst=0
    for s in "${STRATEGIES[@]}"; do
        # small hot balance + 50 % debits: the balance hovers near zero, the 409 path is exercised
        r="$(run_one "$s" "${SMOKE_HOT_RATE:-50}" "${SMOKE_DEBIT_SHARE:-0.5}" --duration 30s --cold-rate 200 \
              --read-rate 50 --no-warmup --hot-initial "${SMOKE_HOT_INITIAL:-500}" --max-vus 300 --read-max-vus 100 \
              --tag smoke "$@")"
        rows+=("$(run_row "${r#* }" "${r%% *}")")
        [ "${r%% *}" = 0 ] || worst=1
    done
    echo; row_header; printf '%s\n' "${rows[@]}"
    return "$worst"
}

cmd_report() {
    [ $# -ge 1 ] || die "usage: report <results-dir>"
    local d="$1"
    [ -d "$d" ] || d="$HERE/results/$1"
    [ -d "$d" ] || d="$HERE/$1"
    [ -d "$d" ] || die "no such results dir: $1"
    local envf="$d/oracle.env" pf="$d/params.env"
    [ -f "$envf" ] || die "$envf not found (k6 did not finish?)"
    get() { local v; v="$(kv "$envf" "$1")"; [ -n "$v" ] || v="$(kv "$pf" "$1")"; printf '%s' "${v:--}"; }
    local dur k o
    dur="$(kv "$envf" K6_DURATION_S)"
    echo "run: $(basename "$d")"
    echo "  strategy $(get STRATEGY)  hot $(get HOT_RATE)/s ($(get C_FRACTION) x C=$(get C_REF))  debit $(get DEBIT_SHARE)  cold $(get COLD_RATE)/s  reads $(get READ_RATE)/s  ${dur}s"
    echo "  hot_initial $(get HOT_INITIAL) ($(get HOT_INITIAL_MODE))  hold $(get HOLD_MODE) at $(get HOLD_AT_S)s for $(get HOLD_FOR_S)s  bulkhead $(get BENCH_BULKHEAD)  fsync $(get PG_FSYNC)  checkpoint_timeout $(get PG_CHECKPOINT_TIMEOUT)"
    echo "  warm-up $(get WARMUP_S)s at $(get WARMUP_FRACTION) (cold $(get WARMUP_COLD_RATE)/s, reads $(get WARMUP_READ_RATE)/s, hot off)  git $(get GIT_REV)"
    echo "  cold top key id $(get COLD_TOP_KEY_ID): $(get COLD_TOP_KEY_RPS) ops/s offered (p1 $(get COLD_TOP_KEY_P1), Zipf s=$(get ZIPF_S))"
    echo "  k6 exit $(get K6_EXIT), oracle exit $(get ORACLE_EXIT), verdict: $(verdict_of "$d")"
    echo
    echo "k6: http_reqs $(get K6_HTTP_REQS), dropped iterations $(get K6_DROPPED_ITERATIONS) (hot $(get K6_DROPPED_HOT_OPS), cold $(get K6_DROPPED_COLD_OPS), reads $(get K6_DROPPED_READS)), max VUs $(get K6_VUS_MAX)/$(get K6_MAX_VUS)"
    echo "errors / offered load: hot_ops $(get K6_ERR_SHARE_HOT_OPS)  cold_ops $(get K6_ERR_SHARE_COLD_OPS)  reads $(get K6_ERR_SHARE_READS)  (SLO < 0.001: $(get K6_SLO_ERR_OK))"
    echo "p99 of successful answers <= 200 ms: $(get K6_SLO_P99_OK) (failed: $(get K6_SLO_P99_FAILED))"
    echo "flags: GENERATOR_LIMITED=$(get GENERATOR_LIMITED) APP_THROTTLED=$(get APP_THROTTLED) (max $(get APP_THROTTLED_PCT_MAX) %, postgres $(get CPU_POSTGRES_THROTTLED_PCT) %) K6_BUSY=$(get K6_BUSY) (k6 CPU mean $(get K6_CPU_PCT_MEAN) % of $(get K6_CPUS) CPUs)"
    echo "Hikari pending (sum of instances): max $(get HIKARI_PENDING_MAX), mean of the first third $(get HIKARI_PENDING_FIRST_THIRD), of the last third $(get HIKARI_PENDING_LAST_THIRD), medians $(get HIKARI_PENDING_FIRST_THIRD_MED) / $(get HIKARI_PENDING_LAST_THIRD_MED), not growing: $(get HIKARI_PENDING_OK) (rule: $(get HIKARI_PENDING_RULE))"
    echo
    printf '%-5s %-8s %10s %8s %8s %8s %8s %8s %8s %9s %9s %9s %10s\n' kind op ok/s 200 409 503 500 tmo/0 other p50_ms p99_ms p99.9_ms ok_p99_ms
    for k in HOT COLD; do
        for o in CHANGE BALANCE; do
            local p="K6_${k}_${o}"
            printf '%-5s %-8s %10s %8s %8s %8s %8s %8s %8s %9s %9s %9s %10s\n' \
                "$(echo "$k" | tr '[:upper:]' '[:lower:]')" "$(echo "$o" | tr '[:upper:]' '[:lower:]')" \
                "$(awk -v n="$(kv "$envf" "${p}_200")" -v s="$dur" 'BEGIN { printf "%.1f", (s > 0 ? n / s : 0) }')" \
                "$(get "${p}_200")" "$(get "${p}_409")" "$(get "${p}_503")" "$(get "${p}_500")" "$(get "${p}_0")" \
                "$(get "${p}_OTHER")" "$(get "${p}_P50_MS")" "$(get "${p}_P99_MS")" "$(get "${p}_P999_MS")" "$(get "${p}_OK_P99_MS")"
        done
    done
    echo
    if [ -f "$d/app-counters.txt" ]; then
        sed -n '1,/^raw non-zero/p' "$d/app-counters.txt" | sed '$d'
    else
        echo "app counters: not captured (old run format)"
    fi
    report_checkpoints "$d"
    if [ -f "$d/oracle.txt" ]; then
        echo "oracle:"; sed 's/^/  /' "$d/oracle.txt" | grep -vE '^  k6' || true
    else
        echo "oracle: not run"
    fi
}

# checkpoints during the run from samples/tables.csv (10 s resolution)
report_checkpoints() {
    local f="$1/samples/tables.csv"
    [ -f "$f" ] || return 0
    awk -F, '
        NR == 1 { for (i = 1; i <= NF; i++) col[$i] = i; if (!("ckpt_num_done" in col)) { print "checkpoints: not sampled (old run format)"; exit } next }
        {
            ts = $1; if (ts == last) next; last = ts
            t = $(col["ckpt_num_timed"]); q = $(col["ckpt_num_requested"]); dn = $(col["ckpt_num_done"])
            w = $(col["ckpt_write_time_ms"]); s = $(col["ckpt_sync_time_ms"]); b = $(col["ckpt_buffers_written"])
            if (n == 0) { t0 = t; q0 = q; d0 = dn; w0 = w; s0 = s; b0 = b; first = ts }
            else if (dn > pd) ev = ev sprintf("  checkpoint done by %s (timed %d, requested %d so far)\n", ts, t - t0, q - q0)
            pd = dn; n++; T = t; Q = q; D = dn; W = w; S = s; B = b
        }
        END {
            if (n == 0) exit
            printf "checkpoints during the run (pg_stat_checkpointer, %s .. %s): timed %d, requested %d, done %d; write %.1f s, sync %.3f s, buffers %d\n", \
                first, last, T - t0, Q - q0, D - d0, (W - w0) / 1000, (S - s0) / 1000, B - b0
            printf "%s", ev
        }' "$f"
}

# ---------------------------------------------------------------------------
# sqllog: the SQL that really reaches Postgres, per strategy
# ---------------------------------------------------------------------------
cmd_sqllog() {
    [ $# -ge 1 ] || die "usage: sqllog <strategy>"
    local strategy="$1" id out i code
    is_strategy "$strategy" || die "unknown strategy '$strategy'"
    mkdir -p "$HERE/results/sqllog"
    out="$HERE/results/sqllog/$strategy.log"
    id="$(date +%s)-$$"
    ensure_pg
    restore_log() {
        pg -c "ALTER SYSTEM RESET log_min_duration_statement" -c "ALTER SYSTEM RESET log_line_prefix" \
           -c "SELECT pg_reload_conf()" -o /dev/null 2>/dev/null \
            && log "sqllog: log_min_duration_statement / log_line_prefix restored" \
            || log "WARN: could not restore logging settings"
    }
    trap restore_log EXIT
    trap 'exit 130' INT TERM
    pg -o /dev/null -c "ALTER SYSTEM SET log_min_duration_statement = 0" \
       -c "ALTER SYSTEM SET log_line_prefix = '%m [%p] %a: '" -c "SELECT pg_reload_conf()"
    recreate_apps "$strategy"
    pgval "SELECT bench.reset(1000000, $COLD_INITIAL, $COLD_COUNT)" >/dev/null
    sleep 2
    {
        echo "# sqllog: strategy=$strategy  $(date -u +%FT%TZ)  app image $(image_info hot-row-bench-app:latest)"
        echo "# 5 credits + 5 debits of 100 + 1 balance read on wallet $HOT_ID via app1 (port ${APP_PORTS[0]}),"
        echo "# sequential, one at a time; pgJDBC switches to a named server-side statement from the 5th execution."
        echo "# HTTP responses:"
    } > "$out"
    pgval "SELECT 'sqllog-begin-$id'" >/dev/null
    for i in 1 2 3 4 5; do
        code="$(curl -sS -m 30 -H 'Content-Type: application/json' -d '{"amount":100}' -w ' HTTP %{http_code}' \
                "http://127.0.0.1:${APP_PORTS[0]}/wallets/$HOT_ID/ops" 2>&1)"
        echo "#   credit $i: $code" >> "$out"; sleep 0.3
    done
    for i in 1 2 3 4 5; do
        code="$(curl -sS -m 30 -H 'Content-Type: application/json' -d '{"amount":-100}' -w ' HTTP %{http_code}' \
                "http://127.0.0.1:${APP_PORTS[0]}/wallets/$HOT_ID/ops" 2>&1)"
        echo "#   debit $i: $code" >> "$out"; sleep 0.3
    done
    code="$(curl -sS -m 30 -w ' HTTP %{http_code}' "http://127.0.0.1:${APP_PORTS[0]}/wallets/$HOT_ID/balance" 2>&1)"
    echo "#   balance: $code" >> "$out"
    sleep "${SQLLOG_TAIL_S:-2.5}"    # let a rollup cycle (ledger) show up
    pgval "SELECT 'sqllog-end-$id'" >/dev/null
    sleep 1
    echo "# ---- postgres log between the markers ----" >> "$out"
    dc logs --no-color --no-log-prefix --since 15m postgres 2>&1 \
        | awk -v b="sqllog-begin-$id" -v e="sqllog-end-$id" 'index($0, b) { on = 1; next } index($0, e) { on = 0 } on' \
        >> "$out"
    log "sqllog: $(grep -c 'duration:' "$out" || true) statements logged -> results/sqllog/$strategy.log"
    restore_log
    trap - EXIT INT TERM
}

# ---------------------------------------------------------------------------
usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "${BASH_SOURCE[0]}"; }

main() {
    local cmd="${1:-help}"; [ $# -gt 0 ] && shift
    case "$cmd" in
        up) cmd_up "$@" ;;
        down) cmd_down "$@" ;;
        calibrate) cmd_calibrate "$@" ;;
        run) cmd_run "$@" ;;
        sweep) cmd_sweep "$@" ;;
        grid) cmd_grid "$@" ;;
        campaign) cmd_campaign "$@" ;;
        summarize) cmd_summarize "$@" ;;
        sqllog) cmd_sqllog "$@" ;;
        smoke) cmd_smoke "$@" ;;
        report) cmd_report "$@" ;;
        help|-h|--help) usage ;;
        *) usage; exit 2 ;;
    esac
}

# sourcing (tests) defines the functions without running anything
if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
