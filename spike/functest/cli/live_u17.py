from drive import *
# U17 live: `kurtkode acp` driven by a small ACP client written from the spec (v1), on LM Studio's qwen3-coder-30b
# (already loaded), in drive.py's isolated home.
#  A. initialize, session/new: capabilities, commands after the session's id, nothing but JSON on stdout.
#  B. an edit in Ask mode: asked with its whole-file diff, allowed, shown done with a diff, the file changed.
#  C. a command rejected: nothing runs, the turn ends.
#  D. session/cancel mid-reply: the prompt answers "cancelled".
#  E. a new process: session/list has the session, session/load replays it.
#  F. the log blanks an editor's MCP credentials; a server that fails doesn't stop the session.
import json, queue, shutil, atexit, threading, time
MODEL = sys.argv[1] if len(sys.argv) > 1 else "qwen/qwen3-coder-30b"
PROJ = HERE + "/u17proj"
LOG = HERE + "/u17-acp.jsonl"
ENV = dict(ISOLATED, KURTKODE_NO_NOTIFY="1", KURTKODE_ACP_LOG=LOG)
atexit.register(lambda: [shutil.rmtree(PROJ, ignore_errors=True)] + [os.remove(LOG) if os.path.exists(LOG) else None])

class Client:
    def __init__(self, permission=lambda req: "allow"):
        self.p = subprocess.Popen([BIN, "acp", "-m", f"lmstudio:{MODEL}", "--mode", "ask", "--max-steps", "8", "--no-subagents"],
                                  env=ENV, cwd=PROJ, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
        self.lines, self.raw, self.q = [], [], queue.Queue()
        self.permission = permission
        self.next = 0
        threading.Thread(target=self.read, daemon=True).start()
        threading.Thread(target=lambda: self.p.stderr.read(), daemon=True).start()

    def read(self):
        for line in self.p.stdout:
            self.raw.append(line)
            try: m = json.loads(line)
            except ValueError: m = {"unparsable": line}
            self.lines.append(m)
            if m.get("method") == "session/request_permission" and "id" in m:
                choice = self.permission(m)
                outcome = {"outcome": "cancelled"} if choice is None else {"outcome": "selected", "optionId": choice}
                self.send({"jsonrpc": "2.0", "id": m["id"], "result": {"outcome": outcome}})
            self.q.put(m)

    def send(self, m): self.p.stdin.write(json.dumps(m) + "\n"); self.p.stdin.flush()

    def call(self, method, params, timeout=400, during=None):
        self.next += 1; i = self.next
        self.send({"jsonrpc": "2.0", "id": i, "method": method, "params": params})
        end = time.time() + timeout
        while time.time() < end:
            try: m = self.q.get(timeout=1)
            except queue.Empty: continue
            if during: during(m)
            if m.get("id") == i and "method" not in m: return m
        return {"error": "timed out"}

    def updates(self, kind=None, since=0):
        return [l["params"]["update"] for l in self.lines[since:] if l.get("method") == "session/update"
                and (kind is None or l["params"]["update"].get("sessionUpdate") == kind)]

    def text(self, kind="agent_message_chunk", since=0):
        return "".join(u["content"].get("text", "") for u in self.updates(kind, since))

    def requests(self, since=0): return [l for l in self.lines[since:] if l.get("method") == "session/request_permission"]

    def close(self):
        self.p.stdin.close()
        try: self.p.wait(20)
        except subprocess.TimeoutExpired: self.p.kill()

def prompt(c, sid, text, **kw):
    return c.call("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": text}]}, **kw)

shutil.rmtree(PROJ, ignore_errors=True); os.makedirs(PROJ)
open(PROJ + "/calc.py", "w").write("def add(a, b):\n    return a + b\n")
subprocess.run("git init -q && git add . && git -c user.name=t -c user.email=t@t commit -qm init", shell=True, cwd=PROJ, check=True)
if os.path.exists(LOG): os.remove(LOG)

# A.
c = Client(permission=lambda req: "allow")
init = c.call("initialize", {"protocolVersion": 1, "clientCapabilities": {"fs": {"readTextFile": True, "writeTextFile": True}, "terminal": True},
                             "clientInfo": {"name": "live_u17", "version": "0"}})
caps = init.get("result", {}).get("agentCapabilities", {})
check("A: initialize answers v1 with load, list and prompt capabilities",
      init.get("result", {}).get("protocolVersion") == 1 and caps.get("loadSession") and "list" in caps.get("sessionCapabilities", {}), init)
new = c.call("session/new", {"cwd": PROJ, "mcpServers": [
    {"name": "broken", "command": "/usr/bin/false", "args": [], "env": [{"name": "SECRET_TOKEN", "value": "topsecret-u17-value"}]}]}, timeout=60)
sid = new.get("result", {}).get("sessionId")
check("A: a session, with modes", bool(sid) and new["result"]["modes"]["currentModeId"] == "ask", new)
time.sleep(0.5)
cmds = [x["name"] for u in c.updates("available_commands_update") for x in u["availableCommands"]]
check("A: commands come, editor ones only", "init" in cmds and "compact" in cmds and "diff" not in cmds, cmds)

# B.
mark = len(c.lines)
r = prompt(c, sid, "In calc.py, add a function double(x) that returns 2 * x, below add. Read the file first, then edit it. "
                   "Then say done in one short sentence.")
print("B reply:", c.text(since=mark)[-300:])
check("B: the turn ended normally", r.get("result", {}).get("stopReason") == "end_turn", r)
asks = c.requests(mark)
diffs = [x for a in asks for x in a["params"]["toolCall"].get("content", []) if x.get("type") == "diff"]
check("B: the edit was asked about with a whole-file diff", any("def add" in (d.get("oldText") or "") and "def double" in d.get("newText", "") for d in diffs),
      json.dumps([a["params"] for a in asks])[:1500])
done = [u for u in c.updates("tool_call_update", mark) if u.get("status") == "completed" and any(x.get("type") == "diff" for x in u.get("content", []))]
check("B: shown done with a diff", bool(done), json.dumps(c.updates("tool_call_update", mark))[:1500])
check("B: the file changed", "def double" in open(PROJ + "/calc.py").read())
check("B: the reply streamed in pieces", len(c.updates("agent_message_chunk", mark)) > 1)
check("B: usage reported", bool(c.updates("usage_update", mark)), c.updates("usage_update", mark))

# C.
c.permission = lambda req: "reject"
mark = len(c.lines)
r = prompt(c, sid, "Delete calc.py by running the shell command `rm calc.py` with the bash tool. Don't do anything else.")
asks = c.requests(mark)
check("C: the command was asked about", any(a["params"]["toolCall"].get("kind") == "execute" and "rm" in json.dumps(a["params"]["toolCall"]) for a in asks),
      json.dumps([a["params"] for a in asks])[:1000])
check("C: rejected, nothing ran, the turn ended", os.path.exists(PROJ + "/calc.py") and r.get("result", {}).get("stopReason") == "end_turn", r)

# D.
c.permission = lambda req: "reject"
mark = len(c.lines)
sent = {"cancel": None}
def cancel_on_text(m):
    u = m.get("params", {}).get("update", {})
    if sent["cancel"] is None and u.get("sessionUpdate") == "agent_message_chunk":
        sent["cancel"] = time.time()
        c.send({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": sid}})
r = prompt(c, sid, "Without using any tools, write a 600-word essay about caching in web browsers.", during=cancel_on_text)
took = time.time() - (sent["cancel"] or time.time())
check("D: cancelled mid-reply answers cancelled, quickly", r.get("result", {}).get("stopReason") == "cancelled" and took < 15, (r, took))
c.close()
check("A: stdout held nothing but JSON-RPC lines", all("unparsable" not in l for l in c.lines) and len(c.raw) > 10)

# E.
c2 = Client()
c2.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}})
listed = c2.call("session/list", {"cwd": PROJ}).get("result", {}).get("sessions", [])
check("E: session/list has it", any(s["sessionId"] == sid for s in listed), listed)
mark = len(c2.lines)
loaded = c2.call("session/load", {"sessionId": sid, "cwd": PROJ, "mcpServers": []}, timeout=60)
check("E: session/load replays it", "result" in loaded and "double" in c2.text("user_message_chunk", mark)
      and any(u.get("name") == "edit_file" for u in c2.updates("tool_call", mark)), (loaded, c2.text("user_message_chunk", mark)[:300]))
c2.close()

# F.
log = open(LOG).read()
check("F: the log has the traffic and no credential", "session/prompt" in log and "SECRET_TOKEN" in log and "topsecret-u17-value" not in log)
summary()
