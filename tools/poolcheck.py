#!/usr/bin/env python3
"""Pool-queue check of a run, recomputed from its samples.

  python3 tools/poolcheck.py <results dir | run dir> ...            # runs whose verdict the median rule changes
  python3 tools/poolcheck.py --verify <results dir | run dir> ...   # recompute the stored rule, compare with the files

The check "the Hikari queue does not grow" compares the first and the last third of the load
window. Until 2026-12-08 bench.sh compared the MEANS of the thirds; one stall of about a second
puts hundreds of requests into the queue for one or two samples, and the mean of a third then
exceeds the limit of 4 although the queue is empty in every other sample. Since then the rule
compares the MEDIANS, and bench.sh writes HIKARI_PENDING_RULE=median next to its result. Runs
made before that carry a verdict by the mean; the reports recompute it here from
samples/app_pool.csv, the stored files stay as they were written.

Standard library only (tools/summarize.py imports this module inside python:3.13-alpine).
"""
import os
import statistics
import sys

LIMIT_FLOOR = 4.0    # a queue this short is noise
LIMIT_CEIL = 50.0    # a queue this deep in the last third is saturation, whatever the first third was
GROWTH = 1.1


def read_env(path):
    """Plain KEY=VALUE; the keys used here never need unquoting."""
    out = {}
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for raw in f:
                raw = raw.rstrip("\n")
                if raw and not raw.startswith("#") and "=" in raw:
                    k, v = raw.split("=", 1)
                    out[k] = v
    except OSError:
        pass
    return out


def pending(run_dir, params=None):
    """Queue length summed over the instances, one value per sample of the load window
    [T_START, T_END] in time order; None when the run has no samples or no window."""
    p = params if params is not None else read_env(os.path.join(run_dir, "params.env"))
    try:
        t0, t1 = float(p["T_START"]), float(p["T_END"])
    except (KeyError, ValueError):
        return None
    sums = {}
    try:
        with open(os.path.join(run_dir, "samples", "app_pool.csv"), encoding="utf-8", errors="replace") as f:
            next(f, None)
            for raw in f:
                c = raw.rstrip("\n").split(",")
                if len(c) < 4:
                    continue
                try:
                    ep = float(c[1])
                except ValueError:
                    continue
                if not t0 <= ep <= t1:
                    continue
                try:
                    v = float(c[3])
                except ValueError:
                    v = 0.0
                sums[c[0]] = sums.get(c[0], 0.0) + v
    except OSError:
        return None
    return list(sums.values())


def rule(vals, how="median"):
    """The check itself: dict(ok, first, last, limit, max, n, busy); None when there are fewer than 3 samples."""
    if not vals or len(vals) < 3:
        return None
    third = max(1, len(vals) // 3)
    head, tail = vals[:third], vals[-third:]
    if how == "median":
        first, last = statistics.median(head), statistics.median(tail)
    else:
        first, last = sum(head) / third, sum(tail) / third
    limit = min(LIMIT_CEIL, max(LIMIT_FLOOR, GROWTH * first))
    return dict(ok=last <= limit, first=first, last=last, limit=limit, max=max(vals), n=len(vals),
                third=third, busy=sum(1 for v in tail if v > 0))


def verdict(run_dir, how="median"):
    """bench.sh verdict_of with the pool check recomputed -> (verdict, pool dict or None).
    Without samples the stored HIKARI_PENDING_OK is used and the pool dict is None."""
    p = read_env(os.path.join(run_dir, "params.env"))
    o = read_env(os.path.join(run_dir, "oracle.env"))
    pool = rule(pending(run_dir, p), how)
    oe = p.get("ORACLE_EXIT", "")
    if oe == "1":
        return "ломается", pool
    if oe != "0":
        return "нет данных", pool
    p99, err = o.get("K6_SLO_P99_OK", ""), o.get("K6_SLO_ERR_OK", "")
    if p99 == "" or err == "":
        return "PASS (SLO n/a)", pool
    try:
        errmax = float(o.get("K6_ERR_SHARE_MAX") or 0)
    except ValueError:
        errmax = 0.0
    pool_ok = pool["ok"] if pool else o.get("HIKARI_PENDING_OK") != "0"
    if errmax >= 0.01 or not pool_ok:
        return "ломается", pool
    return ("работает" if p99 == "1" and err == "1" else "деградирует"), pool


def run_dirs(paths):
    out = []
    for path in paths:
        if os.path.exists(os.path.join(path, "params.env")):
            out.append(path)
            continue
        for name in sorted(os.listdir(path)):
            d = os.path.join(path, name)
            if os.path.exists(os.path.join(d, "params.env")) and os.path.exists(os.path.join(d, "oracle.env")):
                out.append(d)
    return out


def main():
    args = sys.argv[1:]
    verify = "--verify" in args
    paths = [a for a in args if not a.startswith("--")]
    if not paths:
        sys.exit(__doc__)
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8")
        except (AttributeError, ValueError):
            pass
    runs = run_dirs(paths)
    if verify:
        bad = checked = 0
        for d in runs:
            o = read_env(os.path.join(d, "oracle.env"))
            p = read_env(os.path.join(d, "params.env"))
            if "HIKARI_PENDING_OK" not in o:
                continue
            how = "median" if o.get("HIKARI_PENDING_RULE") == "median" else "mean"
            r = rule(pending(d, p), how)
            if r is None:
                print("%s: stored HIKARI_PENDING_OK=%s, but the samples give no result" % (os.path.basename(d), o["HIKARI_PENDING_OK"]))
                bad += 1
                continue
            checked += 1
            sfx = "_MED" if how == "median" else ""
            mine = ("%d" % r["max"], "%.1f" % r["first"], "%.1f" % r["last"], "%d" % r["ok"])
            theirs = (o.get("HIKARI_PENDING_MAX"), o.get("HIKARI_PENDING_FIRST_THIRD" + sfx),
                      o.get("HIKARI_PENDING_LAST_THIRD" + sfx), o.get("HIKARI_PENDING_OK"))
            v, _ = verdict(d, how)
            stored_v = p.get("VERDICT", "")
            if mine != theirs or (stored_v and v != stored_v):
                bad += 1
                print("%s: stored %s %s, recomputed %s %s" % (os.path.basename(d), theirs, stored_v, mine, v))
        print("verify: %d runs with a stored pool check, %d recomputed, %d differ" % (checked + bad, checked, bad))
        sys.exit(1 if bad else 0)
    print("run\trecorded\tby median\tqueue max\tlast third: mean\tmedian\tsamples with a queue\tlimit")
    changed = total = 0
    for d in runs:
        p = read_env(os.path.join(d, "params.env"))
        rec = p.get("VERDICT", "")
        v, pool = verdict(d, "median")
        if pool is None:
            continue
        total += 1
        if rec and v != rec:
            changed += 1
            mean = rule(pending(d, p), "mean")
            print("%s\t%s\t%s\t%d\t%.1f\t%.1f\t%d/%d\t%.1f" % (os.path.basename(d), rec, v, pool["max"], mean["last"],
                                                             pool["last"], pool["busy"], pool["third"], pool["limit"]))
    print("runs with samples: %d, verdict changed: %d" % (total, changed))


if __name__ == "__main__":
    main()
