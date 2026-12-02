from drive import *
# -p's waiting line: on a terminal, a slow run says what it's waiting for ("… waiting for the model (3 s)", "… running
# …"), redrawn in place and erased before the next line and the answer. Not shown when stderr isn't a terminal.
script = [{"sleep": 4, "bash": "sleep 4; echo slept"}, {"sleep": 4, "text": "All done."}]
m, log = mock(18224, script)
a = App(args(18224, "-p", "Run the slow command, then answer.", "--mode", "auto"), rows=24, cols=100)
check("a waiting line while the model is slow", a.wait(r"… waiting for the model \([23] s\)", 8, where="all"), a.raw[-400:])
check("then a line while the command runs", a.wait(r"… Run sleep 4; echo slept \([23] s\)", 12, where="all"), a.raw[-600:])
check("the answer came", a.wait(r"All done\.", 20, where="all"), a.term.all()[-600:])
code = a.exit_code(10)
check("exit 0", code == 0, code)
screen = a.term.all()
check("no waiting line left on the screen", "…" not in screen, screen[-600:])
check("the tool line stayed", "→ " in screen and "sleep 4" in screen, screen[-600:])
stop(m)

# stderr not a terminal: no waiting line, no escapes.
m, log = mock(18225, [{"sleep": 4, "text": "Quiet."}])
p = subprocess.run([BIN, *args(18225, "-p", "hi")], env=ISOLATED, cwd=HERE + "/proj", capture_output=True, text=True, timeout=60)
check("piped: just the answer", p.stdout.strip() == "Quiet." and "waiting" not in p.stderr and "\x1b" not in p.stderr, (p.stdout, p.stderr))
stop(m)
summary()
