from drive import *
# U5: OAuth sign-in to a remote MCP server, in the CLI, against the fake authorization + MCP server
# (AgentCore/Tests/AgentCoreTests/Fixtures/mock_oauth_mcp_server.py) and a stand-in browser (fakebrowser.py, through
# KURTKODE_OPEN_URL). `kurtkode mcp login` signs in and lists the tools; an interactive kurtkode asks to sign in at
# startup and then uses the server's tools; a revoked sign-in tells the model how to sign in again; -p warns.
import shutil
FAKE = os.path.expanduser("~/git/kurtkode-usability/AgentCore/Tests/AgentCoreTests/Fixtures/mock_oauth_mcp_server.py")
alog = HERE + "/oauth22.log"
if os.path.exists(alog): os.remove(alog)
blog = HERE + "/fakebrowser.log"
if os.path.exists(blog): os.remove(blog)
srv = subprocess.Popen([sys.executable, "-I", FAKE, "--log", alog, "--forever"], stdout=subprocess.PIPE, text=True)
port = int(srv.stdout.readline().split()[1])
import atexit; atexit.register(srv.kill)          # also when a check crashes the script
url = f"http://127.0.0.1:{port}/mcp"
def admin(what): urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/admin/{what}", data=b"", method="POST")).read()
import urllib.request
mcpfile = HERE + "/home/.kurtkode/mcp.json"
os.makedirs(os.path.dirname(mcpfile), exist_ok=True)
json.dump({"mcpServers": {"remote": {"type": "http", "url": url}, "local": {"command": "true"}}}, open(mcpfile, "w"))
shutil.rmtree(HERE + "/proj/.kurtkode", ignore_errors=True)
os.environ["KURTKODE_OPEN_URL"] = HERE + "/fakebrowser.py"
ENV = dict(ISOLATED, KURTKODE_OPEN_URL=HERE + "/fakebrowser.py")
def cli(*a, timeout=60):
    p = subprocess.run([BIN, *a], env=ENV, cwd=HERE + "/proj", capture_output=True, text=True, timeout=timeout)
    return p.returncode, p.stdout + p.stderr

code, out = cli("mcp", "login", "nosuch")
check("an unknown server lists the configured ones", code == 1 and "No MCP server named nosuch" in out and "local, remote" in out, out)
code, out = cli("mcp", "login", "local")
check("a stdio server has no sign-in", code == 1 and "isn't a remote (http) server" in out, out)
code, out = cli("mcp", "login", "remote")
check("mcp login signs in and lists the tools", code == 0 and "Signed in to remote (127.0.0.1) as kurtkode, with scopes read offline_access: 2 tools." in out, out)
check("it printed the URL to open by hand", "If it doesn't open, go to:\nhttp://127.0.0.1:%d/auth/authorize?" % port in out, out)
check("and says KURTKODE_NO_KEYCHAIN keeps nothing", "isn't kept after this command" in out, out)
code, out = cli("mcp", "logout", "remote")
check("logout: nothing kept, so not signed in", code == 0 and "You aren't signed in to remote." in out, out)

script = [{"tool": "mcp__remote__whoami", "args": {}}, {"text": "You are signed in."},
          {"tool": "mcp__remote__whoami", "args": {}}, {"text": "It refused."}, {"text": "Extra."}]
m, log = mock(18222, script)
atexit.register(lambda: subprocess.run(["kill", str(m)], capture_output=True))
a = App(["--endpoint", "mock=http://127.0.0.1:18222/v1", "-m", "mock:pm/model", "--skill-router", "off", "--no-subagents"], rows=30, cols=120)
check("asks to sign in at startup", a.wait(r"Sign in to remote now, in the browser\? \[y/N\]", 20, where="all"), a.term.all()[-1500:])
check("saying why", "remote needs you to sign in: kurtkode mcp login remote" in a.term.all(), a.term.all()[-1500:])
a.send("y" + ENTER)
check("signed in at startup", a.wait(r"Signed in to remote: 2 tools\.", 30, where="all"), a.term.all()[-1500:])
check("live screen", a.wait(r"model · Ask", 15), a.term.screen())
a.send("Who am I on the remote server?" + ENTER)
check("asks to run whoami", a.wait(r"whoami on the remote MCP server", 30, where="all"), a.term.all()[-1500:])
a.send("y" + ENTER)
check("finished", a.wait(r"You are signed in\.", 30, where="all"), a.term.all()[-1500:])
reqs = [json.loads(l) for l in open(log)]
check("the tool result came back with the token's client", "client=dyn-" in reqs[1]["last"] and "scopes=read offline_access" in reqs[1]["last"], reqs[1]["last"][:300])
admin("revoke")
a.send("Again?" + ENTER)
check("asks again", a.wait(r"whoami on the remote MCP server", 30, where="all"), a.term.all()[-800:])
a.send("y" + ENTER)
check("finished again", a.wait(r"It refused\.", 30, where="all"), a.term.all()[-1500:])
reqs = [json.loads(l) for l in open(log)]
check("the model is told how to sign in again",
      "remote didn't accept its sign-in, and it couldn't be renewed. Sign in again: kurtkode mcp login remote" in reqs[3]["last"], reqs[3]["last"][:400])
a.send(CTRLC); a.send(CTRLC); a.exit_code()
stop(m)

p = subprocess.run([BIN, "-p", "hi", "--endpoint", "mock=http://127.0.0.1:18223/v1", "-m", "mock:pm/model", "--skill-router", "off"],
                   env=ENV, cwd=HERE + "/proj", capture_output=True, text=True, timeout=60)
check("-p warns that the server needs a sign-in", "MCP server remote isn't used: remote needs you to sign in: kurtkode mcp login remote" in p.stderr, p.stderr[-600:])
check("the stand-in browser was used twice", len(open(blog).read().split()) == 2, open(blog).read())
srv.kill()
os.remove(mcpfile)
summary()
