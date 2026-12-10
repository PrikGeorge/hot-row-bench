#!/usr/bin/env python3
"""Summary of hot-row bench runs: median [min-max] per cell.

Standard library only; bench.sh runs it in python:3.13-alpine:
    python -I /tools/summarize.py --out /results/<dir> <campaign-dir | run-dir | results-dir> ...

Inputs per run directory (older run formats degrade gracefully, missing values are "-"):
    params.env    bench.sh: STRATEGY, HOT_RATE, C_FRACTION, DEBIT_SHARE, HOLD_MODE, GRID_VARS, ORACLE_EXIT, ...
    oracle.env    k6 handleSummary + bench.sh resource flags (APP_THROTTLED, K6_BUSY, HIKARI_PENDING_OK)
    oracle.txt    fallback for the oracle verdict
A campaign directory lists its runs in manifest.tsv (column run_dir); a directory with run
subdirectories (results/) takes every subdirectory that has an oracle.env.

Cell = strategy x C share (or hot rate) x debit share x hold mode x grid variables.
Verdict per run (SLO):
    ломается     oracle FAIL, or errors (incl. dropped iterations) >= 1 % of the offered load in
                 any scenario, or the Hikari queue grows / stays saturated (medians of the first
                 and the last third of the load window; runs written before bench.sh compared
                 medians are recomputed from samples/app_pool.csv, see tools/poolcheck.py)
    работает     oracle PASS, p99 of successful answers <= 200 ms for every kind x op with traffic,
                 errors < 0.1 % of the offered load in every scenario, Hikari pending not growing
    деградирует  oracle PASS, only the latency SLO is broken or errors are 0.1-1 %
    нет данных   no oracle verdict
Cell verdict: "ломается" if any repeat broke the oracle; otherwise the majority verdict,
without a majority the worst one.

Outputs: <out>/summary.csv (one row per cell, med/min/max columns) and <out>/summary.md.
"""
import argparse
import csv
import os
import shlex
import statistics
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))   # python -I does not add the script directory
import poolcheck  # noqa: E402

KINDS = ("hot", "cold")
OPS = ("change", "balance")
SCEN = (("hot_ops", "HOT_OPS", "hot", "change"), ("cold_ops", "COLD_OPS", "cold", "change"),
        ("reads", "READS", None, "balance"))
VERDICT_RANK = {"работает": 0, "деградирует": 1, "нет данных": 2, "ломается": 3}
P99_SLO_MS = 200.0
ERR_SLO = 0.001


def read_env(path):
    """KEY=VALUE file; values may carry bash printf %q quoting."""
    out = {}
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.rstrip("\n")
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                if v.startswith("$'") and v.endswith("'"):
                    try:
                        v = v[2:-1].encode("latin-1", "backslashreplace").decode("unicode_escape")
                    except Exception:
                        v = v[2:-1]
                elif "\\" in v or v.startswith(("'", '"')):
                    try:
                        parts = shlex.split(v)
                        v = parts[0] if len(parts) == 1 else " ".join(parts)
                    except ValueError:
                        pass
                out[k.strip()] = v
    except OSError:
        pass
    return out


def num(d, key, default=None):
    v = d.get(key)
    if v is None or v == "" or v == "-":
        return default
    try:
        return float(v)
    except ValueError:
        return default


def oracle_verdict(run_dir, params):
    oe = params.get("ORACLE_EXIT", "")
    if oe in ("0", "1", "2"):
        return {"0": "PASS", "1": "FAIL", "2": "N/A"}[oe]
    try:
        with open(os.path.join(run_dir, "oracle.txt"), encoding="utf-8", errors="replace") as f:
            text = f.read()
        if "ORACLE: PASS" in text:
            return "PASS"
        if "ORACLE: FAIL" in text:
            return "FAIL"
    except OSError:
        pass
    return "N/A"


def load_run(run_dir):
    params = read_env(os.path.join(run_dir, "params.env"))
    o = read_env(os.path.join(run_dir, "oracle.env"))
    if not params and not o:
        return None
    res = read_env(os.path.join(run_dir, "resources.env"))
    for k, v in res.items():
        o.setdefault(k, v)
    dur = num(o, "K6_DURATION_S") or num(params, "DURATION_S") or 0
    r = {
        "run": os.path.basename(run_dir.rstrip("/")),
        "strategy": params.get("STRATEGY") or "?",
        "hot_rate": params.get("HOT_RATE") or o.get("K6_HOT_RATE") or "?",
        "c_ref": params.get("C_REF", ""),
        "c_fraction": params.get("C_FRACTION", ""),
        "debit": params.get("DEBIT_SHARE") or o.get("K6_DEBIT_SHARE") or "?",
        "hold": params.get("HOLD_MODE") or ("snapshot" if params.get("HOLD_XMIN_AT_S") else ""),
        "grid": params.get("GRID_VARS", ""),
        "fsync": params.get("PG_FSYNC", ""),
        "old_format": "K6_SLO_P99_OK" not in o,
    }
    # successful ops/s per kind x op
    for k in KINDS:
        for op in OPS:
            n = num(o, f"K6_{k.upper()}_{op.upper()}_200")
            r[f"ok_rps_{k}_{op}"] = (n / dur) if (n is not None and dur > 0) else None
            p = num(o, f"K6_{k.upper()}_{op.upper()}_OK_P99_MS")
            if p is None:  # old format: p99 over all statuses
                p = num(o, f"K6_{k.upper()}_{op.upper()}_P99_MS")
            r[f"p99_{k}_{op}"] = p
    # error share of the offered load per scenario
    for name, S, kind, op in SCEN:
        share = num(o, f"K6_ERR_SHARE_{S}")
        if share is None:  # old format: recompute
            rate = num(params, {"HOT_OPS": "HOT_RATE", "COLD_OPS": "COLD_RATE", "READS": "READ_RATE"}[S]) or 0
            offered = rate * dur
            dropped = num(o, f"K6_DROPPED_{S}", 0) or 0
            if kind:
                P = f"K6_{kind.upper()}_CHANGE"
                errs = sum(num(o, f"{P}_{c}", 0) or 0 for c in ("503", "500", "0", "OTHER"))
            else:
                errs = sum((num(o, f"K6_{k.upper()}_BALANCE_TOTAL", 0) or 0) - (num(o, f"K6_{k.upper()}_BALANCE_200", 0) or 0)
                           for k in KINDS)
            share = (errs + dropped) / offered if offered > 0 else None
        r[f"err_{name}"] = share
    gl = o.get("GENERATOR_LIMITED")
    if gl in (None, ""):
        d = num(o, "K6_DROPPED_ITERATIONS")
        gl = None if d is None else (1 if d > 0 else 0)
    r["generator_limited"] = None if gl is None else int(float(gl))
    r["app_throttled"] = None if o.get("APP_THROTTLED", "") == "" else int(float(o["APP_THROTTLED"]))
    r["k6_busy"] = None if o.get("K6_BUSY", "") == "" else int(float(o["K6_BUSY"]))
    r["hikari_ok"] = None if o.get("HIKARI_PENDING_OK", "") == "" else int(float(o["HIKARI_PENDING_OK"]))
    if o.get("HIKARI_PENDING_RULE") != "median":
        pool = poolcheck.rule(poolcheck.pending(run_dir, params), "median")
        if pool is not None:
            r["hikari_ok"] = int(pool["ok"])
    r["oracle"] = oracle_verdict(run_dir, params)
    # SLO
    if not r["old_format"]:
        p99_ok = o.get("K6_SLO_P99_OK") == "1"
        err_ok = o.get("K6_SLO_ERR_OK") == "1"
    else:
        rates = {"hot_change": num(params, "HOT_RATE", 0), "cold_change": num(params, "COLD_RATE", 0),
                 "hot_balance": num(params, "READ_RATE", 0), "cold_balance": num(params, "READ_RATE", 0)}
        p99_ok = all(r[f"p99_{seg}"] is not None and r[f"p99_{seg}"] <= P99_SLO_MS
                     for seg, rate in rates.items() if rate)
        err_ok = all(r[f"err_{name}"] is None or r[f"err_{name}"] < ERR_SLO for name, *_ in SCEN)
    r["slo_p99_ok"], r["slo_err_ok"] = p99_ok, err_ok
    err_max = max((r[f"err_{name}"] for name, *_ in SCEN if r.get(f"err_{name}") is not None), default=0.0)
    if r["oracle"] == "FAIL":
        v = "ломается"
    elif r["oracle"] != "PASS":
        v = "нет данных"
    elif err_max >= 0.01 or r["hikari_ok"] == 0:
        # errors (incl. dropped iterations) >= 1 % of the offered load in any scenario,
        # or the Hikari queue grows / stays saturated
        v = "ломается"
    elif p99_ok and err_ok:
        v = "работает"
    else:
        v = "деградирует"
    r["verdict"] = v
    return r


def expand_inputs(paths):
    """-> (list of run dirs, list of campaign manifests' meta lines)"""
    runs, meta = [], []
    for p in paths:
        p = p.rstrip("/")
        man = os.path.join(p, "manifest.tsv")
        if os.path.isfile(man):
            base = os.path.dirname(p)
            with open(man, encoding="utf-8", errors="replace") as f:
                lines = f.read().splitlines()
            meta.extend(line[2:] for line in lines if line.startswith("# "))
            header = None
            for line in lines:
                if line.startswith("#") or not line.strip():
                    continue
                cols = line.split("\t")
                if header is None:
                    header = cols
                    continue
                row = dict(zip(header, cols))
                rd = row.get("run_dir", "")
                if rd and rd != "none":
                    runs.append(os.path.join(base, rd))
        elif os.path.isfile(os.path.join(p, "params.env")) or os.path.isfile(os.path.join(p, "oracle.env")):
            runs.append(p)
        elif os.path.isdir(p):
            for name in sorted(os.listdir(p)):
                sub = os.path.join(p, name)
                if os.path.isfile(os.path.join(sub, "oracle.env")):
                    runs.append(sub)
        else:
            print(f"summarize: skipping {p} (not a run, campaign or results directory)", file=sys.stderr)
    seen, uniq = set(), []
    for r in runs:
        if r not in seen:
            seen.add(r)
            uniq.append(r)
    return uniq, meta


def stats(values):
    v = [x for x in values if x is not None]
    if not v:
        return None, None, None, 0
    return statistics.median(v), min(v), max(v), len(v)


def fmt_range(med, lo, hi, n, digits=1, scale=1.0, unit=""):
    if med is None:
        return "-"
    f = f"{{:.{digits}f}}"
    s = f.format(med * scale) + unit
    if n > 1 and (lo != hi):
        s += f" [{f.format(lo * scale)}–{f.format(hi * scale)}]"
    return s


def flag_text(values):
    v = [x for x in values if x is not None]
    if not v:
        return "-"
    return f"{sum(v)}/{len(v)}"


def cell_verdict(verdicts):
    counts = {}
    for v in verdicts:
        counts[v] = counts.get(v, 0) + 1
    n = len(verdicts)
    detail = ", ".join(f"{k} {c}/{n}" for k, c in sorted(counts.items(), key=lambda kv: VERDICT_RANK.get(kv[0], 9)))
    if "ломается" in counts:  # a correctness violation is never outvoted
        return "ломается", detail
    best = max(counts.items(), key=lambda kv: (kv[1], VERDICT_RANK.get(kv[0], 9)))
    if best[1] * 2 > n:
        main = best[0]
    else:
        main = max(counts, key=lambda k: VERDICT_RANK.get(k, 9))
    return main, detail


def sort_key(cell):
    strategy, frac, hot, debit, hold, grid = cell
    def f(x):
        try:
            return float(x)
        except (TypeError, ValueError):
            return float("inf")
    return (strategy, f(frac) if frac else f(hot), f(debit), hold, grid)


METRICS = [
    ("ok_rps_hot_change", "hot ok/s", 1, 1.0, ""),
    ("ok_rps_cold_change", "cold ok/s", 0, 1.0, ""),
    ("ok_rps_hot_balance", "hot read ok/s", 0, 1.0, ""),
    ("ok_rps_cold_balance", "cold read ok/s", 0, 1.0, ""),
    ("p99_hot_change", "p99 hot ms", 1, 1.0, ""),
    ("p99_cold_change", "p99 cold ms", 1, 1.0, ""),
    ("p99_hot_balance", "p99 hot read ms", 1, 1.0, ""),
    ("p99_cold_balance", "p99 cold read ms", 1, 1.0, ""),
    ("err_hot_ops", "err hot %", 3, 100.0, ""),
    ("err_cold_ops", "err cold %", 3, 100.0, ""),
    ("err_reads", "err reads %", 3, 100.0, ""),
]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", help="output directory (summary.csv, summary.md); default: print markdown only")
    ap.add_argument("paths", nargs="+")
    a = ap.parse_args()

    run_dirs, meta = expand_inputs(a.paths)
    runs = []
    for d in run_dirs:
        r = load_run(d)
        if r is None:
            print(f"summarize: {d}: no params.env / oracle.env, skipped", file=sys.stderr)
            continue
        runs.append(r)
    if not runs:
        print("summarize: no runs found", file=sys.stderr)
        return 2

    cells = {}
    for r in runs:
        key = (r["strategy"], r["c_fraction"], r["hot_rate"] if not r["c_fraction"] else "", r["debit"], r["hold"], r["grid"])
        cells.setdefault(key, []).append(r)

    rows = []
    for key in sorted(cells, key=sort_key):
        rs = cells[key]
        strategy, frac, _, debit, hold, grid = key
        hot_rates = sorted({r["hot_rate"] for r in rs}, key=lambda x: float(x) if x.replace(".", "", 1).isdigit() else 0)
        row = {"strategy": strategy, "c_fraction": frac or "-", "hot_rate": "/".join(hot_rates), "debit": debit,
               "hold": hold or "-", "grid": grid or "-", "n": len(rs)}
        for m, *_ in METRICS:
            med, lo, hi, n = stats([r[m] for r in rs])
            row[f"{m}_med"], row[f"{m}_min"], row[f"{m}_max"], row[f"{m}_n"] = med, lo, hi, n
        row["generator_limited"] = flag_text([r["generator_limited"] for r in rs])
        row["app_throttled"] = flag_text([r["app_throttled"] for r in rs])
        row["k6_busy"] = flag_text([r["k6_busy"] for r in rs])
        row["hikari_ok"] = flag_text([r["hikari_ok"] for r in rs])
        row["oracle_pass"] = f"{sum(1 for r in rs if r['oracle'] == 'PASS')}/{len(rs)}"
        row["verdict"], row["verdict_detail"] = cell_verdict([r["verdict"] for r in rs])
        row["old_format"] = sum(1 for r in rs if r["old_format"])
        row["runs"] = " ".join(r["run"] for r in rs)
        rows.append(row)

    # CSV
    csv_cols = ["strategy", "c_fraction", "hot_rate", "debit", "hold", "grid", "n"]
    for m, *_ in METRICS:
        csv_cols += [f"{m}_med", f"{m}_min", f"{m}_max"]
    csv_cols += ["generator_limited", "app_throttled", "k6_busy", "hikari_ok", "oracle_pass", "verdict", "verdict_detail",
                 "old_format", "runs"]

    def cv(x):
        if isinstance(x, float):
            return f"{x:.6g}"
        return "" if x is None else x

    # Markdown
    md = ["# Сводка прогонов", ""]
    if meta:
        md += ["```"] + meta + ["```", ""]
    md += [f"Прогонов: {len(runs)}, ячеек: {len(rows)}. Значение — медиана [min–max] по повторам; "
           "флаги — число прогонов с флагом / с данными; вердикт — «ломается», если оракул упал хоть в одном повторе, иначе большинство повторов (без большинства — худший).",
           "SLO: p99 успешных (200) ≤ 200 мс по kind×op, ошибки < 0,1 % предложенной нагрузки по сценарию, "
           "Hikari pending не растёт, оракул PASS.", ""]
    head = ["стратегия", "доля C", "hot/s", "debit", "hold", "grid", "n"] + [t for _, t, *_ in METRICS] + \
           ["GEN_LIM", "THROTTLED", "K6_BUSY", "Hikari ok", "оракул", "вердикт"]
    md.append("| " + " | ".join(head) + " |")
    md.append("|" + "---|" * len(head))
    for row in rows:
        cells_md = [row["strategy"], row["c_fraction"], row["hot_rate"], row["debit"], row["hold"], row["grid"], str(row["n"])]
        for m, _, digits, scale, unit in METRICS:
            cells_md.append(fmt_range(row[f"{m}_med"], row[f"{m}_min"], row[f"{m}_max"], row[f"{m}_n"], digits, scale, unit))
        cells_md += [row["generator_limited"], row["app_throttled"], row["k6_busy"], row["hikari_ok"], row["oracle_pass"],
                     row["verdict"] + (f" ({row['verdict_detail']})" if row["n"] > 1 else "")
                     + (" *" if row["old_format"] else "")]
        md.append("| " + " | ".join(c.replace("|", "/") for c in cells_md) + " |")
    if any(r["old_format"] for r in rows):
        md += ["", "\\* старый формат прогона: p99 по всем статусам, ошибки пересчитаны из счётчиков k6, "
               "флаги ресурсов и Hikari не снимались."]
    md_text = "\n".join(md) + "\n"

    if a.out:
        os.makedirs(a.out, exist_ok=True)
        with open(os.path.join(a.out, "summary.csv"), "w", newline="", encoding="utf-8") as f:
            w = csv.writer(f)
            w.writerow(csv_cols)
            for row in rows:
                w.writerow([cv(row.get(c)) for c in csv_cols])
        with open(os.path.join(a.out, "summary.md"), "w", encoding="utf-8") as f:
            f.write(md_text)
        print(f"summarize: {len(runs)} runs, {len(rows)} cells -> {a.out}/summary.csv, {a.out}/summary.md", file=sys.stderr)
    sys.stdout.buffer.write(md_text.encode("utf-8"))
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
