from drive import *
# U18 live, on LM Studio's qwen3-coder-30b (already loaded), in drive.py's isolated home:
#  A. a notebook: the agent reads it as cells and edits them with edit_file; the result is a valid notebook, the fixed
#     cell changed, a new markdown cell at the end, the other cells' outputs kept.
#  B. --auto-commit: a finished run's file is committed with the request and the trailer; the user's file isn't.
#  C. the live screen colors a Swift code block (keywords magenta).
import shutil, atexit
MODEL = sys.argv[1] if len(sys.argv) > 1 else "qwen/qwen3-coder-30b"
os.makedirs(HERE + "/proj", exist_ok=True)
PROJ = HERE + "/u18proj"
FIXTURE = HERE + "/../../../AgentCore/Tests/AgentCoreTests/Fixtures/sales.ipynb"
ENV = dict(ISOLATED, KURTKODE_NO_NOTIFY="1")
BASE = ["-C", PROJ, "-m", f"lmstudio:{MODEL}", "--skill-router", "off", "--no-subagents", "--no-mcp", "--max-steps", "20", "--time", "8m"]

def fresh():
    shutil.rmtree(PROJ, ignore_errors=True); os.makedirs(PROJ)
    shutil.copy(FIXTURE, PROJ + "/sales.ipynb")
    open(PROJ + "/mine.txt", "w").write("my notes\n")
    subprocess.run("git init -q && git add . && git -c user.name=t -c user.email=t@t commit -qm init", shell=True, cwd=PROJ, check=True)

def git(*a): return subprocess.run(["git", *a], cwd=PROJ, capture_output=True, text=True).stdout
atexit.register(lambda: [shutil.rmtree(d, ignore_errors=True) for d in (PROJ, HERE + "/home", HERE + "/proj")])

# A. A notebook.
fresh()
r = subprocess.run([BIN, "-p", *BASE, "--mode", "edits", "In sales.ipynb, the last code cell divides by zero. Change it to compute "
                    "the mean of rows instead. Then add a markdown cell at the end that says: Done."],
                   env=ENV, capture_output=True, text=True, timeout=600, cwd=PROJ)
print(r.stdout[-1500:])
nb = json.load(open(PROJ + "/sales.ipynb"))
srcs = ["".join(c["source"]) if isinstance(c["source"], list) else c["source"] for c in nb["cells"]]
print(srcs)
check("A: still a notebook (valid JSON)", isinstance(nb.get("cells"), list))
check("A: the division is fixed", not any("/ 0" in s for s in srcs) and any("len(rows)" in s or "mean" in s for s in srcs), srcs)
# The fixture ends with an empty raw cell: "at the end" may come before it or replace it.
last = [(c["cell_type"], s) for c, s in zip(nb["cells"], srcs) if s.strip()][-1]
check("A: a markdown cell at the end says Done", last[0] == "markdown" and "Done" in last[1], last)
check("A: the first code cell's output is kept", any(c.get("outputs") and "loaded 3 rows" in json.dumps(c["outputs"]) for c in nb["cells"]))
diff = git("diff", "--stat")
check("A: only the notebook changed", diff.strip().startswith("sales.ipynb") and "mine.txt" not in diff, diff)

# B. Auto-commit.
fresh()
open(PROJ + "/mine.txt", "a").write("more, not committed\n")       # the user's work in progress
r = subprocess.run([BIN, "-p", *BASE, "--mode", "edits", "--auto-commit", "Create hello.py that prints hi. Don't run it."],
                   env=ENV, capture_output=True, text=True, timeout=600, cwd=PROJ)
out = r.stdout + r.stderr
print(out[-800:])
log = git("log", "-1", "--format=%B")
print(log)
check("B: committed the run's file", "hello.py" in git("show", "--name-only", "--format=", "HEAD") and os.path.exists(PROJ + "/hello.py"))
check("B: the request is the subject, with the trailer", log.startswith("Create hello.py that prints hi.") and "Generated-by: kurtkode (qwen/qwen3-coder-30b)" in log, log)
check("B: the user's change isn't in it", " M mine.txt" in git("status", "--porcelain"), git("status", "--porcelain"))

# C. Colors in the live screen.
fresh()
a = App(BASE + ["--mode", "ask"], rows=40, cols=120)
check("C: live screen", a.wait(r"· Ask", 30), a.term.screen())
a.send("Reply with only a fenced swift code block of three lines that declares a struct with a let property. No tools." + ENTER)
a.wait(r"esc to stop", 30)
a.gone(r"esc to stop", 300)
raw = a.raw.decode(errors="replace")
check("C: a keyword in magenta", "\x1b[35mstruct\x1b[0m" in raw or "\x1b[35mlet\x1b[0m" in raw, raw[-1500:])
a.send(CTRLD); a.exit_code()
summary()
