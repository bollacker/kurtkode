from drive import *
# U10: /diff parts numbers the latest run's parts; /diff revert N shows one, asks, and reverts only it.
import shutil
proj = HERE + "/proj"
shutil.rmtree(proj + "/.kurtkode", ignore_errors=True)
before = "".join(f"line {i}\n" for i in range(1, 31))
after = before.replace("line 2\n", "TWO\n").replace("line 25\n", "TWENTY-FIVE\n")
open(proj + "/f.txt", "w").write(before)
m, log = mock(18181, [{"tool": "read_file", "args": {"path": "f.txt"}},
                      {"tool": "write_file", "args": {"path": "f.txt", "content": after}}, {"text": "Changed two lines."}])
a = App(args(18181, "--mode", "edits"))
check("starts", a.wait(r"model · Accept Edits", 10), a.term.screen())
a.send("Change two lines" + ENTER)
check("run finished", a.wait(r"Changed two lines\.", 20, where="all"), a.term.all())
a.gone(r"esc to stop")
a.send("/diff parts" + ENTER)
check("parts listed", a.wait(r"1\. f\.txt  @@ -1,5 \+1,5 @@", 10, where="all") and a.wait(r"2\. f\.txt  @@", 5, where="all"), a.term.all())
check("their lines", "+TWENTY-FIVE" in a.term.all() and "-line 2" in a.term.all(), a.term.all())
a.send("/diff revert 2" + ENTER)
check("asks", a.wait(r"Revert this part\? \[y/N\]", 10, where="all"), a.term.all())
a.send("y" + ENTER)
check("reverted", a.wait(r"Reverted that part of f\.txt\.", 10, where="all"), a.term.all())
text = open(proj + "/f.txt").read()
check("only that part", text == before.replace("line 2\n", "TWO\n"), text)
a.send("/diff revert 9" + ENTER)
check("no such part", a.wait(r"There's no part 9", 10, where="all"), a.term.all())
a.send(CTRLC); a.send(CTRLC); a.exit_code()
stop(m)
summary()
