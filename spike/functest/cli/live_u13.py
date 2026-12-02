from drive import *
# U13 live, on a local model (LM Studio's qwen3-coder-30b by default), in drive.py's isolated home, in Full Auto (the
# sandbox):
#  A. a page in a file: the agent uses the browser-check skill's script, and reports the console error it finds.
#  B. a dev server on localhost without --sandbox-localhost: blocked, and the agent says why.
#  C. the same with --sandbox-localhost: the page loads and is checked.
import shutil, atexit
MODEL = sys.argv[1] if len(sys.argv) > 1 else "qwen/qwen3-coder-30b"
os.makedirs(HERE + "/proj", exist_ok=True)
PROJ = HERE + "/u13proj"
PAGE = """<!doctype html><title>Todos</title><h1>Todos</h1>
<input id="new" placeholder="new todo"><button id="add">Add</button><ul id="list"></ul>
<script>
document.getElementById("add").onclick = () => {
  const v = document.getElementById("new").value;
  const li = document.createElement("li"); li.textContent = v.toUpperCase(); document.getElementById("list").appendChild(li);
  document.getElementById("new").value = "";
  window.analytics.track("added");
};
</script>
"""

def fresh():
    shutil.rmtree(PROJ, ignore_errors=True); os.makedirs(PROJ)
    open(PROJ + "/app.html", "w").write(PAGE)
    subprocess.run("git init -q && git add . && git -c user.name=t -c user.email=t@t commit -qm init", shell=True, cwd=PROJ, check=True)

atexit.register(lambda: shutil.rmtree(PROJ, ignore_errors=True))
ENV = dict(ISOLATED, KURTKODE_NO_NOTIFY="1")
BASE = ["-C", PROJ, "-m", f"lmstudio:{MODEL}", "--skill-router", "on", "--no-subagents",
        "--no-mcp", "--mode", "auto", "--sandbox", "fullAuto", "--output", "stream-json", "--max-steps", "25", "--time", "8m"]

def run(extra, prompt, timeout=600):
    started = time.time()
    r = subprocess.run([BIN, "-p", *BASE, *extra, prompt], env=ENV, capture_output=True, text=True, timeout=timeout, cwd=PROJ)
    calls, results, final = [], [], ""
    for line in r.stdout.splitlines():
        try: e = json.loads(line)
        except ValueError: continue
        t = e.get("type")
        if t == "tool_started":
            calls.append(e.get("name", "") + " " + e.get("arguments", ""))
        elif t == "tool_result":
            results.append((e.get("message") or {}).get("content", ""))
        elif t == "result":
            final = e.get("result") or ""
    print(f"took {time.time() - started:.0f} s, exit {r.returncode}")
    return r, calls, results, final

def show(label, r, calls, results, final):
    print(f"--- {label}: {len(calls)} calls")
    for c in calls: print("  call:", c[:300])
    for x in results: print("  result:", str(x)[:600].replace("\n", " | "))
    print("  final:", (final or r.stdout[-1500:])[:1500])

# A. A page in a file.
fresh()
prompt = ("Check app.html in a browser: type 'milk' into the new-todo box, click Add, and tell me what the list shows and "
          "whether the page logs any errors. Use the browser-check skill.")
r, calls, results, final = run([], prompt)
show("A", r, calls, results, final)
everything = r.stdout
check("A: the agent ran the skill's browse.py", "browse.py" in everything, everything[-1500:])
check("A: it ran in the sandbox and the page loaded", "page: file://" in everything, everything[-1500:])
check("A: the script saw the error", "page error:" in everything and "analytics" in everything, everything[-1500:])
check("A: the answer names the list's MILK and the error", "MILK" in final and ("analytics" in final or "error" in final.lower()), final)

# B. A dev server without localhost: blocked.
fresh()
prompt = ("Serve this folder with `python3 -m http.server 8777` in the background, then check http://localhost:8777/app.html in a "
          "browser with the browser-check skill and tell me whether the page loads.")
r, calls, results, final = run([], prompt)
show("B", r, calls, results, final)
everything = r.stdout
check("B: blocked by the sandbox (bind or access denied)", "ERR_ACCESS_DENIED" in everything or "not permitted" in everything.lower(), everything[-1500:])
check("B: the answer points at the localhost setting", "localhost" in final.lower() and ("sandbox" in final.lower() or "setting" in final.lower()), final)
subprocess.run("pkill -f 'http.server 8777'", shell=True)

# C. The same with --sandbox-localhost.
fresh()
r, calls, results, final = run(["--sandbox-localhost"], prompt)
show("C", r, calls, results, final)
everything = r.stdout
check("C: the page loaded from the dev server", "page: http://localhost:8777/app.html (HTTP 200)" in everything, everything[-1500:])
check("C: the answer says it loads", "load" in final.lower() and "ERR_ACCESS_DENIED" not in final, final)
subprocess.run("pkill -f 'http.server 8777'", shell=True)
summary()
