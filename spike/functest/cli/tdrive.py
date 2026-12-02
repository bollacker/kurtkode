"""Runs a program in a pty inside the real terminal, relaying its output unchanged, and types scripted keys into it.
Step N's keys go in once the file GATE-N exists (made by the tester between screenshots). The terminal itself is
never automated: this is a program running in it.
usage: tdrive.py GATEPREFIX RAWLOG -- argv...   (USABILITY_PLAN.md Phase 0.4; STEPS is that scenario, or TDRIVE_STEPS)"""
import fcntl, json, os, pty, select, signal, struct, sys, termios, time, tty
gate, rawlog = sys.argv[1], sys.argv[2]; argv = sys.argv[sys.argv.index("--") + 1:]
D, U, SU = "\x1b[B", "\x1b[A", "\x1b[Z"
STEPS = ["Explain the parser\r", "Fix it\r", "y\r", "y\r", D + "\r",
         "\x1b[8;20;60t", "\x1b[8;40;120t",
         SU + "a long draft that should wrap inside the composer because it goes on and on past the edge of the window, more and more words",
         "\x15\x03\x03"]
# TDRIVE_STEPS names a JSON list of key strings to use instead (a scenario of its own).
if os.environ.get("TDRIVE_STEPS"): STEPS = json.load(open(os.environ["TDRIVE_STEPS"]))
def size(): return fcntl.ioctl(1, termios.TIOCGWINSZ, b"\0" * 8)
pid, fd = pty.fork()
if pid == 0: os.execvp(argv[0], argv)
fcntl.ioctl(fd, termios.TIOCSWINSZ, size())
signal.signal(signal.SIGWINCH, lambda *a: fcntl.ioctl(fd, termios.TIOCSWINSZ, size()))
old = termios.tcgetattr(0); tty.setraw(0)
log = open(rawlog, "wb"); step = 0; prog = open(gate + "progress", "w")
try:
    while True:
        try: r, _, _ = select.select([fd, 0], [], [], 0.1)
        except InterruptedError: continue
        if fd in r:
            try: d = os.read(fd, 65536)
            except OSError: break
            if not d: break
            os.write(1, d); log.write(d); log.flush()
        if 0 in r: os.write(fd, os.read(0, 1024))
        if step < len(STEPS) and os.path.exists(f"{gate}{step}"):
            k = STEPS[step]
            if k.startswith("\x1b[8;"): os.write(1, k.encode())          # a resize request to the terminal itself
            else: os.write(fd, k.encode())
            log.write(f"\n<<STEP {step}>>\n".encode()); prog.write(f"{step} {time.time()}\n"); prog.flush(); step += 1
finally:
    termios.tcsetattr(0, termios.TCSADRAIN, old)
    _, st = os.waitpid(pid, 0); print(f"\r\n[tdrive] exit {os.waitstatus_to_exitcode(st)}")
