from drive import *
# U12: a plan's lines numbered at "revise"; "N: text" lines go back as comments; the approved plan lands in the project.
import shutil, glob
proj = HERE + "/proj"
shutil.rmtree(proj + "/.kurtkode", ignore_errors=True)
plan = "# Rename the greeting\n\n1. Change greet() in src/main.swift\n2. Run swift build"
plan2 = plan + "\n3. Run swift test"
m, log = mock(18221, [{"tool": "present_plan", "args": {"plan": plan}}, {"tool": "present_plan", "args": {"plan": plan2}},
                      {"text": "Carrying it out."}])
a = App(args(18221, "--mode", "plan"))
check("starts", a.wait(r"model · Plan", 10), a.term.screen())
a.send("Plan the rename" + ENTER)
check("plan card", a.wait(r"\[3\] revise \(comment by line", 15, where="all"), a.term.all())
a.send("3" + ENTER)
check("numbered lines", a.wait(r"4  2\. Run swift build", 10, where="all"), a.term.all())
# Each line is its own prompt, which ignores an Enter in its first 0.5 s (a stray key can't answer it): type like a person.
for line in ["4: run swift test too", "keep it small", ""]:
    time.sleep(0.8); a.send(line + ENTER)
check("second plan", a.wait(r"3\. Run swift test", 15, where="all"), a.term.all())
reqs = [json.loads(l) for l in open(log)]
sent = reqs[1]["last"]
check("comments reached the model", 'Line 4: "2. Run swift build"\n→ run swift test too' in sent and "Overall: keep it small" in sent, sent[:500])
a.send("1" + ENTER)
check("carried on", a.wait(r"Carrying it out\.", 15, where="all"), a.term.all())
files = glob.glob(proj + "/.kurtkode/plans/*-rename-the-greeting.md")
check("approved plan in the project", len(files) == 1 and open(files[0]).read() == plan2 + "\n", files)
a.send(CTRLC); a.send(CTRLC); a.exit_code()
stop(m)
summary()
