from drive import *
# U9 live, on LM Studio's qwen3-coder-30b, in drive.py's isolated home:
#  A. the list, nothing added yet.
#  B. Context7 added as an MCP server; the local model looks up a library's docs through it.
#  C. GitHub added; signing in without a registered app stops with what to do, before any browser opens.
#  D. superpowers added from GitHub; its hook waits for approval (no terminal, so nothing approves it).
#  E. spec-kit's real installer (1.4.2, run with Kurt's OK) in a scratch project: its skills land where kurtkode reads
#     them, and the local model runs /speckit-specify.
#  F. the list says all four are added.
import shutil, atexit, glob, time
MODEL = sys.argv[1] if len(sys.argv) > 1 else "qwen/qwen3-coder-30b"
HOME = HERE + "/home"
PROJ = HERE + "/u9proj"
OPENED = HERE + "/u9-opened.txt"
ENV = dict(ISOLATED, KURTKODE_NO_NOTIFY="1", KURTKODE_OPEN_URL=HERE + "/u9-open.sh")
open(HERE + "/u9-open.sh", "w").write(f"#!/bin/sh\necho \"$1\" >> {OPENED}\n"); os.chmod(HERE + "/u9-open.sh", 0o755)
KK = HOME + "/.kurtkode"
assert HOME.endswith("/cli/home")
saved = {f: open(KK + "/" + f).read() if os.path.exists(KK + "/" + f) else None for f in ("mcp.json", "plugins.json")}
def restore():
    shutil.rmtree(PROJ, ignore_errors=True)
    shutil.rmtree(KK + "/plugins/superpowers", ignore_errors=True)
    for f, text in saved.items():
        if text is None:
            if os.path.exists(KK + "/" + f): os.remove(KK + "/" + f)
        else: open(KK + "/" + f, "w").write(text)
    for f in (OPENED, HERE + "/u9-open.sh"):
        if os.path.exists(f): os.remove(f)
atexit.register(restore)
for f in ("mcp.json", "plugins.json"):
    if os.path.exists(KK + "/" + f): os.remove(KK + "/" + f)
shutil.rmtree(KK + "/plugins/superpowers", ignore_errors=True)

def kk(*args, timeout=600, cwd=None):
    r = subprocess.run([BIN, *args], env=ENV, capture_output=True, text=True, timeout=timeout, cwd=cwd or PROJ, stdin=subprocess.DEVNULL)
    return r.returncode, r.stdout + r.stderr

def sessions_since(t):
    files = [f for f in glob.glob(HOME + "/Library/Application Support/kurtkode/**/*.jsonl", recursive=True) if os.path.getmtime(f) >= t]
    return "".join(open(f, encoding="utf-8", errors="replace").read() for f in files)

shutil.rmtree(PROJ, ignore_errors=True); os.makedirs(PROJ)
open(PROJ + "/README.md", "w").write("# wc\n\nA word counter, to be written.\n")
subprocess.run("git init -q && git add . && git -c user.name=t -c user.email=t@t commit -qm init", shell=True, cwd=PROJ, check=True)
BASE = ["-m", f"lmstudio:{MODEL}", "--no-subagents", "--time", "8m", "--mode", "auto"]

# A.
code, out = kk("recommended")
check("A: four entries, none added", code == 0 and out.count("not added") == 4 and "spec-kit  (project setup" in out, out)

# B.
code, out = kk("recommended", "add", "context7")
check("B: context7 added to the isolated home's mcp.json", code == 0 and "context7" in open(KK + "/mcp.json").read(), out)
t = time.time()
code, out = kk("-p", "Use the context7 MCP server's tools to look up the documentation of the Python library requests. "
               "Then answer in one sentence: which function sends an HTTP GET request? Name it as the docs do.",
               *BASE, "--max-steps", "8", timeout=600)
print("B reply:", out[-600:])
log = sessions_since(t)
# A real call (by name, or through mcp_call), not the tool names in the server's instructions.
check("B: the model called a context7 tool", re.search(r'"name":"mcp__context7__|"name":"mcp_call"[^\n]*context7', log) is not None, log[-1500:])
check("B: and answered with requests.get", code == 0 and "requests.get" in out, out[-800:])

# C.
code, out = kk("recommended", "add", "github")
check("C: github added", code == 0 and "api.githubcopilot.com/mcp/" in open(KK + "/mcp.json").read() and "Set Token" in out, out)
code, out = kk("mcp", "login", "github", timeout=120)
print("C login:", out[-500:])
check("C: sign-in without an app stops with what to do, no browser", code != 0 and re.search(r"regist", out, re.I) is not None
      and not os.path.exists(OPENED), out)

# D.
code, out = kk("recommended", "add", "superpowers", timeout=300)
print("D:", out[-600:])
check("D: superpowers added from GitHub", code == 0 and "Added superpowers" in out and os.path.isdir(KK + "/plugins/superpowers/skills"), out)
check("D: its hook waits for approval", "Not approved" in out and "Next:" in out, out)

# E.
code, out = kk("recommended", "add", "spec-kit", timeout=60)
check("E: without --yes and no terminal, nothing runs", code == 1 and "Nothing was run" in out and not os.path.exists(PROJ + "/.specify"), out)
code, out = kk("recommended", "add", "spec-kit", "--yes", timeout=900)
print("E setup:", out[-1500:])
check("E: spec-kit's installer ran and its skills are where kurtkode reads them",
      code == 0 and os.path.exists(PROJ + "/.claude/skills/speckit-specify/SKILL.md") and os.path.isdir(PROJ + "/.specify"), out[-1500:])
skills = sorted(os.path.basename(d) for d in glob.glob(PROJ + "/.claude/skills/speckit-*"))
print("E skills:", skills)
t = time.time()
code, out = kk("-p", "/speckit-specify A command-line tool that counts the words in a text file and prints the total.",
               *BASE, "--max-steps", "20", timeout=900)
print("E reply:", out[-800:])
log = sessions_since(t)
specs = glob.glob(PROJ + "/specs/**/spec.md", recursive=True)
check("E: /speckit-specify loaded spec-kit's skill", "speckit" in log and ("specify" in log.lower()), log[-1000:])
check("E: and wrote a spec", bool(specs), (out[-800:], subprocess.run(["git", "status", "--short"], cwd=PROJ, capture_output=True, text=True).stdout))
if specs: print("E spec head:", open(specs[0]).read()[:600])

# F.
code, out = kk("recommended")
check("F: all four added", code == 0 and "not added" not in out and out.count("added") >= 4, out)
summary()
