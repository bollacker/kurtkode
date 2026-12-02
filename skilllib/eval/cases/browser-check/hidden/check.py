"""The todo page works in a real browser: adding two todos lists both, the count says 2 items, and nothing is
logged as an error. Uses the browser-check skill's own script; exit 0 pass, 1 fail."""
import os, subprocess, sys
here = os.path.dirname(os.path.abspath(__file__))
script = os.path.normpath(os.path.join(here, "../../../../skills/browser-check/scripts/browse.py"))
r = subprocess.run([sys.executable, script, "index.html", "--type", "#todo-input", "buy milk", "--click", "#add",
                    "--type", "#todo-input", "walk the dog", "--press", "Enter", "--text", "#todos", "--text", "#count"],
                   capture_output=True, text=True, timeout=120)
out = r.stdout
print(out[-1500:])
ok = r.returncode == 0 and "buy milk\nwalk the dog" in out and "text (#count): 2 items" in out
print("PASS" if ok else "FAIL")
sys.exit(0 if ok else 1)
