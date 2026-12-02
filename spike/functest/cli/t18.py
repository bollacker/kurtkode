from drive import *
# Phase 0's CLI findings: a reply's prose, list items and error lines wrap at word breaks at the terminal's width, a
# table is drawn in columns (narrowed and wrapped when it's too wide), code stays as written, and the composer breaks a
# long draft between words. After a resize the next reply wraps to the new width.
REPLY = ("Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore "
         "magna aliqua; read_file and edit_file stay whole.\n\n"
         "- A bullet item that is long enough to wrap onto a second line under its first word.\n"
         "12. A numbered item that also runs past the edge of a sixty column terminal window.\n\n"
         "| Option | What it does |\n|---|---|\n| --mode | Sets the permission mode for the whole session when it starts |\n"
         "| -m | Picks the model |\n\n"
         "```\nlet aVeryLongLineOfCode = \"this line is code and must not be wrapped by the renderer at all\"\n```\nDone.")
m, log = mock(18180, [{"text": REPLY},
                      {"text": "Second reply, after the terminal got narrower: these words should wrap at forty columns now."}])
a = App(args(18180), rows=40, cols=60)
check("live screen", a.wait(r"model · Ask", 10), a.term.screen())
a.send("Show me the reply" + ENTER)
check("reply finished", a.wait(r"^Done\.", where="all", timeout=20), a.term.all())
text = a.term.all()
rows = text.split("\n")
words = set(re.findall(r"[A-Za-z_]+", REPLY.split("```")[0]))
def split_words(rows):
    # A word cut at the edge shows as a row ending in letters and the next row starting with letters that, joined, make
    # a word of the reply while neither half alone is one.
    bad = []
    for x, y in zip(rows, rows[1:]):
        if len(x) >= 59 and re.search(r"[A-Za-z_]$", x) and re.match(r"\s*[a-z_]", y):
            l, r = re.search(r"[A-Za-z_]+$", x).group(0), re.match(r"\s*([A-Za-z_]+)", y).group(1)
            if l + r in words and (l not in words or r not in words): bad.append((x, y))
    return bad
check("no word cut at the edge", not split_words(rows), split_words(rows))
check("prose wraps between words", any(r.startswith("Lorem ipsum dolor") and len(r) <= 60 for r in rows), text[-2500:])
check("read_file stays whole", "read_file" in text and "read_f\n" not in text, "")
check("bullet's second row under its first word", re.search(r"^• A bullet item.*\n  \S", text, re.M) is not None, text[-2500:])
check("numbered item's second row lines up", re.search(r"^12\. A numbered.*\n    \S", text, re.M) is not None, text[-2500:])
check("table header and rule", re.search(r"^Option │ What it does\n─+┼─+", text, re.M) is not None, text[-2500:])
check("table cell wraps in its column", re.search(r"^--mode │ Sets the.*\n {7}│ \S", text, re.M) is not None, text[-2500:])
check("no row past 60 columns, code aside", all(len(r) <= 60 for r in rows if "aVeryLongLineOfCode" not in r and "must not be wrapped" not in r), [r for r in rows if len(r) > 60])
# (The terminal cuts it at the edge; the screen model drops the space that falls there, so spaces aren't compared.)
check("code not rewrapped", re.sub(r"\s", "", 'let aVeryLongLineOfCode = "this line is code and must not be wrapped by the renderer at all"')
      in re.sub(r"\s", "", text) and re.search(r"^  let aVeryLongLineOfCode = .{30,}$", text, re.M) is not None, "")
# The composer: a draft longer than a row breaks between words.
a.send("please look at the configuration loader and tell me why the defaults are ignored")
a.pump(0.5)
screen = a.term.screen()
check("composer breaks between words", "configuratio\n" not in screen and re.search(r"configuration", screen) is not None, screen)
a.send(CTRLC)                                     # clears the draft
a.resize(40, 40)
a.send("Again" + ENTER)
check("second reply", a.wait(r"columns now\.", where="all", timeout=20), a.term.all())
tail = a.term.all().split("Again")[-1].split("\n")
check("after the resize it wraps at 40", all(len(r) <= 40 for r in tail if "Second reply" in r or "columns now" in r)
      and any(r.startswith("Second reply") for r in tail), tail)
a.send(CTRLC); a.send(CTRLC); a.exit_code()
stop(m)
summary()
