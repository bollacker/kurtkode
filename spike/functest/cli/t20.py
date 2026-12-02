from drive import *
# U6: deferred MCP tools in the live CLI, on the scripted mock model, with a 24-tool tracker server (tracker_mcp.py).
# Part 1, `kurtkode mcp tools deferred`: the model gets mcp_search and mcp_call and a note listing the tools; a search
# shows a schema; an mcp_call asks as the tool itself (Ask mode) and reaches the server; a call with a missing argument
# is refused before the server sees it. Part 2, automatic: the tracker's 24 schemas are under the threshold, so a new
# session offers them by name.
import shutil
mcpfile = HERE + "/home/.kurtkode/mcp.json"
os.makedirs(os.path.dirname(mcpfile), exist_ok=True)
tlog = HERE + "/tracker20.log"
if os.path.exists(tlog): os.remove(tlog)
json.dump({"mcpServers": {"tracker": {"command": sys.executable, "args": ["-I", HERE + "/tracker_mcp.py", tlog]}}}, open(mcpfile, "w"))
shutil.rmtree(HERE + "/proj/.kurtkode", ignore_errors=True)

def mcp_args(port):
    return ["--endpoint", f"mock=http://127.0.0.1:{port}/v1", "-m", "mock:pm/model", "--skill-router", "off", "--no-subagents"]

def cli(*a):
    return subprocess.run([BIN, *a], env=ISOLATED, capture_output=True, text=True, timeout=20).stdout

cli("mcp", "tools", "automatic")          # an earlier run cut short may have left another setting
check("automatic by default", "(automatic)" in cli("mcp", "tools"), cli("mcp", "tools"))
check("set to deferred", "(deferred)" in cli("mcp", "tools", "deferred"))

# Part 1
script = [{"tool": "mcp_search", "args": {"query": "add a label to an issue"}},
          {"tool": "mcp_call", "args": {"server": "tracker", "tool": "add_label", "arguments": {"project": "web", "number": 12, "label": "bug"}}},
          {"tool": "mcp_call", "args": {"server": "tracker", "tool": "assign_issue", "arguments": {"project": "web", "number": 12}}},
          {"text": "Labelled web#12 as a bug."}, {"text": "Extra."}]
m, log = mock(18200, script)
a = App(mcp_args(18200), rows=30, cols=120)
check("live screen", a.wait(r"model · Ask", 15), a.term.screen())
a.send("Label web#12 as a bug" + ENTER)
check("asks to run add_label", a.wait(r"add_label on the tracker MCP server", 30, where="all"), a.term.all())
check("the card shows the call", re.search(r'tracker: add_label \{"label":"bug","number":12,"project":"web"\}', a.term.all()) is not None, a.term.all())
a.send("y" + ENTER)
check("finished", a.wait(r"Labelled web#12 as a bug", 30, where="all"), a.term.all())
reqs = [json.loads(l) for l in open(log)]
check("only the two tools offered, never the server's own", "mcp_call" in reqs[0]["tools"] and "mcp_search" in reqs[0]["tools"]
      and not any(t.startswith("mcp__") for t in reqs[0]["tools"]), reqs[0]["tools"])
check("the tool list stayed the same", all(r["tools"] == reqs[0]["tools"] for r in reqs), [r["tools"] for r in reqs])
check("a note lists the tracker's tools", any(u.startswith("[MCP server tracker's tools, reached through mcp_search and mcp_call:]")
                                               for u in reqs[0]["users"]), reqs[0]["users"])
check("the search showed add_label's schema", "tool: add_label" in reqs[1]["last"] and '"label"' in reqs[1]["last"], reqs[1]["last"][:600])
calls = [json.loads(l) for l in open(tlog)]
check("add_label reached the server", calls == [{"tool": "add_label", "args": {"project": "web", "number": 12, "label": "bug"}, "error": False}], calls)
check("the call without a user was refused before the server", 'missing required \\"user\\"' in reqs[3]["last"] or "missing required \"user\"" in reqs[3]["last"],
      reqs[3]["last"][:400])
a.send(CTRLC); a.send(CTRLC); a.exit_code()
stop(m)

# Part 2
check("back to automatic", "(automatic)" in cli("mcp", "tools", "automatic"))
m, log = mock(18201, [{"text": "Hello."}, {"text": "Extra."}])
a = App(mcp_args(18201), rows=30, cols=120)
check("live screen again", a.wait(r"model · Ask", 15), a.term.screen())
a.send("hi" + ENTER)
check("answered", a.wait(r"Hello\.", 20, where="all"), a.term.all())
reqs = [json.loads(l) for l in open(log)]
check("automatic, under the threshold: the tracker's tools by name", "mcp__tracker__add_label" in reqs[0]["tools"] and "mcp_call" not in reqs[0]["tools"], reqs[0]["tools"])
a.send(CTRLC); a.send(CTRLC); a.exit_code()
stop(m)
check("bad mode refused", subprocess.run([BIN, "mcp", "tools", "sometimes"], env=ISOLATED, capture_output=True, text=True).returncode == 2)
os.remove(mcpfile)
summary()
