from drive import *
# U2: /research in the live CLI on the scripted mock model (priced), with the Brave stand-in. Part 1: five searchers
# asked for, four run on the session's model with only the web tools, the fifth refused; the lead's search runs without
# asking (Ask mode); the report's write asks; its citation is checked against the real python.org (network). Part 2:
# --limit 0.30, a searcher pushes the run over it and stops, the lead is told and writes the report, which is marked as
# cut short.
import glob, shutil
proj = HERE + "/proj"
shutil.rmtree(proj + "/.kurtkode", ignore_errors=True)
shutil.rmtree(proj + "/research", ignore_errors=True)
today = time.strftime("%Y-%m-%d")
BRAVE = 18191
blog = HERE + "/brave19.log"
if os.path.exists(blog): os.remove(blog)
bpid = os.fork()
if bpid == 0:
    os.execv(sys.executable, [sys.executable, "-I", HERE + "/brave_mock.py", str(BRAVE), blog])
time.sleep(0.5)
os.environ.update(BRAVE_API_KEY="stand-in-key", KURTKODE_SEARCH_URL=f"http://127.0.0.1:{BRAVE}/res/v1/web/search")

def research_args(port):
    # 0.0.0.0, not 127.0.0.1: a remote server to kurtkode, so the mock's /models prices count toward the limits.
    return ["--endpoint", f"mock=http://0.0.0.0:{port}/v1", "-m", "mock:pm/model", "--no-mcp", "--skill-router", "off"]

QUOTE = "lets you work quickly"
def report_body(title):
    return (f"# {title}\n\nPython is a programming language, and its site says it lets you work quickly [1].\n\n"
            f"## What wasn't found\n\nNothing.\n\n## References\n[1] https://www.python.org/ \"{QUOTE}\"\n")

# Part 1
report1 = f"research/{today}-what-is-python.md"
found = f'claim: Python lets you work quickly\nurl: https://www.python.org/\nquote: "{QUOTE}"\nNot found: nothing'
script = ([{"calls": [["task", {"description": f"Search {i}", "prompt": f"question {i}", "agent": "searcher"}] for i in range(1, 6)]}]
          + [{"text": found}] * 4
          + [{"tool": "web_search", "args": {"query": "python programming language"}},
             {"tool": "write_file", "args": {"path": report1, "content": report_body("What is Python?")}},
             {"text": f"The report is at {report1}."}, {"text": "Extra."}])
m, log = mock(18190, script)
a = App(research_args(18190))
check("live screen", a.wait(r"model · Ask", 10), a.term.screen())
a.send("/research What is Python?" + ENTER)
check("says where the report goes", a.wait(r"the report goes to research/" + today + "-what-is-python\\.md", 10, where="all"), a.term.all())
check("asks to write the report", a.wait(r"\[y\] yes", 60, where="all"), a.term.all())
check("didn't ask before searching", "Search the web with Brave Search" not in a.term.all(), a.term.all())
a.send("y" + ENTER)
check("citation checked", a.wait(r"Citation\s+check: 1 citation: 1 verified", 90, where="all"), a.term.all())
reqs = [json.loads(l) for l in open(log)]
lead0 = reqs[0]
check("the lead gets the method", any(u.startswith("Research: What is Python?") for u in lead0["users"]) and "task" in lead0["tools"] and "web_search" in lead0["tools"], lead0["users"])
searchers = [r for r in reqs if sorted(r["tools"]) == ["read_file", "web_fetch", "web_search"]]
check("four searchers, web tools only, on the session's model", len(searchers) == 4 and all(r["model"] == "pm/model" for r in searchers),
      [(r["i"], r["tools"]) for r in reqs])
b = [json.loads(l) for l in open(blog)]
check("the lead's search went to the stand-in", len(b) == 1 and b[0]["q"].get("q") == ["python programming language"], b)
text = open(proj + "/" + report1).read()
check("report written and checked", "## Citation check" in text and "Cut short" not in text, text[-600:])
files = sorted(glob.glob(HERE + "/home/Library/Application Support/kurtkode/sessions/**/*.jsonl", recursive=True), key=os.path.getmtime)
session = "".join(open(f).read() for f in files[-8:])
check("the fifth searcher was refused", "allows 4 searchers" in session, "")
a.send(CTRLC); a.send(CTRLC); a.exit_code()
stop(m)

# Part 2
report2 = f"research/{today}-why-is-the-sky-blue.md"
script2 = [{"tool": "task", "args": {"description": "Search", "prompt": "why is the sky blue", "agent": "searcher"}},
           {"tool": "read_file", "args": {"path": "README.md"}, "usage": {"prompt_tokens": 200000}},
           {"tool": "write_file", "args": {"path": report2, "content": report_body("Why is the sky blue?")}},
           {"text": f"Written: {report2}."}, {"text": "Extra."}]
m, log = mock(18192, script2)
a = App(research_args(18192))
check("live screen again", a.wait(r"model · Ask", 10), a.term.screen())
a.send("/research --limit 0.30 Why is the sky blue?" + ENTER)
check("asks to write the report after the limit", a.wait(r"\[y\] yes", 60, where="all"), a.term.all())
check("stopped at the research limit", "this run's limit of $0.30" in a.term.all() and "The searchers have stopped" in a.term.all(), a.term.all())
time.sleep(1.5)
a.send("y" + ENTER)
# (The line breaks between words at the screen's width.)
check("marked cut short", a.wait(r"\(cut short at the limit\)\.\s+Citation\s+check: 1 citation: 1 verified", 90, where="all"), a.term.all())
check("running total shown", re.search(r"Research so far: \$0\.\d\d of its \$0\.30 limit", a.term.all()) is not None, a.term.all())
reqs = [json.loads(l) for l in open(log)]
searchers = [r for r in reqs if sorted(r["tools"]) == ["read_file", "web_fetch", "web_search"]]
check("the searcher stopped after one request", len(searchers) == 1, [(r["i"], r["tools"]) for r in reqs])
check("the lead was told", "reached its spending limit of $0.30" in reqs[2]["last"], reqs[2]["last"][:300])
text = open(proj + "/" + report2).read()
check("the report says so under its title", text.startswith("# Why is the sky blue?\n\n> **Cut short:** this research run reached its $0.30 spending limit"), text[:300])
a.send(CTRLC); a.send(CTRLC); a.exit_code()
stop(m)
stop(bpid)
shutil.rmtree(proj + "/research", ignore_errors=True)
summary()
