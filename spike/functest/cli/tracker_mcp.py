#!/usr/bin/env python3
"""A made-up issue tracker as an MCP server over stdio, for U6's checks (standard library only).

24 tools with full schemas (plus `board_snapshot`, which returns an image), and two prompts (U7). Data is in memory and
starts the same every time. Every tools/call is logged as a JSON line to the file named by the first argument:
{"tool", "args", "error"}.
"""
import json, sys

LOG = sys.argv[1] if len(sys.argv) > 1 else None

ISSUES = {
    "web": {
        7: {"title": "Logout button misaligned on mobile", "state": "open", "labels": ["ui"], "assignee": None, "comments": []},
        12: {"title": "Login page times out on slow networks", "state": "open", "labels": [], "assignee": None, "comments": []},
        15: {"title": "Login page: add a remember-me option", "state": "open", "labels": ["feature"], "assignee": "sam", "comments": []},
        3: {"title": "Login page times out when the API is down", "state": "closed", "labels": ["bug"], "assignee": "dana", "comments": []},
    },
    "api": {
        4: {"title": "Rate limiter counts retries twice", "state": "open", "labels": ["bug"], "assignee": "lee", "comments": []},
    },
}
LABELS = {"web": ["bug", "ui", "feature", "docs"], "api": ["bug", "perf"]}
USERS = {"dana": "Dana Ruiz", "sam": "Sam Okafor", "lee": "Lee Park"}

P = {"type": "string", "description": "The project's key, such as \"web\" (see list_projects)."}
N = {"type": "integer", "description": "The issue's number within the project."}

def tool(name, description, props, required, read_only=False):
    t = {"name": name, "description": description,
         "inputSchema": {"type": "object", "properties": props, "required": required, "additionalProperties": False}}
    if read_only:
        t["annotations"] = {"readOnlyHint": True}
    return t

TOOLS = [
    tool("list_projects", "List the projects in the tracker with their keys and names. Use a project's key in every other tool.", {}, [], True),
    tool("get_project", "Get one project's details: its name, description, default assignee and counts of open and closed issues.", {"project": P}, ["project"], True),
    tool("list_issues", "List a project's issues, newest first. Filter by state (open, closed or all; open by default), by label, or by assignee. "
         "Returns each issue's number, title, state, labels and assignee.",
         {"project": P, "state": {"type": "string", "enum": ["open", "closed", "all"], "description": "Which issues; open by default."},
          "label": {"type": "string", "description": "Only issues with this label."},
          "assignee": {"type": "string", "description": "Only issues assigned to this user's login."}}, ["project"], True),
    tool("get_issue", "Get one issue in full: title, body, state, labels, assignee, milestone and comment count.", {"project": P, "number": N}, ["project", "number"], True),
    tool("search_issues", "Search issue titles and bodies across projects for words. Returns matching issues with their project and number.",
         {"query": {"type": "string", "description": "Words to look for."}, "project": {"type": "string", "description": "Only this project (optional)."},
          "state": {"type": "string", "enum": ["open", "closed", "all"], "description": "Which issues; all by default."}}, ["query"], True),
    tool("create_issue", "Open a new issue in a project. Labels must exist in the project (see list_labels).",
         {"project": P, "title": {"type": "string", "description": "A short summary."}, "body": {"type": "string", "description": "Details, in Markdown."},
          "labels": {"type": "array", "items": {"type": "string"}, "description": "Label names to add."},
          "assignee": {"type": "string", "description": "A user's login to assign."}}, ["project", "title"]),
    tool("update_issue", "Change an issue's title or body. To close or reopen it use close_issue or reopen_issue.",
         {"project": P, "number": N, "title": {"type": "string"}, "body": {"type": "string"}}, ["project", "number"]),
    tool("close_issue", "Close an issue, with a reason.",
         {"project": P, "number": N, "reason": {"type": "string", "enum": ["completed", "not_planned", "duplicate"], "description": "Why it's closed."}}, ["project", "number"]),
    tool("reopen_issue", "Reopen a closed issue.", {"project": P, "number": N}, ["project", "number"]),
    tool("add_comment", "Add a comment to an issue.", {"project": P, "number": N, "body": {"type": "string", "description": "The comment, in Markdown."}}, ["project", "number", "body"]),
    tool("list_comments", "List an issue's comments, oldest first.", {"project": P, "number": N}, ["project", "number"], True),
    tool("add_label", "Add a label to an issue. The label must exist in the project (see list_labels; create_label makes one).",
         {"project": P, "number": N, "label": {"type": "string", "description": "The label's name."}}, ["project", "number", "label"]),
    tool("remove_label", "Remove a label from an issue.", {"project": P, "number": N, "label": {"type": "string"}}, ["project", "number", "label"]),
    tool("list_labels", "List the labels a project has.", {"project": P}, ["project"], True),
    tool("create_label", "Create a label in a project.",
         {"project": P, "name": {"type": "string"}, "color": {"type": "string", "description": "A hex color such as d73a4a."}}, ["project", "name"]),
    tool("assign_issue", "Assign an issue to a user, replacing any assignee. Use the user's login (see list_users).",
         {"project": P, "number": N, "user": {"type": "string", "description": "The user's login."}}, ["project", "number", "user"]),
    tool("unassign_issue", "Remove an issue's assignee.", {"project": P, "number": N}, ["project", "number"]),
    tool("list_users", "List the tracker's users: logins and names.", {}, [], True),
    tool("get_user", "Get a user's name and the issues assigned to them.", {"login": {"type": "string"}}, ["login"], True),
    tool("list_milestones", "List a project's milestones with due dates.", {"project": P}, ["project"], True),
    tool("create_milestone", "Create a milestone in a project.",
         {"project": P, "title": {"type": "string"}, "due_on": {"type": "string", "description": "A date, YYYY-MM-DD."}}, ["project", "title"]),
    tool("set_milestone", "Put an issue in a milestone.", {"project": P, "number": N, "milestone": {"type": "string", "description": "The milestone's title."}},
         ["project", "number", "milestone"]),
    tool("link_issues", "Link two issues of a project.",
         {"project": P, "number": N, "other": {"type": "integer", "description": "The other issue's number."},
          "kind": {"type": "string", "enum": ["relates_to", "blocks", "duplicates"]}}, ["project", "number", "other", "kind"]),
    tool("export_project", "Export a project's issues as CSV or JSON text.",
         {"project": P, "format": {"type": "string", "enum": ["csv", "json"]}}, ["project", "format"], True),
]

TOOLS.append(tool("board_snapshot", "A picture of a project's board: its issues by state, as a PNG image.", {"project": P}, ["project"], True))

# A 64×32 PNG: red, green, blue and white squares on top, black below.
def png():
    import base64, struct, zlib
    def chunk(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
    top = b"".join(bytes(c) * 16 for c in ([255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 255]))
    raw = b"".join(b"\x00" + (top if y < 16 else bytes(64 * 3)) for y in range(32))
    data = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 64, 32, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
    return base64.b64encode(data).decode()

PROMPTS = [
    {"name": "triage", "description": "Triage a project's open issues", "arguments": [
        {"name": "project", "description": "The project's key", "required": True},
        {"name": "focus", "description": "What to look at first"}]},
    {"name": "standup", "description": "Write today's standup from the tracker"},
]

def send(o):
    sys.stdout.write(json.dumps(o) + "\n")
    sys.stdout.flush()

def result(text, error=False):
    return {"content": [{"type": "text", "text": text}], "isError": error}

def log(name, args, error):
    if LOG:
        with open(LOG, "a") as f:
            f.write(json.dumps({"tool": name, "args": args, "error": error}) + "\n")

def issue_line(p, n, i):
    return f"{p}#{n} [{i['state']}] {i['title']}" + (f" labels={','.join(i['labels'])}" if i["labels"] else "") + (f" assignee={i['assignee']}" if i["assignee"] else "")

def call(name, a):
    spec = next((t for t in TOOLS if t["name"] == name), None)
    if spec is None:
        raise KeyError("unknown tool " + name)
    s = spec["inputSchema"]
    missing = [r for r in s["required"] if r not in a]
    if missing:
        return "missing " + ", ".join(missing), True
    extra = [k for k in a if k not in s["properties"]]
    if extra:
        return "unknown argument " + ", ".join(extra), True
    p = a.get("project")
    if p is not None and p not in ISSUES:
        return f"no project {p!r}; projects: " + ", ".join(ISSUES), True
    n = a.get("number")
    if n is not None:
        if not isinstance(n, int) or n not in ISSUES[p]:
            return f"no issue {n!r} in {p}", True
        i = ISSUES[p][n]
    if name == "board_snapshot":
        return {"image": png(), "text": f"{p}'s board:"}, False
    if name == "list_projects":
        return "web: Website\napi: Public API", False
    if name == "get_project":
        iss = ISSUES[p].values()
        return f"{p}: open {sum(x['state'] == 'open' for x in iss)}, closed {sum(x['state'] == 'closed' for x in iss)}", False
    if name == "list_issues":
        st = a.get("state", "open")
        rows = [issue_line(p, k, v) for k, v in sorted(ISSUES[p].items(), reverse=True)
                if (st == "all" or v["state"] == st) and (not a.get("label") or a["label"] in v["labels"])
                and (not a.get("assignee") or v["assignee"] == a["assignee"])]
        return "\n".join(rows) or "no issues", False
    if name == "get_issue":
        return issue_line(p, n, i) + f"\ncomments: {len(i['comments'])}", False
    if name == "search_issues":
        words = a["query"].lower().split()
        st = a.get("state", "all")
        rows = [issue_line(pp, k, v) for pp, d in ISSUES.items() for k, v in sorted(d.items())
                if (not a.get("project") or pp == a["project"]) and (st == "all" or v["state"] == st)
                and any(w in v["title"].lower() for w in words)]
        return "\n".join(rows) or "no matches", False
    if name == "add_label":
        if a["label"] not in LABELS[p]:
            return f"no label {a['label']!r} in {p}; labels: " + ", ".join(LABELS[p]), True
        if a["label"] not in i["labels"]:
            i["labels"].append(a["label"])
        return issue_line(p, n, i), False
    if name == "remove_label":
        if a["label"] in i["labels"]:
            i["labels"].remove(a["label"])
        return issue_line(p, n, i), False
    if name == "assign_issue":
        if a["user"] not in USERS:
            return f"no user {a['user']!r}; users: " + ", ".join(USERS), True
        i["assignee"] = a["user"]
        return issue_line(p, n, i), False
    if name == "unassign_issue":
        i["assignee"] = None
        return issue_line(p, n, i), False
    if name == "add_comment":
        i["comments"].append(a["body"])
        return f"comment {len(i['comments'])} added to {p}#{n}", False
    if name == "list_comments":
        return "\n".join(i["comments"]) or "no comments", False
    if name == "close_issue":
        i["state"] = "closed"
        return issue_line(p, n, i), False
    if name == "reopen_issue":
        i["state"] = "open"
        return issue_line(p, n, i), False
    if name == "list_labels":
        return ", ".join(LABELS[p]), False
    if name == "list_users":
        return "\n".join(f"{k}: {v}" for k, v in USERS.items()), False
    if name == "get_user":
        if a["login"] not in USERS:
            return "no such user", True
        return USERS[a["login"]], False
    return "done", False

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    method, mid = msg.get("method"), msg.get("id")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": msg["params"]["protocolVersion"],
              "capabilities": {"tools": {}, "prompts": {}}, "serverInfo": {"name": "tracker", "version": "1.0"}}})
    elif method == "prompts/list":
        send({"jsonrpc": "2.0", "id": mid, "result": {"prompts": PROMPTS}})
    elif method == "prompts/get":
        name, args = msg["params"]["name"], msg["params"].get("arguments") or {}
        if LOG:
            with open(LOG, "a") as f:
                f.write(json.dumps({"prompt": name, "args": args}) + "\n")
        if name == "triage":
            text = (f"Triage the open issues of the tracker's {args.get('project')} project: list them, say which look like bugs, "
                    "and suggest a label for each that has none." + (f" Look first at: {args['focus']}." if args.get("focus") else ""))
        else:
            text = "Write a three-line standup from the tracker's open issues assigned to dana."
        send({"jsonrpc": "2.0", "id": mid, "result": {"messages": [{"role": "user", "content": {"type": "text", "text": text}}]}})
    elif method == "tools/list":
        send({"jsonrpc": "2.0", "id": mid, "result": {"tools": TOOLS}})
    elif method == "tools/call":
        name, args = msg["params"]["name"], msg["params"].get("arguments") or {}
        try:
            text, error = call(name, args)
        except KeyError as e:
            log(name, args, True)
            send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": str(e)}})
            continue
        log(name, args, error)
        if isinstance(text, dict):
            send({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": text["text"]},
                  {"type": "image", "data": text["image"], "mimeType": "image/png"}]}})
        else:
            send({"jsonrpc": "2.0", "id": mid, "result": result(text, error)})
    elif mid is not None:
        send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "no " + method}})
