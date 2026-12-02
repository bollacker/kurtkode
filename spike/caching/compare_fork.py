"""Fork against fresh subagents (CACHING_PLAN.md 4.4) from a kurtkode-eval --out file.

python3 spike/caching/compare_fork.py eval-results/fork-main.json
Per arm: runs, passes, runs that delegated, $ per run (parent and subagents), the subagents' share, their prompt
tokens per run, and how much of their first request they read from the cache. Then $ per run by task.
"""
import json, statistics, sys
from collections import defaultdict

rows = json.load(open(sys.argv[1]))
rows = rows if isinstance(rows, list) else rows.get("results", rows)
arms = defaultdict(list)
for r in rows:
    arms["fork" if r["model"].endswith(" fork") else "fresh"].append(r)

print(f"{'arm':6} {'runs':>4} {'pass':>4} {'deleg':>5} {'$/run':>7} {'sub$/run':>8} {'sub tok/run':>11} {'1st read':>8}")
for arm in ("fresh", "fork"):
    rs = arms[arm]
    if not rs:
        continue
    usd = [r.get("listPrice") or 0 for r in rs]
    sub = [r.get("subagentListPrice") or 0 for r in rs]
    us = [r.get("subagentUsage") or {} for r in rs]
    tok = [u.get("promptTokens", 0) for u in us]
    fp = sum(u.get("firstPromptTokens", 0) for u in us)
    fr = sum(u.get("firstCacheReadTokens", 0) for u in us)
    print(f"{arm:6} {len(rs):4} {sum(r['check']['passed'] for r in rs):4} {sum((r.get('subagentRuns') or 0) > 0 for r in rs):5} "
          f"{statistics.mean(usd):7.4f} {statistics.mean(sub):8.4f} {statistics.mean(tok):11.0f} {fr / max(fp, 1):8.0%}")

print("\n$/run by task (fresh → fork), passes out of 3:")
by = defaultdict(lambda: defaultdict(list))
for arm, rs in arms.items():
    for r in rs:
        by[r["scenario"]][arm].append(r)
for task in sorted(by):
    a, b = by[task]["fresh"], by[task]["fork"]
    if a and b:
        ma = statistics.mean(r.get("listPrice") or 0 for r in a)
        mb = statistics.mean(r.get("listPrice") or 0 for r in b)
        print(f"  {task:28} {ma:.4f} → {mb:.4f} ({mb / ma - 1:+.0%})   pass {sum(r['check']['passed'] for r in a)} → {sum(r['check']['passed'] for r in b)}")
