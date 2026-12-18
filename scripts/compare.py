#!/usr/bin/env python3
"""Side-by-side table of results_rust.json and results_java.json (no dependencies).

Both sides run the same chain on the same events: publish -> event/record
conversion -> hub storage and subscriptions -> delivery -> order book model.

Usage: python3 scripts/compare.py [results_rust.json] [results_java.json]
"""
import json
import sys

rust_path = sys.argv[1] if len(sys.argv) > 1 else "results_rust.json"
java_path = sys.argv[2] if len(sys.argv) > 2 else "results_java.json"
r = json.load(open(rust_path))
j = json.load(open(java_path))


def by(rows, key):
    return {row[key]: row for row in rows}


def ratio(slow, fast):
    return f"{slow / fast:.1f}x" if fast else "-"


print(f"Rust ({r['build']['rustc_version']}) vs dxFeed {j['build']['dxfeed_version']} "
      f"on Java {j['build']['java_version']} ({j['build']['gc']})")
print(f"{r['config']['num_symbols']} books x {r['config']['orders_per_symbol']} orders, "
      f"{r['config']['churn_ops_per_symbol']} churn events/book, publish batch "
      f"{r['config']['publish_batch']} (Rust) / {j['config']['publish_batch']} (Java), same events\n")

print("Throughput, whole chain (ns per event, lower is better)")
print("| phase | Rust | dxFeed | Rust faster by |")
print("|---|---:|---:|---:|")
rt, jt = by(r["throughput"], "phase"), by(j["throughput"], "phase")
for phase in ("load", "churn", "drain", "all"):
    a, b = rt[phase]["ns_per_op"], jt[phase]["ns_per_op"]
    print(f"| {phase} | {a:.0f} | {b:.0f} | {ratio(b, a)} |")

print("\nLive heap per resting order (bytes, lower is better)")
print("| orders in one book | Rust total | Rust model | Rust hub | dxFeed total | dxFeed model | dxFeed hub |")
print("|---:|---:|---:|---:|---:|---:|---:|")
rs, js = by(r["scaling"], "orders"), by(j["scaling"], "orders")
for n in sorted(rs):
    a, b = rs[n], js.get(n)
    if not b:
        continue
    print(f"| {n:,} | {a['bytes_per_order']:.0f} | {a['model_bytes_per_order']:.0f} | {a['hub_bytes_per_order']:.0f} | "
          f"{b['bytes_per_order']:.0f} | {b['model_bytes_per_order']:.0f} | {b['hub_bytes_per_order']:.0f} |")
print(f"\nAll books loaded: Rust {r['aggregate']['bytes_per_order']:.0f} B/order, "
      f"dxFeed {j['aggregate']['bytes_per_order']:.0f} B/order (live heap; dxFeed measured after a forced GC)")
g = j.get("gc", {})
print(f"dxFeed GC during timed phases: load {g.get('load_collections')} ({g.get('load_ms')} ms), "
      f"churn {g.get('churn_collections')} ({g.get('churn_ms')} ms), drain {g.get('drain_collections')} ({g.get('drain_ms')} ms). "
      f"Rust has no GC.")
print(f"Events published/delivered: Rust {r['events_published']}/{r['events_delivered']}, "
      f"dxFeed {j['events_published']}/{j['events_delivered']} (counting-subscriber pass)")
