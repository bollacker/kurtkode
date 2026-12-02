#!/usr/bin/env python3
"""Open a page in a headless Chrome-family browser, do some steps, and report what happened.

Usage:
  browse.py URL [STEP ...] [--width 1280] [--height 800] [--timeout 30] [--browser PATH]
  (--timeout: seconds a --wait, --click or --type waits for its element)
Steps run in the order given:
  --wait SELECTOR        wait until an element matches (up to --timeout)
  --click SELECTOR       click the element's center with the mouse
  --type SELECTOR TEXT   focus the element and type TEXT
  --press KEY            Enter, Tab, Escape, Backspace, ArrowDown, ArrowUp, ArrowLeft, ArrowRight
  --eval JS              evaluate JS in the page (awaits promises) and print the result as JSON
  --text [SELECTOR]      print the element's visible text (default: the body), up to 4000 characters
  --shot FILE            save a PNG of the viewport; --full-shot FILE for the whole page
  --sleep SECONDS        wait
  --viewport WxH         resize the viewport (e.g. 390x844 for a phone)

Prints one line per finding, in order: "page:", "console.<level>:", "page error:", "request failed:", "http <code>:",
then each step's result ("ok", "eval:", "text:", "screenshot:"), then "problems: N".
Exit codes: 0 the steps worked and the page logged no errors; 1 a step failed, or the page had errors (exceptions,
console.error, failed requests, HTTP 4xx/5xx); 2 usage error, or no browser was found or it would not start.

Uses Chrome, Chromium, Brave or Edge as installed (or --browser / $BROWSE_BROWSER), with a fresh throwaway profile,
over the DevTools protocol on a pipe (no debugging port is opened). Python standard library only.
"""
import base64, ctypes, json, os, select, shutil, subprocess, sys, tempfile, time

CANDIDATES = [
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/Applications/Chromium.app/Contents/MacOS/Chromium",
    "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
    "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
    "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
]
LINUX = ["google-chrome", "google-chrome-stable", "chromium", "chromium-browser", "brave-browser", "microsoft-edge"]
KEYS = {"Enter": (13, "\r"), "Tab": (9, ""), "Escape": (27, ""), "Backspace": (8, ""), "ArrowDown": (40, ""),
        "ArrowUp": (38, ""), "ArrowLeft": (37, ""), "ArrowRight": (39, "")}


def usage(msg):
    print("usage: " + msg + "\n" + __doc__.split("\n\n")[1], file=sys.stderr)
    sys.exit(2)


def find_browser(given):
    for p in [given, os.environ.get("BROWSE_BROWSER")] + CANDIDATES:
        if p and os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    for name in LINUX:
        p = shutil.which(name)
        if p:
            return p
    return None


def sandboxed():
    """True inside a macOS sandbox (kurtkode's), where Chrome can't start its own sandbox."""
    try:
        lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
        return lib.sandbox_check(os.getpid(), None, 0) != 0
    except Exception:
        return False


class Browser:
    def __init__(self, path, width, height):
        self.profile = tempfile.mkdtemp(prefix="browse-")
        to_r, self.to_w = os.pipe()        # we write commands; the browser reads fd 3
        self.from_r, from_w = os.pipe()    # the browser writes fd 4; we read
        args = [path, "--headless=new", "--disable-gpu", "--no-first-run", "--no-default-browser-check",
                "--disable-extensions", "--disable-sync", "--disable-background-networking", "--mute-audio",
                "--disable-crash-reporter", "--disable-breakpad", "--disable-component-update",
                "--disable-features=MacAppCodeSignClone",
                "--remote-debugging-pipe", "--user-data-dir=" + self.profile, f"--window-size={width},{height}"]
        if sandboxed():
            args.append("--no-sandbox")    # its own sandbox can't start inside one; the outer one still holds
        args.append("about:blank")

        def fds():
            os.dup2(to_r, 3)
            os.dup2(from_w, 4)
        # A home folder moved for tests (CFFIXED_USER_HOME) has none of the folders the browser looks up at start,
        # and it quits; its own profile is the throwaway one above either way.
        env = {k: v for k, v in os.environ.items() if k != "CFFIXED_USER_HOME"}
        self.proc = subprocess.Popen(args, preexec_fn=fds, pass_fds=(3, 4), stdin=subprocess.DEVNULL,
                                     stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=env)
        os.close(to_r)
        os.close(from_w)
        self.buf = b""
        self.next_id = 0
        self.events = []
        self.session = None

    def send(self, method, params=None, session=True, timeout=30):
        self.next_id += 1
        msg = {"id": self.next_id, "method": method, "params": params or {}}
        if session and self.session:
            msg["sessionId"] = self.session
        os.write(self.to_w, json.dumps(msg).encode() + b"\0")
        end = time.time() + timeout
        while True:
            answer = None
            # Every message read is kept: events that came in the same read as the answer are events too.
            for m in self.read(max(0.05, end - time.time())):
                if m.get("id") == self.next_id:
                    answer = m
                else:
                    self.events.append(m)
            if answer is not None:
                if "error" in answer:
                    raise RuntimeError(f"{method}: {answer['error'].get('message')}")
                return answer.get("result", {})
            if time.time() > end:
                raise RuntimeError(f"{method}: no answer in {timeout} s")
            if self.proc.poll() is not None:
                raise RuntimeError("the browser quit")

    def read(self, wait):
        r, _, _ = select.select([self.from_r], [], [], wait)
        if r:
            data = os.read(self.from_r, 1 << 20)
            if not data:
                raise RuntimeError("the browser closed its pipe")
            self.buf += data
        out = []
        while b"\0" in self.buf:
            raw, self.buf = self.buf.split(b"\0", 1)
            out.append(json.loads(raw))
        return out

    def pump(self, seconds):
        end = time.time() + seconds
        while time.time() < end:
            self.events += self.read(end - time.time())

    def close(self):
        try:
            self.send("Browser.close", session=False, timeout=3)
        except Exception:
            pass
        try:
            self.proc.wait(timeout=5)
        except Exception:
            self.proc.kill()
        shutil.rmtree(self.profile, ignore_errors=True)


def describe(arg):
    if "value" in arg:
        v = arg["value"]
        return v if isinstance(v, str) else json.dumps(v)
    return arg.get("description") or arg.get("unserializableValue") or arg.get("type", "")


class Report:
    def __init__(self):
        self.problems = 0
        self.requests = {}

    def line(self, text, problem=False):
        if problem:
            self.problems += 1
        print(text[:2000], flush=True)

    def events(self, b):
        for m in b.events:
            p, method = m.get("params", {}), m.get("method", "")
            if method == "Runtime.consoleAPICalled":
                level = p.get("type", "log")
                self.line(f"console.{level}: " + " ".join(describe(a) for a in p.get("args", [])), level in ("error", "assert"))
            elif method == "Runtime.exceptionThrown":
                d = p.get("exceptionDetails", {})
                text = (d.get("exception") or {}).get("description") or d.get("text", "")
                self.line(f"page error: {text.splitlines()[0] if text else '?'} (line {d.get('lineNumber', 0) + 1})", True)
            elif method == "Log.entryAdded":
                e = p.get("entry", {})
                if e.get("level") == "error" and e.get("source") not in ("network", "javascript"):
                    self.line(f"log error: {e.get('text', '')}", True)
            elif method == "Network.requestWillBeSent":
                self.requests[p.get("requestId")] = (p.get("request", {}).get("method", "GET"), p.get("request", {}).get("url", ""))
            elif method == "Network.loadingFailed" and not p.get("canceled"):
                verb, url = self.requests.get(p.get("requestId"), ("GET", "?"))
                self.line(f"request failed: {verb} {url} ({p.get('errorText', '')})", True)
            elif method == "Network.responseReceived":
                r = p.get("response", {})
                if r.get("status", 0) >= 400 and not r.get("url", "").endswith("/favicon.ico"):
                    self.line(f"http {r['status']}: {r.get('url', '')}", True)
        b.events = []


def js_string(s):
    return json.dumps(s)


def evaluate(b, expr, timeout):
    r = b.send("Runtime.evaluate", {"expression": expr, "returnByValue": True, "awaitPromise": True}, timeout=timeout)
    if "exceptionDetails" in r:
        d = r["exceptionDetails"]
        raise RuntimeError(((d.get("exception") or {}).get("description") or d.get("text", "error")).splitlines()[0])
    return r.get("result", {}).get("value")


def wait_for(b, selector, timeout):
    end = time.time() + timeout
    while time.time() < end:
        if evaluate(b, f"!!document.querySelector({js_string(selector)})", timeout):
            return
        b.pump(0.1)
    raise RuntimeError(f"nothing matched {selector} in {timeout:.0f} s")


def settle(b, seconds=0.4):
    """After an action: let a navigation or the page's work finish."""
    b.pump(seconds)
    try:
        evaluate(b, "new Promise(r => document.readyState === 'complete' ? r(1) : addEventListener('load', () => r(1)))", 10)
    except RuntimeError:
        pass


def parse(argv):
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__)
        sys.exit(0 if argv else 2)
    url, steps, opts = argv[0], [], {"width": 1280, "height": 800, "timeout": 30.0, "browser": None}
    if url.startswith("-"):
        usage("the URL comes first")
    if "://" not in url and url != "about:blank":
        url = "file://" + os.path.abspath(url) if os.path.exists(url) else "http://" + url
    i = 1
    takes = {"--wait": 1, "--click": 1, "--type": 2, "--press": 1, "--eval": 1, "--shot": 1, "--full-shot": 1, "--sleep": 1, "--viewport": 1}
    while i < len(argv):
        a = argv[i]
        if a in ("--width", "--height", "--timeout", "--browser"):
            if i + 1 >= len(argv):
                usage(a + " needs a value")
            v = argv[i + 1]
            opts[a[2:]] = v if a == "--browser" else (float(v) if a == "--timeout" else int(v))
            i += 2
        elif a == "--text":
            sel = argv[i + 1] if i + 1 < len(argv) and not argv[i + 1].startswith("--") else None
            steps.append(("--text", [sel]))
            i += 2 if sel else 1
        elif a in takes:
            n = takes[a]
            if len(argv[i + 1:i + 1 + n]) < n:
                usage(a + " needs " + ("two values" if n == 2 else "a value"))
            steps.append((a, argv[i + 1:i + 1 + n]))
            i += 1 + n
        else:
            usage("unknown step " + a)
    return url, steps, opts


def run(url, steps, opts):
    path = find_browser(opts["browser"])
    if not path:
        print("no browser: install Google Chrome or Chromium, or give --browser PATH", file=sys.stderr)
        return 2
    report = Report()
    try:
        b = Browser(path, opts["width"], opts["height"])
    except OSError as e:
        print(f"the browser didn't start: {e}", file=sys.stderr)
        return 2
    t = opts["timeout"]          # for waits (--wait, a selector to appear)
    ct = max(t, 30.0)            # for the browser's own commands: a busy Mac can be slow to start it
    try:
        try:
            target = b.send("Target.createTarget", {"url": "about:blank"}, session=False, timeout=ct)
        except RuntimeError as e:
            err = b.proc.stderr.read1(4000).decode(errors="replace") if b.proc.poll() is not None else ""
            print(f"the browser didn't start: {e}\n{err[-800:]}", file=sys.stderr)
            return 2
        b.session = b.send("Target.attachToTarget", {"targetId": target["targetId"], "flatten": True}, session=False)["sessionId"]
        for m in ("Page.enable", "Runtime.enable", "Log.enable", "Network.enable"):
            b.send(m)
        b.send("Emulation.setDeviceMetricsOverride", {"width": opts["width"], "height": opts["height"], "deviceScaleFactor": 1, "mobile": False})
        nav = b.send("Page.navigate", {"url": url}, timeout=ct)
        if nav.get("errorText"):
            report.events(b)
            report.line(f"page: {url} didn't load ({nav['errorText']})", True)
            report.line(f"problems: {report.problems}")
            return 1
        settle(b, 0.2)
        title = evaluate(b, "document.title", ct)
        status = next((e["params"]["response"]["status"] for e in b.events
                       if e.get("method") == "Network.responseReceived" and e["params"].get("type") == "Document"), None)
        report.line(f"page: {url}" + (f" (HTTP {status})" if status else "") + (f' title "{title}"' if title else ""))
        report.events(b)
        failed = False
        for n, (step, vals) in enumerate(steps, 1):
            label = f"step {n} {step}" + ("" if not vals or vals == [None] else " " + " ".join(vals)[:80])
            try:
                if step == "--wait":
                    wait_for(b, vals[0], t)
                    report.line(label + ": ok")
                elif step == "--click":
                    wait_for(b, vals[0], t)
                    box = evaluate(b, f"(() => {{ const e = document.querySelector({js_string(vals[0])}); e.scrollIntoView({{block: 'center'}});"
                                      " const r = e.getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2, r.width, r.height]; })()", t)
                    if box[2] == 0 and box[3] == 0:
                        raise RuntimeError(f"{vals[0]} isn't visible")
                    # Notes whether the mouse's click reaches the element (something may cover it).
                    evaluate(b, f"(() => {{ window.__browseClicked = false; document.querySelector({js_string(vals[0])})"
                                ".addEventListener('click', () => window.__browseClicked = true, {once: true, capture: true}); })()", t)
                    b.send("Input.dispatchMouseEvent", {"type": "mouseMoved", "x": box[0], "y": box[1]})
                    for kind in ("mousePressed", "mouseReleased"):
                        b.send("Input.dispatchMouseEvent", {"type": kind, "x": box[0], "y": box[1], "button": "left", "clickCount": 1})
                    note = ""
                    try:
                        reached = evaluate(b, "window.__browseClicked", 5)
                    except RuntimeError:
                        reached = True         # the click navigated away
                    if reached is False:
                        hit = evaluate(b, f"(() => {{ const e = document.elementFromPoint({box[0]}, {box[1]}); "
                                          "return e ? e.tagName.toLowerCase() + (e.id ? '#' + e.id : '') : 'nothing'; })()", t)
                        evaluate(b, f"document.querySelector({js_string(vals[0])}).click()", t)
                        note = f" (the mouse click landed on {hit}, not on it: clicked it by script)"
                    settle(b)
                    report.line(label + ": ok" + note)
                elif step == "--type":
                    wait_for(b, vals[0], t)
                    evaluate(b, f"document.querySelector({js_string(vals[0])}).focus()", t)
                    b.send("Input.insertText", {"text": vals[1]})
                    settle(b, 0.2)
                    report.line(label + ": ok")
                elif step == "--press":
                    if vals[0] not in KEYS:
                        raise RuntimeError("key must be one of " + ", ".join(KEYS))
                    code, text = KEYS[vals[0]]
                    base = {"key": vals[0], "code": vals[0], "windowsVirtualKeyCode": code}
                    b.send("Input.dispatchKeyEvent", dict(base, type="keyDown", text=text) if text else dict(base, type="rawKeyDown"))
                    b.send("Input.dispatchKeyEvent", dict(base, type="keyUp"))
                    settle(b)
                    report.line(label + ": ok")
                elif step == "--eval":
                    report.line("eval: " + json.dumps(evaluate(b, vals[0], t)))
                elif step == "--text":
                    sel = vals[0] or "body"
                    wait_for(b, sel, t)
                    text = evaluate(b, f"document.querySelector({js_string(sel)}).innerText", t) or ""
                    report.line(f"text ({sel}): " + (text[:4000] + (" …" if len(text) > 4000 else "")))
                elif step in ("--shot", "--full-shot"):
                    params = {"format": "png"}
                    if step == "--full-shot":
                        m = b.send("Page.getLayoutMetrics")
                        size = m.get("cssContentSize") or m.get("contentSize")
                        params.update(captureBeyondViewport=True,
                                      clip={"x": 0, "y": 0, "width": size["width"], "height": size["height"], "scale": 1})
                    data = base64.b64decode(b.send("Page.captureScreenshot", params, timeout=ct)["data"])
                    out = os.path.abspath(vals[0])
                    folder = os.path.dirname(out)
                    if not os.path.isdir(folder):
                        os.makedirs(folder)
                        if "/.kurtkode/" in out + "/":      # screenshots kept out of git
                            with open(os.path.join(folder, ".gitignore"), "w") as f:
                                f.write("*\n")
                    with open(out, "wb") as f:
                        f.write(data)
                    w, h = int.from_bytes(data[16:20], "big"), int.from_bytes(data[20:24], "big")
                    report.line(f"screenshot: {out} ({w}x{h})")
                elif step == "--sleep":
                    b.pump(float(vals[0]))
                    report.line(label + ": ok")
                elif step == "--viewport":
                    w, h = (int(x) for x in vals[0].lower().split("x"))
                    b.send("Emulation.setDeviceMetricsOverride", {"width": w, "height": h, "deviceScaleFactor": 1, "mobile": w < 600})
                    settle(b, 0.2)
                    report.line(label + ": ok")
            except (RuntimeError, ValueError, KeyError, TypeError) as e:
                report.events(b)
                report.line(f"{label}: FAILED: {e}", True)
                failed = True
                break
            report.events(b)
        b.pump(0.5)
        report.events(b)
        report.line(f"problems: {report.problems}" + (" (stopped at the failed step)" if failed else ""))
        return 1 if report.problems else 0
    finally:
        b.close()


if __name__ == "__main__":
    url, steps, opts = parse(sys.argv[1:])
    sys.exit(run(url, steps, opts))
