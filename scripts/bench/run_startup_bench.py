#!/usr/bin/env python3
"""Interleaved A/B startup benchmark of two ClusterDeck builds (e.g. Tauri vs SwiftUI).

    python3 -I scripts/bench/run_startup_bench.py --a /Applications/ClusterDeck.app --a-label tauri \
        --b dist-app/ClusterDeck.app --b-label swiftui --runs 7 --out docs/benchmarks/<dir>

Per run it launches the app through LaunchServices, samples it for --duration seconds (see
startup_bench.swift for the exact definitions), then quits it through the normal terminate path.
Runs alternate A,B / B,A so drift and order effects cancel; one warm-up per app is discarded.

Evidence written to --out: raw.jsonl (one record per run, warm-ups flagged), results.json
(environment + statistics), nothing else. No hostnames, paths of the user's home, profile names or
credentials are recorded. WARNING: launching an app runs its startup (orphaned-tunnel reap and
tunnel restore, local-DNS agent check), exactly like opening it by hand.
"""
import argparse
import hashlib
import json
import os
import platform
import statistics
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
METRICS = [
    ("proc_ms", "process exists (ms)"),
    ("window_ms", "first window (ms)"),
    ("settle_ms", "CPU settled <5% for 1s (ms)"),
    ("mb_at_10s", "memory @10s, all (MB)"),
    ("mb_main_at_10s", "  main process (MB)"),
    ("mb_webkit_at_10s", "  WebKit helpers (MB)"),
    ("mb_other_children_at_10s", "  CLI children (MB)"),
    ("mb_peak", "memory peak, all (MB)"),
    ("idle_cpu_pct_10_to_end", "idle CPU 10s..end (% of 1 core)"),
    ("quit_ms", "quit via terminate (ms)"),
]


def sh(*cmd, check=True):
    return subprocess.run(cmd, capture_output=True, text=True, check=check).stdout.strip()


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def app_info(app):
    plist = Path(app) / "Contents" / "Info.plist"
    exe = sh("/usr/libexec/PlistBuddy", "-c", "Print :CFBundleExecutable", str(plist))
    binary = Path(app) / "Contents" / "MacOS" / exe
    linked = sh("otool", "-L", str(binary)).splitlines()[1:]
    return {
        # ClusterDeckVersion carries the full (pre-release) version; Apple's keys hold the numeric base.
        "version": sh("/usr/libexec/PlistBuddy", "-c", "Print :ClusterDeckVersion", str(plist), check=False)
        or sh("/usr/libexec/PlistBuddy", "-c", "Print :CFBundleShortVersionString", str(plist)),
        "bundle_mb": round(int(sh("du", "-sk", str(app)).split()[0]) / 1024, 1),
        "executable_mb": round(binary.stat().st_size / 1048576, 2),
        "executable_sha256": sha256(binary)[:16],
        "linked_libraries": len(linked),
        "links_webkit": any("WebKit" in l for l in linked),
        "archs": sh("lipo", "-archs", str(binary)),
    }


def running(app):
    out = sh("pgrep", "-f", str(Path(app).resolve() / "Contents/MacOS"), check=False)
    return [p for p in out.split() if p]


def tunnels():
    return len([p for p in sh("pgrep", "-f", "ssh -N", check=False).split() if p])


def one_run(helper, app, label, duration):
    if running(app):
        sys.exit(f"{label}: an instance is already running; quit it first")
    r = subprocess.run([str(helper), "--app", str(app), "--label", label, "--duration", str(duration)],
                       capture_output=True, text=True, timeout=duration + 60)
    if r.returncode != 0:
        return {"label": label, "error": (r.stderr or r.stdout).strip()[:300]}
    rec = json.loads(r.stdout)
    time.sleep(2.5)
    rec["leftover_processes"] = len(running(app))
    rec["ssh_tunnels_after"] = tunnels()
    return rec


def stats(vals):
    vals = [v for v in vals if isinstance(v, (int, float))]
    if not vals:
        return None
    return {
        "n": len(vals),
        "median": round(statistics.median(vals), 2),
        "min": round(min(vals), 2),
        "max": round(max(vals), 2),
        "mean": round(statistics.fmean(vals), 2),
        "stdev": round(statistics.stdev(vals), 2) if len(vals) > 1 else 0.0,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--a", required=True)
    ap.add_argument("--a-label", required=True)
    ap.add_argument("--b", required=True)
    ap.add_argument("--b-label", required=True)
    ap.add_argument("--runs", type=int, default=7)
    ap.add_argument("--duration", type=int, default=22)
    ap.add_argument("--helper", default=None, help="compiled startup_bench (built if missing)")
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    helper = Path(args.helper) if args.helper else out / ".startup_bench"
    if not helper.exists():
        subprocess.run(["swiftc", "-O", "-swift-version", "5", str(HERE / "startup_bench.swift"), "-o", str(helper)], check=True)

    apps = {args.a_label: Path(args.a), args.b_label: Path(args.b)}
    for label, app in apps.items():
        if running(app):
            sys.exit(f"{label} is running; quit it before benchmarking")

    env = {
        "date_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "macos": sh("sw_vers", "-productVersion"),
        "arch": platform.machine(),
        "cpu": sh("sysctl", "-n", "machdep.cpu.brand_string", check=False),
        "cores": os.cpu_count(),
        "load_avg_1m_at_start": os.getloadavg()[0],
        "runs_per_app": args.runs,
        "duration_s": args.duration,
        "apps": {label: app_info(app) for label, app in apps.items()},
    }
    raw = out / "raw.jsonl"
    raw.write_text("")
    records = []

    schedule = [(args.a_label, True), (args.b_label, True)]  # warm-ups (discarded)
    for i in range(args.runs):
        pair = [args.a_label, args.b_label]
        if i % 2:
            pair.reverse()  # alternate order so drift cancels
        schedule += [(pair[0], False), (pair[1], False)]

    for n, (label, warm) in enumerate(schedule, 1):
        rec = one_run(helper, apps[label], label, args.duration)
        rec.update({"seq": n, "warmup": warm})
        records.append(rec)
        with raw.open("a") as f:
            f.write(json.dumps(rec, sort_keys=True) + "\n")
        print(f"[{n}/{len(schedule)}] {label}{' (warm-up)' if warm else ''}: "
              f"settle={rec.get('settle_ms')} mem10s={rec.get('mb_at_10s')} err={rec.get('error')}", flush=True)
        time.sleep(3)

    measured = [r for r in records if not r["warmup"] and "error" not in r]
    result = {"environment": env, "metrics": {}, "anomalies": []}
    for label in apps:
        rs = [r for r in measured if r["label"] == label]
        result["metrics"][label] = {k: stats([r.get(k) for r in rs]) for k, _ in METRICS}
        result["metrics"][label]["runs_ok"] = len(rs)
        result["metrics"][label]["helper_names_seen"] = sorted({n for r in rs for n in r.get("helper_names", [])})
        result["metrics"][label]["child_processes_max_incl_cli_probes"] = max((r.get("helper_processes", 0) for r in rs), default=0)
        result["metrics"][label]["webkit_helper_processes_max"] = max((r.get("webkit_helper_processes", 0) for r in rs), default=0)
    for r in records:
        if "error" in r:
            result["anomalies"].append({"seq": r["seq"], "label": r["label"], "error": r["error"]})
        elif r.get("quit_forced") or r.get("leftover_processes") or r.get("ssh_tunnels_after"):
            result["anomalies"].append({k: r.get(k) for k in ("seq", "label", "quit_forced", "leftover_processes", "ssh_tunnels_after")})
    (out / "results.json").write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
    print("done ->", out)


if __name__ == "__main__":
    main()
