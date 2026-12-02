from drive import *
# U16 live, on a local model (LM Studio's qwen3-coder-30b by default), in the isolated home drive.py checks:
#  A. -p "/goal … --check": runs until the check passes, exit 0.
#  B. -p "/loop --times 2": two runs, exit 0.
#  C. the live screen's /goal: the status line shows it; it ends when the agent says GOAL MET.
#  D. the live screen's /loop with an interval: waits, and Esc during the wait stops it.
#  E. /goal without --limit is refused (D5); -p --time stops a run.
#  F. kurtkode schedule: add (a launchd job in this user's GUI domain), run it now, read its log, remove it.
import shutil, atexit, plistlib
MODEL = sys.argv[1] if len(sys.argv) > 1 else "qwen/qwen3-coder-30b"
os.makedirs(HERE + "/proj", exist_ok=True)
PROJ = HERE + "/u16proj"
shutil.rmtree(PROJ, ignore_errors=True); os.makedirs(PROJ)
open(PROJ + "/notes.txt", "w").write("first line of the notes\nsecond line\n")
subprocess.run("git init -q && git add . && git -c user.name=t -c user.email=t@t commit -qm init", shell=True, cwd=PROJ, check=True)
atexit.register(lambda: shutil.rmtree(PROJ, ignore_errors=True))
ENV = dict(ISOLATED, KURTKODE_NO_NOTIFY="1")
subprocess.run([BIN, "endpoint", "remove", "lms"], env=ENV, capture_output=True)   # left by an earlier run: --endpoint lms would clash
atexit.register(lambda: subprocess.run([BIN, "endpoint", "remove", "lms"], env=ENV, capture_output=True))
EP = ["--endpoint", "lms=http://127.0.0.1:1234/v1", "-m", f"lms:{MODEL}"]
BASE = ["-C", PROJ, *EP, "--skill-router", "off", "--no-subagents", "--no-mcp"]

def p(args, timeout=400):
    started = time.time()
    r = subprocess.run([BIN, *args], env=ENV, capture_output=True, text=True, timeout=timeout, cwd=PROJ)
    return r.returncode, r.stdout + r.stderr, time.time() - started

# A. A goal with a check.
code, out, secs = p(["-p", *BASE, "--mode", "edits",
                     "/goal --limit 1 --steps 12 --check 'grep -q ok done.txt' Create a file named done.txt that contains the word ok"])
print(f"A took {secs:.0f} s\n" + out[-1500:])
check("A: the goal's first line", "Goal ($1.00, 12 steps, met when `grep -q ok done.txt` passes)" in out, out[-800:])
check("A: met by its check, exit 0", code == 0 and "The goal is met: `grep -q ok done.txt` passed" in out, out[-800:])
check("A: done.txt was made", os.path.exists(PROJ + "/done.txt"))

# B. A loop, back to back, twice.
code, out, secs = p(["-p", *BASE, "--mode", "ask", "/loop --limit 1 --times 2 Use the bash tool to run `ls`, then reply with one short sentence."])
print(f"B took {secs:.0f} s\n" + out[-1200:])
check("B: ran twice and ended, exit 0", code == 0 and "Done: ran 2 runs." in out, out[-800:])
check("B: its status line before each run", out.count("loop · run") >= 2, out[-800:])

# B2. With --output json, one JSON object a run on stdout; the loop's own lines on stderr.
r = subprocess.run([BIN, "-p", *BASE, "--mode", "ask", "--output", "json",
                    "/loop --limit 1 --times 2 Use the bash tool to run `ls`, then reply with one short sentence."],
                   env=ENV, capture_output=True, text=True, timeout=400, cwd=PROJ)
objs = []
for line in r.stdout.splitlines():
    try: objs.append(json.loads(line))
    except ValueError: pass
check("B2: two JSON results on stdout, nothing else", r.returncode == 0 and len(objs) == 2 and len(r.stdout.strip().splitlines()) == 2,
      (r.returncode, r.stdout[-800:]))
check("B2: the loop's lines on stderr", "Done: ran 2 runs." in r.stderr and "loop · run 2" in r.stderr, r.stderr[-600:])

# G. The GitHub Action's script, run here: an isolated home of its own, the key from the environment only.
ghout = HERE + "/gh_output.txt"
if os.path.exists(ghout): os.remove(ghout)
genv = dict(os.environ, GITHUB_WORKSPACE=PROJ, GITHUB_OUTPUT=ghout, RUNNER_TEMP=HERE + "/runner", KK_BIN=BIN,
            KK_PROMPT="Read notes.txt and reply with its first line only.", KK_LIMIT="0.5", KK_MODEL=MODEL,
            KK_ENDPOINT_URL="http://127.0.0.1:1234/v1", KK_API_KEY="lm-studio-ignores-this", KK_MODE="ask", KK_TIME="5m")
r = subprocess.run([HERE + "/../../../github-action/run.sh"], env=genv, capture_output=True, text=True, timeout=400)
out = open(ghout).read() if os.path.exists(ghout) else ""
check("G: the action's script runs, exit 0", r.returncode == 0, (r.returncode, r.stdout[-500:], r.stderr[-500:]))
check("G: its outputs: exit-code and the JSON result", "exit-code=0" in out and "result<<kurtkode_" in out and "first line of the notes" in out, out[-800:])
listed = subprocess.run([BIN, "endpoint", "list"], env=dict(ENV, CFFIXED_USER_HOME=HERE + "/runner/kurtkode-home"), capture_output=True, text=True).stdout
check("G: its endpoint asks for a key from the environment, none saved", "ci  http://127.0.0.1:1234/v1" in listed and "key" in listed, listed)
shutil.rmtree(HERE + "/runner", ignore_errors=True)

# E. Refusals and -p's time limit.
code, out, _ = p(["-p", *BASE, "/goal fix everything"], timeout=60)
check("E: /goal without --limit is refused (exit 2)", code == 2 and "--limit DOLLARS" in out, out[-400:])
code, out, secs = p(["-p", *BASE, "--mode", "auto", "--time", "8s", "Use the bash tool to run `sleep 60`, then say done."], timeout=120)
check("E: --time stops a -p run (exit 130, well before 60 s)", code == 130 and secs < 45, (code, secs, out[-400:]))

# C. The live screen's /goal.
a = App(BASE + ["--mode", "ask"], rows=40, cols=150)
check("C: live screen", a.wait(r"· Ask", 30), a.term.screen())
a.send("/goal --limit 1 --steps 8 Read notes.txt and tell me its first line." + ENTER)
check("C: the status line shows the goal", a.wait(r"goal · run 1 · \$0\.00 of \$1\.00 · 0 of 8 steps", 30), a.term.screen())
check("C: it ends when the agent says GOAL MET", a.wait(r"The goal is met, the agent says", 300, where="all"), a.term.all()[-2000:])
check("C: the status line no longer shows it", a.gone(r"goal · run", 10), a.term.screen())
check("C: the reply had the first line", "first line of the notes" in a.term.all(), a.term.all()[-1500:])

# D. The live screen's /loop with an interval: Esc while it waits stops it.
a.send("/loop 1m --limit 1 --times 3 Reply with the single word ping." + ENTER)
check("D: waits for the next run", a.wait(r"Next run in", 240, where="all"), a.term.all()[-1500:])
check("D: the status line counts down to it", a.wait(r"loop every 1m · run 2 of 3 · .* · next in", 10), a.term.screen())
a.send(ESC)
check("D: Esc stops the loop", a.wait(r"Stopped\. Spent \$0\.00 over 1 run", 15, where="all"), a.term.all()[-1200:])
a.send(CTRLD); a.exit_code()

# F. A schedule: a launchd job in the isolated home's LaunchAgents, run now, then removed.
home = HERE + "/home"
subprocess.run([BIN, "endpoint", "remove", "lms"], env=ENV, capture_output=True)
r = subprocess.run([BIN, "endpoint", "add", "lms", "http://127.0.0.1:1234/v1", "--no-key"], env=ENV, capture_output=True, text=True)
check("F: an endpoint in the test home", r.returncode == 0, r.stdout + r.stderr)
env = dict(ENV); env.pop("KURTKODE_NO_NOTIFY")       # the scheduled run's one real notification
r = subprocess.run([BIN, "schedule", "add", "u16live", "--every", "1h", "--limit", "0.5", "--mode", "edits", "-C", PROJ,
                    "-m", f"lms:{MODEL}", "Create a file named scheduled.txt containing the word hello. Then say done."],
                   env=env, capture_output=True, text=True, cwd=PROJ)
print(r.stdout + r.stderr)
plist_path = home + "/Library/LaunchAgents/org.mlcommons.kurt.kurtkode.schedule.u16live.plist"
check("F: added", r.returncode == 0 and os.path.exists(plist_path), r.stdout + r.stderr)
label = f"gui/{os.getuid()}/org.mlcommons.kurt.kurtkode.schedule.u16live"
try:
    pl = plistlib.load(open(plist_path, "rb"))
    check("F: the job carries the test home, not keys", pl["EnvironmentVariables"].get("CFFIXED_USER_HOME") == home
          and not any("API_KEY" in k for k in pl["EnvironmentVariables"]), pl["EnvironmentVariables"])
    check("F: launchd has it", subprocess.run(["launchctl", "print", label], capture_output=True).returncode == 0)
    listed = subprocess.run([BIN, "schedule", "list"], env=ENV, capture_output=True, text=True).stdout
    check("F: listed", "u16live: every 1h" in listed and "$0.50 a run" in listed, listed)
    r = subprocess.run([BIN, "schedule", "run", "u16live"], env=ENV, capture_output=True, text=True)
    check("F: run now", r.returncode == 0, r.stdout + r.stderr)
    log = home + "/Library/Logs/kurtkode/schedule-u16live.log"
    end = time.time() + 300
    while time.time() < end and not os.path.exists(PROJ + "/scheduled.txt"): time.sleep(2)
    time.sleep(5)
    check("F: the scheduled run made its file", os.path.exists(PROJ + "/scheduled.txt"))
    text = open(log).read() if os.path.exists(log) else ""
    print("log:\n" + text[-1000:])
    check("F: it logged its reply", len(text.strip()) > 0, text)
finally:
    r = subprocess.run([BIN, "schedule", "remove", "u16live"], env=ENV, capture_output=True, text=True)
    check("F: removed", r.returncode == 0 and not os.path.exists(plist_path), r.stdout + r.stderr)
    check("F: launchd no longer has it", subprocess.run(["launchctl", "print", label], capture_output=True).returncode != 0)
summary()
