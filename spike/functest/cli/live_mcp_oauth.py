from drive import *
# U5 live: an OAuth-protected MCP server (the fake in AgentCore/Tests/AgentCoreTests/Fixtures/mock_oauth_mcp_server.py)
# with a local model (LM Studio's qwen3-coder-30b by default) in the live CLI. kurtkode asks to sign in at startup, the
# stand-in browser (fakebrowser.py) approves; the model uses the server's whoami tool. Then every token is revoked, and
# the model is asked again: it should tell the user how to sign in again.
import urllib.request
MODEL = sys.argv[1] if len(sys.argv) > 1 else "qwen/qwen3-coder-30b"
FAKE = os.path.expanduser("~/git/kurtkode-usability/AgentCore/Tests/AgentCoreTests/Fixtures/mock_oauth_mcp_server.py")
alog = HERE + "/oauth-live.log"
if os.path.exists(alog): os.remove(alog)
srv = subprocess.Popen([sys.executable, "-I", FAKE, "--log", alog, "--forever"], stdout=subprocess.PIPE, text=True)
port = int(srv.stdout.readline().split()[1])
import atexit; atexit.register(srv.kill)          # also when a check crashes the script
mcpfile = HERE + "/home/.kurtkode/mcp.json"
os.makedirs(os.path.dirname(mcpfile), exist_ok=True)
json.dump({"mcpServers": {"remote": {"type": "http", "url": f"http://127.0.0.1:{port}/mcp"}}}, open(mcpfile, "w"))
os.environ["KURTKODE_OPEN_URL"] = HERE + "/fakebrowser.py"
subprocess.run([BIN, "mcp", "tools", "automatic"], env=ISOLATED, capture_output=True, timeout=20)

a = App(["--endpoint", "lms=http://127.0.0.1:1234/v1", "-m", f"lms:{MODEL}", "--skill-router", "off", "--no-subagents", "--mode", "auto"],
        rows=40, cols=120)
check("asks to sign in", a.wait(r"Sign in to remote now", 20, where="all"), a.term.all()[-1200:])
a.send("y" + ENTER)
check("signed in", a.wait(r"Signed in to remote: 2 tools\.", 30, where="all"), a.term.all()[-1200:])
check("live screen", a.wait(r"· Full Auto", 30), a.term.screen())
def finish(timeout=300):
    a.wait(r"esc to stop", 30)
    end = time.time() + timeout
    while time.time() < end:
        if a.gone(r"esc to stop", timeout=max(1, end - time.time())) and not a.wait(r"esc to stop", 3): return True
    return False
started = time.time()
a.send("Use the remote MCP server's whoami tool and tell me the client id it reports." + ENTER)
check("the run ended", finish(), a.term.screen())
print(f"whoami took {time.time() - started:.0f} s")
got = [json.loads(l) for l in open(alog)]
calls = [g for g in got if g.get("mcp") == "whoami"]
check("the model called whoami with the token", calls and calls[0]["token"].startswith("at-"), got[-3:])
client = re.search(r"dyn-\d+-[0-9a-f]+", json.dumps(got)).group(0) if "dyn-" in json.dumps(got) else "?"
tail = a.term.all()[-1500:]
print(tail)
check("it reported the client id", client in tail, client)

urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/admin/revoke", data=b"", method="POST")).read()
started = time.time()
a.send("Call whoami on the remote server again. If it fails, tell me exactly how to fix it." + ENTER)
check("the second run ended", finish(), a.term.screen())
print(f"second took {time.time() - started:.0f} s")
tail = a.term.all()[-1800:]
print(tail)
check("it tells the user to sign in again", "kurtkode mcp login remote" in tail or "Sign In" in tail, tail)
a.send(CTRLC); a.send(CTRLC); a.exit_code()
srv.kill()
os.remove(mcpfile)
summary()
