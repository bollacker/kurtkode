from drive import *
# U7 live: an MCP prompt and an MCP image result on a local vision model (LM Studio's gemma-4-e4b-it), in the live
# CLI with the tracker server (tracker_mcp.py). /mcp__tracker__triage web: the model gets the prompt's text and works
# through the tracker's tools. Then it fetches board_snapshot (a 64×32 PNG: red, green, blue and white squares on top,
# black below) and says the top row's colors.
import glob, shutil
MODEL = sys.argv[1] if len(sys.argv) > 1 else "gemma-4-e4b-it"
mcpfile = HERE + "/home/.kurtkode/mcp.json"
os.makedirs(os.path.dirname(mcpfile), exist_ok=True)
tlog = HERE + "/tracker-live-prompt.log"
if os.path.exists(tlog): os.remove(tlog)
json.dump({"mcpServers": {"tracker": {"command": sys.executable, "args": ["-I", HERE + "/tracker_mcp.py", tlog]}}}, open(mcpfile, "w"))
shutil.rmtree(HERE + "/proj/.kurtkode", ignore_errors=True)
subprocess.run([BIN, "mcp", "tools", "automatic"], env=ISOLATED, capture_output=True, timeout=20)

a = App(["--endpoint", "lms=http://127.0.0.1:1234/v1", "-m", f"lms:{MODEL}", "--skill-router", "off", "--no-subagents", "--mode", "auto"],
        rows=40, cols=120)
check("live screen", a.wait(r"model · Full Auto|· Full Auto", 30), a.term.screen())
started = time.time()
a.send("/mcp__tracker__triage web" + ENTER)
def finish(timeout=400):
    """Until the run ends: its status line ("esc to stop") gone for 3 s."""
    a.wait(r"esc to stop", 30)
    end = time.time() + timeout
    while time.time() < end:
        if a.gone(r"esc to stop", timeout=max(1, end - time.time())) and not a.wait(r"esc to stop", 3):
            return True
    return False
check("the triage run ended", finish(), a.term.screen())
print(f"triage took {time.time() - started:.0f} s")
got = [json.loads(l) for l in open(tlog)] if os.path.exists(tlog) else []
check("the server filled the prompt", {"prompt": "triage", "args": {"project": "web"}} in got, got)
used = [g["tool"] for g in got if "tool" in g]
check("the model worked through the tracker's tools", any(t in used for t in ("list_issues", "search_issues", "get_issue")), used)
print(a.term.all()[-2500:])

started = time.time()
a.send("Call the tracker's board_snapshot tool for the web project, then tell me the colors of the four squares in the "
       "top row of the picture, left to right." + ENTER)
check("the board run ended", finish(), a.term.screen())
print(f"board took {time.time() - started:.0f} s")
got = [json.loads(l) for l in open(tlog)]
check("it called board_snapshot", any(g.get("tool") == "board_snapshot" for g in got), got[-3:])
tail = a.term.all()[-1500:].lower()
print(a.term.all()[-1500:])
order = [tail.rfind(c) for c in ("red", "green", "blue", "white")]
check("it named the colors", all(i >= 0 for i in order), tail)
check("in order", all(i >= 0 for i in order) and order == sorted(order), order)
a.send(CTRLC); a.send(CTRLC); a.exit_code()
os.remove(mcpfile)
summary()
