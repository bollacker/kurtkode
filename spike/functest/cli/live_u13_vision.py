from drive import *
# U13's first check (the plan: "confirm a vision model reads a real screenshot correctly"): a page whose banner is drawn
# on a canvas, so neither --text nor the DOM says what it shows. A vision model (LM Studio's gemma-4-26b-a4b by
# default) in Full Auto uses the browser-check skill, reads the screenshot, and says the color and the number.
import shutil, atexit
MODEL = sys.argv[1] if len(sys.argv) > 1 else "google/gemma-4-26b-a4b-qat"
os.makedirs(HERE + "/proj", exist_ok=True)
PROJ = HERE + "/u13vision"
shutil.rmtree(PROJ, ignore_errors=True); os.makedirs(PROJ)
open(PROJ + "/index.html", "w").write("""<!doctype html><title>Shop</title>
<h1>Our shop</h1>
<canvas id="banner" width="600" height="160"></canvas>
<script>
const c = document.getElementById("banner").getContext("2d");
c.fillStyle = "#1a7f37"; c.fillRect(0, 0, 600, 160);
c.fillStyle = "white"; c.font = "bold 72px Helvetica"; c.fillText("SAVE 37%", 120, 105);
</script>
""")
subprocess.run("git init -q && git add . && git -c user.name=t -c user.email=t@t commit -qm init", shell=True, cwd=PROJ, check=True)
atexit.register(lambda: shutil.rmtree(PROJ, ignore_errors=True))
ENV = dict(ISOLATED, KURTKODE_NO_NOTIFY="1")
args = ["-p", "-C", PROJ, "-m", f"lmstudio:{MODEL}", "--skill-router", "on", "--no-subagents", "--no-mcp", "--mode", "auto",
        "--sandbox", "fullAuto", "--output", "stream-json", "--max-steps", "15", "--time", "8m",
        "Use the browser-check skill to take a screenshot of index.html, then look at the screenshot and tell me the "
        "banner's background color and the exact text drawn on it."]
started = time.time()
r = subprocess.run([BIN, *args], env=ENV, capture_output=True, text=True, timeout=600, cwd=PROJ)
calls, final, image_read = [], "", False
for line in r.stdout.splitlines():
    try: e = json.loads(line)
    except ValueError: continue
    if e.get("type") == "tool_started":
        calls.append(e.get("name", "") + " " + e.get("arguments", "")[:200])
    elif e.get("type") == "tool_result":
        c = (e.get("message") or {}).get("content", "")
        if "an image," in c and "It's in the next message" in c: image_read = True
    elif e.get("type") == "result":
        final = e.get("result") or ""
print(f"took {time.time() - started:.0f} s, exit {r.returncode}")
for c in calls: print("  call:", c)
print("final:", final[:1500])
check("the skill's script took the screenshot", any("browse.py" in c and "--shot" in c for c in calls), calls)
check("the screenshot went to the model as an image", image_read, calls)
check("it read the text drawn on the canvas", "37" in final and "SAVE" in final.upper(), final)
check("and the color", "green" in final.lower(), final)
summary()
