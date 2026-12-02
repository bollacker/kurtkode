from drive import *
# U2c: /check-citations in the live CLI. The page is real (python.org, fetched over the network); the judge is the mock.
import shutil
proj = HERE + "/proj"
shutil.rmtree(proj + "/.kurtkode", ignore_errors=True)        # no project checks waiting for approval (t12 leaves some)
open(proj + "/report.md", "w").write(
    "# Notes\n\nPython's site calls it \"a language for building toasters\" [1].\n\n[1] https://www.python.org/\n")
m, log = mock(18151, [{"tool": "citation_verdict", "args": {"verdict": "unsupported", "reason": "The page says nothing about toasters."}}])
a = App(args(18151, "--mode", "edits"))
check("starts", a.wait(r"model · Accept Edits", 10), a.term.screen())
a.send("/check-citations report.md" + ENTER)
check("summary", a.wait(r"report\.md: 1 citation: 1 quote not found, unsupported", 60, where="all"), a.term.all())
check("the reason", "The page says nothing about toasters." in a.term.all(), a.term.all())
text = open(proj + "/report.md").read()
check("marked in the report", "[1] **[citation check: quote not found, unsupported]**" in text, text)
check("section written", "## Citation check" in text and "pm/model" in text, text)
reqs = [json.loads(l) for l in open(log)]
check("one judge request", len(reqs) == 1, reqs)
a.send(CTRLC); a.send(CTRLC); a.exit_code()
stop(m)
summary()
