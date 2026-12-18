#!/usr/bin/env python3
"""Side-by-side table of results_zig.json and results_java.json (no dependencies).

Usage: python3 scripts/compare.py [results_zig.json] [results_java.json]
"""
import json
import sys

zig_path = sys.argv[1] if len(sys.argv) > 1 else "results_zig.json"
java_path = sys.argv[2] if len(sys.argv) > 2 else "results_java.json"
z = json.load(open(zig_path))
j = json.load(open(java_path))


def by(rows, key):
    return {r[key]: r for r in rows}


def ratio(a, b):
    return f"{a / b:.1f}x" if b else "-"


print(f"Zig {z['build']['zig_version']} {z['build']['optimize']} vs "
      f"dxFeed {j['build']['dxfeed_version']} on Java {j['build']['java_version']} "
      f"(publish batch {j['config']['publish_batch']})")
print(f"{z['config']['num_symbols']} books x {z['config']['orders_per_symbol']} orders, "
      f"{z['config']['churn_ops_per_symbol']} churn events/book, same event stream on both sides\n")

print("Throughput (ns per event, lower is better)")
# "path only" is a separate run with a counting subscriber instead of the
# model. A JFR profile showed it is NOT a reliable split of a normal run
# (see BENCHMARK.md), so it's shown for reference only, not subtracted.
print(f"| phase | Zig | dxFeed total | dxFeed path-only run (unreliable) | Zig faster by |")
print(f"|---|---:|---:|---:|---:|")
zt, jt, jp = by(z["throughput"], "phase"), by(j["throughput"], "phase"), by(j.get("pipeline_only", []), "phase")
for phase in ("load", "churn", "drain", "all"):
    zn, jn = zt[phase]["ns_per_op"], jt[phase]["ns_per_op"]
    pn = jp.get(phase, {}).get("ns_per_op")
    path = f"{pn:.0f}" if pn is not None else "-"
    print(f"| {phase} | {zn:.0f} | {jn:.0f} | {path} | {ratio(jn, zn)} |")

print("\nMemory per resting order (bytes, lower is better)")
print("| orders in one book | Zig logical | Zig RSS | dxFeed heap total | dxFeed model only | dxFeed hub copy |")
print("|---:|---:|---:|---:|---:|---:|")
zs, js = by(z["scaling"], "orders"), by(j["scaling"], "orders")
for n in sorted(zs):
    a, b = zs[n], js.get(n)
    if not b:
        continue
    rss = f"{a['rss_bytes_per_order']:.0f}" if a.get("rss_bytes_per_order") is not None else "n/a"
    print(f"| {n:,} | {a['bytes_per_order']:.0f} | {rss} | {b['bytes_per_order']:.0f} | "
          f"{b['model_bytes_per_order']:.0f} | {b['hub_bytes_per_order']:.0f} |")
print(f"\nAll books loaded: Zig {z['aggregate']['bytes_per_order']:.0f} B/order logical, "
      f"dxFeed {j['aggregate']['bytes_per_order']:.0f} B/order heap")

g = j.get("gc", {})
print(f"dxFeed GC: load {g.get('load_collections')} ({g.get('load_ms')} ms), "
      f"churn {g.get('churn_collections')} ({g.get('churn_ms')} ms), "
      f"drain {g.get('drain_collections')} ({g.get('drain_ms')} ms); Zig has no GC")
print(f"dxFeed delivery synchronous: {j.get('delivery_synchronous')}; "
      f"events published {j.get('events_published')}, delivered {j.get('events_delivered')}")
