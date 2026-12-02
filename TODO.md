# Upcoming enhancements

Agreed with the user but not scheduled. Bigger planned work is in HANDOFF.md ("Next steps") and
SUBAGENTS_DESIGN.md ("Phases").

## MCP sign-in (U5, 2026-11-11)

- **GitHub (signed in 2026-11-14 with `read:user` only):** a session's `get_me` call worked (through mcp_search and
  mcp_call, since 46 tools pass the deferral threshold). Not yet checked there: broader scopes, whether GitHub minds the `offline_access` scope kurtkode adds when the config sets no scopes, and
  refresh with a GitHub App's expiring tokens (an OAuth app's tokens don't expire).
- Client ID Metadata Documents (the spec's preferred registration) need an https page describing kurtkode; not built.
- A step-up (403 `insufficient_scope`) waits for the user to sign in again; nothing opens the browser mid-run.
- (Not U5.) The unit tests' subagent runs without an attempt store use `SubagentSetup.defaultAttemptStore`, in the real
  ~/Library/Application Support/kurtkode/attempts: the full suite creates and removes attempts there (it's left empty).
  Give those tests a temporary store.
- The CLI signs in at startup or with `kurtkode mcp login` (a running session then uses it); there's no in-session
  command. The app has no banner in the chat for a server that needs a sign-in, only its row in Settings → MCP.

## MCP prompts and images (U7, 2026-11-11)

- Legacy HTTP+SSE servers still get a clear "not supported" status; the plan builds the transport only when a server the
  user wants needs it.
- A prompt's text is sent as the user's message; the CLI's transcript shows the command as typed, the app shows the
  filled-in text. Make them the same (either way) if it confuses.
- A prompt's messages are joined into one (labelled User/Assistant when the prompt has assistant turns), not replayed
  as separate turns.
- Audio results are still described, not sent.

## Deferred MCP tools (U6, 2026-11-11)

- The resource tools (`mcp_list_resources`, `mcp_read_resource`) still join the tool list when a server with resources
  is running, so a late server with resources is a cache miss even when its tools are deferred. Fold them into
  mcp_search/mcp_call, or offer them whenever a server is configured.
- A server's tool list changing mid-session (`notifications/tools/list_changed`) isn't announced in a new note; mcp_search
  finds the new tools.
- MCP spec 2026-07-28 (read for Phase 3) drops the `initialize` handshake and sessions: every request carries the
  protocol version and client capabilities in `_meta`, and change notifications move to `subscriptions/listen`.
  kurtkode speaks 2025-06-18. Servers will keep answering older clients for a while; supporting the new revision is
  its own item.

## Research (U2, 2026-11-11)

- **A real Brave key has never been used.** Every test and live run used the stand-in's recorded results. One real
  run would show whether the searchers' queries and Brave's snippets work as well as the recorded ones.
- **Searcher quotes from snippets.** qwen3-coder-30b quoted search snippets rather than the fetched page, although
  the searcher's instructions say a snippet isn't enough. The citation check catches it (quote not found, then
  judged); a searcher-side check (is the quote in a page this run fetched?) would catch it before the report.
- **The Report tab shows only the latest report** of the app session, and only from the run that wrote it; reopening
  the session doesn't bring it back. Listing `research/` there would fix both.

## Debug window

- **Trace values into subagent runs** (deferred from subagents phase 2, 2026-10-12). "Where did these values come
  from?" stops at a `task` result ("from task result, turn 2"). When the origin is a task result, load that run and
  search its entries the same way, so the answer names the run and the entry ("from grep result, turn 1, in the
  explore subagent"). The link opens the run (the existing drill-in) and selects and scrolls to that entry, which
  needs a target entry passed into the child's Journal. If the subagent reworded the value, say the trail ends at
  its report. Core: extend `SessionJournal.origin(of:before:)` with the session's runs; test it. About an hour plus
  a check in the app.

## Subagents

- **Wake on queued input while waiting for a background report** (deferred from subagents phase 5, 2026-10-12).
  When the main loop would finish but background subagents still run, it waits for the next report
  (`BackgroundRuns.waitForReport`); a message the user queues meanwhile is delivered only with that report. Wake
  on either: let the wait also return when `config.takeInput` has something (it can't be peeked today, so add a
  way to check without taking), then go on with the user's message and keep waiting for the report afterwards.
  Test: queue input during the wait and check it reaches the model before the report.

## Default model picker (2026-11-02)

- **Built, not seen.** Settings → Generation → Models picks the server for new chats and a model from that server's
  list (`DefaultModelPicker`), so a default can't name a model only another server has; one typed in is kept only
  when the server can't be listed. It compiles; it hasn't been looked at on screen or clicked.
- **The Endpoints tab's "Default for new chats" toggle** changes the server without fitting the model to it; the
  Generation tab then shows the model as missing there. Fit it there too, or drop the toggle for the picker.
- **No server chosen yet:** the Endpoints toggle shows This Mac as the default, `AppModel.defaultEndpoint` takes
  `endpoints[0]`. The same while This Mac is first in the list, which `EndpointStore.load` ensures only when it's
  missing.

## Round 8 (2026-10-31)

- **A nested repository still acts on the user's own git.** kurtkode's git is safe (`GitRepo.safeConfig`), but `git status`
  in a terminal, or a shell prompt that runs it, runs a `core.fsmonitor` a sandboxed command left in a nested repository or
  in `.git/modules`. Stopping that means refusing nested `.git/config`, which takes `git clone` and `git init` out of the
  sandbox. The user's call.
- **Plan mode's unreadable patterns and links**: a command reading `.env` when that's a link to an ordinary name gets the
  file, because Seatbelt sees the target. `read_file` and the rest refuse it.
- **A worktree's commands can move `main`'s ref.** Refs are open as a group; it's data, not code.
- **Unconfirmed**: C10 assumed Return submits a vertical `TextField`. The guard costs nothing if it doesn't.

## Real local models (2026-10-31)

- **A vision model on an opaque image**: `t11.py vision` hasn't had a clean run. The image reached gemma-4-e4b-it, which invented
  its reply, but that page was 77% transparent, so it proves nothing about reading. Retest with `label.png` when memory allows.
- **Transparent PNGs**: flatten them onto white before sending? A model may see black on black. Only worth doing if the retest
  bears that out.
- **`rate_task` with no subagent run**: qwen3-coder called it again and again after finishing, inventing task names. The error
  now says there's nothing to rate; the next step, if it comes back, is not to offer it until a subagent has run.
- **Small models wander off `read_file`**: asked to read a PDF, qwen3-coder once tried `web_fetch` on a parser's website.
  The sandbox's network setting stopped it at the approval.
- **The shell-scripts skill** had qwen3-coder write a script for a one-line `sleep`.

## Agent capabilities (2026-10-30)

- **A prompt typed during startup isn't sent**: typed before the terminal goes raw, it lands in the composer and Enter is lost,
  so it needs Enter again. Three attempts didn't move it (a poll at the reader's start, `FIONREAD` before raw, mapping the first
  read's newlines); read what actually arrives before trying a fourth.

- **Images to unknown endpoints (seen in U13's live check)**: a model behind `--endpoint NAME=URL` (or any endpoint
  whose model list doesn't say) is assumed to see images (`CLISession.acceptsImages`), so `read_file` on a screenshot
  sends an image to a text-only model and the turn fails. Ask LM Studio's `/api/v0/models` when the URL is one, or
  assume no until a profile says yes.
- **Browser checks and local models (U13)**: qwen3-coder-30b, told by the sandbox note and the skill to ask for
  localhost, tried 25 other ways to start a server instead. Worth an eval case once evals are back.
- **`/goal`, `/loop`, schedules (U16, built 2026-11-15)**: left: the app can't list or edit schedules except through
  `/schedule`; a schedule pins the command-line program's path when it was made (a rebuild elsewhere breaks it);
  the GitHub Action hasn't run on GitHub's runners.
- **Ctrl-B**, moving a running command to the background: `BashTool.run` waits on `Subprocess`; it needs to hand the process
  and its output to `BackgroundCommands` while it runs.
- **MCP**: OAuth login (U5). Prompts as slash commands and image results were built in U7 (2026-11-11).
- **`web_fetch`**: a host that changes its address between the check and the connection isn't covered.
- **MCP**: a server's exit can be noticed before its last stderr is read, so "Stopped." can lack the reason (seen once under
  load, `aServerThatExitsIsMarkedFailedUntilRestarted`; an old race in `MCPClient`, not from this batch).

## Worktrees and review (2026-10-30)

- **Files a worktree doesn't get**: ignored files (`.env`, a build) aren't in a new worktree. Codex has `.worktreeinclude`.
- **Chats of a removed worktree** stay in the sidebar with a blocker saying the folder is gone; there's no way to file them.
- **A review in the Git bases**: Review works on the snapshot scopes only.
- **Conflicts**: Merge undoes itself and shows git's message; there's no help resolving them.

## CLI live screen (2026-10-30)

- **Try it in Terminal.app and iTerm2**: only a small emulator has seen it. Flicker, `?2026`, wide characters and a resize
  while wrapped (the block's rows re-wrap, so a redraw can leave a row behind) need real eyes.
- **Images**: LM Studio models count as not taking images (the CLI doesn't read its model list for that); Ctrl-V is
  untested with a real clipboard.
- **Syntax highlighting**: done 2026-11-15 (U18), for the languages in `CodeHighlight`. (Word wrap and tables: done 2026-11-10.)
- **Dictation button** (U18): never pressed in a test, since it turns on the microphone. Try it once by hand.
- **A full-screen mode** on the same `Frame`, if the inline block turns out to flicker.

## App friction (2026-10-30)

- **No escalation card on a run the user stopped.** Esc on a run with an open todo list offers a stronger model ("it left
  2 todos unfinished"): the user stopped it, nothing went wrong. Seen on a mock; from before this batch.
- **A fork's permission mode.** `AppModel.forkSession(_:before:)` gets the session as it is in memory, where a mode set
  during the session isn't kept (`controller.permissionMode` is), so a fork starts on the default: the safer side, but
  a surprise. Pass the controller's.
- **Approvals of a cut-off run** come back only as the model's next request, not as the card that was waiting (U5's
  other half).
- **Next, in the comparison's order:** the CLI's interaction layer (C6), worktree sessions and write-capable background
  subagents (C2), inline review comments and a diff base in Changes, `web_fetch` and images in `read_file` (B8), hooks
  and MCP depth (D2, D3), onboarding (C8).

## Phase 3 (session 16, 2026-10-26)

- **Round 7's noted items** (FUNCTIONAL_TEST_RESULTS.md "Round 7"): R7-5 edits made by the user or another session
  during a run count as the run's (a rewind reverts them); R7-25 a `/review` the user asks for isn't checked against
  the spending limits; R7-32 older builds skip the new record kinds and read lower spending; R7-36 a call kurtkode
  writes counts as a step and a task call in run stats; R7-37 no total cap on a large git project's first snapshot.
- **A7's threshold** is a fifth of the context, which large-context hosted models never reach: try a token threshold,
  measured on the delegation scenarios (`kurtkode-eval --kk-delegation both`).
- **Open a changed file at its line** in the user's editor from the Changes tab (needs an editor setting).
- **Click through** the rewind dialog's three choices and the Changes tab's checkpoint list in the app (built and
  unit-tested; not tried by hand).

## Editors over ACP (U17 left, 2026-11-15)

- The client's `fs/read_text_file` / `fs/write_text_file` (unsaved buffers, edits through the editor) and `terminal/*`.
- `ask_user` through `elicitation/create`: Zed 1.28.1 advertises form and url elicitation (it isn't offered over ACP now, as in `-p`).
- The model as a session config option (a select), instead of only `-m`.
- `session/delete`; protocol v2 once it's stable.

## Plugins (U8 left, 2026-11-15)
- Marketplaces: `plugin add name@<marketplace repo>`, `plugin marketplace add|list` (relative, `url`, `git-subdir` sources pinned by `sha`).
- LSP servers (with U3b), output styles, `userConfig`, `bin/` on PATH, monitors, `` !`cmd` `` in commands, http/prompt/agent hooks.
- Hook events kurtkode lacks: PostToolUseFailure, PermissionRequest, UserPromptExpansion, StopFailure, SessionEnd.
- Maybe: read the plugins Claude Code itself installed (`~/.claude/plugins` + `enabledPlugins`).
