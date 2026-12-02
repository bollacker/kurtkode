---
name: browser-check
description: Use when a change shows up in a web page or web app and you need to see it work in a browser: load it, click, type, catch console errors, screenshot it. Headless Chrome through a script. Not for unit tests (write-tests).
---

# Check a page in a browser

Load the page the change affects in a real (headless) browser, do what a user would do, and report what you saw:
console errors, failed requests, the text on the page, and a screenshot you have looked at.

## Fast path

A static page: `python3 <skill folder>/scripts/browse.py index.html --shot .kurtkode/screenshots/page.png`, read
the output, then read the screenshot with `read_file`. Exit 0 and a screenshot that shows what was asked: done.

## Steps

1. **Find what to load.** A plain HTML file loads as a path. An app with a dev server: find its command
   (`package.json` scripts `dev`/`start`/`preview`, `manage.py runserver`, `rails s`, `python3 -m http.server`).
   Start it with the bash tool's `run_in_background`, then wait until it answers:
   `for i in $(seq 30); do curl -s -o /dev/null http://localhost:PORT && break; sleep 1; done`.

2. **Run the check.** Steps run in order; one call can do a whole flow:
   ```
   python3 <skill folder>/scripts/browse.py http://localhost:5173 \
     --wait "#app" --type "#email" "a@b.co" --click "button[type=submit]" --wait ".welcome" \
     --text ".welcome" --shot .kurtkode/screenshots/after-login.png
   ```
   Steps: `--wait SEL`, `--click SEL`, `--type SEL TEXT`, `--press Enter|Tab|Escape|…`, `--eval JS`,
   `--text [SEL]`, `--shot FILE`, `--full-shot FILE`, `--viewport 390x844`, `--sleep S`. `--help` lists them.

3. **Read the output.** It prints `console.<level>:`, `page error:`, `request failed:` and `http 4xx:` lines as
   they happen, each step's result, and `problems: N`. Exit 0: no problems. Exit 1: a step failed or the page
   logged errors; the lines say which. Exit 2: no browser, or bad arguments. An error that was there before your
   change still counts: say so, don't hide it.

4. **Look at the screenshot.** `read_file .kurtkode/screenshots/after-login.png`. Check the specific thing the
   change was about (the new button is there, the layout isn't broken at 390 px wide), and say what you see. If
   `read_file` says this model can't see images, rely on `--text` and `--eval`, and list the look as not verified.

5. **Clean up.** Stop the dev server you started (`kill_shell`). Screenshots stay in `.kurtkode/screenshots/`
   (the script keeps that folder out of git).

## When it fails

- **`net::ERR_ACCESS_DENIED`, or the dev server can't bind its port ("Operation not permitted")**: the command
  ran in kurtkode's sandbox without network. Pages from files still work. For a dev server, the user turns on
  Settings → Sandbox → "Allow this Mac's network (localhost)" (or runs `kurtkode --sandbox-localhost`); tell them,
  don't work around it.
- **`net::ERR_CONNECTION_REFUSED`**: the server isn't up yet, or on another port; read its output.
- **No browser found**: say so and stop. Don't install one; Chrome, Chromium, Brave or Edge must already be there
  (`--browser PATH` for another).
- **A selector doesn't match**: `--text` or `--eval "document.body.innerHTML.slice(0, 2000)"` shows what is there.

## Rules

- **Don't** say a page looks right without having read its screenshot; a passing script only means no errors.
- **Don't** open the user's own browser (`open URL`) or reuse its profile: the script's throwaway profile keeps
  their sessions out of it.
- **Don't** fetch remote sites with it unless the task needs them; it is for checking this project's pages.

## When no one can answer

Pick the page and flow from the request itself (the screen the change touches, the steps in the bug report), run
it, and report what you checked. A missing browser or a blocked localhost is reported, not worked around.

## Done means

- the command you ran and its `problems:` line;
- each console error or failed request, quoted, and whether your change caused it;
- what the screenshot shows about the change, or "look not verified" and why.
