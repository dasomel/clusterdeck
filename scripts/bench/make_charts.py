#!/usr/bin/env python3
"""Render SVG bar charts (stdlib only) from a benchmark dir's raw.jsonl + raw-after-fix.jsonl.
    python3 -I scripts/bench/make_charts.py docs/benchmarks/<dir>
"""
import json, statistics, sys
from html import escape
from pathlib import Path

d = Path(sys.argv[1])
def load(path):
    return [json.loads(l) for l in path.read_text().splitlines() if l.strip()]


pre = load(d / "raw.jsonl")                      # first session, original tool (pre-fix SwiftUI build)
rer = load(d / "rerun-fixed-tool" / "raw.jsonl")  # one invocation, fixed tool, post-fix build + Tauri control
pick = lambda rs, lab: [r for r in rs if r["label"] == lab and not r["warmup"]]
TAURI = ("Tauri (WebKit)", pick(rer, "tauri"), "#64748b")
SWIFT = ("SwiftUI", pick(rer, "swiftui-fixed"), "#6366f1")
PREFIX = ("SwiftUI before fix\n(first session)", pick(pre, "swiftui"), "#ef4444")


def med(rs, k):
    v = [r[k] for r in rs if r.get(k) is not None]
    return (statistics.median(v), min(v), max(v)) if v else (None, None, None)


def chart(fname, title, unit, items, note=""):
    """items: list of (label, value|None, lo, hi, color)."""
    title, unit, note = escape(title), escape(unit), escape(note)
    W, H, L, B, T = 760, 360, 70, 70, 60
    vmax = max([i[3] for i in items if i[3] is not None] + [1]) * 1.15
    ph = H - B - T
    bw = (W - L - 30) / len(items)
    s = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" font-family="-apple-system,BlinkMacSystemFont,Helvetica,Arial,sans-serif">',
         f'<rect x="0.5" y="0.5" width="{W-1}" height="{H-1}" rx="12" fill="#f8fafc" stroke="#e2e8f0"/>',
         f'<text x="{L}" y="28" font-size="17" font-weight="600" fill="#0f172a">{title}</text>',
         f'<text x="{L}" y="46" font-size="11" fill="#475569">{unit}  ·  bar = median, whisker = min–max</text>']
    for i in range(5):
        y = T + ph - ph * i / 4
        s.append(f'<line x1="{L}" x2="{W-20}" y1="{y:.1f}" y2="{y:.1f}" stroke="#e2e8f0"/>')
        s.append(f'<text x="{L-8}" y="{y+4:.1f}" font-size="11" text-anchor="end" fill="#475569">{vmax*i/4:.4g}</text>')
    for n, (lab, v, lo, hi, col) in enumerate(items):
        x = L + n * bw + bw * 0.2
        w = bw * 0.6
        cx = x + w / 2
        if v is None:
            s.append(f'<text x="{cx:.1f}" y="{T+ph-8}" font-size="12" text-anchor="middle" fill="#ef4444">never settled</text>')
        else:
            h = ph * v / vmax
            s.append(f'<rect x="{x:.1f}" y="{T+ph-h:.1f}" width="{w:.1f}" height="{h:.1f}" fill="{col}" rx="3"/>')
            ylo, yhi = T + ph - ph * lo / vmax, T + ph - ph * hi / vmax
            s.append(f'<line x1="{cx:.1f}" x2="{cx:.1f}" y1="{ylo:.1f}" y2="{yhi:.1f}" stroke="#0f172a"/>')
            for yy in (ylo, yhi):
                s.append(f'<line x1="{cx-6:.1f}" x2="{cx+6:.1f}" y1="{yy:.1f}" y2="{yy:.1f}" stroke="#0f172a"/>')
            s.append(f'<text x="{cx:.1f}" y="{yhi-6:.1f}" font-size="12" font-weight="600" text-anchor="middle" fill="#0f172a">{v:.4g}</text>')
        for j, part in enumerate(escape(lab).split("\n")):
            s.append(f'<text x="{cx:.1f}" y="{T+ph+18+j*14}" font-size="11" text-anchor="middle" fill="#475569">{part}</text>')
    if note:
        s.append(f'<text x="{L}" y="{H-10}" font-size="10" fill="#64748b">{note}</text>')
    s.append("</svg>")
    (d / fname).write_text("\n".join(s))


out = d / "charts"
out.mkdir(exist_ok=True)
import os
os.chdir(out)
d = Path(".")


def items(key, series):
    r = []
    for lab, rs, col in series:
        m, lo, hi = med(rs, key)
        r.append((lab.replace(" (", "\n("), m, lo, hi, col))
    return r


two = [TAURI, SWIFT]
n = "n=6 each, same invocation, alternating order"
chart("memory-10s.svg", "Memory at 10 s (all processes)", "MB, lower is better", items("mb_at_10s", two), n)
chart("memory-peak.svg", "Peak memory during startup", "MB, lower is better", items("mb_peak", two), n + "; peaks include short-lived CLI probes")
chart("idle-cpu.svg", "CPU from 10 s to 22 s", "% of one core, lower is better", items("idle_cpu_pct_10_to_end", [TAURI, SWIFT, PREFIX]),
      "Red bar: first session with the original tool (top showed 19% independently); others: fixed tool")
chart("settle-time.svg", "Time until CPU below 5% for 1 s", "ms, lower is better", items("settle_ms", two), n + "; depends on how long the inventory probes run")

# stacked memory breakdown at 10 s
def stacked(fname):
    parts = [("main process", "mb_main_at_10s", "#6366f1"), ("WebKit helpers", "mb_webkit_at_10s", "#f59e0b"), ("CLI children", "mb_other_children_at_10s", "#94a3b8")]
    W, H, L, T, B = 760, 360, 70, 70, 70
    data = [(lab, [med(rs, k)[0] for _, k, _ in parts]) for lab, rs, _ in two]
    vmax = max(sum(v) for _, v in data) * 1.15
    ph = H - T - B
    s = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" font-family="-apple-system,BlinkMacSystemFont,Helvetica,Arial,sans-serif">',
         f'<rect x="0.5" y="0.5" width="{W-1}" height="{H-1}" rx="12" fill="#f8fafc" stroke="#e2e8f0"/>',
         f'<text x="{L}" y="28" font-size="17" font-weight="600" fill="#0f172a">Where the memory goes (10 s)</text>',
         f'<text x="{L}" y="46" font-size="11" fill="#475569">MB, median of 6 launches per app</text>']
    for i in range(5):
        y = T + ph - ph * i / 4
        s.append(f'<line x1="{L}" x2="{W-20}" y1="{y:.1f}" y2="{y:.1f}" stroke="#e2e8f0"/>')
        s.append(f'<text x="{L-8}" y="{y+4:.1f}" font-size="11" text-anchor="end" fill="#475569">{vmax*i/4:.4g}</text>')
    bw = 150
    for n_, (lab, vals) in enumerate(data):
        x = L + 80 + n_ * 280
        y = T + ph
        for (pl, _, col), v in zip(parts, vals):
            h = ph * v / vmax
            y -= h
            s.append(f'<rect x="{x}" y="{y:.1f}" width="{bw}" height="{h:.1f}" fill="{col}"/>')
            if h > 16:
                s.append(f'<text x="{x+bw/2}" y="{y+h/2+4:.1f}" font-size="11" text-anchor="middle" fill="#fff">{v:.0f}</text>')
        s.append(f'<text x="{x+bw/2}" y="{y-6:.1f}" font-size="12" font-weight="600" text-anchor="middle" fill="#0f172a">{sum(vals):.0f}</text>')
        s.append(f'<text x="{x+bw/2}" y="{T+ph+18}" font-size="11" text-anchor="middle" fill="#475569">{escape(lab)}</text>')
    for k, (pl, _, col) in enumerate(parts):
        s.append(f'<rect x="{L+k*150}" y="{H-30}" width="10" height="10" fill="{col}"/><text x="{L+k*150+16}" y="{H-21}" font-size="11" fill="#475569">{pl}</text>')
    s.append("</svg>")
    (d / fname).write_text("\n".join(s))


stacked("memory-breakdown.svg")
print("charts written")
