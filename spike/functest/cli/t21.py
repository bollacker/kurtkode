from drive import *
# U7: MCP prompts as slash commands, and an image in an MCP tool's result, in the live CLI on the scripted mock model
# with the tracker server (tracker_mcp.py). /help lists the prompts; a prompt without its required argument is refused
# with the form; with arguments, the server fills it in and its text is the message sent; board_snapshot's PNG reaches
# the model in the next message.
import shutil
mcpfile = HERE + "/home/.kurtkode/mcp.json"
os.makedirs(os.path.dirname(mcpfile), exist_ok=True)
tlog = HERE + "/tracker21.log"
if os.path.exists(tlog): os.remove(tlog)
json.dump({"mcpServers": {"tracker": {"command": sys.executable, "args": ["-I", HERE + "/tracker_mcp.py", tlog]}}}, open(mcpfile, "w"))
shutil.rmtree(HERE + "/proj/.kurtkode", ignore_errors=True)
subprocess.run([BIN, "mcp", "tools", "automatic"], env=ISOLATED, capture_output=True, timeout=20)

script = [{"text": "Triaged: web#12 and web#7 look like bugs."},
          {"tool": "mcp__tracker__board_snapshot", "args": {"project": "web"}},
          {"text": "The board is red, green and blue over black."}, {"text": "Extra."}]
m, log = mock(18220, script)
if os.path.exists(log + ".image"): os.remove(log + ".image")
a = App(["--endpoint", "mock=http://127.0.0.1:18220/v1", "-m", "mock:pm/model", "--skill-router", "off", "--no-subagents"], rows=30, cols=120)
check("live screen", a.wait(r"model · Ask", 15), a.term.screen())
a.send("/help" + ENTER)
check("/help lists the prompts", a.wait(r"/mcp__tracker__triage <project> \[focus\]\s+\[tracker MCP prompt\] Triage a project's open issues", 10, where="all")
      and "/mcp__tracker__standup" in a.term.all(), a.term.all()[-2500:])
a.send("/mcp__tracker__triage" + ENTER)
check("a missing argument shows the form", a.wait(r"/mcp__tracker__triage needs project \(The project's key\)\. Use: /mcp__tracker__triage <project> \[focus\]", 10, where="all"),
      a.term.all()[-1500:])
a.send("/mcp__tracker__triage web the login bugs" + ENTER)
check("the reply came", a.wait(r"Triaged: web#12", 30, where="all"), a.term.all()[-1500:])
reqs = [json.loads(l) for l in open(log)]
check("the prompt's text was the message", any(u.startswith("Triage the open issues of the tracker's web project") and "Look first at: the login bugs." in u
                                               for u in reqs[0]["users"]), reqs[0]["users"])
got = [json.loads(l) for l in open(tlog)]
check("the server got the arguments", {"prompt": "triage", "args": {"project": "web", "focus": "the login bugs"}} in got, got)
a.send("Show me the web board" + ENTER)
check("asks to run board_snapshot", a.wait(r"board_snapshot on the tracker MCP server", 30, where="all"), a.term.all()[-1500:])
a.send("y" + ENTER)
check("finished", a.wait(r"red, green and blue over black", 30, where="all"), a.term.all()[-1500:])
reqs = [json.loads(l) for l in open(log)]
import glob
sessions = sorted(glob.glob(HERE + "/home/Library/Application Support/kurtkode/sessions/**/*.jsonl", recursive=True), key=os.path.getmtime)
saved = open(sessions[-1]).read() if sessions else ""
check("the tool result says where the image went", "web's board:\\n[An image, 64×32: it's in the next message.]" in saved, saved[-800:])
check("the next message carries it", reqs[2]["last"].startswith("[{'text': '[The image the tool read.]'") or "[The image the tool read.]" in reqs[2]["last"], reqs[2]["last"][:200])
img = log + ".image"
check("the PNG reached the model", os.path.exists(img) and open(img, "rb").read()[:8] == b"\x89PNG\r\n\x1a\n", os.path.exists(img))
a.send(CTRLC); a.send(CTRLC); a.exit_code()
stop(m)
os.remove(mcpfile)
summary()
