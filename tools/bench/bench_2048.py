#!/usr/bin/env python3
"""Engine throughput on the real 2048 (play2048.co) in a background Chrome window.

Measures how fast Updraft's CUA engine turns a key command into a dispatched event, through the same MCP socket that
external agents use. The move policy is a fixed down/left/down/right cycle: this times the engine, not the player.

  open -n -g build/Updraft.app --args --serve-cua 900
  open -n -g -a "Google Chrome" --args --user-data-dir=/tmp/chrome-2048 --new-window https://play2048.co/
  python3 tools/bench/bench_2048.py <chrome-pid> [moves]
"""
import re, statistics, sys, time
from mcp_client import MCP

pid, n = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 200
m, seq, lat, disp = MCP(), ["down", "left", "down", "right"], [], []
t0 = time.perf_counter()
for i in range(n):
    text, ms, err = m.call("act", {"app": pid, "return_state": False, "steps": [{"type": "press_key", "value": seq[i % 4]}]})
    if err: sys.exit(f"error at move {i}: {text[:200]}")
    lat.append(ms)
    d = re.search(r"dispatch=([\d.]+)ms", text); disp.append(float(d.group(1)) if d else float("nan"))
wall = time.perf_counter() - t0
q = lambda a, p: sorted(a)[max(0, int(len(a) * p) - 1)]
print(f"moves={n} wall={wall:.2f}s rate={n / wall:.1f} moves/s")
print(f"round trip ms  p50={statistics.median(lat):.1f} p90={q(lat, .9):.1f} p99={q(lat, .99):.1f}")
print(f"engine dispatch ms  p50={statistics.median(disp):.2f} p90={q(disp, .9):.2f}")
