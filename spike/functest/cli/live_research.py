from drive import *
# U2 live: `kurtkode research` headless on a local model (LM Studio's qwen3-coder-30b) with the Brave stand-in's
# recorded results; pages are fetched for real, and so is the citation check. Passes when the searchers ran with only
# the web tools, a report was written in research/ with references, and its citations were checked.
import glob, shutil
proj = HERE + "/proj"
shutil.rmtree(proj + "/research", ignore_errors=True)
BRAVE = 18186
blog = HERE + "/brave-research.log"
if os.path.exists(blog): os.remove(blog)
bpid = os.fork()
if bpid == 0:
    os.execv(sys.executable, [sys.executable, "-I", HERE + "/brave_mock.py", str(BRAVE), blog])
time.sleep(0.5)
env = dict(ISOLATED, BRAVE_API_KEY="stand-in-key", KURTKODE_SEARCH_URL=f"http://127.0.0.1:{BRAVE}/res/v1/web/search")
question = "When was Apple's Swift Testing library first released, and what does it ship with?"
started = time.time()
p = subprocess.run([BIN, "research", question, "--endpoint", "lms=http://127.0.0.1:1234/v1", "-m", "lms:qwen/qwen3-coder-30b",
                    "--no-mcp", "--skill-router", "off", "--mode", "edits"],
                   cwd=proj, env=env, capture_output=True, text=True, timeout=1500)
print(f"exit {p.returncode} after {time.time() - started:.0f} s")
print("stderr (last 3000):", p.stderr[-3000:])
print("stdout:", p.stdout[-2000:])
b = [json.loads(l) for l in open(blog)] if os.path.exists(blog) else []
print("searches:", [x["q"].get("q") for x in b])
check("it searched", len(b) >= 1, b)
# The report named in kurtkode's last line (the model may write other notes there, such as its plan).
named = re.search(r"Research report: (research/\S+\.md)", p.stdout)
reports = [proj + "/" + named.group(1)] if named and os.path.exists(proj + "/" + named.group(1)) else []
check("a report in research/", len(reports) == 1, glob.glob(proj + "/research/*"))
text = open(reports[0]).read() if reports else ""
print(text)
check("with references", re.search(r"^\[1\]:? https?://", text, re.M) is not None, text[-800:])
check("its citations were checked", "## Citation check" in text and "Citation check:" in p.stdout, p.stdout)
check("and there were citations to check", "no citations found" not in p.stdout, p.stdout[-400:])
files = sorted(glob.glob(HERE + "/home/Library/Application Support/kurtkode/sessions/**/*.jsonl", recursive=True), key=os.path.getmtime)
recent = [f for f in files if os.path.getmtime(f) >= started]
subs = [f for f in recent if ".subagents/" in f]
check("searchers ran", any('"agent":"searcher"' in open(f).read() for f in subs), [os.path.basename(f) for f in recent])
stop(bpid)
summary()
