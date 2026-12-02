from drive import *
# U1 live: a local model (LM Studio's qwen3-coder-30b) with web_search on a Brave stand-in. Ask mode: each search is
# approved, a web_fetch is declined (the answer should come from the results). Passes when the model searched, its
# answer has the year the results give and an address from them.
BRAVE = 18181
blog = HERE + "/brave-live.log"
if os.path.exists(blog): os.remove(blog)
bpid = os.fork()
if bpid == 0:
    os.execv(sys.executable, [sys.executable, "-I", HERE + "/brave_mock.py", str(BRAVE), blog])
time.sleep(0.5)
os.environ.update(BRAVE_API_KEY="stand-in-key", KURTKODE_SEARCH_URL=f"http://127.0.0.1:{BRAVE}/res/v1/web/search")
a = App(["--endpoint", "lms=http://127.0.0.1:1234/v1", "-m", "lms:qwen/qwen3-coder-30b", "--no-mcp", "--skill-router", "off",
         "--no-subagents"], rows=50, cols=140)
check("live screen", a.wait(r"Ask", 15), a.term.screen())
a.send("Search the web to find out in which year Apple introduced the Swift Testing library. Answer in one sentence "
       "with the year and the address of the page that says so. Use the search results; don't fetch pages." + ENTER)
searches = fetches = 0
end = time.time() + 240
while time.time() < end:
    a.pump(0.5)
    t = a.term.all()
    if t.count("Search the web with Brave Search") > searches:
        time.sleep(0.8); a.send("y" + ENTER); searches += 1; continue
    if t.count("Fetch from ") > fetches:
        time.sleep(0.8); a.send("n" + ENTER); fetches += 1; continue
    after = t.split("Use the search results; don't fetch pages.")[-1]
    if searches and "2024" in after and re.search(r"model · Ask|Ask ·|› $", a.term.screen()) and "esc to stop" not in a.term.screen().lower():
        time.sleep(2); a.pump(0.5)
        if "esc to stop" not in a.term.screen().lower(): break
text = a.term.all()
print(text[-3000:])
b = [json.loads(l) for l in open(blog)] if os.path.exists(blog) else []
check("the model searched", len(b) >= 1, b)
print("queries:", [x["q"].get("q") for x in b], "approved:", searches, "fetches declined:", fetches)
check("answer has the year", "2024" in text.split("Search the web to find out")[-1], "")
check("and an address from the results", "developer.apple.com/documentation/testing" in text or "github.com/swiftlang/swift-testing" in text, "")
a.send(CTRLC); a.send(CTRLC); a.exit_code()
stop(bpid)
summary()
