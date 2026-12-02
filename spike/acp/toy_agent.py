#!/usr/bin/env python3 -I
# A toy ACP agent (v1) for U17's gate: logs everything Zed sends, answers with each feature kurtkode will use.
import json, sys, os, time, threading

LOG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "toy_log.jsonl")
lock = threading.Lock()
next_id = [1000]
pending = {}

def log(direction, msg):
    with open(LOG, "a") as f:
        f.write(json.dumps({"t": round(time.time(), 3), "dir": direction, "msg": msg}) + "\n")

def send(msg):
    log("out", msg)
    with lock:
        sys.stdout.write(json.dumps(msg) + "\n")
        sys.stdout.flush()

def request(method, params):
    next_id[0] += 1
    i = next_id[0]
    ev = threading.Event()
    pending[i] = [ev, None]
    send({"jsonrpc": "2.0", "id": i, "method": method, "params": params})
    ev.wait(300)
    return pending.pop(i)[1]

def update(sid, u):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": u}})

MODES = {"currentModeId": "ask", "availableModes": [
    {"id": "ask", "name": "Ask", "description": "Edits and commands ask first"},
    {"id": "acceptEdits", "name": "Accept Edits", "description": "Edits run, commands ask"},
    {"id": "plan", "name": "Plan", "description": "Read-only"},
    {"id": "fullAuto", "name": "Full Auto", "description": "Everything runs"}]}

def handle_prompt(i, p):
    sid = p["sessionId"]
    text = " ".join(b.get("text", "") for b in p["prompt"] if b.get("type") == "text")
    for chunk in ["Toy agent here. ", "You said: ", text[:200]]:
        update(sid, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": chunk}})
        time.sleep(0.2)
    update(sid, {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "Thinking about a diff."}})
    update(sid, {"sessionUpdate": "plan", "entries": [
        {"content": "Show a diff", "priority": "high", "status": "in_progress"},
        {"content": "Ask permission", "priority": "medium", "status": "pending"}]})
    cwd = SESS.get(sid, "/tmp")
    path = os.path.join(cwd, "toy.txt")
    old = open(path).read() if os.path.exists(path) else None
    new = (old or "") + "a line from the toy agent\n"
    call = {"toolCallId": "call_1", "title": "Edit toy.txt", "kind": "edit", "status": "pending",
            "locations": [{"path": path, "line": 1}], "rawInput": {"path": path},
            "content": [{"type": "diff", "path": path, "oldText": old, "newText": new}]}
    update(sid, dict(call, sessionUpdate="tool_call"))
    r = request("session/request_permission", {"sessionId": sid, "toolCall": {"toolCallId": "call_1", "title": "Edit toy.txt", "kind": "edit"},
                "options": [{"optionId": "allow", "name": "Allow once", "kind": "allow_once"},
                            {"optionId": "always", "name": "Always allow edits in this session", "kind": "allow_always"},
                            {"optionId": "reject", "name": "Reject", "kind": "reject_once"}]})
    outcome = (r or {}).get("result", {}).get("outcome", {})
    if outcome.get("outcome") == "selected" and outcome.get("optionId") in ("allow", "always"):
        update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": "call_1", "status": "in_progress"})
        open(path, "w").write(new)
        update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": "call_1", "status": "completed"})
    else:
        update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": "call_1", "status": "failed",
                     "content": [{"type": "content", "content": {"type": "text", "text": "Rejected: " + json.dumps(outcome)}}]})
    update(sid, {"sessionUpdate": "tool_call", "toolCallId": "call_2", "title": "Run `ls`", "kind": "execute", "status": "completed",
                 "content": [{"type": "content", "content": {"type": "text", "text": "```\ntoy.txt\n```"}}]})
    update(sid, {"sessionUpdate": "usage_update", "used": 1234, "size": 32768, "cost": {"amount": 0.0, "currency": "USD"}})
    update(sid, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "\n\nDone. Outcome: " + json.dumps(outcome)}})
    send({"jsonrpc": "2.0", "id": i, "result": {"stopReason": "cancelled" if outcome.get("outcome") == "cancelled" else "end_turn"}})

SESS = {}
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    log("in", msg)
    if "method" not in msg:
        if msg.get("id") in pending:
            pending[msg["id"]][1] = msg
            pending[msg["id"]][0].set()
        continue
    m, p, i = msg["method"], msg.get("params", {}), msg.get("id")
    if m == "initialize":
        send({"jsonrpc": "2.0", "id": i, "result": {"protocolVersion": 1, "agentInfo": {"name": "toy", "title": "Toy", "version": "0.1"},
              "agentCapabilities": {"loadSession": True, "promptCapabilities": {"image": True, "embeddedContext": True},
                                    "sessionCapabilities": {"list": {}, "close": {}}}, "authMethods": []}})
    elif m == "session/new":
        sid = "toy_%d" % (len(SESS) + 1)
        SESS[sid] = p.get("cwd")
        send({"jsonrpc": "2.0", "id": i, "result": {"sessionId": sid, "modes": MODES}})
        update(sid, {"sessionUpdate": "available_commands_update", "availableCommands": [
            {"name": "init", "description": "Write AGENTS.md"},
            {"name": "compact", "description": "Summarize the conversation", "input": {"hint": "what to keep"}}]})
    elif m == "session/list":
        send({"jsonrpc": "2.0", "id": i, "result": {"sessions": [{"sessionId": "toy_old", "cwd": p.get("cwd") or "/tmp", "title": "An old toy session", "updatedAt": "2026-11-15T10:00:00Z"}]}})
    elif m == "session/load":
        SESS[p["sessionId"]] = p.get("cwd")
        update(p["sessionId"], {"sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": "an old question"}})
        update(p["sessionId"], {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "an old answer"}})
        send({"jsonrpc": "2.0", "id": i, "result": {"modes": MODES}})
    elif m == "session/prompt":
        threading.Thread(target=handle_prompt, args=(i, p), daemon=True).start()
    elif m == "session/set_mode":
        send({"jsonrpc": "2.0", "id": i, "result": {}})
        update(p["sessionId"], {"sessionUpdate": "current_mode_update", "currentModeId": p["modeId"]})
    elif m in ("session/cancel",):
        pass
    elif m == "session/close":
        send({"jsonrpc": "2.0", "id": i, "result": {}})
    elif i is not None:
        send({"jsonrpc": "2.0", "id": i, "error": {"code": -32601, "message": "Method not found: " + m}})
