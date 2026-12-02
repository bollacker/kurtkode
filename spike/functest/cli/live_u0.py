from drive import *
# U0 live: in Ask mode, read-only commands (ls, git status) run without an approval card; touch still asks. With
# --no-readonly-auto, ls asks too. A local model (LM Studio's qwen3-coder-30b by default) makes the calls.
import shutil, atexit
MODEL = sys.argv[1] if len(sys.argv) > 1 else "qwen/qwen3-coder-30b"
os.makedirs(HERE + "/proj", exist_ok=True)          # the driver starts there; -C picks the project
PROJ = HERE + "/u0proj"
shutil.rmtree(PROJ, ignore_errors=True); os.makedirs(PROJ)
open(PROJ + "/notes.txt", "w").write("hello from u0\n")
subprocess.run("git init -q && git add . && git -c user.name=t -c user.email=t@t commit -qm init", shell=True, cwd=PROJ, check=True)
atexit.register(lambda: shutil.rmtree(PROJ, ignore_errors=True))
BASE = ["-C", PROJ, "--endpoint", "lms=http://127.0.0.1:1234/v1", "-m", f"lms:{MODEL}", "--skill-router", "off",
        "--no-subagents", "--mode", "ask"]
ASK = ("Use the bash tool three times, one command per call, in this order: `ls`, then `git status`, then `touch x`. "
       "After each, go on to the next. Then say what each printed.")

def run(extra, prompt):
    a = App(BASE + extra, rows=40, cols=120)
    check("live screen" + (" " + extra[0] if extra else ""), a.wait(r"· Ask", 30), a.term.screen())
    a.send(prompt + ENTER)
    a.wait(r"esc to stop", 30)
    cards = []
    end = time.time() + 300
    while time.time() < end:
        if a.wait(r"\[y\] yes", 2):
            cards.append(a.term.screen())
            a.send("n" + ENTER); a.pump(1)
            break                                   # a plain "no" stops the run
        if a.gone(r"esc to stop", 1) and not a.wait(r"esc to stop", 3): break
    a.gone(r"esc to stop", 30)
    text = a.term.all()
    a.send(CTRLD); a.exit_code()
    return cards, text

started = time.time()
cards, text = run([], ASK)
print(f"first run took {time.time() - started:.0f} s")
print(text[-2500:])
check("one approval card", len(cards) == 1, cards)
check("the card is for touch x", cards and "touch x" in cards[0], cards[-1][-800:] if cards else "")
check("ls ran unasked (notes.txt listed before the card)", "notes.txt" in text.split("[y] yes")[0], text[-2000:])
check("git status ran unasked", re.search(r"On branch|nothing to commit", text.split("[y] yes")[0]) is not None, text[-2000:])
check("touch x didn't run", not os.path.exists(PROJ + "/x"))

started = time.time()
cards, text = run(["--no-readonly-auto"], "Use the bash tool to run `ls`, then say what it printed.")
print(f"second run took {time.time() - started:.0f} s")
check("with --no-readonly-auto, ls asks", len(cards) == 1 and re.search(r"\bls\b", cards[0]) is not None, text[-1500:])
summary()
