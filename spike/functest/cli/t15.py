from drive import *
# U11: /review uncommitted and /review commit REF, the mock as reviewer; the tree is left as it was.
import shutil
proj = HERE + "/proj"
shutil.rmtree(proj + "/.kurtkode", ignore_errors=True)
G = "git -c user.name=t -c user.email=t@t"
if not os.path.exists(proj + "/.git"):
    subprocess.run(f"git init -q && {G} add -A && {G} commit -qm base", shell=True, cwd=proj)
open(proj + "/r.txt", "w").write("alpha\n")
subprocess.run(f"{G} add r.txt && {G} commit -qm 'Add r: the first letter' -m 'Body of the message.'", shell=True, cwd=proj)
open(proj + "/r.txt", "w").write("alpha\nbeta\n")
status = lambda: subprocess.run("git status --porcelain && git rev-parse HEAD && git stash list", shell=True, cwd=proj, capture_output=True, text=True).stdout
before = status()
verdict = {"tool": "submit_review", "args": {"verdict": "has_problems", "summary": "One nit.",
           "findings": [{"file": "r.txt", "line": 2, "severity": "low", "problem": "beta has no tests"}]}}
m, log = mock(18201, [verdict])
a = App(args(18201, "--mode", "edits"))
check("starts", a.wait(r"model · Accept Edits", 10), a.term.screen())
a.send("/review uncommitted -m mock:pm/model" + ENTER)
check("review shown", a.wait(r"beta has no tests", 20, where="all"), a.term.all())
check("offers the fix", a.wait(r"Send the findings to .* to fix\? \[y/N\]", 5, where="all"), a.term.all())
a.send("n" + ENTER)
reqs = [json.loads(l) for l in open(log)]
check("the reviewer saw the uncommitted change", "+beta" in reqs[0]["last"] and "uncommitted" in reqs[0]["last"], reqs[0]["last"][:600])
a.send("/review commit HEAD -m mock:pm/model" + ENTER)
check("second review", a.wait(r"Send the findings", 20, where="all") and len(open(log).readlines()) == 2, a.term.all())
a.send("n" + ENTER)
reqs = [json.loads(l) for l in open(log)]
check("the reviewer saw the commit and its message", "+alpha" in reqs[1]["last"] and "Body of the message." in reqs[1]["last"]
      and "+beta" not in reqs[1]["last"], reqs[1]["last"][:600])
a.send("/review commit nosuch -m mock:pm/model" + ENTER)
check("an unknown commit", a.wait(r"There's no commit nosuch", 10, where="all"), a.term.all())
check("the tree as it was", status() == before, status())
a.send(CTRLC); a.send(CTRLC); a.exit_code()
stop(m)
summary()
