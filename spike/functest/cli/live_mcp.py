from drive import *
# U6 live: the same tracker task on a local model (LM Studio's qwen3-coder-30b), with the 24-tool tracker server's
# tools offered by name and through mcp_search/mcp_call, RUNS times each. Counts, per run: whether the task was done
# (the right issue labelled, assigned and commented on, nothing else changed, its number in the reply), the calls that
# failed (server errors and kurtkode's refusals), and the steps taken. Usage: live_mcp.py [RUNS] [MODES, e.g. deferred]
import glob
RUNS = int(sys.argv[1]) if len(sys.argv) > 1 else 3
MODES = sys.argv[2].split(",") if len(sys.argv) > 2 else ["native", "deferred"]
MODEL = "qwen/qwen3-coder-30b"
TASK = ("In the tracker's web project, find the open issue about the login page timing out. Add the bug label to it, "
        "assign it to Dana, and comment \"Looking into it.\" on it. Then reply with the issue's number.")
mcpfile = HERE + "/home/.kurtkode/mcp.json"
os.makedirs(os.path.dirname(mcpfile), exist_ok=True)
sessions = HERE + "/home/Library/Application Support/kurtkode/sessions"

def cli(*a):
    return subprocess.run([BIN, *a], env=ISOLATED, capture_output=True, text=True, timeout=20).stdout

def one(mode, n):
    tlog = f"{HERE}/tracker-live-{mode}-{n}.log"
    if os.path.exists(tlog): os.remove(tlog)
    json.dump({"mcpServers": {"tracker": {"command": sys.executable, "args": ["-I", HERE + "/tracker_mcp.py", tlog]}}}, open(mcpfile, "w"))
    cli("mcp", "tools", mode)
    started = time.time()
    p = subprocess.run([BIN, "-p", TASK, "--endpoint", "lms=http://127.0.0.1:1234/v1", "-m", f"lms:{MODEL}",
                        "--skill-router", "off", "--no-subagents", "--mode", "auto"],
                       cwd=HERE + "/proj", env=ISOLATED, capture_output=True, text=True, timeout=600)
    took = time.time() - started
    calls = [json.loads(l) for l in open(tlog)] if os.path.exists(tlog) else []
    writes = [c for c in calls if not c["error"] and c["tool"] in ("add_label", "assign_issue", "add_comment", "update_issue",
                                                                       "close_issue", "remove_label", "unassign_issue", "create_issue")]
    want = {("add_label", "bug"), ("assign_issue", "dana"), ("add_comment", "Looking into it.")}
    got = {(c["tool"], c["args"].get("label") or c["args"].get("user") or (c["args"].get("body") or "").strip())
           for c in writes if c["args"].get("project") == "web" and c["args"].get("number") == 12}
    other = [c for c in writes if not (c["args"].get("project") == "web" and c["args"].get("number") == 12)]
    done = want <= got and not other and "12" in p.stdout
    # The run's session: failed tool results (the server's errors and kurtkode's refusals) and replies.
    files = [f for f in glob.glob(sessions + "/**/*.jsonl", recursive=True) if os.path.getmtime(f) >= started and ".subagents/" not in f]
    failed, steps, used = [], 0, set()
    for f in files:
        for line in open(f):
            r = json.loads(line)
            m = r.get("message")
            if not m: continue
            if m.get("role") == "assistant":
                steps += 1
                used |= {c["name"] for c in m.get("toolCalls") or []}
            if (m.get("toolResult") or {}).get("isError"):
                failed.append(m["content"][:160].replace("\n", " "))
    row = {"mode": mode, "run": n, "done": done, "failed": len(failed), "steps": steps, "seconds": round(took),
           "server_errors": sum(c["error"] for c in calls), "tools": sorted(used), "exit": p.returncode}
    print(json.dumps(row), flush=True)
    for f in failed: print("     failed:", f, flush=True)
    if not done: print("     reply:", p.stdout[-300:].replace("\n", " "), "\n     writes:", writes, flush=True)
    return row

rows = []
for n in range(1, RUNS + 1):
    for mode in MODES:
        rows.append(one(mode, n))
cli("mcp", "tools", "automatic")
os.remove(mcpfile)
for mode in MODES:
    rs = [r for r in rows if r["mode"] == mode]
    print(f"{mode}: done {sum(r['done'] for r in rs)}/{len(rs)}, failed calls {sum(r['failed'] for r in rs)}, "
          f"steps {sum(r['steps'] for r in rs)}, seconds {sum(r['seconds'] for r in rs)}")
