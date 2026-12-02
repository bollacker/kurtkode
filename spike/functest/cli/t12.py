from drive import *
# U3a: a project's checks after edits. The approval asked at start (project checks are the repository's commands),
# the failing check's line under the edit, the pass after the fix, what the model was sent, and -p skipping them
# while unapproved.
import shutil
proj = HERE + "/proj"
shutil.rmtree(proj + "/.kurtkode", ignore_errors=True)
for f in ("a.py",):
    if os.path.exists(f"{proj}/{f}"): os.remove(f"{proj}/{f}")
appr = HERE + "/home/Library/Application Support/kurtkode/hook-approvals.json"
if os.path.exists(appr): os.remove(appr)
os.makedirs(proj + "/.kurtkode", exist_ok=True)
lint = "grep -q good {file} || { echo \"lint: {file} lacks good\"; exit 1; }"
json.dump({"checks": {"*.py": lint}}, open(proj + "/.kurtkode/settings.json", "w"))
write = lambda content: {"tool": "write_file", "args": {"path": "a.py", "content": content}}
m, log = mock(18141, [write("bad = 1\n"), write("good = 1\n"), {"text": "Fixed it."}])
a = App(args(18141, "--mode", "edits"))
check("asks about the project's checks", a.wait(r"has checks, commands that would run in the sandbox", 10), a.term.all())
check("lists the check", a.wait(r"Check after editing \*\.py: grep -q good"), a.term.all())
a.send("y" + ENTER)
check("live screen after the answer", a.wait(r"model · Accept Edits"), a.term.screen())
a.send("Fix the lint" + ENTER)
check("failed check under the edit", a.wait(r"✗ check failed \(exit 1\): grep -q good 'a\.py'", where="all"), a.term.all())
check("its first output line", "lint: 'a.py' lacks good" in a.term.all(), a.term.all())
check("pass after the fix", a.wait(r"✓ check: grep -q good 'a\.py'", where="all"), a.term.all())
check("run finished", a.wait(r"Fixed it\.", where="all"), a.term.all())
reqs = [json.loads(l) for l in open(log)]
check("the model was sent the failure", "[Check after edit failed (exit 1)" in reqs[1]["last"], reqs[1]["last"][:400])
check("and the pass", "[Check after edit passes now" in reqs[2]["last"], reqs[2]["last"][:400])
a.send(CTRLC); a.send(CTRLC); a.exit_code()
stop(m)

# Approved once: no question the next time.
m, log = mock(18142, [{"text": "hi"}])
a = App(args(18142, "--mode", "edits"))
check("no question once approved", a.wait(r"model · Accept Edits", 10) and "has checks" not in a.term.all(), a.term.all())
a.send(CTRLC); a.send(CTRLC); a.exit_code()
stop(m)

# A changed check asks again; -p skips it with a warning rather than running it.
json.dump({"checks": {"*.py": "true"}}, open(proj + "/.kurtkode/settings.json", "w"))
m, log = mock(18143, [write("x = 1\n"), {"text": "done"}])
r = subprocess.run([BIN] + args(18143, "--mode", "auto", "-p", "go"), cwd=proj, env=ISOLATED, capture_output=True, text=True,
                   timeout=60, stdin=subprocess.DEVNULL)
check("-p warns it skips unapproved checks", "skipping the project's checks" in r.stderr, r.stderr[-500:])
check("-p ran no check", "Check after edit" not in r.stdout, r.stdout[-500:])
stop(m)
summary()
