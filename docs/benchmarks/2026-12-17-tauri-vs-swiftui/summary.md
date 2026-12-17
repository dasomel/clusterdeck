# Startup benchmark: Tauri 2 (v0.9.2) vs SwiftUI shell (same Rust core, v0.9.2)

Date 2026-12-17 · macOS 27.3 · Apple M6 (12 cores, arm64). Charts: `charts/*.svg` (`scripts/bench/make_charts.py`).

## Two sessions, and why only one is the comparison

| Session | Dir | What it is | Use for |
|---|---|---|---|
| 1 | `raw.jsonl`, `results.json` | Original tool, SwiftUI build **before** the skeleton fix, 6 measured runs per app | Evidence of the idle-CPU regression only |
| 2 | `rerun-fixed-tool/` | **Fixed tool**, SwiftUI build **after** the fix, Tauri as control, one invocation, 1 warm-up + 6 measured per app, alternating order | **The like-for-like comparison** |

The original tool summed the CPU time of *live* processes, so a child process that exited removed its accumulated CPU from the total. That biases idle CPU and the settle metric, and with unsigned arithmetic a drop can wrap. Session 2 keeps each pid's highest CPU time. **Session-1 CPU numbers for Tauri (3.9% idle, 6.4 s settle) are superseded and were not reproduced.** The SwiftUI regression itself does not depend on the tool: `top` showed 19.2% and `ps` 18.8% for the same pre-fix build.

## Results, session 2 (median, min–max, n=6 per app)

| Metric | Tauri (WebKit) | SwiftUI (after fix) |
|---|---|---|
| Memory @10 s, all processes (MB) | 135.4 (133.8–136.1) | 66.3 (63.1–80.5) |
| – main process | 59.0 (58.2–60.5) | 64.2 (61.0–78.4) |
| – WebKit helpers | 69.0 (66.1–70.4) | 0 |
| – CLI children | 7.2 | 2.1 |
| Memory peak, all (MB) | 228 (222–234) | 99 (93–106) |
| CPU 10 s→22 s (% of one core) | 0.34 (0.15–0.67) | 0.06 (0.01–0.40) |
| CPU below 5% for 1 s (ms) | 3236 (971–4875) | 969 (900–995) |
| First window frame (ms) | 220 (213–230) | 228 (211–352) |
| Process visible (ms) | 82 (79–90) | 78 (69–94) |
| WebKit helper processes (max) | 3 (+1 audio sandbox helper) | 0 |

Session 1 (pre-fix SwiftUI, original tool): idle CPU 18.3% (4.3–18.9), memory @10 s 62.9 MB.

## Findings

1. **The memory difference is the WebKit helper processes (about 69 MB), not the main process.** Main-process memory is equal or slightly higher in SwiftUI (64 vs 59 MB; SwiftUI is bimodal, 61–64 MB in 4 runs and 78 MB in 2 runs, cause not investigated). Peaks (228 vs 99 MB) are partly short-lived CLI probes (ruby/vagrant/system_profiler) and depend on probe timing.
2. **Tauri's memory shrinks during the run, SwiftUI's does not:** Tauri about 172 MB at 2 s to about 125 MB at 20 s; SwiftUI about 64 MB at 2 s, 64–80 MB at 20 s.
3. **The pre-fix SwiftUI regression was real and caused by one endless animation.** `CDSkeleton` used `withAnimation(.easeInOut(duration: 0.9).repeatForever())`; a `sample` of the main thread showed a continuous SwiftUI display cycle (CoreAnimation commit and layout passes). Replacing it with a static opacity dropped CPU from about 18% to 0.06%.
4. **The old React app had the same kind of skeleton** (`.skeleton { animation: shimmer 1.5s infinite }`, `src/styles/tables.css` at HEAD) and its measured family CPU stayed at 0.34%. It was not recorded whether the skeleton was still visible during 10–22 s, so "CSS opacity animation is cheap in WebKit" is consistent with the data but **not proven**.
5. **Startup speed is a tie** (first window 220 vs 228 ms, process visible 82 vs 78 ms). `window_ms` is the window frame only; time-to-content of a WebView is understated.
6. **The two apps do not do identical startup work:** `curl` (update check) appeared in all 6 measured Tauri runs but 1 of 6 SwiftUI runs in session 1; SwiftUI ran `sw_vers`.

## Anomaly (open)

- Session 2, SwiftUI run 8: `terminate()` did not finish within 15 s and the bench forced a quit (`quit_ms` 15518, `quit_forced: true`). 10 follow-up launches (8 s each) all quit in 66–108 ms; every other recorded SwiftUI quit was clean. Not reproduced, root cause unknown. It is the first suspect for a shutdown path hang (tunnel `stop_all` in `shutdown()`).
- No leftover processes and no `ssh -N` tunnels after any run.

## Static comparison

| | Old (HEAD) | New |
|---|---|---|
| UI code | TS/TSX 9,518 + CSS 1,388 lines | Swift 8,238 lines (+822 generated bindings, +2,051 test) |
| Cargo packages | 446 | 202 |
| App bundle | 16.4 MB | 14.0 MB (executable 15.98 vs 13.61 MB) |
| Linked system libraries | 14 (WebKit) | 28 (no WebKit) |
| Test attributes / functions | Rust 765, frontend 0 | Rust 773 + Swift 134 |

`node_modules` (147 MB) is a development-time cost, not shipped. The shipped difference is 2.4 MB; the runtime difference is the WebKit helper processes.

## Limits

n=6 per app, one machine, load average about 3 at start. `settle` depends on how long the inventory probes run in this environment (it is bimodal for Tauri, about 1 s or 3–5 s). The post-fix SwiftUI build was only benchmarked in session 2. Not measured: interaction latency, scrolling, battery, first-content time of the WebView. Launching either app runs `startup()` (tunnel reap/restore, DNS agent copy), which also makes the two apps overwrite each other's `~/.clusterdeck/bin/clusterdeck-dns`.
