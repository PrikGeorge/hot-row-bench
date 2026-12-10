#!/usr/bin/env bash
# Oracle for one run. Runs inside pgtools:
#   docker compose run --rm -T --no-deps pgtools /db/ops/oracle.sh /results/<run> <strategy>
#
# Inputs in <run>/: oracle.env (k6 counters, KEY=VALUE) and initial.env
# (HOT_ID, HOT_INITIAL, COLD_INITIAL, COLD_COUNT written by bench.sh before the run).
# For hot and for the sum of cold wallets:
#   end - start = applied_credit - applied_debit + delta,  delta in [-unknown_debit, +unknown_credit]
# plus min(balance) >= 0, and for the ledger strategies the internal consistency
# of the journal (snapshot + tail == initial + all rows; running prefix >= 0;
# ledger-running: wallet == initial + all rows).
# With the app counters (app-counters.env, written by bench.sh after the load):
#   - bench_check_violations_total > 0                         -> FAIL (a strategy leans on the CHECK)
#   - 409 on a wallet that could not reach zero                -> FAIL (false refusals):
#       initial > AMOUNT x offered operations of its scenario (every one a debit)
#   - applied by the app outside [k6 200, k6 200 + k6 unknown] -> FAIL (per kind)
# Writes <run>/oracle.txt; exit 0 = PASS, 1 = FAIL ("ЛОМАЕТСЯ"), 2 = cannot judge.
#
# Start snapshot for a run with a pre-roll (bench.sh run --preroll), before the main load:
#   oracle.sh --start <run_dir> <strategy>
# reads the balances the same way as the final check and appends HOT_START / COLD_SUM_START
# to <run>/initial.env. The final check then takes "start" from them instead of the reset
# values; the journal checks keep the reset values, they cover every row since the reset.
set -uo pipefail

MODE=judge
if [ "${1:-}" = "--start" ]; then MODE=start; shift; fi
RUN="${1:?usage: oracle.sh [--start] <run_dir> <strategy>}"
STRATEGY="${2:?usage: oracle.sh [--start] <run_dir> <strategy>}"
QUIESCE_S="${ORACLE_QUIESCE_S:-30}"
OUT="$RUN/oracle.txt"
NEED="oracle.env initial.env"
if [ "$MODE" = start ]; then OUT="$RUN/oracle-start.txt"; NEED="initial.env"; fi
export PGAPPNAME=bench-oracle

for f in $NEED; do
    if [ ! -s "$RUN/$f" ]; then
        echo "ORACLE: CANNOT JUDGE - $RUN/$f is missing" | tee "$OUT"
        exit 2
    fi
done
if [ "$MODE" = judge ]; then
    # shellcheck disable=SC1091
    . "$RUN/oracle.env"
fi
# shellcheck disable=SC1091
. "$RUN/initial.env"
APP_COUNTERS_OK=0
if [ -s "$RUN/app-counters.env" ]; then
    # shellcheck disable=SC1091
    . "$RUN/app-counters.env"
fi

q() { psql -X -q -At -F ' ' -v ON_ERROR_STOP=1 -c "$1"; }

: > "$OUT"
say() { printf '%s\n' "$*" | tee -a "$OUT"; }
fails=()

# 1. Wait until the apps have no statement or transaction in flight: a request
#    k6 gave up on (unknown outcome) may still commit server-side.
quiet=0
for ((i = 0; i < QUIESCE_S * 2; i++)); do
    busy="$(q "SELECT count(*) FROM pg_stat_activity
               WHERE backend_type = 'client backend' AND pid <> pg_backend_pid()
                 AND datname = current_database()
                 AND coalesce(application_name, '') NOT LIKE 'bench-%'
                 AND coalesce(application_name, '') NOT IN ('postgres_exporter', 'psql', 'pgbench')
                 AND state IN ('active', 'idle in transaction', 'idle in transaction (aborted)')")" || busy=1
    if [ "$busy" = "0" ]; then
        quiet=$((quiet + 1))
        [ "$quiet" -ge 2 ] && break
    else
        quiet=0
    fi
    sleep 0.5
done
say "strategy: $STRATEGY    run: $RUN    judged at: $(date -u +%FT%TZ)    app sessions busy at judge time: ${busy:-?}"

case "$STRATEGY" in
    ledger) SOURCE=ledger ;;
    *)      SOURCE=wallet ;;
esac

# 2. End balances.
if [ "$SOURCE" = wallet ]; then
    read -r HOT_END COLD_SUM COLD_N MIN_BAL < <(q "
        SELECT (SELECT balance FROM wallet WHERE id = $HOT_ID),
               coalesce(sum(balance) FILTER (WHERE id <> $HOT_ID), 0),
               count(*) FILTER (WHERE id <> $HOT_ID),
               min(balance)
        FROM wallet")
else
    read -r HOT_END COLD_SUM COLD_N MIN_BAL < <(q "
        WITH s AS (
            SELECT DISTINCT ON (wallet_id) wallet_id, upto_xid, balance
            FROM wallet_snapshot ORDER BY wallet_id, upto_xid DESC
        ), t AS (
            SELECT l.wallet_id, sum(l.amount) AS tail
            FROM ledger l JOIN s ON s.wallet_id = l.wallet_id AND l.xid >= s.upto_xid
            GROUP BY l.wallet_id
        ), b AS (
            SELECT s.wallet_id, s.balance + coalesce(t.tail, 0) AS bal
            FROM s LEFT JOIN t USING (wallet_id)
        )
        SELECT (SELECT bal FROM b WHERE wallet_id = $HOT_ID),
               coalesce(sum(bal) FILTER (WHERE wallet_id <> $HOT_ID), 0),
               count(*) FILTER (WHERE wallet_id <> $HOT_ID),
               min(bal)
        FROM b")
    HOT_FN="$(q "SELECT bench.ledger_balance($HOT_ID)")"
    if [ "$HOT_FN" != "$HOT_END" ]; then
        fails+=("bench.ledger_balance($HOT_ID)=$HOT_FN differs from set-based $HOT_END")
    fi
fi
if [ -z "${HOT_END:-}" ] || [ -z "${COLD_SUM:-}" ]; then
    say "ORACLE: CANNOT JUDGE - could not read balances"
    exit 2
fi
if [ "$MODE" = start ]; then
    if [ "${#fails[@]}" -gt 0 ]; then
        say "ORACLE START: FAIL - ${fails[*]}"
        exit 1
    fi
    printf 'HOT_START=%s\nCOLD_SUM_START=%s\n' "$HOT_END" "$COLD_SUM" >> "$RUN/initial.env"
    say "start snapshot after the pre-roll ($SOURCE): hot=$HOT_END cold_sum=$COLD_SUM cold_n=$COLD_N min=$MIN_BAL"
    exit 0
fi

# 3. Bounds.
check() { # name start end applied_credit applied_debit unknown_credit unknown_debit
    local name="$1" start="$2" end="$3" ac="$4" ad="$5" uc="$6" ud="$7"
    local diff=$((end - start)) exp=$((ac - ad))
    local lo=$((exp - ud)) hi=$((exp + uc)) verdict=ok
    if [ "$diff" -lt "$lo" ] || [ "$diff" -gt "$hi" ]; then
        verdict=VIOLATION
        fails+=("$name: end-start=$diff outside [$lo, $hi]")
    fi
    say "$(printf '%-5s start=%s end=%s diff=%s | applied +%s -%s => %s | unknown +%s -%s => allowed [%s, %s] | %s' \
        "$name" "$start" "$end" "$diff" "$ac" "$ad" "$exp" "$uc" "$ud" "$lo" "$hi" "$verdict")"
}
COLD_START="${COLD_SUM_START:-$((COLD_INITIAL * COLD_COUNT))}"
if [ -n "${HOT_START:-}" ]; then
    say "start values: read after the pre-roll (initial.env HOT_START, COLD_SUM_START), not the reset values"
fi
check hot "${HOT_START:-$HOT_INITIAL}" "$HOT_END" "${K6_HOT_APPLIED_CREDIT:-0}" "${K6_HOT_APPLIED_DEBIT:-0}" \
      "${K6_HOT_UNKNOWN_CREDIT:-0}" "${K6_HOT_UNKNOWN_DEBIT:-0}"
check cold "$COLD_START" "$COLD_SUM" "${K6_COLD_APPLIED_CREDIT:-0}" "${K6_COLD_APPLIED_DEBIT:-0}" \
      "${K6_COLD_UNKNOWN_CREDIT:-0}" "${K6_COLD_UNKNOWN_DEBIT:-0}"
if [ "$COLD_N" != "$COLD_COUNT" ]; then
    fails+=("cold wallets: $COLD_N rows, expected $COLD_COUNT")
fi
say "min(balance) over all wallets ($SOURCE) = $MIN_BAL"
if [ "$MIN_BAL" -lt 0 ]; then fails+=("negative balance: min=$MIN_BAL"); fi

# 4. Journal consistency (ledger, ledger-running).
case "$STRATEGY" in
    ledger|ledger-running)
        # snapshot + tail must equal initial + every journal row: a rollup that
        # loses or double-counts rows (e.g. boundary by max(id)) shows up here.
        read -r ROLLUP_BAD ROLLUP_HOT_DIFF < <(q "
            WITH s AS (
                SELECT DISTINCT ON (wallet_id) wallet_id, upto_xid, balance
                FROM wallet_snapshot ORDER BY wallet_id, upto_xid DESC
            ), tail AS (
                SELECT l.wallet_id, sum(l.amount) AS v
                FROM ledger l JOIN s ON s.wallet_id = l.wallet_id AND l.xid >= s.upto_xid
                GROUP BY l.wallet_id
            ), allrows AS (
                SELECT wallet_id, sum(amount) AS v FROM ledger GROUP BY wallet_id
            ), cmp AS (
                SELECT s.wallet_id,
                       s.balance + coalesce(tail.v, 0) AS via_snapshot,
                       CASE WHEN s.wallet_id = $HOT_ID THEN $HOT_INITIAL ELSE $COLD_INITIAL END
                         + coalesce(allrows.v, 0) AS via_journal
                FROM s LEFT JOIN tail USING (wallet_id) LEFT JOIN allrows USING (wallet_id)
            )
            SELECT count(*) FILTER (WHERE via_snapshot <> via_journal),
                   coalesce(max(via_snapshot - via_journal) FILTER (WHERE wallet_id = $HOT_ID), 0)
            FROM cmp")
        say "journal: wallets where snapshot+tail <> initial+all rows: $ROLLUP_BAD (hot diff $ROLLUP_HOT_DIFF)"
        [ "$ROLLUP_BAD" = "0" ] || fails+=("rollup inconsistent for $ROLLUP_BAD wallets (hot diff $ROLLUP_HOT_DIFF)")

        # ledger only: running sum in xid order never below zero. A debit takes
        # the advisory lock and reads before its first write (xid assignment),
        # so debit xids follow the lock order, and a credit with a larger xid
        # cannot have been visible to an earlier debit. A negative prefix
        # therefore means a debit really overdrew the wallet. (Not valid for
        # ledger-running: its xid is assigned before the row-lock wait; there
        # the CHECK on wallet.balance guards every intermediate state.)
        if [ "$STRATEGY" = ledger ]; then
            read -r NEG_WALLETS NEG_MIN < <(q "
                WITH r AS (
                    SELECT wallet_id,
                           CASE WHEN wallet_id = $HOT_ID THEN $HOT_INITIAL ELSE $COLD_INITIAL END
                             + sum(amount) OVER (PARTITION BY wallet_id ORDER BY xid, id) AS run
                    FROM ledger
                )
                SELECT count(DISTINCT wallet_id) FILTER (WHERE run < 0), coalesce(min(run), 0) FROM r")
            say "journal: wallets whose running balance (xid order) went below zero: $NEG_WALLETS (min prefix $NEG_MIN)"
            [ "$NEG_WALLETS" = "0" ] || fails+=("running balance below zero in $NEG_WALLETS wallets (min $NEG_MIN)")
        fi
        ;;
esac
if [ "$STRATEGY" = ledger-running ]; then
    RB_BAD="$(q "
        WITH allrows AS (SELECT wallet_id, sum(amount) AS v FROM ledger GROUP BY wallet_id)
        SELECT count(*) FROM wallet w LEFT JOIN allrows a ON a.wallet_id = w.id
        WHERE w.balance <> CASE WHEN w.id = $HOT_ID THEN $HOT_INITIAL ELSE $COLD_INITIAL END + coalesce(a.v, 0)")"
    say "ledger-running: wallets where wallet.balance <> initial + journal: $RB_BAD"
    [ "$RB_BAD" = "0" ] || fails+=("running balance differs from journal in $RB_BAD wallets")
fi

# 5. App counters and false refusals.
ival() { local n="$1"; printf '%s' "${!n:-0}"; }
if [ "${APP_COUNTERS_OK:-0}" = 1 ]; then
    CV=$(( ${APP_CHECK_VIOLATIONS_HOT:-0} + ${APP_CHECK_VIOLATIONS_COLD:-0} ))
    say "app: check violations (bench_check_violations_total) hot ${APP_CHECK_VIOLATIONS_HOT:-0} cold ${APP_CHECK_VIOLATIONS_COLD:-0}"
    [ "$CV" -eq 0 ] || fails+=("bench_check_violations_total = $CV: the CHECK balance >= 0 refused an update the strategy let through")
    for K in HOT COLD; do
        ok="$(ival "K6_${K}_CHANGE_200")"; app="$(ival "APP_OPS_${K}_APPLIED")"
        unk=$(( $(ival "K6_${K}_CHANGE_500") + $(ival "K6_${K}_CHANGE_0") + $(ival "K6_${K}_CHANGE_OTHER") ))
        verdict=ok
        if [ "$app" -lt "$ok" ] || [ "$app" -gt $(( ok + unk )) ]; then
            verdict=VIOLATION
            fails+=("$K: applied by the app $app outside [k6 200 = $ok, + unknown $unk]")
        fi
        say "applied $K: app $app, k6 200 $ok, k6 unknown $unk | $verdict"
    done
else
    say "app counters: not available (app-counters.env missing or partial) - applied/check-violation checks skipped"
fi
# A 409 is only legitimate if the balance could reach zero: initial <= AMOUNT x offered ops.
AMT="${K6_AMOUNT:-100}"
HOT_MAXOPS="${K6_OFFERED_HOT_OPS:-}"
[ -n "$HOT_MAXOPS" ] || HOT_MAXOPS=$(awk -v r="${K6_HOT_RATE:-0}" -v d="${K6_DURATION_S:-0}" 'BEGIN { printf "%d", r * d + 1 }')
COLD_MAXOPS="${K6_OFFERED_COLD_OPS:-}"
[ -n "$COLD_MAXOPS" ] || COLD_MAXOPS=$(awk -v r="${K6_COLD_RATE:-0}" -v d="${K6_DURATION_S:-0}" 'BEGIN { printf "%d", r * d + 1 }')
if [ "$HOT_INITIAL" -gt $(( AMT * HOT_MAXOPS )) ]; then
    say "hot 409: ${K6_HOT_CHANGE_409:-0} (balance $HOT_INITIAL > $AMT x $HOT_MAXOPS offered ops: must be 0)"
    [ "${K6_HOT_CHANGE_409:-0}" -eq 0 ] || fails+=("hot: ${K6_HOT_CHANGE_409} x 409 although the balance could not reach zero")
else
    say "hot 409: ${K6_HOT_CHANGE_409:-0} (balance $HOT_INITIAL can reach zero: 409 allowed)"
fi
if [ "$COLD_INITIAL" -gt $(( AMT * COLD_MAXOPS )) ]; then
    say "cold 409: ${K6_COLD_CHANGE_409:-0} (balance $COLD_INITIAL > $AMT x $COLD_MAXOPS offered ops: must be 0)"
    [ "${K6_COLD_CHANGE_409:-0}" -eq 0 ] || fails+=("cold: ${K6_COLD_CHANGE_409} x 409 although no cold balance could reach zero")
fi

# 6. Context (not part of the verdict).
say "k6: http_reqs=${K6_HTTP_REQS:-?} dropped_iterations=${K6_DROPPED_ITERATIONS:-?} failed_rate=${K6_HTTP_REQ_FAILED_RATE:-?}"
say "k6 hot change: 200=${K6_HOT_CHANGE_200:-?} 409=${K6_HOT_CHANGE_409:-?} 503=${K6_HOT_CHANGE_503:-?} 500=${K6_HOT_CHANGE_500:-?} timeout/0=${K6_HOT_CHANGE_0:-?} other=${K6_HOT_CHANGE_OTHER:-?}"
say "k6 cold change: 200=${K6_COLD_CHANGE_200:-?} 409=${K6_COLD_CHANGE_409:-?} 503=${K6_COLD_CHANGE_503:-?} 500=${K6_COLD_CHANGE_500:-?} timeout/0=${K6_COLD_CHANGE_0:-?} other=${K6_COLD_CHANGE_OTHER:-?}"

if [ "${#fails[@]}" -eq 0 ]; then
    say "ORACLE: PASS"
    exit 0
fi
for f in "${fails[@]}"; do say "  - $f"; done
say "ORACLE: FAIL (ЛОМАЕТСЯ)"
exit 1
