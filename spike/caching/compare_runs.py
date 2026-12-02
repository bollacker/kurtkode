"""Before/after the caching work: Haiku's runs in two eval records (CACHING_PLAN.md, the overall measurement).

python3 spike/caching/compare_runs.py real4 real5 [--model SUBSTRING]
Per record: runs, passes, $ per run, steps, and the share of prompt tokens read from the cache or written to it,
plus how often consecutive requests in a run went to a different provider.
"""
import glob, json, os, sys, statistics

def runs(record, model):
    for f in sorted(glob.glob(f"eval-results/runs/{record}/*/run.json")):
        d = json.load(open(f))
        if model in d["model"]:
            yield d

def summary(record, model):
    rows = list(runs(record, model))
    if not rows:
        return None
    s = dict(runs=len(rows), passed=sum(1 for d in rows if d["gold"]["passed"]))
    s["usd"] = sum(d["listPrice"] for d in rows)
    s["steps"] = statistics.mean(d["steps"] for d in rows)
    prompt = read = write = hops = pairs = 0
    per_task = {}
    for d in rows:
        prev = None
        for m in d["transcript"]:
            meta = m.get("meta") or {}
            u = meta.get("usage")
            if not u:
                continue
            prompt += u.get("promptTokens", 0); read += u.get("cacheReadTokens", 0); write += u.get("cacheWriteTokens", 0)
            p = meta.get("provider")
            if prev is not None and p:
                pairs += 1; hops += p != prev
            prev = p or prev
        per_task.setdefault(d["task"] if isinstance(d["task"], str) else d["id"].split("__")[0], []).append(d["listPrice"])
    s.update(prompt=prompt, read=read / prompt, write=write / prompt, hops=hops / max(pairs, 1),
             per_task={k: statistics.mean(v) for k, v in per_task.items()})
    return s

def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    model = sys.argv[sys.argv.index("--model") + 1] if "--model" in sys.argv else "claude-haiku-5.5"
    args = [a for a in args if a != model]
    out = {r: summary(r, model) for r in args}
    print(f"{'record':8} {'runs':>4} {'pass':>5} {'$/run':>7} {'steps':>6} {'read':>6} {'write':>6} {'hops':>6}")
    for r, s in out.items():
        if s:
            print(f"{r:8} {s['runs']:4} {s['passed']:5} {s['usd']/s['runs']:7.4f} {s['steps']:6.1f} {s['read']:6.1%} {s['write']:6.1%} {s['hops']:6.1%}")
    if len(args) == 2 and all(out.values()):
        a, b = out[args[0]], out[args[1]]
        print("\n$/run by task:")
        for t in sorted(a["per_task"]):
            if t in b["per_task"]:
                print(f"  {t:6} {a['per_task'][t]:.4f} → {b['per_task'][t]:.4f}  ({b['per_task'][t]/a['per_task'][t]-1:+.0%})")

if __name__ == "__main__":
    main()
