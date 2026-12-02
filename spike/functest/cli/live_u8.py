from drive import *
# U8 live, on LM Studio's qwen3-coder-30b (already loaded), in drive.py's isolated home:
#  A. superpowers installs from its GitHub repository; nothing runs; its hook waits for approval.
#  B. its skills load through the skill router on the local model; the hook doesn't run unapproved.
#  C. approved, its SessionStart hook runs and its context reaches the model.
import shutil, atexit, glob, time
MODEL = sys.argv[1] if len(sys.argv) > 1 else "qwen/qwen3-coder-30b"
HOME = HERE + "/home"
PROJ = HERE + "/u8proj"
ENV = dict(ISOLATED, KURTKODE_NO_NOTIFY="1")
atexit.register(lambda: [shutil.rmtree(d, ignore_errors=True) for d in (PROJ, HOME)])

def kk(*args, timeout=600):
    r = subprocess.run([BIN, *args], env=ENV, capture_output=True, text=True, timeout=timeout, cwd=PROJ, stdin=subprocess.DEVNULL)
    return r.returncode, r.stdout + r.stderr

def sessions_since(t):
    files = [f for f in glob.glob(HOME + "/Library/Application Support/kurtkode/**/*.jsonl", recursive=True) if os.path.getmtime(f) >= t]
    return "".join(open(f, encoding="utf-8", errors="replace").read() for f in files)

shutil.rmtree(PROJ, ignore_errors=True); os.makedirs(PROJ)
open(PROJ + "/checkout.py", "w").write("import random\n\ndef total(items):\n    return sum(items) + (1 if random.random() < 0.2 else 0)\n")
subprocess.run("git init -q && git add . && git -c user.name=t -c user.email=t@t commit -qm init", shell=True, cwd=PROJ, check=True)
assert HOME.endswith("/cli/home")
shutil.rmtree(HOME + "/.kurtkode/plugins", ignore_errors=True)
for f in ("plugins.json",):
    if os.path.exists(HOME + "/.kurtkode/" + f): os.remove(HOME + "/.kurtkode/" + f)

# A. Install from the repository.
code, out = kk("plugin", "add", "obra/superpowers")
print(out)
check("A: added from GitHub", code == 0 and "Added superpowers" in out and "15 skills, 1 hook" in out, out)
check("A: the hook waits for approval", "Not approved" in out and "SessionStart" in out, out)
check("A: installed in the isolated home", os.path.isdir(HOME + "/.kurtkode/plugins/superpowers/skills/systematic-debugging"))
code, out = kk("plugin", "list")
check("A: list says it waits", "hooks and servers waiting for approval" in out, out)

BASE = ["-m", f"lmstudio:{MODEL}", "--skill-router", "on", "--no-subagents", "--no-mcp", "--max-steps", "10", "--time", "6m", "--mode", "ask"]
# A request only a superpowers skill covers (using-git-worktrees): for debugging or TDD, kurtkode's own built-in skills
# fit as well and the router may rightly pick them (it picked fix-flaky-tests for a flaky-test question).
ASK = ("I want to start a risky new pricing feature in this repository without disturbing my current checkout and its "
       "uncommitted work. How should I set up an isolated workspace for it? Explain in five short lines; don't run anything.")

# B. Unapproved: the skills route, the hook doesn't run.
t = time.time() - 1
code, out = kk("-p", *BASE, ASK)
print(out[-1500:])
text = sessions_since(t)
check("B: the run finished", code == 0, out[-500:])
check("B: warned the hook is skipped", "skipping the hooks and MCP servers of the plugin superpowers" in out, out[-800:])
routed = re.findall(r'the skill router loaded the \\?"(superpowers:[a-z-]+)', text)
print("routed:", routed)
check("B: the router loaded a superpowers skill", bool(routed), text[-2000:])
check("B: the hook didn't run", "You have superpowers" not in text)

# C. Approved: the SessionStart hook runs and its context is sent.
code, out = kk("plugin", "approve", "superpowers")
check("C: approved", code == 0 and "Approved for superpowers" in out, out)
t = time.time() - 1
code, out = kk("-p", *BASE, ASK)
print(out[-1200:])
text = sessions_since(t)
check("C: the hook's context reached the model", "[Context from a hook]" in text and "You have superpowers" in text, text[:1500])
check("C: no skip warning now", "skipping the hooks" not in out, out[-500:])
code, out = kk("plugin", "remove", "superpowers")
check("C: removed", code == 0 and not os.path.exists(HOME + "/.kurtkode/plugins/superpowers"), out)
summary()
