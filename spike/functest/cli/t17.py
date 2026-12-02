from drive import *
# U1: web_search on the scripted mock model, with a stand-in for Brave. Ask mode asks first (the card shows the query,
# sites and recency), the result is shown and sent back to the model, the key goes in the header, and the search's cost
# entry is in the session file. `kurtkode search` reports the environment's key.
import glob
BRAVE = 18171
blog = HERE + "/brave.log"
if os.path.exists(blog): os.remove(blog)
bpid = os.fork()
if bpid == 0:
    os.execv(sys.executable, [sys.executable, "-I", HERE + "/brave_mock.py", str(BRAVE), blog])
time.sleep(0.5)
os.environ.update(BRAVE_API_KEY="stand-in-key", KURTKODE_SEARCH_URL=f"http://127.0.0.1:{BRAVE}/res/v1/web/search")
search = {"tool": "web_search", "args": {"query": "swift testing release", "domains": ["developer.apple.com"], "recency": "year"}}
m, log = mock(18170, [search, {"text": "Swift Testing came out in 2024."}])
a = App(args(18170))
check("live screen", a.wait(r"model · Ask", 10), a.term.screen())
a.send("When did Swift Testing come out?" + ENTER)
check("asks before searching", a.wait(r"Search the web with Brave Search", where="all"), a.term.all())
check("the card shows the query and limits", a.wait(r"swift testing release", where="all") and "on developer.apple.com" in a.term.all()
      and "from the last year" in a.term.all(), a.term.all())
a.send("y" + ENTER)
check("run finished", a.wait(r"Swift Testing came out in 2024\.", where="all"), a.term.all())
reqs = [json.loads(l) for l in open(log)]
check("tool offered to the model", any(t == "web_search" for t in reqs[0].get("tools", [])), reqs[0].get("tools"))
check("results sent back", "Swift Testing | Apple Developer Documentation" in reqs[1]["last"] and "data from the web" in reqs[1]["last"], reqs[1]["last"][:400])
b = [json.loads(l) for l in open(blog)]
check("one search, key in the header", len(b) == 1 and b[0]["token"] == "stand-in-key", b)
check("sites and recency in the request", b and b[0]["q"].get("q") == ["swift testing release site:developer.apple.com"] and b[0]["q"].get("freshness") == ["py"], b)
a.send(CTRLC); a.send(CTRLC); a.exit_code()
stop(m)
files = sorted(glob.glob(HERE + "/home/Library/Application Support/kurtkode/sessions/**/*.jsonl", recursive=True), key=os.path.getmtime)
text = open(files[-1]).read() if files else ""
check("the search's cost entry is in the session", '"purpose":"webSearch"' in text and '"requestedModel":"Brave Search"' in text, files[-1:] )
out = subprocess.run([BIN, "search"], env=dict(ISOLATED, BRAVE_API_KEY="k"), capture_output=True, text=True, timeout=20).stdout
check("kurtkode search sees the environment's key", "BRAVE_API_KEY from the environment" in out, out)
out = subprocess.run([BIN, "search"], env={k: v for k, v in ISOLATED.items() if k != "BRAVE_API_KEY"}, capture_output=True, text=True, timeout=20).stdout
check("and says when nothing is set up", "No search service is set up" in out, out)
stop(bpid)
summary()
