# Usability features: implementation plan

2026-11-09. This is the plan that follows USABILITY_RESEARCH.md. The goal is to close the usability gaps between
kurtkode and Claude Code, Codex, opencode and Antigravity, for coding and for research, without giving up what
kurtkode is for: cheap models first, every token priced.

Each item is **ready**, meaning the facts it needs are known, or **gated**, meaning a spec has to be read or an
experiment run first. For each gated item the gate is given.

**Built so far:** Phase 0 and U3a (see "Status"). No decision below has been made by the user.

## For the session picking this up

1. Read HANDOFF.md's newest "Start here" entries, then USABILITY_RESEARCH.md, then this file.
2. Ask the user the questions in "Decisions for the user" that block the item you are starting. Don't pick for them.
3. Work on a branch in a worktree (`git worktree add ~/git/kurtkode-usability -b usability`), one commit per item,
   and merge into local main when an item is done and tested. Main is not pushed; the public repository
   (`~/git/kurtkode-public`) is a separate filtered export and never receives this history.
4. After each item, add a row to "Status" at the bottom of this file: commit, what went in, what differs from the
   plan.
5. Start with Phase 0. It is small and it settles things later items assume.

## Principles for every item

- **The prompt cache comes first.** 1.2 of CACHING_PLAN.md made the tool list the same in every mode
  (`PermissionPolicy.offeredInEveryMode`). A new tool is a change to that list for every session, and a tool that
  appears mid-session is a cache miss. Each item says how it stays inside this rule. Check with
  `kurtkode cost cache` before and after.
- **Measure what claims to help.** U3, U14 and U15 are worth building only if they move pass rate or $/run on
  `kurtkode-eval`. Run the same set and model before and after, and record the numbers here.
- **Don't trim skills or tool descriptions for prompt size.** The user's standing decision.
- **Tests follow the repository's rules:**
  - unit tests (Swift Testing) on encoded requests, decoded results and pure logic;
  - live checks on local LM Studio models or recorded responses, not keyed APIs;
  - `CFFIXED_USER_HOME` for data, a separate bundle id for app preferences, `Endpoint|model` naming. Check that
    the isolation holds before relying on it;
  - no Keychain-touching tests.
- **Spending.** A paid step under $20 is mentioned and run. Anything that surprises stops and asks.
- **Outside content is untrusted.** Search results, fetched pages, MCP output and plugin files are data. Anything
  that brings in code from outside (plugins, MCP servers, hooks) needs per-item approval, as project `.mcp.json`
  servers and project hooks do today (`MCPApprovals`, `HookApprovals`).
- **Both front ends.** A feature isn't done until it works in the app and in the CLI, or the status row says which
  one is missing.

## Decisions for the user

| # | Question | Blocks | Recommendation |
|---|---|---|---|
| D1 | Which search backend for `web_search`? Brave, Exa and Tavily need a key and are paid per query; a search MCP server is the alternative | U1 | **Decided 2026-11-10 by the user:** one built-in keyed backend behind a small protocol, Brave first, key in `SecretVault`; provider-native search kept where the model has it |
| D2 | Which languages get diagnostics first? | U3 | **Decided 2026-11-14 by the user:** Python (pyright) and TypeScript (typescript-language-server). U3b stays gated on its eval |
| D3 | Plugin trust: approve a plugin once as a whole, or each hook and MCP server in it separately? | U8 | **Decided 2026-11-14 by the user:** once per plugin version, showing every hook command and MCP server it would add; re-ask when an update changes any of them |
| D4 | Does a research run have its own spending limit, separate from the session's? | U2 | **Decided 2026-11-10 by the user:** yes, its own limit, default $2 (Settings, and `--limit` per run), checked instead of the run limit; at the limit the searchers stop and the lead writes the report from what it has, marked as cut short. Session, day and project limits still apply |
| D5 | What limits `/goal`, `/loop` and scheduled runs: dollars, steps, wall time, or all three? | U16 | **Decided 2026-11-14 by the user:** a dollar limit is required to start one; step and wall-time limits are optional |
| D6 | Order. The plan's order is Phase 1 → 6. Research first (Phase 2) is the other sensible start | all | As written: per-edit feedback helps every coding session and feeds the escalation cascade |

## Phase 0: check the ground (ready, about half a day)

The inventory behind this plan was read from the code, not run. Settle these before building on them.

- **0.1 Read-only commands outside plan mode.** `Agent/Permissions.swift:138` uses `Self.readOnly(command)` for plan
  mode. Find out whether ask mode still prompts for `ls` or `git status`. If it does, auto-approving commands that
  `readOnly` accepts (Crush's behaviour) is a small item on its own: add it here as U0, with tests on
  `ShellSplit` for pipes, redirects, `$(…)` and `;`.
- **0.2 Which edit tool each model gets** (`edit_file`, `apply_patch`, or both), and whether the choice is per
  model. Aider's finding is that matching the edit format to the model is what makes weak models reliable. If
  kurtkode offers both to every model, note it; a per-model choice is an eval question, not part of this plan.
- **0.3 Claude Code hooks compatibility.** GAP_ANALYSIS.md (2026-10-25) said Claude Code hook files load but do
  nothing. `Hooks/Hooks.swift` now has eight events. Confirm that a `.claude/settings.json` hook block runs, since
  U8 depends on it.
- **0.4 The CLI in Terminal.app and iTerm2.** Already in TODO.md. Do it now: U11 and U17 change CLI rendering.
- **0.5 Baselines.** Record `kurtkode cost cache` and one `kurtkode-eval` run (Haiku, Go sets: $0.0300 a run,
  95.8% of input from cache on 2026-11-07) so later items have a before.

### Phase 0 results (2026-11-09, main 8cde997)

Runs used the debug CLI from 8cde997 against `spike/functest/pmock.py` (scripted replies, no model cost), with
`CFFIXED_USER_HOME` set to a scratch folder and `KURTKODE_NO_KEYCHAIN=1`. Isolation was checked first:
`kurtkode endpoint list` showed only This Mac.

**0.1 Ask mode still prompts for read-only commands. Yes.** `PermissionPolicy.isAllowedWithoutAsking`
(`Agent/Permissions.swift:134`) consults `readOnly` only in plan mode. In ask and acceptEdits mode, bash is allowed
only by a rule. Run: `-p` in ask mode with a mock that calls `ls`, then `git status`. Both came back
"Not run: The user can't approve actions in this run", which is the answer a call that needs approval gets. So
U0 is proposed below.

**0.2 Which edit tool each model gets.**
- Every model gets `edit_file` and `write_file`. `apply_patch` is added beside `edit_file`, never instead of it.
- The choice is per model:
  - The family table picks it (`ModelFamily.patchToolByDefault`, `Models/ModelProfile.swift:147`). It is on for ids
    containing `gpt-`, `codex` or `openai/o` (the GPT row) and `gpt-oss`. Every other family is off.
  - A model's `patchTool` in `profiles.json` overrides the table (`ModelProfile.swift:31`). Neither the app nor the
    CLI has a control for it.
  - The tool is added in `Agent/SessionRun.swift:439` for the app and CLI, and in `EvalKit/Runner.swift:211` for
    the eval. `Phase1Tests.swift:406` tests the table.
- **Subagents get the patch tool from the parent's model, not their own.** `subagentTools`
  (`Agent/Subagents.swift:442`) filters the parent's list. So a GPT subagent under a Claude session has no
  `apply_patch`, and a Haiku subagent under a GPT session has it. Whether that matters is an eval question, as the
  plan says for edit formats in general; it's not fixed here.

**0.3 A hook block in `.claude/settings.json` doesn't run.**
- Hooks are read only from `~/.kurtkode/settings.json` and `<project>/.kurtkode/settings.json`
  (`HookConfig.userFile` / `projectFile`, `Hooks/Hooks.swift:62`).
- Permission rules *are* read from `.claude/settings.json` and `.claude/settings.local.json`, user and project
  (`Agent/PermissionRules.swift:329`). So a Claude Code settings file applies only in part: its allow and deny
  rules work, and its hooks are silently ignored.
- **Run:** a PreToolUse block (`"matcher": "Bash"`, a command that touches a marker file and exits 2) went into
  `~/.claude/settings.json` and `<project>/.claude/settings.json`. Neither marker was written, and both bash calls
  went on to the permission check.
- **Control:** the same block, unchanged, in `~/.kurtkode/settings.json` ran on both calls, and the model got
  "A hook blocked this bash call: …".
- **So the format is compatible and only the file locations differ.** Matchers accept Claude Code's tool names
  (`Hooks.claudeNames`), exit 2 blocks, `hookSpecificOutput.permissionDecision` is read, and `CLAUDE_PROJECT_DIR`
  is set.
- **For U8:** add `.claude/settings.json` (and `settings.local.json`) as hook sources, with the project's files
  approved through `HookApprovals` as `.kurtkode`'s are.
- **Not checked:** which of Claude Code's events kurtkode lacks. An unknown event name is skipped without a note
  (`Hooks.swift:136`). The list of Claude Code's events is part of U8's reading.

**0.4 The CLI in Terminal.app and iTerm2.**
- **Method.** Each terminal opened a `.command` script. The script ran the CLI under a small pty relay
  (`spike/functest/cli/tdrive.py`, scenario `tdrive-scenario.json` for pmock) that passes output through unchanged and types scripted keys into the CLI, one step at a time;
  the terminals themselves were only screenshotted. Terminal.app 2.14 on macOS 15.7.9 (80×24); iTerm2 3.4.15
  (`~/Applications`).
- **The scenario, in ask mode:**
  - a Markdown reply with a heading, bold, a code span, bullets, CJK text and an emoji, a table, a code block and
    a long paragraph;
  - read and edit `calc.py` (the approval card with its diff);
  - a command that prints five lines over 2 s (the approval card and the live tail);
  - an `ask_user` picker;
  - a resize, Shift-Tab, a draft longer than a row, and Ctrl-C twice.
- **Works in both:**
  - colours, bold and dim;
  - CJK and emoji widths (the bullets and the text after them line up);
  - code blocks, the diff card, both approval cards and the "waiting for your answer" line;
  - the live command tail and its "… 5 lines in all" fold;
  - the picker's highlight (reverse video), ↓ and Enter, and a typed answer;
  - Shift-Tab to Accept Edits, and a draft that wraps inside the composer;
  - quitting with Ctrl-C twice: exit 130, with bracketed paste turned off and the cursor shown again. The shell
    prompt came back clean.
- **Resize (Terminal.app only).** The program asked the terminal to resize (`CSI 8 t`) from 80×24 to 60×20, then
  to 120×40. No rows were left behind either way, the status line was cut with "…" at 60 columns, and Terminal
  re-wrapped the scrollback itself.
- **What breaks or is rough:**
  1. **No word wrap** (fixed 2026-11-10, with 2; see "CLI word wrap and tables as built"). Long prose is written as one line and the terminal wraps it at the column, so words split
     ("dolor si|t amet", "read_f|ile"). This happens in both terminals, in replies, error lines and the composer.
  2. **Tables are shown as typed** (`| Col A | Col B |`, `|---|---|`). This is already in TODO.md.
  3. **Resize in iTerm2 is untested.** iTerm2 ignores a program's resize request by default. On this Mac a
     double-click on the title bar minimizes the window instead of zooming it, so it wasn't resized another way.
  4. **Flicker can't be judged from screenshots.** Terminal.app doesn't implement synchronized output (`?2026`);
     it ignored the sequences, with no stray characters. Whether iTerm2 3.4.15 honours them wasn't checked.
  5. **Not tried:** Esc during a run, Ctrl-O, a real paste, mouse selection, and light vs dark profiles (Terminal
     was a light profile, iTerm2 a dark one; both were readable).
  6. **Not CLI issues:** iTerm2 shows its bell icon on each approval card (the CLI rings the bell; this is
     intended), and the iTerm2 profile here closes the window when the program exits.

**0.5 Baselines.**
- **`kurtkode cost cache`** (the installed CLI, 2ac4bf8, on this Mac's real data):
  - 207 reply requests and 2,280,274 prompt tokens, 12% read from the cache;
  - misses: 3 from an expired cache (pause), 50,398 tokens, $0.0958; 16 server-side (unexplained), 53,842 tokens,
    $0.0546;
  - by the pause before a request: under 1 min, 145 requests, 13% read; 1–5 min, 8 requests, 22%; 5–60 min,
    10 requests, 0%; over 1 h, 3 requests, 0%;
  - cache lifetime, 41 requests: $0.1187 as recorded, $0.1182 if all 5-minute, $0.1701 if all 1-hour;
  - no session grew past 150k.
- **Using it as a before-and-after check:** the ledger changes only with real use, so it won't move between two
  builds by itself. For an item's cache check, compare the eval's "input read from cache" (`compare_runs.py`), and
  run `kurtkode cost cache` on an isolated home after a scripted session on each build.
- **Eval (Haiku, Go sets): not run, by the user's decision (2026-11-09: cost optimization is set aside for now).**
  This also sets aside U3a's before-and-after eval, so U3b's gate stays open until the user wants that eval.
  What it would have been: real5's command unchanged, as record `real6`, 11 tasks × 3 trials, about $1.00
  (33 runs at $0.030), after a release rebuild of `kurtkode-eval` (a Keychain dialog). Notes for when it runs:
  - A `responsedigger run` is going on now. `--max-cost` counts the whole OpenRouter key's usage, so that job's
    spending counts against the cap.
  - This run can also serve as U3a's "before", since main has changed only in documents since 048e750.

### U0 Read-only commands without asking (proposed by 0.1; built 2026-11-14)

**What.** In ask and acceptEdits mode, a bash call that `PermissionPolicy.readOnly` accepts runs without asking, as
in plan mode and as Crush does.

**Order of checks.** Hooks, deny and ask rules, the danger check and the repeat check still come first
(`AgentLoop.swift:1500–1550`). The approval record's decider is `.mode`, with the detail "read-only".

**Two things plan mode does that this must do too:**
- **Run in a sandbox that blocks writes, and in a clean shell.** Run these commands in `planSandbox` with
  `cleanShell` (`AgentLoop.swift:1305`). Outside plan mode the mode's own sandbox may allow writes, and the shell
  keeps variables that earlier commands exported (a `GIT_EXTERNAL_DIFF` or `PAGER` would make `git diff` run a
  program). Without both, `readOnly` would be the only guard.
- **Keep plan mode's exception.** When Read deny rules or withheld files exist, ask, because a command could read
  them (`AgentLoop.swift:1555`).

**Setting.** Proposed: on by default, with a switch in Settings → Sandbox and `--no-readonly-auto` in the CLI.
**Decided 2026-11-14 by the user:** on by default.

**Cache.** No tool or prompt prefix change. The mode note may say that read-only commands run unasked; that note
is a message, not part of the prefix.

**Tests.**
- `ShellSplit` and `readOnly` on pipes, `;`, `&&`, redirects to a file and to `/dev/null`, `$(…)`, backticks,
  `sh -c`, `git -c`, `find -exec`, `sed -i` and `xargs`.
- The decision in ask mode is allowed with decider `.mode`; it is refused when a deny rule or the danger check
  applies.
- The sandbox and clean shell are used.
- Live: the pmock scenario above, in ask mode, runs `ls` and `git status` unasked and still asks for `touch x`.

## Phase 1: feedback after edits

### U3a A check command after edits (ready, S)

**What.** A project setting, `checks`, maps file globs to a command (`"*.swift": "swift build 2>&1 | tail -20"`,
`"*.py": "ruff check {file}"`). After an edit tool succeeds on a matching file, kurtkode runs the command in the
sandbox and appends its output, trimmed, to the tool result when it fails. Aider's `--lint-cmd`.

**Where.** Settings in `<project>/.kurtkode/settings.json` beside hooks. The run goes after the edit tools return
(`Tools/WriteTools.swift`, `Tools/ApplyPatch.swift`), or in `AgentLoop` where PostToolUse hooks fire, whichever
keeps it out of the tools themselves. A project-scope check command is code from the repository: it needs the same
approval as a project hook.

**Cache.** No new tool, no prompt change. Only tool results grow.

**Limits.** A timeout (10 s default), an output cap, and at most one run per file per step. A check that fails
three times running on the same file stops being appended, with a note, so a broken linter can't loop the model.

**Tests.** Unit: glob matching, trimming, the three-failure cut-off, approval. Live on a local model: a seeded
syntax error is fixed in the next step.

**Done when** a failing check shows in the tool row in the app and the CLI, and the escalation logic
(`Agent/Escalation.swift`) can read "check failed after edit" as a grounded failure signal.

### U3b LSP diagnostics (gated, L)

**Gate.** U3a on the Go eval set with a cheap model: if a check command gives no gain in pass rate or $/run, LSP
won't either, and this item is dropped. If it does, build this for the languages in D2.
**Open (2026-11-09):** the eval was set aside with cost work, so this gate hasn't been run. Running it
needs a `kurtkode-eval` flag that gives a task checks.

**What.** A small LSP client (JSON-RPC over stdio: `initialize`, `didOpen`, `didChange`,
`publishDiagnostics`, shutdown), one server per language per workspace, started on the first edit of a matching
file. Errors (not warnings, by default) for the edited file are appended to the edit's tool result, as in U3a.

**Where.** New `AgentCore/Sources/AgentCore/LSP/`. The stdio plumbing in `MCP/MCPClient.swift` (`StdioTransport`)
is close to what LSP needs; LSP frames with `Content-Length` headers, so share the process handling, not the
framing. Servers are found on `PATH` through `LoginShell`, as MCP stdio servers are.

**Not in this item.** Go-to-definition, references and rename as model tools. They would add tools to the list;
decide after diagnostics are measured. Don't bundle Serena: it is GPL-3.0 like kurtkode, but it is a Python
application and a second process tree.

**Tests.** Unit: framing, diagnostic filtering, restart after a crash, the wait for diagnostics (bounded: 2 s,
then go on without). Live: sourcekit-lsp on a small Swift package.

## Phase 2: research

### U1 `web_search` for every model (ready after D1, M)

**What.** A `web_search` tool (query, optional domain filters, count) that returns title, URL, date and snippet.
Models with provider-native search keep it (`ChatRequest.webSearch`, `LLM/ChatTypes.swift:359`); the rest get this
tool.

**Where.** New `Tools/WebSearch.swift` beside `WebFetch.swift`, behind a `SearchBackend` protocol so a second
backend is one file. The key goes in `SecretVault`. Permissions as for `web_fetch`. Each query gets a cost entry
(`LLM/CostEntry.swift` already counts `webSearches`), so searches show in `kurtkode cost report`.

**Cache.** The tool must be in the list for every session or none. Decide once: offered whenever a backend is
configured. Turning the backend on or off between runs is then a known miss cause; name it in the cache ledger.

**Tests.** Unit: request encoding and result decoding from a recorded response; refusal with no backend; the cost
entry. No live keyed test in the suite.

### U2 Research mode (ready after U1 and D4, L)

**What.** `/research <question>` in the app and CLI, `kurtkode research` headless.

1. The lead model writes a short plan: sub-questions, and how many searchers (default cap 4; the known failure is
   50 subagents for a simple question).
2. Searchers run as `task` subagents on a cheap pool tier, each with `web_search`, `web_fetch` and `read_file`
   only. Each returns findings as claim, URL, quoted supporting passage.
3. The lead writes a report to a file in the project (`research/<date>-<slug>.md`): findings with numbered
   citations, then what was not found.
4. U2c checks the citations before the report is shown as done.

**Where.** `Agent/Subagents.swift` for the fan-out (parallel and background runs exist; `CacheWarmup` already
staggers a fan-out on one model). A built-in agent definition for the searcher and a built-in skill for the lead's
method are better than new loop code: try that first. The report file is the artifact; the app opens it beside the
chat.

**Cost.** Anthropic's own figure is about 15× a chat. The run shows a running total, and stops at the D4 limit
with what it has.

**Tests.** Unit: the searcher cap, the limit stop, report assembly from recorded subagent results. Live on a local
model with recorded search results.

### U2c Citation check (ready, M; can ship before U2 as `/check-citations <file>`)

**What.** For each cited URL in a report:

1. **Resolve**: fetch it. Dead or redirected-to-home is flagged. No model call.
2. **Find the quote**: look for the quoted passage in the fetched text, with whitespace and punctuation
   normalised. No model call.
3. **Judge support**, only where 2 fails: a one-off call to a cheap model with the claim and the page text
   (`ChatRequest.oneOff`, so no cache write).

The report gets a section listing each citation as verified, quote not found, unsupported, or unreachable.
Unsupported claims are marked in the text, not silently removed.

**Where.** New `Agent/Citations.swift`; reuses `Tools/WebFetch.swift` and its SSRF block.

**Tests.** Unit, all on recorded pages: quote matching, each verdict, a page that changes between fetches.

**Why first.** The measured failure of deep-research tools is 3–13% invented URLs. This is the part the
commercial tools do worst, and steps 1 and 2 cost nothing.

## Phase 3: MCP

**Gate for the phase.** Read the current MCP specification's authorization and tools sections first. The research
saw the 2026-07-28 revision only as a release candidate, and did not read the OAuth flow.

### U5 OAuth login (gated on the spec, M)

**What.** For an HTTP server that answers 401 with resource metadata: discovery, dynamic client registration where
offered, authorization code with PKCE in the user's browser, a loopback redirect, tokens in `SecretVault`,
refresh. `kurtkode mcp login <server>` and a button in the app's MCP settings.

**Where.** `MCP/HTTPTransport.swift`. `Endpoints/ChatGPTPlan.swift` already does a browser sign-in with a loopback
redirect; reuse its listener rather than writing a second one.

**Tests.** Unit against a local fake authorization server: discovery, PKCE, refresh, a revoked token. Then one
manual login to GitHub's hosted server.

### U6 Deferred MCP tools that keep the cache (ready, M)

**What.** Above a threshold of MCP schema size (start at 5k tokens), don't send MCP tool schemas. Send two fixed
tools instead: `mcp_search(query)` returns names, descriptions and schemas of matching tools as a tool result;
`mcp_call(server, tool, arguments)` calls one.

**Why this shape.** The tool list never changes, so a server that connects late or a search that "loads" tools
costs no cache miss. This also closes the open item 4.5 in HANDOFF.md (inline tool additions for late MCP servers)
without needing Anthropic-only API features.

**Where.** `MCP/MCPHub.swift` (`MCPTool` is the per-tool wrapper today). Permissions must still see the real server
and tool name, so `mcp_call` resolves to the same rule check an `MCPTool` call gets, and the `readOnly` hint still
counts in plan mode (`Permissions.swift:127`).

**Risk.** Weak models may call `mcp_call` with wrong arguments more often than a native tool. Measure on a local
model with one server of 20 or more tools; if failures rise, keep native schemas for servers under the threshold
and for models marked weak in `ModelProfile`.

**Tests.** Unit: the threshold, search ranking, permission resolution, argument validation against the schema
before the call.

### U7 Prompts as slash commands, image results, legacy SSE (ready, S each)

All three are in TODO.md already. MCP prompts appear as `/mcp__server__prompt` (`Commands/SlashCommands.swift`).
Image results go through the same path as `read_file` images (`LLM/Images.swift`). Legacy SSE only if a server the
user wants still needs it.

## Phase 4: plugins

### U8 Claude Code plugin compatibility (built 2026-11-15; see "U8 as built")

**Gate.** Read Claude Code's plugin and marketplace documentation and the manifests in
`anthropics/claude-plugins-official` and `obra/superpowers`. The research did not read the format. Write the
field list into this file before any code. Also needs 0.3 and D3.

**What.** A plugin is a directory that bundles things kurtkode already loads: skills, commands, agents, hooks and
MCP servers.

- `kurtkode plugin add <git url | path>`, `list`, `remove`, `update`; the same in the app's settings.
- Installed under `~/.kurtkode/plugins/<name>/`; nothing is run at install time.
- On first use, the approval sheet lists every hook command and MCP server the plugin adds (D3).
- A marketplace is a repository with an index of plugins; `kurtkode plugin marketplace add <url>` and a browse
  list. Second step, after single plugins work.

**Where.** Loaders exist for each part: `Agent/Skills.swift`, `Commands/SlashCommands.swift`,
`Agent/Subagents.swift` (agents), `Hooks/Hooks.swift`, `MCP/MCPConfig.swift`. The item is a manifest reader plus a
plugin root added to each loader's search path, with names prefixed by the plugin's to avoid collisions.

**Safety.** A plugin's text reaches the model as instructions, and its hooks run as the user. Before approval,
scan skill and command files for invisible Unicode (the Goose recipe attack) and show a warning. An update that
changes a hook or server asks again.

**Cache.** Installing a plugin changes the skill listing and so the system prompt: a miss once, at install. Fine.

**Done when** superpowers installs from its repository, its skills load through the skill router on a small local
model, and its hooks run only after approval.

#### U8: the format, as read (2026-11-15)

Sources:
- Claude Code's docs at code.claude.com/docs/en: plugins-reference, plugins/components, plugins/marketplace-reference, plugins/loading, plugins/security, hooks, skills, sub-agents and mcp.
- `anthropics/claude-plugins-official` at b5b01ac: 317 marketplace entries, 57 plugin folders in the repository.
- `obra/superpowers` at 22f0b46 (7.0.2).

"Used" means it appears in those two repositories.

**Layout.** A plugin is a folder. `.claude-plugin/plugin.json` is optional; without it, the name is the folder's (or the marketplace entry's). Each component has a default place at the plugin's root:

| Component | Default place | Used |
|---|---|---|
| Skills | `skills/<name>/SKILL.md`, or a single `SKILL.md` at the root | 21 plugins, 72 skills |
| Commands | `commands/**/*.md`; subfolders add `:` segments | 14 |
| Agents | `agents/**/*.md` | 10 |
| Hooks | `hooks/hooks.json` | 8 |
| MCP servers | `.mcp.json`, wrapped `{"mcpServers": {…}}` or flat `{name: {…}}` | 15 (6 wrapped, 9 flat) |
| LSP servers | `.lsp.json` | inline only, 12 |

`output-styles/`, `bin/` (put on the Bash PATH), `monitors/`, `themes/` and `workflows/` are in the docs; `bin/`, `output-styles/` and `monitors/` aren't used. A `CLAUDE.md` in a plugin isn't loaded. Paths may not leave the plugin's folder (no `..`, no symlinks out).

**plugin.json.** `name` is required when there's a manifest: kebab-case, no `:`, `@` or `/`. Unknown keys are ignored.
- Metadata: `version` (pins updates; 38 of 58 set it), `description`, `author {name, email?, url?}`, `homepage`, `repository`, `license`, `keywords`, `displayName`, `defaultEnabled`, `dependencies`.
- Component keys take paths that start with `./`:
  - `skills`: path or array. Adds to `skills/`.
  - `commands`: path, array, or a map of `name → {source | content, description, argumentHint, model, allowedTools}`. Replaces `commands/`.
  - `agents`: files. Replaces `agents/`.
  - `hooks`: path, inline event map, or an array of them. Merges with `hooks/hooks.json`.
  - `mcpServers`: path, inline map, array, or an `.mcpb` bundle. Merges; a later server of the same name wins.
  - `lspServers`, `outputStyles`, `userConfig` (options given at install; `CLAUDE_PLUGIN_OPTION_<KEY>` in hooks, `${user_config.KEY}` in configs), `channels`, `types`, `experimental`.
- **No plugin.json in either repository sets a component key.** Every plugin uses the default places. Used beyond metadata: `lspServers` 12, `userConfig` 1, `types` 1.

**Names.** Everything is prefixed with the manifest's name:
- skills `/<plugin>:<skill>` (a skill's front-matter `name` replaces only the last part)
- commands `/<plugin>:<file>[:<sub>]`
- agents `<plugin>:<name>`
- MCP servers `plugin:<plugin>:<server>`, so tools are `mcp__plugin_<plugin>_<server>__<tool>`

Superpowers refers to its own skills as `superpowers:<skill>`, 48 times in 21 files.

**Substitutions.** `${CLAUDE_PLUGIN_ROOT}` is the installed folder. `${CLAUDE_PLUGIN_DATA}` is a folder per plugin that survives updates. `${CLAUDE_PROJECT_DIR}` is the project.
- They are replaced in:
  - hook `command` (and `args`);
  - MCP `command`, `args`, `env`, `url`, `headers`;
  - the text of skills, commands and agents;
  - commands' `allowed-tools`.
- The first three are also exported to hooks and to stdio MCP servers, but not to the Bash tool.
- Skills also get `${CLAUDE_SKILL_DIR}`.
- In MCP configs, any `${VAR}` and `${VAR:-default}` is expanded too. Used: `TFE_TOKEN`, `GITHUB_PERSONAL_ACCESS_TOKEN` in a header, and `${FUSION_MCP_PORT:-27182}` in a URL.

**Hooks.** `hooks/hooks.json` is `{"description"?, "hooks": {Event: [{matcher?, hooks: [handler]}]}}`, the settings format inside a `"hooks"` key. A file that is only the event map fails to load. (`"modules"` beside it is the desktop app's UI mods; it's ignored here.)
- Claude Code has 33 events. Used: SessionStart 6, Stop 4, UserPromptSubmit 3, PostToolUse 3, PostToolUseFailure 2, PreToolUse 1, PermissionRequest 1, UserPromptExpansion 1, StopFailure 1.
- kurtkode has 8 events: PreToolUse, PostToolUse, UserPromptSubmit, Stop, SessionStart, SubagentStop, PreCompact, Notification.
- Matchers: empty or `*` matches everything; letters, digits, `_`, `-`, `|` and `,` give an exact list; anything else is a regular expression. SessionStart's matcher is the source (`startup|resume|clear|compact`).
- Handler types: `command`, `http`, `mcp_tool`, `prompt`, `agent`. Only `command` is used.
- Handler fields: `command`, `args` (exec form, no shell), `timeout` (seconds; default 600), `async`, `asyncRewake`, `shell` (`bash` or `powershell`), `if` (a permission rule such as `Bash(git push *)`; 4 used), `statusMessage`, `onFailure`.
- Shell form runs `sh -c`. Used commands: `"${CLAUDE_PLUGIN_ROOT}/hooks/x" arg`, `bash "…/x.sh"`, `python3 "…/x.py"`, `sh "…" || true`.
- The output contract is the one kurtkode already reads:
  - exit 2 blocks;
  - JSON `decision`/`reason`, `continue`/`stopReason`, `systemMessage`;
  - `hookSpecificOutput.permissionDecision` and `additionalContext`.
- **Superpowers' only hook:** SessionStart (`startup|clear|compact`) runs `"${CLAUDE_PLUGIN_ROOT}/hooks/run-hook.cmd" session-start`, a cmd/bash polyglot that runs `hooks/session-start`. That script prints `{"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": "<EXTREMELY_IMPORTANT>You have superpowers… using-superpowers' SKILL.md…"}}`. It prints that form only when `CLAUDE_PLUGIN_ROOT` is set in its environment; otherwise it prints a flat `additionalContext` form meant for other tools.

**Skills.** Front matter used:
- name 72, description 72;
- compatibility 17, version 13, allowed-tools 10, argument-hint 10, user-invocable 7, disable-model-invocation 2, disallowed-tools 2.

Superpowers uses only name and description. Its skills point to their own files by relative path (`references/x.md`, `../other-skill/scripts/y`) and tell the model to run scripts "by absolute path". It names Claude Code's tools generically ("the Skill tool", "subagent", `general-purpose`).

**Commands.** Front matter used: description 33, argument-hint 22, allowed-tools 14, arguments 13 (named: `$system`), disable-model-invocation 2.
- Text: `$ARGUMENTS` (12 files), `$1…` (2), named arguments (13), `` !`cmd` `` run before the model sees it (2 files), ```` ```! ```` blocks (1), `${CLAUDE_PLUGIN_ROOT}` (15).
- Not used: `@file` references.

**Agents.** Front matter used: name 37, description 37, model 29 (inherit 16, sonnet 10, opus 3), tools 28 (a comma string), color 22, effort 12, maxTurns 3. The docs say a plugin's agents ignore `permissionMode`, `hooks`, `mcpServers` and `initialPrompt`.

**Marketplaces.** `.claude-plugin/marketplace.json` has `name`, `owner {name, email?}` and `plugins[]`, plus optional `description`, `metadata.pluginRoot` and `renames`.
- Each entry has `name`, `source` and `description`, plus optional `version`, `category`, `tags`, `strict` and any plugin.json field. With `strict: false`, the entry is the manifest.
- Sources used:
  - a relative path `./plugins/x` (55);
  - `{"source": "url", url, sha, path?}` (163);
  - `{"source": "git-subdir", url, path, ref?, sha}` (98);
  - `{"source": "command", …}` (1).
- Sources documented but unused: `github`, `npm`, `archive`.
- Claude Code keeps installs in `~/.claude/plugins/cache/<marketplace>/<plugin>/<version>/` and turns them on with `enabledPlugins: {"name@marketplace": true}` in a settings file.
- A version is the manifest's `version`, else the entry's, else the commit's first 12 characters.

**Trust in Claude Code.** No consent prompt per plugin beyond a warning ("Plugins can run code on your computer…"). A project-scope plugin's MCP servers go through the project-server approval. Hooks and servers run as the user, outside any sandbox.

**Safety scan of both repositories.** Invisible Unicode appears in 3 files only (test fixtures and an emoji join); none in manifests, skills, commands, agents or hooks. No symlinks, no BOM, no CRLF.

#### U8 design (2026-11-15)

**v1 builds:**
- **Commands.** `kurtkode plugin add <git URL | owner/repo | path>`, `list`, `info`, `remove`, `update`, `enable`, `disable`, `approve`; and Settings → Plugins in the app.
  - A git source is cloned shallow (`owner/repo` means GitHub). A path is copied.
  - Nothing in the plugin runs at install.
  - A repository holding only a marketplace says so and lists its plugins; installing from it is v2.
- **Where things live.**
  - `~/.kurtkode/plugins/<name>/`: the copy.
  - `~/.kurtkode/plugins.json`: name, source, version, commit, enabled, when added.
  - `~/.kurtkode/plugin-data/<name>/`: `CLAUDE_PLUGIN_DATA`.
  - Plugins are the user's: they apply in every project.
- **Components.**
  - Skills, commands, agents, hooks and MCP servers, from the default places and the manifest's component keys, with Claude Code's add, replace and merge rules and its `plugin:` names.
  - The skill tool takes `superpowers:brainstorming`, and a bare `brainstorming` when only one skill has that name.
  - Commands get named `arguments`. `` !`cmd` `` isn't run; it's left as written, as unknown syntax is now.
- **Substitutions.**
  - `${CLAUDE_PLUGIN_ROOT}`, `${CLAUDE_PLUGIN_DATA}` and `${CLAUDE_PROJECT_DIR}` wherever Claude Code replaces them.
  - `${CLAUDE_SKILL_DIR}` in every skill's text, not only plugins'.
  - Other `${VAR}` in an approved plugin's MCP config, which the approval names.
  - Hooks and stdio servers get `CLAUDE_PLUGIN_ROOT`, `CLAUDE_PLUGIN_DATA` and `CLAUDE_PROJECT_DIR` in their environment.
- **Hooks.**
  - Plugin hooks run like the user's: `zsh -lc`, the event on stdin, the same output contract.
  - `command` handlers only. `timeout` is honoured. `async` hooks are waited for like the others. A handler with `if` runs only when kurtkode's permission-rule matcher says the call matches.
  - Events and handler types kurtkode doesn't have are skipped, and `plugin info` lists them.
- **Approval (D3).** A plugin's hooks and MCP servers need the user's approval of the whole plugin, shown as one list: every hook command with its event and every server with its command or URL, environment and headers. Its skills, commands and agents load without it: they are text the user chose to install, though the scan below warns about them.
  - The approval covers a fingerprint of those hooks and servers, recorded with the version. An update that changes none of them keeps it; one that changes any asks again.
  - It's asked for at `plugin add` and `plugin update` in a terminal, by `plugin approve`, or with Settings → Plugins → Approve.
  - Until then, a session says once which plugin's hooks and servers are waiting.
- **Scan.** At add and update, skill, command, agent and hook files are checked for invisible Unicode (zero-width, bidi controls, tag characters). Hits are shown with file and line, and `plugin list` keeps the warning.
- **Check 0.3's leftover.** Hooks are also read from `~/.claude/settings.json` (trusted, as `~/.kurtkode`'s), and from a project's `.claude/settings.json` and `.claude/settings.local.json`, approved through `HookApprovals` like `.kurtkode/settings.json`.
- **Cache.** Adding, removing, turning on or off, or updating a plugin changes the skill listing and the agent list: one prompt-cache miss, at that moment. Nothing changes per turn.

**Later (v2 and beyond):**
- Marketplaces: `plugin add name@<marketplace repo>` and `plugin marketplace add|list`, with relative, `url` and `git-subdir` sources pinned by `sha`.
- LSP servers (with U3b).
- Output styles, `userConfig`, `bin/`, monitors, `` !`cmd` ``, and http, prompt and agent hooks.
- Hook events kurtkode lacks (PostToolUseFailure, PermissionRequest, UserPromptExpansion, StopFailure, SessionEnd).
- Reading the plugins Claude Code itself installed (`~/.claude/plugins` + `enabledPlugins`).

### U9 First-class recommended set (built 2026-11-17; see "U9 as built")

A short "Recommended" list in settings, each added with one click and nothing bundled: Context7, GitHub (needs
U5), superpowers, spec-kit. Don't ship a default MCP set.

#### U9: what each one is, read 2026-11-17

- **Context7** (upstash/context7). Its Claude Code plugin (`plugins/claude/context7`) holds only a `.mcp.json`: one
  remote server, `https://mcp.context7.com/mcp`. An API key is optional ("recommended" for higher rate limits) and
  goes as `Authorization: Bearer …`, which is what Settings → MCP → Set Token… sends. So kurtkode adds the server, not
  the plugin. The repo's `.claude-plugin/marketplace.json` is a marketplace, which U8 doesn't read.
- **GitHub** (github/github-mcp-server). The hosted server `https://api.githubcopilot.com/mcp/`. Its sign-in has no
  self-registration (U5): the user registers an OAuth app and gives its client id and callback port, or sets a
  personal access token with Set Token….
- **superpowers** (obra/superpowers). A Claude Code plugin, already tested with U8 (`plugin add obra/superpowers`).
- **spec-kit** (github/spec-kit, 1.4.2 on PyPI). Not a plugin: a Python command, `specify`, that writes into one
  project: `.specify/` (templates, scripts, a constitution) and, for the `claude` integration, skills in
  `.claude/skills/speckit-<command>/SKILL.md`, which kurtkode already reads. Its documented way for an existing
  folder is `specify init --here --force --non-interactive --integration claude`; `--ignore-agent-tools` skips the
  check that Claude Code is installed. It needs `uv` (`uvx`) and Python 3.11+.

#### U9: the design

- **Catalog.** `AgentCore/Plugins/Recommended.swift`: four entries, fixed in the code (nothing fetched to build the
  list), each one of three kinds:
  - an **MCP server** written into the user's own `~/.kurtkode/mcp.json` (Context7, GitHub). The file's other
    content is kept; a file that isn't valid JSON isn't touched; a different server with the same name is an
    error, the same URL is "added already". Like any of the user's servers, it starts with the next chat (the app
    reloads its running projects).
  - a **plugin**, through U8's `Plugins.add` (superpowers). Its hook still waits for approval (D3): the CLI asks as
    `plugin add` does, the app shows Review and Approve… on the plugin's row.
  - a **project setup**, run in one project folder (spec-kit): `uvx --from specify-cli==1.4.2 specify init --here
    --force --non-interactive --ignore-agent-tools --integration claude --script sh`. The version is pinned, so the
    one click runs a known release, not whatever is newest. Before it runs, the command and the folder are shown and
    confirmed: it downloads and runs third-party code that writes into the project. Without `uvx` on the login
    shell's PATH, it says so and links uv's install page.
- **State.** Each row says whether it's there: the server's name in the user's file; the plugin installed; for
  spec-kit, `.specify/` and `.claude/skills/speckit-specify/` in the chosen project.
- **What next.** Each entry carries one line for after the add: Context7, an optional key with Set Token…; GitHub,
  Sign In… with a registered app or Set Token… with a token; superpowers, approve its hook; spec-kit, start with
  `/speckit-specify`.
- **CLI.** `kurtkode recommended` (list, with state) and `kurtkode recommended add NAME [--yes]`; for GitHub
  `--client-id ID --callback-port N`; for spec-kit the current folder, and `--yes` skips the confirmation.
- **App.** A "Recommended" section at the top of Settings → Plugins, one row each with Add (or "Added"). GitHub's
  Add opens a small sheet for an optional client id and callback port; spec-kit's asks for the project (the chats'
  projects, or a folder) and confirms the command.
- **Not in this item.** Removing (the MCP tab's Edit My Servers… and the plugin's Remove already do it), updating
  spec-kit, and fetching the list from anywhere.
- **Cache.** Nothing here changes a running chat's tool list: servers and plugins load when a chat starts, as
  before.
- **Tests.** Unit: the catalog, writing the user's MCP file (kept content, invalid file, name clash, same URL),
  state, the spec-kit command and the missing-`uvx` message, the CLI's list and add with a stand-in plugin source and
  a stand-in `uvx`. Live: in drive.py's home, add each from the CLI, and from the app's Settings; Context7's tools
  used by a local model in a chat; GitHub up to the sign-in it asks for; superpowers' approval; spec-kit's skills in
  a scratch project, used by a local model.

## Phase 5: review

### U10 Per-hunk accept and reject (ready, M)

**What.** In the app's Changes tab, each hunk has keep and revert. Reverting a hunk applies its reverse to the
working file. CLI: `/diff` gains a hunk picker, or leave it to the app and say so.

**Where.** `Tools/Diff.swift` for hunks; `Session/Snapshots.swift` and `Rewind.swift` for the snapshot scopes the
Changes tab works on. Mind R7-5 in TODO.md: edits the user makes during a run are counted as the run's.

**Tests.** Unit: reverse-apply on first, last and adjacent hunks, on a file changed since the snapshot (refuse),
on CRLF and no-trailing-newline files.

### U11 Review on git bases (ready, M)

Already in TODO.md: Review works on snapshot scopes only. Let `/review` and the Changes tab take uncommitted
changes, a commit, or a base branch (Codex's `/review`), without touching the tree. `Git/GitRepo.swift`,
`Agent/Review.swift` (`ReviewInput`).

### U12 Comments on the plan (ready, M)

**What.** `present_plan` (`Agent/Plan.swift`) shows a plan to approve or reject. Add line comments on the plan, as
the diff view has for code, sent back as one message; the model revises and presents again. The approved plan is
also written to a file in the project so the user can edit it directly (Pi's argument for plan-as-file).

**Where.** `PlanProposal` and `PlanDecision` in `Agent/Plan.swift` (a new decision case carrying comments); the
app's plan card; the CLI's plan prompt takes free-text feedback if it doesn't already.

## Phase 6: later, each on its own

### U13 Browser verification as a skill (built 2026-11-15; see "U13 as built")

A built-in skill that drives a browser through a CLI (Playwright's CLI, or Chrome DevTools') in the sandbox,
saves screenshots, and reads them back with `read_file`. No MCP server and no new tool. Needs the sandbox to allow
the browser process and localhost; work out the seatbelt profile first, since that is the real effort. First
confirm a vision model reads a real screenshot correctly (open in HANDOFF.md).

### U14 Handoff instead of compaction (gated, M; gate failed 2026-11-16, see "U14 gate eval")

**Gate.** An eval on a long-investigation task: compaction (`Agent/Context.swift`, `Compactor`) against a handoff
at the same point, on pass rate and $/run. A handoff starts a new session, so it gives up the cached history;
compaction gives it up too. If handoff isn't better on either measure, record that and stop.

#### U14: the gate's design (2026-11-15)

- **What's compared.** Two ways of continuing at the moment the loop would compact (`AgentLoop.compact`, the same
  threshold in both: 70% of the window less the output reserve):
  - **summary**, as today: a structured summary goes into the system prompt, and the recent messages (up to a fifth
    of the window) are kept verbatim;
  - **handoff**, as Amp does it, automated for the eval: the model writes a handoff (Goal, State, Facts, Files, Next
    step), and nothing of the conversation is kept. The next prompt is the system prompt with the handoff, then one
    user message: "continue from the handoff", followed by the files it names, read fresh from disk (a fifth of the
    window at most).

  There's no user edit in the eval; that belongs to `/handoff`, built only if the gate passes.
- **Switch.** `ContextBudget.style` (`.summary` or `.handoff`), set in the eval by `kurtkode-eval --context-style`,
  and part of the run's config fingerprint. The default stays `.summary`, so nothing else changes.
- **Tasks.** The real-set tasks whose stored runs compacted most at a 32k context:
  - `kkq01`, `kkq02`, `kkq03`: lookups in kurtkode's own repository, with regex-checked answers;
  - `kk03`: a multi-file edit with hidden tests;
  - `rd04`, `rdh02`: long fixes that often hit the step limit.
- **Model.** qwen3-coder-30b on LM Studio at 32k, the one already loaded (`--no-load`), so the eval costs no money.
  Local runs have no dollars. In place of $/run, the eval reports the prompt tokens processed, the wall time and the
  steps; those are what a paid model's bill would follow.
- **Size.** First a pilot: one task, both arms, one trial, to see that handoffs happen and how long a run takes. Then
  the eval's size is set from the pilot's times.
- **Decision.** Handoff passes the gate if it's better on pass rate, or equal on pass rate and clearly lower on
  prompt tokens. Otherwise, record the numbers here and stop.

#### U14 pilot (2026-11-15)

kkq02 ("when does automatic escalation happen", regex-checked facts), qwen3-coder-30b at 32k, one trial each
(`eval-results/runs/u14p-summary`, `u14p-handoff`; commit 3e600a4):

| arm | passed | score | steps | stop | compactions | prompt tokens | wall time |
|---|---|---|---|---|---|---|---|
| summary | no | 0.5 | 35 | completed | 4 | 428,501 | 546 s |
| handoff | no | 0 | 60 | step limit | 9 | 899,361 | 1,248 s |

After each handoff, the run read the same files again: SessionRun.swift 11 times and ChatView.swift 9 times, against
at most 5 rereads of any file under summary. It handed off every 6 or 7 steps and never wrote an answer. One trial
each is noise; the rereading isn't.

#### U14 gate eval (2026-11-16): handoff fails, stop

kkq01, kkq02 and kk03, two trials per arm, qwen3-coder-30b at 32k (`eval-results/runs/u14-summary`, `u14-handoff`;
logs in `eval-results/u14/gate-*.log`; build 8e97c24). (kkq03, rd04 and rdh02 were left out to keep it to an
afternoon.) No run passed in either arm, so pass rate is 0 against 0; the scores and costs:

| arm | mean score | answered | steps | compactions | prompt tokens | wall time |
|---|---|---|---|---|---|---|
| summary | 0.57 | 3 of 6 | 263 | 20 | 3.56 M | 59 min |
| handoff | 0.17 | 0 of 6 | 331 | 67 | 5.68 M | 149 min |

By task (score, two trials each):
- kkq01: summary 0.92 and 0 (one answered); handoff 0 and 0, both at the step limit.
- kkq02: summary 0.83 and 0.67, both answered in about 20 steps; handoff 0 and 0, both at the step limit with 13–14
  handoffs.
- kk03: 0.5 in all four runs (the half point is "existing tests kept, nothing outside the task changed"; the hidden
  tests failed in every run). Summary hit the step limit after editing 3 files; handoff hit the 30-minute wall
  limit without editing any.

The pilot's pattern held in every handoff run. After a handoff the model went back to the files it had already read:
AgentLoop.swift 25 and 30 times in kk03, SessionRun.swift 18 and 25 times in kkq02, main.swift 9 and 11 times in
kkq01. The rereads fill the window again within a few steps, so the run hands off again (8–14 times a run, against
1–6 compactions under summary) and never reaches an answer or an edit. The handoff note lists files but not what was
learned from them closely enough for the model to trust it; the recent messages that summary keeps verbatim are what
carry a run across.

**Decision, by the gate's rule:** handoff isn't better on pass rate (both 0) and costs 60% more prompt tokens, so it
fails. `/handoff` isn't built. The switch (`ContextBudget.style`, `kurtkode-eval --context-style`) stays as an eval
option; the default is unchanged. A later try would need a different handoff (keeping the last few messages, or
facts with file:line rather than files to reread), and a model stronger than qwen3-coder-30b to judge it on.

**What.** `/handoff [goal]`: the model drafts a goal and a list of files and facts to carry; the user edits it;
a new session starts from that, linked to the old one. `Session/Fork.swift` is the nearest existing code.

### U15 Repo map (gated, M–L)

**Gate.** A probe before any tree-sitter work: generate a symbol map with `ctags` or ripgrep patterns for one
eval repository, put it in the first user message, and compare pass rate, steps and $/run on a local model and on
Haiku. Build the real thing (tree-sitter, ranked, fitted to a token budget) only if the probe pays.

**Cache.** The map must be fixed for the session, or change only at compaction; a map that updates each turn
breaks the cache prefix.

### U16 `/goal`, `/loop` and scheduled runs (built 2026-11-15; see "U16 as built")

`Agent/Spending.swift` has limits. A looping or scheduled run requires one to start (D5), shows it in the status
line, and stops with a notification when it is reached. Scheduling on macOS is a launchd agent that runs
`kurtkode -p`; write the plist from a `kurtkode schedule` command. A GitHub Action is a thin wrapper around `-p`
with `--output json` and belongs in the public repository.

### U17 Editor integration through ACP (built 2026-11-15; see "U17 as built")

**Gate.** Read the ACP specification (github.com/agentclientprotocol/agent-client-protocol) and check Zed's client
against a toy agent. The research did not read the spec. Then `kurtkode acp`: the agent loop behind ACP's JSON-RPC
over stdio, with permission requests and diffs mapped to the protocol's.

#### U17: the spec, as read (2026-11-15)

Read from agentclientprotocol/agent-client-protocol at 13b7658 (v1.18.0, 2026-11-14): `docs/protocol/v1/*` and
`schema/v1/schema.json`. v1 is the stable protocol; v2 is still marked unstable, so kurtkode speaks v1
(`protocolVersion: 1`).

- **Transport.** JSON-RPC 2.0 on stdio, one message per line, no batches. Nothing but ACP on stdout; logs go to stderr.
- **Agent methods.** Required: `initialize`, `session/new`, `session/prompt`, `session/cancel` (a notification). By
  capability: `session/load` (replays the whole conversation as `session/update`s before answering), `session/resume`
  (no replay), `session/close`, `session/list` (cwd filter, opaque cursor), `session/set_mode`, `authenticate`.
- **Client methods.** `session/request_permission` (required of clients): a `toolCall` and options of kind
  `allow_once | allow_always | reject_once | reject_always`; the answer is `selected` with an option id, or `cancelled`.
  The agent owns remembered decisions and names their scope in the option's name. Optional: `fs/read_text_file`,
  `fs/write_text_file`, `terminal/*`, `elicitation/create`.
- **Updates.** `agent_message_chunk`, `agent_thought_chunk`, `user_message_chunk` (replay), `tool_call` and
  `tool_call_update` (id, title, name, kind, status `pending | in_progress | completed | failed`, content, locations,
  rawInput, rawOutput), `plan` (the whole list each time), `available_commands_update`, `current_mode_update`,
  `session_info_update`, `usage_update` (used, size, cost). `notice` and the compaction updates only when the client
  says it takes them.
- **Tool call content.** Text blocks, `diff` (`path`, `oldText` (null: a new file), `newText`, whole texts), or a
  client terminal's id.
- **Stop reasons.** `end_turn`, `max_tokens`, `max_turn_requests`, `refusal`, `cancelled`. After `session/cancel` the
  agent answers the prompt with `cancelled`, never an error.
- **Prompt content.** Text and `resource_link` always; `image`, `audio`, `resource` (embedded text) by the agent's
  `promptCapabilities`.
- **Slash commands.** Only advertised; they come back as the prompt's text (`/name args`).
- **Errors.** -32601 unknown method, -32602 bad params, -32002 unknown session (with `data.sessionId`), -32600 before
  `initialize`.
- **Client MCP servers.** `session/new` carries the editor's servers: stdio always, http and sse by capability. Their
  `env` and `headers` are credentials: not to be logged, echoed or stored.

Zed (1.28.1, installed for this check) runs one: `agent_servers` in `~/.config/zed/settings.json`, an entry with
`"type": "custom"`, `command`, `args` and `env`. `dev: open acp logs` shows the traffic. The toy agent the gate asks
for (`spike/acp/toy_agent.py`, every update kind above, logging what Zed sends) was written, but driving Zed was
declined (Kurt, 2026-11-15). The Zed check is Kurt's, by hand, with `KURTKODE_ACP_LOG` recording the traffic.

#### U17 design (2026-11-15)

`kurtkode acp [options]` runs the ACP agent on stdio. It takes the CLI's options (`-m`, `--mode`, `--max-steps`,
`--no-mcp`, `--sandbox` …), which apply to every session it opens. Zed's entry is `"command": "kurtkode", "args":
["acp", "-m", "lmstudio:qwen/qwen3-coder-30b"]`.

- **Shape.** One process, many sessions. Each ACP session is a `CLISession` for its `cwd`: the same loop, tools,
  sandbox, session file, MCP and hooks as the CLI. The app lists these sessions as it lists the CLI's.
- **stdout.** At start, fd 1 is moved to a private descriptor for ACP alone, and fd 1 becomes stderr. A stray print
  anywhere can't corrupt the stream. fd 0 is moved too, and becomes /dev/null, so a command the agent runs can't read
  the client's messages.
- **Capabilities.**
  - `loadSession`; `sessionCapabilities` `list`, `resume`, `close`.
  - Prompts: `image`, `embeddedContext`.
  - MCP: `http` (no `sse`: kurtkode has no legacy SSE, see U7).
  - `authMethods: []`: keys come from kurtkode's own settings.
- **Turns.** `session/prompt` runs `CLISession.send` in a task:
  - streamed text and reasoning become `agent_message_chunk` and `agent_thought_chunk`, as deltas;
  - each call in a reply becomes a `tool_call` (pending), `toolStarted` makes it `in_progress`, and `toolFinished`
    makes it `completed` or `failed` with its text;
  - the title is the CLI's one-line summary; `kind` comes from the tool (read, edit, delete, search, execute, fetch,
    think, switch_mode, other), `locations` from its path argument, `rawInput` from its arguments;
  - an edit gets a `diff` with the file's whole old and new text: read before it runs, and after;
  - `todo_write` also sends a `plan`;
  - `modeChanged` becomes `current_mode_update`;
  - context and cost become `usage_update`;
  - hook notices become `notice` when the client takes them, else part of the reply.
- **Stop reasons.** completed, denied, costLimit and turnStopped give `end_turn`; stepLimit gives
  `max_turn_requests`; truncated gives `max_tokens`; cancelled gives `cancelled`. A failure before the run (the
  session is busy elsewhere, a hook blocked the message) is a JSON-RPC error with kurtkode's message.
- **Cancel.** `session/cancel` cancels the turn's task, as Ctrl-C does; the prompt answers `cancelled`.
- **Permissions.** kurtkode's `approve` becomes `session/request_permission` on the call's id:
  - the options are Allow once; "Always allow …", named by the suggested rule's own words (`AllowRule.displayName`),
    when there is one; and Reject;
  - the request carries the call's diff, or its command and folder;
  - reject is a deny without feedback (the run stops for the user, as in the CLI); `cancelled` is the same;
  - an outcome kurtkode doesn't know is a reject.
- **Plan mode.** `present_plan` becomes a `switch_mode` permission request showing the plan, with three options:
  approve in Accept Edits, approve in Full Auto, reject. An editor has no field for revision notes; the user says
  what to change in the next message.
- **`ask_user`.** Not offered, as in `-p`, so the tool list is the same for every ACP session (the cache rule). Its
  ACP counterpart, `elicitation`, waits for clients that take it.
- **What waits for approval** (a plugin's hooks and servers, a project's MCP servers, hooks and allow rules):
  - before a session's first prompt, each is asked about with `request_permission`, on a call of its own (kind
    `execute`, its commands listed);
  - "Allow" saves the approval as the CLI's yes does; anything else skips it for this session;
  - asked before the first message, so the session's tool list is fixed from the start.
- **Editor MCP servers.** These are the ones `session/new` sends: stdio, or http with headers. They join the session's
  servers as a new scope, `.client`, trusted like the user's own file (the user configured them in the editor). They
  are named as sent, and the user's and project's servers come first on a clash. Their env and header values are
  never logged.
- **Slash commands.** Advertised after `session/new` and `session/load`:
  - custom commands, plugins' commands and MCP prompts;
  - built-ins that answer in text: `compact`, `context`, `skills`, `memory`, `agents`, `good`, `bad`, `rename`;
  - built-ins that send a message: `init`, `research`, `retry`;
  - any other built-in answers that it's in the CLI and the app only.
- **Modes.** `ask`, `acceptEdits`, `plan` and `fullAuto` as ACP modes; `session/set_mode` sets the session's mode.
- **Load and list.**
  - `session/list`: this project's sessions from the store, newest first, 100 a page.
  - `session/load` replays the conversation: user messages (without kurtkode's own notes), replies with their
    reasoning, and tool calls with their results, as completed calls.
  - `session/resume` is the same without the replay.
- **Log.** `KURTKODE_ACP_LOG=FILE` appends every message in and out, as JSON lines, with env and header values
  blanked. It's for the Zed check and for bug reports.
- **Not in this step.**
  - The client's `fs/*` (unsaved buffers) and `terminal/*`: kurtkode's tools read and write the disk and run in its
    sandbox, and Zed reloads changed files.
  - `elicitation`; model choice as a config option (the model is `-m`); `authenticate`; `session/delete`; v2.

### U18 Small items (built 2026-11-15; see "U18 as built")

- Notebook editing: a `notebook_edit` tool, or cell-aware `read_file` plus `edit_file` on the JSON. Adds a tool:
  bundle the change with U1 so the list changes once.
- CLI syntax highlighting in code blocks (TODO.md). Tables: done 2026-11-10, see "CLI word wrap and tables as built".
- Optional auto-commit per run with a configurable trailer; off by default.
- Voice dictation in the app (macOS speech recognition). Last.

## Not in this plan, on purpose

- A bundled set of MCP servers (context cost; see the research's MCP section).
- Memory-bank files and more modes (no evidence of value).
- Cloud agents and phone hand-off (against the local, pay-as-you-go design).
- A server-side auto-permission classifier. A local-model guardian is an idea for COST_IDEAS.md, not this plan.
- LSP navigation tools, until U3b's diagnostics are measured.

## Order and size

| Phase | Items | Size | Needs |
|---|---|---|---|
| 0 | 0.1–0.5 | half a day | — |
| 1 | U3a, then U3b | S, then L | D2 for U3b; U3a's eval result |
| 2 | U2c, U1, U2 | M, M, L | D1, D4 |
| 3 | U6, U7, U5 | M, S, M | the MCP spec read |
| 4 | U8, U9 | L, S | the plugin format read; 0.3; D3; U5 and U6 for U9 |
| 5 | U10, U11, U12 | M each | — |
| 6 | U13–U18 | varies | per item |

S = under a day, M = a few days, L = a week or more. Phases 1, 2, 3 and 5 don't depend on each other. U1 and U18's
notebook tool both change the tool list; land them together.

## Status

Add a row per item as it lands.

| Item | Commit | What went in | Differs from the plan / not done |
|---|---|---|---|
| Phase 0 | 63b57ea | Checks 0.1–0.4 and the cost-cache baseline, in "Phase 0 results"; U0 proposed; `spike/functest/cli/tdrive.py` | 0.5's eval not run (the user's decision: cost optimization set aside) |
| U3a | bcd6134 | See "U3a as built" below | No eval before and after (set aside with cost work), so U3b's gate is open; the eval harness can't set checks yet |
| U2c | 41c8c36 | See "U2c as built" below | The judge is the session's model (or `-m`), not a cheap model: cost work is set aside. Verdict labels are finer than the plan's four |
| U10 | c812adf | See "U10 as built" below | Revert by part was already built (C1); this adds Keep, the CLI, the edge-case tests and a CRLF fix |
| U11 | fbefa2b | See "U11 as built" below | The Changes tab can't pick a commit; `/review commit REF` does that |
| U12 | f2f7eba | See "U12 as built" below | Comments go back through the existing `.revise`, formatted in one place, not a new decision case |
| U1 | fe1906e | See "U1 as built" below | No live Brave key was used: the tests and the live run used a stand-in for Brave's API. App Settings doesn't show a key that comes from `BRAVE_API_KEY` |
| CLI wrap, tables | dc511ce | Phase 0's findings 1 and 2; see "CLI word wrap and tables as built" below | Syntax highlighting came with U18. Resize in a real iTerm2 window still untested; resizing is covered in the pty scenario |
| U2 | 2d1f179 | See "U2 as built" below | Searchers on the session's model, not a cheap tier; the method in the message, not a skill; searches allowed without asking in a research run. No real Brave key used |
| U6 | 8e35119 | See "U6 as built" below | No weak-model flag (not needed once the note listed argument names); the resource tools still change the tool list; plan mode's read-only MCP tools now ask instead of being refused (a fix) |
| U7 | a34989e | See "U7 as built" below | Legacy SSE not built (no server needs it yet); a prompt's messages are joined into one message |
| U5 | 0b06df7 | See "U5 as built" below | GitHub's hosted server needs an OAuth app the user registers (no self-registration); Kurt's sign-in worked 2026-11-14. Client ID Metadata Documents not built (kurtkode has no https page for one) |
| U13 | 8a62379 | See "U13 as built" below | No Playwright: a stdlib script drives installed Chrome over the DevTools protocol on a pipe. Localhost is a new sandbox setting, off by default. A local model (qwen3-coder-30b) still tries other ways to start a server when localhost is off |
| U16 | 5da33bf | See "U16 as built" below | The limits live in `RepeatRun`, not `Spending.swift` (that's the report); the CostMeter carries a goal's dollars as the run limit. The GitHub Action is in `github-action/`, for the next public export, untested on GitHub's runners. Schedules go through the command-line program, so the app's `/schedule` needs it installed |
| U18 | 71d7e7c | See "U18 as built" below | Notebooks through `read_file` and `edit_file`, no new tool, so the tool list doesn't change. Dictation is macOS's own, started from a button: no speech code of ours, and the button wasn't pressed in testing, since it turns on the microphone |
| U8 | 8737925 | See "U8 as built" below | Single plugins only: marketplaces, LSP servers, output styles, userConfig, bin/ and http/prompt/agent hooks are later steps. Hook events kurtkode lacks are skipped and named. Also takes hooks from Claude Code's settings files (check 0.3) |
| U17 | 6898bfa | See "U17 as built" below | ACP v1 only (v2 is unstable). Kurtkode's own tools act on the disk and its sandbox, not the editor's fs/terminal. ask_user isn't offered (Zed does take elicitation: a follow-up). Zed checked by Kurt by hand: edit, allow, reject, a command, all fine. The app wasn't opened (nothing new there) |
| U14 | 3e600a4 | Gate only: `ContextBudget.style` and `kurtkode-eval --context-style`; see "U14 gate eval" | Gate failed (handoff 0.17 mean score against 0.57, 60% more prompt tokens, no run passed in either arm); `/handoff` not built. Local model only (no $/run); 3 of the 6 planned tasks |
| U9 | 6829a77 | See "U9 as built" below | spec-kit's sheet starts with the open chat's project. Found and fixed on the way: commands kurtkode ran (the bash tool's too) inherited a blocked signal mask, so uv/uvx hung after finishing. qwen3-coder-30b called Context7's tools in 4 of 5 command-line chats and not in the one app chat |
| U0 | 9c1d956 | See "U0 as built" below | Applies to the task check command too (a read-only check now runs unasked and still counts). The mode note doesn't mention it: the prompt is unchanged |

### U0 as built (2026-11-14)

- **Where.** `AgentLoop.authorize`: after hooks, deny and ask rules, the danger check, the repeat check, an allow
  rule and the mode's own allowances, a bash call that `PermissionPolicy.readOnly` accepts runs in Ask and Accept
  Edits with `ApprovalRecord(decider: .mode, detail: "read-only")` (`ranReadOnly`). Both callers (the loop and the
  task check command) then run it in `readOnlyContext`: Plan mode's sandbox (`planSandbox`: the project and every
  extra folder read-only, withheld files unreadable) and a clean shell.
- **Only with a sandbox.** Without `sandbox-exec` (`SandboxPolicy.isAvailable`) it asks as before, so `readOnly`
  is never the only guard. A sandbox setting of "never" doesn't turn it off: these commands get the read-only one.
- **Plan mode's exception.** With Read deny rules it asks. Files withheld from a remote model don't make it ask: the
  sandbox makes them unreadable, as in Plan mode.
- **Unchanged.** A user's allow rule or a hook's allow still runs the command in the mode's own sandbox; Full Auto
  and Plan mode are untouched; anything `readOnly` refuses (writes, redirects to files, `sh -c`, `git -c`,
  `find -exec`, `sed -i`, `xargs`, a substitution that isn't read-only) asks as before.
- **Setting.** `RunSettings.readOnlyWithoutAsking` (key `readOnlyWithoutAsking`), on by default (the user's call,
  2026-11-14). App: Settings → Sandbox, "Run commands that only read without asking". CLI: `--no-readonly-auto`.
  Subagents copy the parent's config, so they follow it.
- **Cache.** No tool, prompt or mode-note change.
- **Tests.** `U0ReadOnlyTests` (8): what counts as read-only, both modes, the rules/repeat/hidden-file cases, the
  sandbox and clean shell, a loop run, the flag and the setting; `aReadOnlyCheckRunsUnaskedInAskMode`. Four older
  tests used `echo`, `ls` or `grep` as "a command that asks" and now use `touch`, `mkdir` or `make`.
- **Live (2026-11-14), qwen3-coder-30b on LM Studio (already loaded):**
  - **CLI:** `spike/functest/cli/live_u0.py` (8/8, run with `KK_BIN` set to the worktree's build; `drive.py` now
    reads it). In Ask mode `ls` and `git status` ran with no card and `touch x` got one (denied, not made); with
    `--no-readonly-auto`, `ls` got a card.
  - **App:** the Debug app (`…kurtkode.u3a`, isolated home): the switch shows on in Settings → Sandbox and writes
    `readOnlyWithoutAsking`; the same three commands in Ask mode ran `ls` and `git status` unasked and showed the
    approval card for `touch x`.
  - **Full suite:** 1239 tests; the failures are the timing ones (each passes alone) and the missing eval fixtures.
    Run it without `CFFIXED_USER_HOME`: with a temp home, tests that check paths under `~` fail (the temp home is
    writable in the sandbox), which isn't U0.

### U3a as built (2026-11-09)

- **Setting.** `"checks"` in `~/.kurtkode/settings.json` or `<project>/.kurtkode/settings.json` maps globs to a command,
  as a string or `{"command", "timeout"}`. A glob without "/" matches the file name; with "/", the project path (`**`
  allowed). `{file}` becomes the edited file's path, quoted (`Agent/EditChecks.swift`).
- **Approval.** Checks live in `HookConfig` beside `hooks`, so a project's checks are approved with its hooks by the
  existing `HookApprovals`. Any change asks again. A file without checks fingerprints as before, so earlier hook
  approvals still hold. The app's banner and the CLI's question name checks ("Allow Checks"); `-p` skips unapproved
  ones with a warning.
- **Running.** In `AgentLoop`, after an `edit_file`, `write_file` or `apply_patch` call that changed a matching file:
  - from the project's root, in a copy of the session's shell, in the run's sandbox;
  - through `BashTool`, so it gets the same process groups and timeout (10 s default);
  - with no approval card.
  - Each distinct command runs once per reply, after the reply's last call that calls for it, so it sees the final
    state.
- **What the model sees.** A failure appends `[Check after edit failed (exit N): command]` and the output's first
  2,000 bytes, cut at a line. A pass after a failure appends `[Check after edit passes now: …]`; other passes add
  nothing. After three failures in a row a command isn't run again in that run, and the third result says so.
- **Front ends.** `ToolResultInfo.checks` holds each result.
  - **App:** the edit's card gets a "check failed" or "checked" badge, a red line while it's collapsed and a red
    border, and when opened, the check's output under the diff.
  - **CLI:** a red `✗ check failed (exit N): …` line with the output's first line, or a dim `✓ check: …`.
  - While a check runs it shows as the edit's progress.
- **Escalation.** `RunSignals.failedEditChecks` lists the checks whose last run failed. `Escalation.reasons` adds "a
  check after its edits still fails: …".
- **Cache.** No tool, prompt or tool-description change; only tool results grow. The one-tool-list rule holds.
- **Tests.**
  - **Unit:** `EditCheckTests`, 13 tests: globs, `{file}` quoting, the per-reply plan, trimming, decoding and
    fingerprints, approval, fail then pass, a pass says nothing, once per reply, running from the root, three
    failures, timeout, the escalation signal. With them, `HookTests` and the escalation tests pass (41).
  - **Full suite:** 1146 tests. 12 failed at about 19 s each at load average 38; 11 pass alone. The 12th
    (`theShippedRealSetsAreConsistentWhenPresent`) needs the gitignored eval fixtures, which a new worktree doesn't
    have.
  - **CLI pty:** `spike/functest/cli/t12.py`, 12 of 12: the approval, the failure line, the pass, what the model was
    sent, no question once approved, `-p` skipping.
  - **App:** the Debug app with its own bundle id (`…kurtkode.u3a`) on a mock, isolated with `CFFIXED_USER_HOME`:
    the banner, Allow Checks, the failed and checked cards, the opened card's output. The real data folder was
    unchanged afterwards.
  - **Live:** qwen3-coder-30b in LM Studio, `--mode auto --sandbox always`, asked to add `sub` to a `calc.py` whose
    `mul` lacks a colon. Its first edit got the check's `SyntaxError: expected ':'` at line 5. It read the file,
    fixed the colon in its next edit, and got "passes now". The file parses at the end. (The model also appended
    `sub` twice and cleaned that up itself.)
- **Not done.**
  - `kurtkode-eval` has no way to give a task checks, so the U3b gate's eval needs a flag first.
  - Edits by MCP tools or by bash (`sed -i`) aren't checked.

### U2c as built (2026-11-09)

- **Commands:**
  - `/check-citations FILE [-m endpoint:model]` in the app and the interactive CLI;
  - `kurtkode check-citations FILE` headless. Its exit code is 0 when every citation is verified or supported, 1
    when any isn't, and 2 when the check couldn't run.
  - Code: `Agent/Citations.swift` (`CitationCheck`).
- **What it reads** in a Markdown report:
  - numbered markers (`[3]`, `[1, 3]`, `[2–4]`, also after the full stop);
  - references as `[3] URL "quote"` or `[3]: URL`, with a quote also on the next line as `> quote`;
  - inline links `[text](URL)`.
  - A claim is the sentence around a marker or link. A passage in quotation marks in that sentence is its quote.
  - Code blocks and the references themselves aren't claims.
- **The steps:**
  1. Each URL is fetched once per check, four at a time. Redirects are followed, each one checked against private
     addresses like web_fetch's first address. An HTTP error, a refused redirect, or a deep link that now lands on
     the site's front page counts as **unreachable**.
  2. The quote is looked for on the page, ignoring case, punctuation, Markdown and spacing, with parts between
     ellipses in order. If it's there, the citation is **verified**.
  3. Otherwise the judge gets the claim, the quote it couldn't find, and the page's most related paragraphs (up to
     6,000 characters). Its answer through one tool is **supported**, **partly** or **unsupported**, with a reason.
     With no judge, or no usable answer, the citation is **not checked**.
- **What it writes:**
  - after each claim that isn't verified or supported, `**[citation check: …]**`;
  - a "## Citation check" section with a table of every citation and its result.
  - A re-run first removes both, so the same results give the same file. Nothing else is changed.
- **Differs from the plan:**
  - The judge is the session's model, or one named with `-m`, rather than a cheap one (cost work is set aside).
  - Labels are combined where needed: "quote not found, unsupported", "quote not found, supported", "partly
    supported", "not checked".
  - Judge requests are recorded like every request, as the new cost purpose `citationCheck`.
- **Tests:**
  - **Unit:** `CitationTests`, 9 tests on recorded pages with the mock server as judge: parsing, quote matching,
    each result, the marks and the section, a re-run giving the same file, one fetch per page (a page that changes
    between fetches), unreachable and front-page redirects, the excerpt of a long page, a judge without an answer.
  - **Full suite:** 1155 tests. 14 failed at about 15–25 s each at load average 44; 13 pass alone. The 14th is the
    worktree's missing eval fixtures again.
  - **CLI pty:** `spike/functest/cli/t13.py`, 6 of 6: python.org fetched, the mock judging.
  - **App:** the Debug app (bundle id `…kurtkode.u3a`, isolated home), autosending the command. The notice gave the
    summary and the file was marked.
  - **Live:** qwen3-coder-30b with five real citations, headless. Each came out as intended:
    - python.org's tagline quote: verified, with no model call;
    - "Swift was first released in 1985 by Bell Labs": unsupported, citing swift.org's 2015 date;
    - SQLite "self-contained, serverless, zero-configuration": supported;
    - a missing sqlite.org page: unreachable (HTTP 404);
    - an invented quote on rust-lang.org: "quote not found, unsupported".
    - A second run left the file byte for byte the same.
- **Not done:**
  - No research mode yet (U2), so no report comes with quotes from searchers.
  - Pages that need JavaScript to show their text read as nearly empty and are judged on that.

### U10 as built (2026-11-09)

- **Already there (C1, Phase 3), which the research missed:**
  - "Revert This Part" in the Changes tab (`ProjectSnapshots.revertHunk`). It finds the part again by its content
    and refuses, changing nothing, when the part isn't there any more.
  - Files changed since the run's end revert only whole.
- **Added in the app:** "Keep" on each part, which marks it as reviewed.
  - A kept part folds to its header with Undo; each file shows "N of M parts kept" and "Keep All".
  - Kept parts are remembered by file and content, so a part that changes again shows again. They last while the
    app runs and aren't saved with the session.
- **Added in the CLI:**
  - `/diff parts [session]` numbers each part of the latest run's (or the session's) change, with its first
    changed lines;
  - `/diff revert N [session]` shows the part, asks, and reverts only it;
  - `/diff` says both exist. Code: `ProjectSnapshots.parts`.
- **A bug found and fixed:** `UnifiedDiff` split diffs on `"\n"`, and Swift reads `"\r\n"` as one character.
  - A CRLF file's diff came out as one part, so reverting a part reverted every change in the file.
  - In `UnifiedDiff.withholding`, a `diff --git` line after a CRLF line went unseen. A withheld file next to a CRLF
    file could reach a remote reviewer.
  - Both now split on Unicode scalars (`UnifiedDiff.lines`), and the app doesn't draw the `\r`.
- **Tests:**
  - **Unit:** `HunkReviewTests`, 7 tests:
    - reverting the first, middle or last part alone;
    - adjacent parts;
    - CRLF line endings;
    - no final newline;
    - a part the user changed is refused while others revert;
    - the CRLF withholding case;
    - numbering a scope's parts (new files have none; a file changed since isn't revertable).
  - **CLI pty:** `spike/functest/cli/t14.py`, 8 of 8.
  - **App:** the Debug app (`…kurtkode.u3a`, isolated) after a two-part change. Keep folded part 1 and showed "1 of
    2 parts kept". Revert This Part on part 2 left only part 1's change on disk.
- **Not done:** keeping and reverting parts on git bases (uncommitted, branch). The Changes tab shows those, but its
  part buttons work on snapshots only.

### U11 as built (2026-11-09)

- **What can be reviewed:** `ReviewTarget` (`Agent/Review.swift`) is the latest run or the session (snapshots, as
  before), what isn't committed, a branch's work since its base, or one commit.
  - CLI: `/review [session | uncommitted | branch [name] | commit REF] [-m endpoint:model]`.
  - App: the same words after `/review`, and the Changes tab's Review button, now enabled on its Uncommitted and
    Branch views (it was disabled there).
- **Read only:**
  - The git targets read through `GitRepo` (its safe config, `--no-ext-diff`, and `--no-textconv` for a commit).
  - A ref that starts with "-" is refused.
  - The tree, index, HEAD and stashes are left as they were (checked in the tests and the pty scenario).
- **What the reviewer gets:**
  - for a git base, the session's latest request, labelled as possibly covering other work (or a note that there is
    none);
  - for a commit, its message as "what was asked".
  - A git review isn't one run's, so it records no judgment.
- **Tests:**
  - **Unit:** `GitReviewTests`, 6 tests: parsing; the uncommitted change (new files included) with the tree
    unchanged; a branch's work, with the default branch found; one commit with its message, a root commit, an
    unknown ref and an option-like ref; not a repository.
  - **CLI pty:** `spike/functest/cli/t15.py`, 8 of 8, with the mock as reviewer: the reviewer saw the uncommitted
    change, then the commit with its message and nothing else, and the tree was the same afterwards.
  - **App:** the Debug app, isolated, its pool given one reviewer, qwen3-coder-30b on LM Studio. Review on the
    Uncommitted view gave a real review ("looks right", with a summary covering all four changed files).

### U12 as built (2026-11-09)

- **Already there:** a plan card with Approve, Reject and a free-text Revise in the app; numbered choices with
  free-text feedback in the CLI; each plan saved in the session's outputs folder.
- **Line comments:**
  - App: the plan card's "Comment on Lines" switch shows the plan's numbered lines, each with a comment button.
    The button is always there (faint until hovered), so it's reachable without a mouse. Revise sends every
    comment and the typed note together.
  - CLI: choosing revise lists the numbered lines. "N: text" comments on line N, other lines are the overall note,
    and an empty line sends.
  - Both go back as one message: each comment under the line it's about (`PlanComment`,
    `PlanDecision.revise(comments:note:)`).
- **The approved plan in the project:** on approval, `present_plan` writes it to
  `.kurtkode/plans/<date>-<title>.md`. The model is told the path and to follow the file if the user edits it.
  - This adds an untracked file to the user's repository each time a plan is approved. The user may want
    `.kurtkode/plans/` in `.gitignore`; that isn't done for them.
- **Tests:**
  - **Unit:** `PlanCommentTests`, 5 tests: parsing typed lines, the message's format, the file's name and content,
    approval telling the model where it is, a revision with comments reaching the model and writing no file. The
    existing plan tests still pass.
  - **CLI pty:** `spike/functest/cli/t16.py`, 7 of 7: numbered lines, a comment and a note reaching the mock,
    approval, the file in the project.
    - Each typed line is its own prompt, which ignores Enter for 0.5 s; the scenario types at a person's pace.
  - **App:** the Debug app (isolated, plan mode, the mock). A comment on line 4 went back as "Line 4: "2. Run swift
    build" → run swift test too", the revised plan came back, and approving wrote it to `.kurtkode/plans/`.
- **Phase 5 full suite:** 1172 tests. 8 failed at about 16–24 s each at load average 57; 7 pass alone, and the 8th is
  the worktree's missing eval fixtures.

### U1 as built (2026-11-10)

- **Decision D1 (the user's):** one built-in keyed backend, Brave Search first.
- **Tool.** `web_search` (`Tools/WebSearch.swift`): query, count (1–20, default 8), domains, recency (day, week,
  month, year). It returns each result's title, address, date when known, and snippet, marked as data from the web.
  - `SearchBackend` is the protocol, and `BraveSearch` is the only backend.
  - Sites become `site:` terms joined with OR, and recency becomes Brave's `freshness`.
- **When it's offered** (`WebSearchTool.offered`, from `SessionRun`):
  - A backend must be set up: the `searchBackend` preference is `brave`, or `BRAVE_API_KEY` is in the environment.
  - The run must have `web_fetch`, so plain chats and plan mode don't get it.
  - The model's own search must be off. With "Let Claude and Gemini search the web" on, Anthropic, Gemini and the
    Responses API keep their own and don't get this one; Claude's own tool has the same name.
  - Whether to offer the tool is decided from the preference alone, so a session start never reads the Keychain.
    The key is read only when a search runs.
- **Cache.** The tool is appended after the built-in tools whenever a backend is set up, so the tool list is stable
  for a session. Setting up or removing the backend between runs changes it: a known cause of a cache miss.
  - If a request's model has its provider's own search on (a Claude subagent or fallback under a local parent),
    `AgentLoop` drops `web_search` from that request only.
- **Key.**
  - `BRAVE_API_KEY` comes first. Otherwise the key is read from the Keychain item (`SecretVault`), service
    `org.mlcommons.kurt.kurtkode.search`, account `brave`. Not with `KURTKODE_NO_KEYCHAIN=1`.
  - CLI: `kurtkode search` shows the status. `kurtkode search brave [--key-env VAR]` saves a key, typed without
    showing it. `kurtkode search off` forgets it.
  - App: Settings › Generation › "Web search for other models", with a key field, Save Key and Forget the Key.
  - `KURTKODE_SEARCH_URL` points requests at a stand-in on 127.0.0.1 or localhost, for tests. No other host is
    accepted.
- **Permissions.** Like `web_fetch`:
  - It asks in Ask and Accept Edits mode. In Full Auto it also asks when the sandbox has no network.
  - "Always allow" covers all `web_search` calls for the session.
  - Claude Code's `WebSearch` name works in permission rules, hooks, and agent tool lists.
- **Cost.** Each answered search writes a cost entry: purpose `webSearch`, model "Brave Search", list price $0.005,
  Brave's reported 2026 rate. It counts toward the run's spending limit and shows in cost reports and the run total.
  A failed search costs nothing.
  - The CLI's per-run line counts a search as one of the run's "requests".
- **Errors.** Each error tells the model what to do: no key (how the user sets one), a refused key (401/403), the
  rate or monthly limit (429), and any other HTTP status with the start of Brave's message.
- **Tests:**
  - **Unit:** `SearchToolTests`, 11 tests:
    - request encoding, and decoding a response in Brave's documented shape (HTML and entities stripped);
    - the tool's output and its cost entry, and failures costing nothing;
    - argument checks, and when the tool is offered;
    - permissions, a run where the model searches, and the Full Auto sandbox question;
    - the native-search name clash (checked to fail without the fix);
    - `kurtkode search`.
  - **Full suite:** 1183 tests at load average 68. The failures were the known timing tests and the worktree's missing
    eval fixtures, plus two native-search tests. All 10 pass alone.
  - **CLI pty:** `spike/functest/cli/t17.py`, 11 of 11, with the scripted mock and `brave_mock.py`:
    - the approval card shows the query, sites and recency;
    - the results reach the model, and the key goes in the header;
    - the cost entry is in the session file;
    - `kurtkode search` reports the environment's key.
    - `mock.py` now logs the tool names it was offered.
  - **Live:** `spike/functest/cli/live_search.py` on LM Studio's qwen3-coder-30b (loaded for it, then unloaded):
    - qwen made one search, which was approved, and answered "2024" with the Apple docs address from the results;
    - the run's total showed the $0.005 search.
  - **App:** the Debug app (isolated, Ask mode, the mock):
    - the card showed "Search the web with Brave Search" with the query, site and recency, and Allow / "Always allow
      all web_search calls" / Deny;
    - after Allow, the row opened to the results, and the toolbar showed ≈$0.005;
    - the Settings section renders. A key wasn't saved there, which would have touched the Keychain.

### CLI word wrap and tables as built (2026-11-10)

Phase 0's findings 1 and 2: words split at the terminal's edge, and tables shown as typed.

- **Wrapping** (`TerminalText.wrap`):
  - A finished line breaks at spaces to the terminal's width. A word longer than a row is cut.
  - A style open at a break is closed at the row's end and opened again on the next row.
  - The width is read for each line, so after a resize the next line wraps to the new width.
  - Output that isn't a terminal (`-p`, pipes) isn't wrapped.
- **What wraps:**
  - Reply text (`MarkdownLines`), by kind: a list item's later rows line up under its first word (bullets and
    numbered items), a quote keeps its "│", and a heading or paragraph keeps its indent.
  - Code blocks aren't wrapped, so code copied from the terminal stays as written.
  - Error lines, with later rows indented two spaces.
  - The startup lines.
  - The composer, the live line and the pickers' descriptions: `TerminalText.layout` moves a word that doesn't fit
    to the next row and keeps the caret's positions right.
- **Tables** (`MarkdownTable`):
  - Rows starting with "|" are held until the table ends, then drawn: columns padded and divided by "│", and the
    header bold over a "─┼─" rule.
  - The "|:-:|" alignments are followed, and escaped pipes are read as text.
  - A table too wide for the terminal has its widest columns narrowed, and their cells wrap within the column.
  - When even that doesn't fit (under six cells a column), each row becomes a list: the first cell after a bullet,
    the rest as "header: value".
  - Rows with no "|---|" line under the first aren't a table and are shown as typed. Pipes in code are left alone.
  - While a table streams in, its rows show only once it ends.
- **Tests:**
  - **Unit:** `WordWrapTests`, 11 tests: wrapping and its styles, wide characters, the composer's breaks and caret,
    each Markdown kind, the three table layouts, a table at the end of a reply, non-tables, and error lines. The
    existing terminal, Markdown, frame and CLI tests (75 in all) pass.
  - **Full suite:** 1194 tests. It ran beside the pty scenarios, and the failures were tests that stalled under that
    load; all 11 pass alone. The worktree's missing eval fixtures fail as before.
  - **CLI pty:** `spike/functest/cli/t18.py`, 14 of 14 at 60 columns:
    - no word cut at the edge, prose, the list items' indent, the table drawn and its long cell wrapped;
    - no row past the width except code, and the code line not rewrapped;
    - the composer breaking between words;
    - after a resize to 40 columns, the next reply wraps there.
  - t1–t9 and t12–t17 still pass. t10 and t11 drive a live model and weren't run: t11 was stopped after it made
    LM Studio load qwen3-coder on demand, which was then unloaded.
  - **Real terminals** (`tdrive.py`, now reading its steps from `TDRIVE_STEPS`; scenario `wrap-scenario.json` and
    `wrap-steps.json`), at 80 columns in Terminal.app (light) and iTerm2 3.4.15 (dark):
    - prose broke between words, and "read_file" and "edit_file" stayed whole;
    - the bullet's second row hung under its first word, and the CJK and emoji bullet lined up;
    - the table had a bold header, a centered "Default" column, and a long cell wrapped in its column;
    - the code block was unchanged;
    - a long draft broke between words with the caret at its end.
    - Both runs exited cleanly.
    - iTerm2 showed the startup line split mid-word ("re|members"), so startup lines are now wrapped too.

### U2 as built (2026-11-11)

- **Commands:**
  - `/research [--limit DOLLARS] <question>` in the app and the interactive CLI;
  - `kurtkode research "QUESTION" [--limit DOLLARS]` headless. It needs `--mode edits` (or auto), since nobody can
    approve the report's write. Exit 0: every citation verified or supported; 1: some aren't, or the run was cut
    short; 2: no report.
  - Code: `Agent/Research.swift` (`ResearchRun`), with small hooks in the loop, `SessionRun.research(_:)` and the two
    front ends.
- **How a run goes:**
  - The session's model leads. The method goes in the user's message (as `/init` does): plan at most N
    sub-questions, hand each to a searcher in one reply, fill gaps itself, write the report to
    `research/<date>-<slug>.md` (`-2`, `-3`… if taken) with numbered citations, a "What wasn't found" section and
    `[n] URL "passage"` references, then reply with a summary.
  - **Searcher:** a built-in agent, `searcher`, with `web_search`, `web_fetch` and `read_file` only. It reports each
    finding as claim, address and a passage quoted word for word, then what it didn't find.
  - **Cap:** 4 searchers a run. A task call for a fifth is refused with a note to work with the findings. Other
    agents aren't counted.
  - In a research run, `web_search` and `web_fetch` are allowed without asking, for that run only: the user asked for
    a web search by starting it. The report's write asks as usual in Ask mode.
  - **Report check:** when the lead would finish, kurtkode looks at the report once. If it isn't there, or it cites
    nothing the citation check can read (no `[n]` after any claim), the lead is told what's wrong and goes on. Seen on
    qwen3-coder-30b: it copied the searchers' claim/url/quote lists into the report, so the check found nothing.
  - **Afterwards:** U2c checks the citations with the session's model as judge and writes its section into the
    report. The app shows the report in a new Report tab of the inspector; the CLI prints the summary line.
- **The limit (D4):**
  - `RunSettings.researchCostLimit`, $2 by default: Settings → Generation → Spending, "Stop a research run after
    spending". `--limit` sets it for one run; 0 means no limit of its own.
  - It replaces the run limit. The session's, project's and day's limits still apply, and stop the run outright.
  - At the limit the searchers stop (they share the meter and stop before their next request), and `web_search`,
    `web_fetch` and `task` are refused. The lead gets a note saying so and 3 more replies to write the report; after
    them the run stops as at any limit. Those replies can take the run a little past the limit.
  - A report written after the limit gets a "> **Cut short:**" line under its title, put there by kurtkode, not left
    to the model.
  - **Running total:** a status line ("Research so far: $0.41 of its $2.00 limit") each time spending passes another
    tenth of the limit.
- **Fixed on the way:** a `web_search`'s cost didn't count toward any spending limit (U1 recorded it but never added
  it to the meter). Tool charges now count. Also, the CLI's command messages (`say`) now break between words, like
  the rest of its output.
- **Differs from the plan:**
  - Searchers run on the session's model, not a cheap pool tier (cost work is set aside). A subagent model chosen in
    Settings still applies. `AgentDefinition.poolRouted` is false for the searcher.
  - No built-in skill for the lead's method: the method is in the message, so the skill list and the system prompt
    don't change.
  - The cache rule: the searcher is in every session's task tool description (the built-ins), so turning research on
    changes nothing in the tool list. Adding it is a one-time change to every session's task tool description.
- **Tests:**
  - **Unit:** `ResearchTests`, 10 tests on the mock server with recorded pages: arguments, report paths and the
    prompt; when research can't start; the searcher definition and its tools; the cap with five searchers asked for
    in one reply; the limit (the searcher stops, the lead is told, its search and second searcher are refused, it
    writes the report, the cut-short mark, the citation check); the end of the wrap-up and a session limit stopping
    at once; a search's cost on the meter; finishing with and without a report; the report check; the running total.
  - `SubagentTests.loadsCustomAgents` and `PromptTemplateTests.toolDescriptionsComeFromTemplates` now expect the third
    built-in.
  - **Full suite:** 1203 tests at load average 26–75. The failures were timing tests that pass alone, the two tests
    above (updated), and the worktree's missing eval fixtures as before.
  - **CLI pty:** `spike/functest/cli/t19.py`, 18 of 18, on the priced mock (at `0.0.0.0`, so its prices count) with the
    Brave stand-in and the real python.org for the citation check:
    - five searchers asked for, four ran with only `read_file`, `web_fetch` and `web_search`, on the session's model,
      and the fifth was refused;
    - the lead's search went out in Ask mode without a card, and the report's write asked;
    - the report was written and its citation verified;
    - with `--limit 0.30`: the searcher stopped after the request that crossed it, the lead was told, the running
      total showed, and the report came out marked as cut short under its title.
  - t1–t9 and t12–t18 still pass. t2's `/export` check now allows a line break after "Saved" (`say` wraps).
  - **App:** the Debug app (bundle id `…kurtkode.u3a`, isolated home), autosending `/research What is Python?` in Full
    Auto against the mock at 127.0.0.1 (the app refuses plain http to `0.0.0.0`). Two searchers ran, the search went
    to the stand-in, the report was written and checked, and the Report tab showed it beside the chat.
  - **Live:** `spike/functest/cli/live_research.py`, headless `kurtkode research --mode edits` on LM Studio's
    qwen3-coder-30b (already loaded), with the stand-in's recorded results and real page fetches. No money is spent.
    - First run (344 s): two searchers, 13 searches and 6 fetches. The report copied the searchers' lists with no
      `[n]` after any claim, so the check found nothing. That led to the report check and to clearer wording in the
      method.
    - Second run (519 s): four searchers, and a report with 6 citations in the right form, so the report check didn't
      need to fire. All 6 quotes were Brave snippets, not page text, so none were found on the pages. The judge read
      4 claims as supported and 2 as partly supported, and marked them in the report. The run exited 1, as it should
      when any citation isn't fully held up.
    - The model also wrote its plan to `research/plan.md`. The scenario's "one file in research/" check failed on
      that, and on the two checks after it, so it now reads the report's path from kurtkode's last line. Re-scored
      from that run's files, all 7 checks hold. The scenario wasn't run a third time.

### U6 as built (2026-11-11)

- **Phase 3's gate:** the MCP specification's 2026-07-28 revision (the newest listed; not labelled final or draft) was
  read for authorization, tools, prompts and transports. It says nothing about tool search or deferred loading, so U6
  is kurtkode's own. The revision also drops `initialize` and sessions (every request carries its version and
  capabilities in `_meta`); kurtkode speaks 2025-06-18. Noted in TODO.md, not built.
- **What the model gets:** with deferral on, two fixed tools in place of every MCP server's tools:
  - `mcp_search(query, server?)`: each matching tool's description and the JSON schema of its arguments, best first
    (a word in the tool's name counts most, then its server's name, then its description; an exact name returns just
    that tool). Six with schemas, then the names of the rest.
  - `mcp_call(server, tool, arguments)`.
  - A note in the conversation for each server it hasn't been told of: its tools, one line each with their argument
    names and the first sentence of their descriptions (`- add_comment(project, number, body): Add a comment to an
    issue.`). In the conversation, not the tool list, so a late server costs no cache miss.
- **When (`MCPToolMode`, `RunSettings.mcpToolMode`):**
  - `automatic` (the default) defers once the running servers' schemas pass 5,000 estimated tokens
    (`MCPOffer.threshold`), and from then on in that session. The session counts as deferred when its history has the
    note or a call of either tool, so switching back can't change its tool list.
  - `native` and `deferred` force one or the other.
  - Set in the app's Settings → MCP ("Offer MCP tools") or with `kurtkode mcp tools [automatic|native|deferred]`.
- **The cache rule:** deferred, the tool list is the same whichever servers are running, and also before any has
  started (when one is configured). The resource tools still come and go with servers that have resources (TODO.md).
- **Calls (`MCPCatalog.resolve`):**
  - The loop turns an `mcp_call` into a call of the tool it names before anything else. Rules, hooks, approval cards,
    "Always allow" (`mcp__server__tool`), plan mode and the cut-off and repeat checks all see the real tool. The
    result goes back under the model's own call.
  - The arguments are checked against the tool's schema first: a missing required argument, a wrong type, or an
    unknown one when the schema says `additionalProperties: false` is refused with the schema, so the server never
    sees the call. `arguments` written out as a JSON string is accepted, as is the server left out when one server has
    a tool by that name, and the tool's exposed name.
  - A call of a deferred tool by its own name (`mcp__tracker__add_label`) runs it too. The glued-text name repair
    leaves those names alone (`mcp__s__read_file` would otherwise have become `read_file`).
  - Subagents get the two tools reaching only the servers and tools their definition lists.
- **Fixed on the way:** in plan mode an MCP tool that says it only reads was offered but then refused at approval
  ("isn't available in plan mode"), contrary to the code's own comment. It now asks, as intended.
- **Differs from the plan:**
  - No `ModelProfile` flag for weak models: the live check didn't call for one once the note listed argument names.
  - Servers under the threshold keep native schemas only in `automatic`, which is how the threshold works anyway.
- **Tests:**
  - **Unit:** `MCPDeferredTests`, 9 tests: the threshold, staying deferred, a late server's own note, the setting,
    the resource tools; search ranking and output; resolving and refusing calls (unknown server or tool with the
    closest names, missing or mistyped arguments, string arguments, closed schemas); call summaries; subagents'
    reach and plan mode's offer; and two loop runs against the real mock MCP server. In those runs echo asked as
    `mcp__mock__echo` with that rule offered; add ran without asking by its allow rule; fail was denied by a deny rule;
    a direct-name call ran; the model saw no `mcp__` tool; and in plan mode echo (read-only) ran while add was refused.
  - **Full suite:** 1213 tests at load average 104. The 17 that failed pass alone (timing); the worktree's missing eval
    fixtures fail as before.
  - **CLI pty:** `spike/functest/cli/t20.py`, 17 of 17, on the mock model with `tracker_mcp.py`, a made-up issue
    tracker with 24 tools. Deferred: only the two tools were offered, in every request; the note listed the tools;
    the search returned add_label's schema; the card read "add_label on the tracker MCP server"; the call reached the
    server; a call missing `user` was refused before it. Automatic: the tracker's 24 schemas are under the threshold,
    so a new session offers them by name. `kurtkode mcp tools` reports and sets the mode.
  - **App:** the Debug app (bundle id `…kurtkode.u3a`, isolated home) with the setting at deferred, autosending a task
    to the mock. The request had only the two tools and the note, the approval card showed the real tool and offered
    "Always allow all mcp__tracker__add_label calls", and the call reached the server. (The skill router took the
    mock's first scripted reply, so that run had no search.)
  - **Live:** `spike/functest/cli/live_mcp.py`, headless on LM Studio's qwen3-coder-30b (already loaded): label,
    assign and comment on the right one of four similar issues, then give its number. Three runs a mode.
    - Native: 3 of 3 done, 0 failed MCP calls, 32 steps, 277 s.
    - Deferred, the note with names only: 3 of 3 done, 4 failed MCP calls, all guessed argument names (`comment` for
      `body` three times, `issue_number` once), each refused before the server and fixed on the next call.
    - Deferred, the note with argument names: 3 of 3 done, 0 failed MCP calls, 47 steps (the searches), 195 s.
    - In both modes the model sometimes wrote summary files nobody asked for; those failed edits aren't MCP's.

### U7 as built (2026-11-11)

- **Prompts as slash commands:**
  - A running server's prompts appear as `/mcp__server__prompt` (Claude Code's form, lowercase) after the built-ins,
    custom commands and skills, in `/help`, the CLI's completion and the app's command list (marked "MCP"). The hint
    lists the arguments: `<required> [optional]`.
  - What's typed after the name fills the prompt's arguments in order: a word or a quoted phrase each, and the last
    takes the rest of the line. A required one left out is refused with the form, before the server is asked.
  - The server fills the prompt in (`prompts/get`), and its text is sent as the user's message. When the prompt has
    assistant turns too, each part is labelled "User:" or "Assistant:". Its images go with the message (`pendingImages`)
    when the model sees images; otherwise the user is told they were left out.
  - The list follows `notifications/prompts/list_changed`, and goes with the server when it stops.
  - Code: `MCP/MCPPrompts.swift`, `SlashCommand.Kind.mcpPrompt`, `MCPClient.listPrompts`/`getPrompt`, the hub's
    `promptCommands` (readable without waiting, since command lists are built as the user types).
- **Image results:**
  - An image in a tool result (or an embedded resource that's an image) is decoded and goes to the model as
    `read_file`'s images do: saved next to the session, sent in a message after the turn's results, with a line in the
    result: "[An image, 64×32: it's in the next message.]". At most 4 a call.
  - A model that can't see images gets a line saying the server returned one; an image that won't decode is named as
    such. Before, every image was a placeholder.
  - Through `mcp_call` (U6) the same, since the call runs the tool itself.
- **Legacy SSE:** not built. The plan builds it only for a server the user wants that still needs it; such servers get
  a clear status saying so, as before.
- **Tests:**
  - **Unit:** `MCPPromptTests`, 6 tests: argument filling (order, quotes, the last taking the rest, the refusal and
    its form); names, hints and the "MCP" mark; the client listing and filling prompts on the mock server (one with
    an image and an assistant turn); the hub's prompt commands while the server runs, after a restart and after
    shutdown; images to a model that sees them, one that doesn't, one that won't decode, the cap, and image resources;
    a loop run where `mcp__mock__picture`'s PNG went to the model in the next request. The mock server got prompts
    and a real PNG (it sent only a PNG header before); `MCPTests.talksToAServer` now expects the decoded image.
  - **Full suite:** 1219 tests at load average 55. The 13 that failed pass alone (timing); the worktree's missing eval
    fixtures fail as before.
  - **CLI pty:** `spike/functest/cli/t21.py`, 11 of 11, on the mock model with `tracker_mcp.py` (now with two prompts
    and `board_snapshot`, a 64×32 PNG): `/help` lists the prompts with their hints; the triage prompt without its
    project is refused with the form; with it, the server got `project` and `focus` and its text was the message; the
    board's tool result says where the image went, the next request carries it, and the PNG reached the model. t20
    still passes (17 of 17).
  - **App:** the Debug app (bundle id `…kurtkode.u3a`, isolated home, Full Auto, skill router off), against the mock.
    Typing `/mcp__tracker` listed both prompts with their hints; the triage prompt sent the server's text as the
    message; `board_snapshot`'s row read "web's board: [An image, 4×2: it's in the next message.]" (before the image
    was enlarged), and the PNG reached the model in the next request.
  - **Live:** `spike/functest/cli/live_mcp_prompt.py` on LM Studio's gemma-4-e4b-it (a small vision model; nothing
    was loaded, so it was loaded for this and unloaded after), 8 of 8. `/mcp__tracker__triage web`: the server filled
    the prompt, and the model listed the issues and asked which were bugs (an ask_user question, which the next
    message answered). Then it called `board_snapshot` and named the top row's squares in order: "Red, Green, Blue,
    and White".

### U5 as built (2026-11-11)

- **The spec:** MCP 2026-07-28's Authorization pages (read for this item, with the 2025-11-25 changes they build on).
  Followed as written: the 401's `WWW-Authenticate` (`resource_metadata`, `scope`), else the protected resource
  metadata's well-known URLs (path-inserted, then root); the authorization server's metadata from the spec's three
  well-known URLs in order, used only when its `issuer` is the one asked about; no sign-in without S256 PKCE;
  `resource` (RFC 8707) on the authorization and token requests; `state` checked, and `iss` (RFC 9207) checked when
  sent and required when the server says it sends it, before anything in the answer is shown; scopes from the 401,
  else all the server lists, plus `offline_access` when the authorization server offers it; credentials bound to the
  issuer; a step-up adds the 403's scopes to the ones held.
- **Registration, in the spec's order:** an app named in the server's config (`"oauth": {"clientId", "callbackPort",
  "scopes"}`, Claude Code's keys), with its secret asked for at sign-in and kept with the sign-in; else the client
  kurtkode registered at that issuer before (same redirect); else Dynamic Client Registration as a native app. Client
  ID Metadata Documents aren't built: they need an https page for kurtkode. A server with none of these gets a message
  saying what to register and what to put in the config.
- **Signing in:**
  - CLI: `kurtkode mcp login SERVER [--client-secret]` and `kurtkode mcp logout SERVER`; login connects with the new
    sign-in and counts the tools. An interactive kurtkode whose server needs a sign-in asks at startup ("Sign in to
    remote now, in the browser? [y/N]"); `-p` warns and goes on without the server.
  - App: Settings → MCP, the server's row: Sign In… (a sheet for the client secret when the config names an app),
    Cancel Sign-In while it waits, with the URL to open again, then Sign Out.
  - The browser opens at the authorization page and the redirect comes to 127.0.0.1:47213–47223/callback (the
    config's `callbackPort` pins it), on `ChatGPTPlan.Callback`, now given its ports, path and page. The URL is also
    printed, for a browser elsewhere. `KURTKODE_OPEN_URL` names a program to open it instead of `open` (tests use a
    stand-in browser; `echo` suits a machine with none).
- **Using it (`MCPOAuth.TokenSource`, `HTTPTransport`'s authorizer):** each request asks for the token; it's
  refreshed a minute before it lapses, and once after a 401 (then the request is sent again). Refreshes take a file
  lock, so the app and the CLI don't both spend one refresh token. A sign-in that can't be renewed makes the server's
  state "needs sign-in" (`MCPHub.State.needsLogin`, orange) at start, and a tool call's error says how to sign in by
  the server's name; a running session picks up a sign-in made in another process. The order of tokens: the config's
  own Authorization header (never replaced; a 401 there stays a failure), then the sign-in, then Set Token…'s token.
- **Where:** `MCP/MCPOAuth.swift` (discovery, registration, PKCE, the callback's checks, tokens, refresh, sign-out with
  revocation when offered), `HTTPTransport` (the authorizer, 401/403 as `MCPError.unauthorized`), `MCPHub`
  (`login`, `logout`, `isSignedIn`), `SetupCommands`, the CLI's startup, `AppModel` and `SettingsView`.
- **The cache rule:** unchanged. A server waiting for a sign-in offers no tools, as a failed one doesn't; once signed
  in it starts like any other (with U6's deferral, the tool list doesn't change).
- **Isolation fix:** with `KURTKODE_NO_KEYCHAIN=1`, `SecretVault.shared` is now in memory. Before, the endpoint keys
  skipped the Keychain but an HTTP MCP server's token was still read from it.
- **Tests:**
  - **Unit:** `MCPOAuthTests`, 11 tests, against `Fixtures/mock_oauth_mcp_server.py` (an OAuth-protected MCP server and
    its authorization server, with options for each case): parsing challenges; the discovery URLs' order (GitHub's
    issuer among them); the callback's state and `iss` table; a whole sign-in through the hub with registration, PKCE
    and `resource` checked by the server, reuse of the registration, and sign-out with revocation; the well-known
    fallback; refusals (no PKCE, another issuer, a wrong `iss`, plain http) with nothing exchanged; a registered app
    and its secret, with errors sent as HTTP 200 and comma-separated scopes (GitHub's ways); refresh before expiry and
    after a 401, and a revoked sign-in; a step-up; a running session picking up another process's sign-in; a config's
    own header left alone. `MCPHTTPTests` still pass.
  - **Full suite:** 1230 tests at load average about 30. Three timing tests failed and pass alone; the worktree's
    missing eval fixtures fail as before.
  - **CLI pty:** `spike/functest/cli/t22.py`, 18 of 18, with the fake server and `fakebrowser.py`: `mcp login` for an
    unknown and a stdio server; a login that prints the URL, signs in and counts 2 tools; the startup question, a
    sign-in, and `whoami`'s result reaching the mock model with the registered client; after a revocation the tool's
    error tells the model how to sign in again; `-p` warns. t20 and t21 still pass.
  - **App:** the Debug app (bundle id `…kurtkode.u3a`, isolated home, the stand-in browser). The server's row showed
    "remote needs you to sign in" in orange; Sign In… signed in ("Running (mock-oauth 1.0). Signed in to remote.",
    2 tools, Sign Out); a chat's `whoami` call returned the registered client; Sign Out deleted it and told the
    server (one revocation), and the row asked for a sign-in again.
  - **Live:** `spike/functest/cli/live_mcp_oauth.py` on LM Studio's qwen3-coder-30b (already loaded), 8 of 8: signed
    in at startup, the model called `whoami` and reported the client id; after a revocation it quoted the fix
    (`kurtkode mcp login remote`, or Settings → MCP → Sign In…).
  - **GitHub:** discovery run for real against `https://api.githubcopilot.com/mcp/` with no app configured: GitHub's
    401 names its metadata, its authorization server (`https://github.com/login/oauth`) offers S256 and `iss` but no
    registration, and kurtkode stopped there with the message to register an app, before opening a browser.
  - **GitHub, signed in (2026-11-14):** Kurt registered a GitHub OAuth app (callback
    `http://127.0.0.1:47213/callback`), its client id went in `~/.kurtkode/mcp.json` with `"callbackPort": 47213` and
    `"scopes": "read:user"`, and he ran `kurtkode mcp login github --client-secret` (the worktree's debug build):
    "Signed in to github (api.githubcopilot.com) as kurtkode, with scopes read:user: 46 tools." So the registered-app
    path, the secret, GitHub's `iss`, its token endpoint and the connection with the new token all work for real.
    Then `kurtkode -p "Use the github MCP server's get_me tool…" --mode auto` found `get_me` with mcp_search, called
    it with mcp_call (46 tools are past the deferral threshold) and answered with Kurt's login.
  - **-p's waiting line (2026-11-14):** Kurt's own run of that command "just sat there": gemini-4-argon took 48 s on
    the one-line answer after the tool call, and `-p` showed nothing until the answer was complete. Now `-p` on a
    terminal shows what it's waiting for after 2 s, redrawn each second on stderr and erased before the next line and
    the answer: "… waiting for the model (12 s)", "… the model is writing (3 s)", or the running tool's line
    (`Renderer.startWaitingLine`; also for `kurtkode research`). Not with `--show-thinking` (that streams on stderr
    itself), JSON output, or a stderr that isn't a terminal. `spike/functest/cli/t23.py`, 7 of 7.

### U16 as built (2026-11-15)

- **`/goal` and `/loop`, app and CLI.** `Agent/Repeating.swift` (`RepeatRun`) holds what both decide with; the CLI
  (`runRepeating` in `kurtkode/main.swift`) and the app (`ChatController.startRepeating`, `repeatAfterRun`) drive the
  runs.
  - `/goal --limit DOLLARS [--steps N] [--time 30m] [--check "CMD"] <goal>` sends the goal with how to end it (a last
    line `GOAL MET`, or `GOAL BLOCKED: why`), then "Continue toward the goal…" until one of those, a limit, a stop,
    a denial or a failed turn. With `--check`, the command (run as `!command` runs, outside the conversation) decides
    instead of the agent's word, and a failure's output goes into the next message. Two replies in a row with no tool
    call and no marker stop it (the agent is probably asking something).
  - `/loop [INTERVAL] --limit DOLLARS [--times N] [--steps N] [--time 2h] <prompt>` sends the same prompt each run,
    INTERVAL (at least 1m) from one run's start to the next, or back to back.
  - Flags go anywhere among the words; values may be quoted. `/goal stop`, `/loop stop` in the app; Esc or Ctrl-C in
    the CLI (during a run or the wait).
- **Limits (D5).** No `--limit`, no start. The limits are over the whole goal or loop: before each run
  `SessionRun.repeating` sets the CostMeter's run limit to the dollars left (in place of Settings' run limit, as
  research does, D4; the session, project and day limits still apply) and `maxSteps` to the steps left; the time
  limit cancels the running run when it passes. Spending is the session's counted cost, subagent runs included
  (`CostMeter.counted`), since the goal started. A local model's runs count nothing, so steps or time bound those.
- **Status and the end.** CLI: the status line gets "goal · run 2 · $0.42 of $2.00 · 14 of 50 steps · 4m of 30m"
  (plain mode prints it before each run). App: a toolbar item first in its group, "goal · run 2 · $0.42/$2.00", whose
  menu has the full status and Stop. The end is a line ("Stopped at its limit of $1.00 (spent $1.02) after 3 runs.
  Spent … over 3 runs, 21 steps.") and a desktop notification: the app's Notifier (per-run notifications are held
  back while a goal runs), the CLI's `DesktopNotice` (osascript) and bell, under Settings' "Notify me".
- **`-p`.** A `-p` prompt of `/goal …` or `/loop …` runs the whole of it: exit 0 when the goal is met or the loop ran
  its count, else 1; each run's result in `--output`'s format (JSON: one object a run), the goal's own lines on
  stderr. New for any `-p`: `--limit DOLLARS` (the run's limit over Settings'), `--time 30m` (exit 130 when reached),
  `--notify`.
- **Scheduled runs.** `Commands/Schedules.swift`: `kurtkode schedule add|list|remove|run|log`, and `/schedule …` in
  the CLI and the app (defaults: the project, the session's model and mode). `add NAME (--every 1h | --at 09:30
  [--on mon,fri]) --limit DOLLARS [--steps N] [--time 30m] [-m MODEL] [--mode M] "PROMPT"` writes
  `~/Library/LaunchAgents/org.mlcommons.kurt.kurtkode.schedule.NAME.plist` (the only record; `list` reads them back)
  and loads it with `launchctl bootstrap gui/UID`; the job runs `kurtkode -p --notify -C DIR --limit … -- PROMPT`,
  logging to `~/Library/Logs/kurtkode/schedule-NAME.log`. A `/goal` or `/loop` prompt carries its own `--limit`
  instead (checked at `add`). The job's environment is PATH plus `CFFIXED_USER_HOME` and the `KURTKODE_NO_*`
  switches when set, never keys: a scheduled run reads its key from the Keychain. The app finds the command-line
  program on PATH or in ~/.local/bin (`make install-cli`); without it, `/schedule add` says so.
- **GitHub Action.** `github-action/` (action.yml, run.sh, README): a composite action for a macOS runner that builds
  kurtkode (or takes `kurtkode-bin`), adds an endpoint with the new `kurtkode endpoint add NAME URL --key-from-env`
  (a key read from `KURTKODE_API_KEY_<NAME>` at each run, nothing saved), runs `-p --output json` with the required
  `limit`, and sets the `result` and `exit-code` outputs. It belongs in the public repository; it goes there with
  the next export (not done here).
- **Cache.** No tool, system prompt or mode note changes: the goal's instructions and continuations are user messages.
- **Tests.** `U16RepeatTests`, 16: parsing and D5's refusal, durations, the first message, met and blocked, the
  check, the limits over runs (dollars, the day's limit, steps, time), stops, denials, errors and quiet replies, a
  loop's clock and count, the status text, `SessionRun.repeating`, a goal through `CLISession` on a recorded server
  (stops after the check passes; the check isn't in the conversation), schedule arguments, plists and their round
  trip, the launchctl calls (a stand-in launchctl), the `schedule` command, the environment carried (keys left out),
  `--limit`/`--time`/`--notify`, AppleScript quoting and `--key-from-env`. Full suite: 1254 tests; the only failures
  were timing tests under load (each of their suites passes alone) and the missing eval fixtures.
- **Live** (LM Studio's qwen3-coder-30b, already loaded; the isolated home): `spike/functest/cli/live_u16.py`, 30 of
  30. `-p "/goal … --check 'grep -q ok done.txt' …"` made the file and passed its check after one run (exit 0);
  `-p "/loop --limit 1 --times 2 …"` ran twice (exit 0), and with `--output json` printed two JSON objects and its own
  lines on stderr; `/goal` without `--limit` exit 2; `-p --time 8s` on `sleep 60` exit 130. Live screen: the status
  line showed "goal · run 1 · $0.00 of $1.00 · 0 of 8 steps"; the goal ended on the agent's GOAL MET; `/loop 1m`
  showed "next in", and Esc during the wait stopped it after one run. A real schedule: added (the plist in the test
  home carried it and no key), launchd had it, `schedule run` ran it under launchd (the file made, the reply logged),
  `remove` took it out of launchd. The Action's run.sh, run here against LM Studio, exit 0 with its outputs.
- **App** (the Debug app, bundle id `…kurtkode.u3a`, an empty home): `/goal --limit 1 --steps 8 Read notes.txt…`
  listed the folder, read the file, answered with GOAL MET, and ended with "The goal is met, the agent says, after 1
  run. Spent $0.00 over 1 run, 3 steps." `/loop 1m --limit 1 --times 3 …` showed "loop · run 2 · $0.00/$1.00" in the
  toolbar while it waited, ran its 3 runs and ended with "Done: ran 3 runs."; another, stopped with `/loop stop`
  during its wait, said "Stopped. Spent $0.00 over 1 run, 1 step." and no run started after the interval.
  `/schedule add apptest --every 1h --limit 0.5 "Say hi"` wrote the plist (with the session's model and mode) and
  loaded it; `/schedule remove apptest` took it out of launchd. The first build's long toolbar label fell into the
  overflow menu of a 900-point window: now it's short and first.
- **Note.** A schedule made from the app runs the installed command-line program (~/.local/bin/kurtkode): until
  `make install-cli` installs this build, it lacks `--notify` and `--limit` and the job fails.

### U13 as built (2026-11-15)

- **The skill.** `browser-check` (the 31st built-in skill; `skilllib/skills/browser-check`), with
  `scripts/browse.py`: Python standard library only. It starts the installed Chrome (or Chromium, Brave, Edge;
  `--browser`) headless with a throwaway profile and speaks the DevTools protocol over `--remote-debugging-pipe`, so
  no debugging port is opened. Steps in order: `--wait`, `--click` (a real mouse click; when it doesn't reach the
  element, it says what it landed on and clicks by script), `--type`, `--press`, `--eval`, `--text`, `--shot` and
  `--full-shot`, `--viewport`, `--sleep`. It prints console messages, page errors, failed requests and HTTP errors
  as they come, each step's result, and `problems: N`; exit 0 clean, 1 a step failed or the page had errors, 2 no
  browser. Screenshots go in `.kurtkode/screenshots/` (it writes a `.gitignore` there) for `read_file`. Eval case
  `skilllib/eval/cases/browser-check` (a todo page broken by an id mismatch; its check drives the page with the
  script), validated: fails untouched, passes with the reference.
- **The sandbox.** Headless Chrome under kurtkode's profile needed three things, found by running it:
  - its singleton socket: commands may now create (bind) Unix sockets in their temp folder, never connect to one
    there. That folder holds other apps' sockets, the user's own Chrome's among them: connecting to it would open
    pages in their signed-in browser. A test checks the bind works and the connect is refused.
  - `--no-sandbox`: Chrome's own sandbox can't start inside another. The script adds it only when it runs sandboxed
    (`sandbox_check`), so outside kurtkode's sandbox Chrome keeps its own.
  - no `CFFIXED_USER_HOME` for the browser: with a moved home it quits at start.
- **Localhost.** `SandboxPolicy.allowLocalhost`: TCP to and from this Mac only, for dev servers and pages on them.
  Off by default, since it also reaches every local service (databases, Redis, Docker's TCP port), some of which
  are a way out of the sandbox. Settings → Sandbox → "Allow this Mac's network (localhost)", or
  `kurtkode --sandbox-localhost`. The mode note says "no network except to this Mac (localhost)" only when it's
  on (the `localhost` template flag), so prompts are unchanged otherwise.
- **The sandbox note.** A command started in the background that ends at once in the sandbox now gets the note a
  foreground one gets (a dev server that couldn't bind was a bare traceback). When the network was refused and
  localhost is off, the note names the setting. macOS logs a repeated denial once, so the second refusal left no
  log line: "Operation not permitted" in the output now gives the note too, and the log is checked up to three
  times.
- **A bug found on the way:** the script dropped events that arrived in the same pipe read as a command's answer
  (a quarter of single clicks lost their `console.error`). Every message read is kept now; 30 of 30 after the fix.
- **Tests.** `U13BrowserTests`, 8: the profile's rules, the setting and `--sandbox-localhost`, the mode note, the
  skill ships, a socket of its own but not others', localhost only when allowed, a server that can't bind says
  why (twice), and the script in the real sandbox with Chrome (a page's flow, a missing image, a console error, the
  screenshot and its `.gitignore`, a missing selector, a moved home, localhost denied). `BuiltinSkillTests` counts
  31. Full suite: 1263 tests; the failures were timing tests during a model load (107 pass alone) and the missing
  eval fixtures.
- **Live.** `spike/functest/cli/live_u13.py` on qwen3-coder-30b, Full Auto (sandbox), 7 of 8:
  - a page in a file: the agent typed, clicked, saw the page's TypeError and reported "MILK" and the error;
  - with `--sandbox-localhost`, a dev server's page loaded and was checked;
  - without it, the server was refused and the note named the setting, but qwen spent its 25 steps on other ways
    to start a server (even rewrote the page) instead of telling the user. A model's habit; the note and the skill
    both say to stop.
- **Vision** (the plan's first check; `live_u13_vision.py`): gemma-4-26b-a4b (loaded for it in place of
  qwen3-coder-30b with the user's OK, then swapped back) took the screenshot with the skill, read it with
  `read_file`, and answered "a green background, SAVE 37%", text drawn on a canvas that `--text` can't see. 4 of 4.
- **App** (the Debug app, bundle id `…kurtkode.u3a`, an empty home, Full Auto, qwen3-coder-30b): the same page
  check ran in the sandbox and the reply gave the list and quoted the TypeError. Settings → Sandbox shows the new
  switch, and it saves.
- **Left.** An endpoint given with `--endpoint` is assumed to take images, so a text-only model behind it gets
  screenshots it can't read (the built-in LM Studio endpoint knows better); TODO.md. Chrome still tries a few writes
  and network calls the sandbox refuses (crash reporter settings); harmless, and they show in the sandbox note when
  the check fails.

### U18 as built (2026-11-15)

- **Notebooks** (`Tools/Notebook.swift`), with no new tool, so the tool list (and its cache) is unchanged.
  - `read_file` on a `.ipynb` shows the cells, not the JSON. Each cell starts with `##### cell N [code|markdown|raw] #####`. Outputs follow under `##### output of cell N (shown only; edits here are ignored) #####`: text with ANSI codes stripped and cut at 2,000 characters, and images as `[image/png output]`. A note says how to edit.
  - `edit_file` works on that same view and writes the notebook back:
    - A cell keeps its id, metadata and outputs while its number stays.
    - A new marker (or a number used twice) makes a new cell, with an id when the format has them (nbformat 4.5+).
    - Changing the kind converts the cell.
    - Text before the first marker, or an unknown kind, is refused with the line.
  - The JSON is written as Jupyter writes it: sorted keys, the file's own indent, and Python's escaping (`json.dumps`). An edit to one cell therefore diffs as one line. A file that wasn't in that form gets a note that more changed than the edit.
  - The diff and the preview show the cell view, not the JSON.
- **CLI code colors** (`Terminal/CodeHighlight.swift`). A fenced block whose language it knows gets colors:
  - keywords magenta, strings green, comments dim, numbers yellow, the rest cyan as before.
  - Languages covered: Swift, JS/TS, Go, Rust, C-family and Java/Kotlin/C#, Python, Ruby, shell, SQL, Lua, JSON, and a generic set for YAML, TOML, Dockerfile and the like.
  - It lexes a line at a time as the reply streams. Only block comments and multi-line strings carry over to the next line, since what's printed can't be redrawn.
  - An unknown language stays all cyan, and `NO_COLOR` or a pipe gets none.
  - Found live: the screen's `TerminalText.safe` keeps only the program's own styles, and magenta wasn't one. Every keyword printed uncolored until 35 was added; a test now passes a colored line through `safe`.
- **Auto-commit** (`Agent/AutoCommit.swift`). Off by default; Settings → Generation → Git, or `kurtkode --auto-commit`.
  - After a run that ended `.completed`, the files its edit tools changed are committed, and only those (`git commit --only`, so what the user staged stays staged). Files changed by commands aren't the run's.
  - The message is the request's first line (cut to 72 characters), then `Files: …`, then the trailer (default `Generated-by: kurtkode ({model})`; empty for none). It's written without a model call, so it costs nothing.
  - It refuses when a file the run changed already had uncommitted changes before the run, and says so. It's silent outside a repository.
  - The result is a notice in the app and a status line in the CLI.
- **Dictation.** A microphone button left of the composer starts macOS's own dictation (`startDictation:`) in that window's composer. There's no speech code of ours and no new permission beyond what macOS asks for itself.
- **Found on the way: a deadlock in the full suite** (commit 43f641f).
  - Waits for child processes, their pipe reads and their stdin writes all ran on GCD's shared pool (about 64 threads). With enough git commands at once, every pool thread waited on work queued behind it: the suite hung for 5 hours.
  - They now run on threads of their own (`OwnThread.run`).
  - `ThreadStarvationTests` runs 150 git commands with stdin at once: 0.24 s now. On the old code it deadlocks past its one-minute limit.
- **Tests.** `U18NotebookTests` (6) and `U18SmallItemsTests` (8: colors, cross-line state, language quirks, the markdown path and `safe`, the message, only the run's files, staying out of the way, through `CLISession`).
  - Full suite: 1278 tests, finishing in 31 s (no hang). The failures were the missing eval fixtures and timing tests during a stall at the start; those 37 pass alone.
- **Live.** `spike/functest/cli/live_u18.py` on qwen3-coder-30b, 10 of 10:
  - the notebook's divide-by-zero fixed and a "Done" markdown cell added, other outputs kept, only the notebook changed;
  - `--auto-commit` committed `hello.py` with the request and trailer and left the user's modified file alone;
  - the live screen colored a Swift block's keywords magenta.
  - The first runs failed twice for real reasons. The magenta escape was dropped by `safe` (fixed). The check was too strict about where "at the end" falls when the notebook ends in an empty raw cell (the check fixed; both of qwen's readings were fine).
- **App** (the Debug app, bundle id `…kurtkode.u3a`, an empty home, Accept Edits, qwen3-coder-30b, auto-commit on):
  - The same notebook fix was a one-line diff, committed as `ec88c4c In sales.ipynb, the last code cell divides by zero. Change it to comput…`, with the notice under the reply.
  - Settings shows the Git section, and its switch saves.
  - The Dictate button is there. It wasn't pressed, since that turns on the microphone.
- **Left.** Pressing the mic button by hand. Colors for languages outside the list. Auto-commit of files a command changed, on purpose (a formatter's output): left to the user.

### U8 as built (2026-11-15)

The format was read first: see "U8: the format, as read" and "U8 design" under U8 above (commit 5ad473e).

- **Installing** (`Plugins/Plugins.swift`):
  - `PluginStore` keeps `~/.kurtkode/plugins.json`, `~/.kurtkode/plugins/<name>/` and `~/.kurtkode/plugin-data/<name>/`.
  - `Plugins.add` takes a git URL, `owner/repo` (GitHub) or a folder: a shallow clone, or a copy without `.git`. Nothing in the plugin runs.
  - The name is the manifest's, else the source's last part.
  - A repository that is a marketplace is refused, and the message lists its plugins.
  - `update` fetches again and swaps the folder. `remove` deletes the files and the data folder.
- **Reading.** `Plugins.read` follows Claude Code's rules:
  - `skills/` plus the manifest's `skills` (added); a lone root `SKILL.md` is one skill.
  - `commands/**` or the manifest's `commands` (replaced; paths or a `name → {source | content}` map).
  - `agents/**` or the manifest's files.
  - `hooks/hooks.json` merged with the manifest's hooks (paths, inline maps, lists).
  - `.mcp.json`, wrapped or flat, merged with the manifest's `mcpServers`.
  - Paths may not leave the plugin.
  - Names: `plugin:skill`, `/plugin:cmd[:sub]`, `plugin:agent`, MCP servers `plugin:<plugin>:<server>`, which gives Claude Code's tool names `mcp__plugin_<plugin>_<server>__<tool>`.
  - What kurtkode lacks is listed in `plugin info` and the Plugins tab: hook events and handler types, LSP servers, output styles, `userConfig`, `bin/`, monitors, MCP bundles.
- **Substitutions.**
  - `${CLAUDE_PLUGIN_ROOT}`, `${CLAUDE_PLUGIN_DATA}` and `${CLAUDE_PROJECT_DIR}` in skill, command and agent text, hook commands and MCP configs.
  - Hooks and stdio servers also get the three in their environment. Superpowers' hook checks for `CLAUDE_PLUGIN_ROOT` there before it prints Claude Code's JSON form.
  - `${CLAUDE_SKILL_DIR}` in every skill's text, not only plugins'.
  - Other `${VAR}` in a plugin's MCP config is expanded, and the approval names those variables.
- **Approval (D3).** The whole plugin's hooks and servers are approved together. The approval is a fingerprint of them as written, saved in the plugin's entry.
  - An update keeps the approval unless they changed. A test checks that a changed skill keeps it and a changed hook doesn't.
  - Unapproved: skills, commands and agents load; hooks and servers don't.
  - Asked for at `plugin add` and `plugin update` in a terminal (`--yes`), by `plugin approve`, at a CLI session's start (before its MCP servers start), from a banner in the app's chat, and from Settings → Plugins → Review and Approve.
- **Scan.** At add and update, every text file is checked for zero-width characters, bidi controls, invisible operators, soft hyphens and Unicode tags; hits show with file and line. A test plants U+200B and a tag character in a skill. Neither repository read for the format has any in a plugin component.
- **Wiring.**
  - Skills: plugins' skills come first, by their own names. `Skills.find` takes a bare name when only one skill ends with it, as models often drop the prefix; both the skill tool and the router use it, and the router reads `plugin:skill` as one word.
  - `SlashCommands.all`: commands get named `arguments` (`$target` becomes `$1`) for every custom command.
  - `AgentDefinitions.load` reads `tools` in Claude Code's list forms.
  - `Hooks.load`, `MCPConfigFile.load` (scope `.plugin`).
  - Hook handlers take `if` (a permission rule matched with kurtkode's rule matcher) and an environment.
- **Check 0.3's leftover.** Hooks are also read from `~/.claude/settings.json` (trusted), and from a project's `.claude/settings.json` and `.claude/settings.local.json`, joined to `.kurtkode/settings.json` under one project approval. The approval text names both. Kurt's own `~/.claude/settings.json` has no hooks today.
- **CLI.** `kurtkode plugin list | add SOURCE [--yes] | info NAME | update NAME|--all | remove NAME | enable NAME | disable NAME | approve NAME` (`KurtkodeCLI/PluginCommands.swift`).
- **App.** Settings → Plugins: add (a text field or Choose Folder…), on/off, Review and Approve… (a sheet listing every hook and server), Update, Show in Finder, Remove…. A chat in a project shows a banner for each plugin that's on and waiting, with Allow. Approving there reloads the project's MCP servers.
- **Tests.** `U8PluginTests`, 8 tests. They use a plugin written for them that covers each rule:
  - every component and its name;
  - the substitutions and named arguments;
  - the skipped parts;
  - waiting, then approving (the SessionStart hook's `additionalContext` through `CLAUDE_PLUGIN_ROOT`; the `if` rule running for `git push` only; turning the plugin off);
  - an update that keeps or loses the approval;
  - refusals (a marketplace, a non-plugin, paths out, a second install);
  - the scan;
  - bare names and the router;
  - Claude Code settings hooks;
  - the command line.
  Related suites: 384 tests pass. Full suite: 1286 tests in 34 s; the failures were the missing eval fixtures and timing tests during a stall at the start (those 14 pass alone).
- **Live** (`spike/functest/cli/live_u8.py`, qwen3-coder-30b, 12 of 12). Running superpowers' hook was approved by Kurt.
  - `plugin add obra/superpowers` cloned it from GitHub: 15 skills and 1 hook, waiting.
  - Unapproved, a worktree question was routed to `superpowers:using-git-worktrees`, the hook didn't run, and the session warned.
  - Approved, the SessionStart hook's "You have superpowers…" reached the model.
  - Found on the way: for a flaky-test question, the router rightly picked kurtkode's built-in `fix-flaky-tests` over superpowers' `systematic-debugging`. Six built-ins overlap superpowers' skills (debugging, TDD, plans, review), so the live question aims at one only superpowers has.
- **App** (the Debug app, bundle id `…kurtkode.u3a`, an empty home):
  - Settings → Plugins added superpowers from a folder: "15 skills, 1 hook", "Hooks and servers wait for your approval".
  - The review sheet listed the hook.
  - A chat in a project showed the banner; Allow saved the approval.
  - In a new chat, `/superpowers:` listed the skills as commands, and the reply's history held the hook's context.
- **Left.** These are in the design's "Later" list:
  - marketplaces (`name@marketplace`);
  - LSP servers;
  - output styles;
  - `userConfig`;
  - `bin/`;
  - `` !`cmd` `` in commands;
  - http, prompt and agent hooks;
  - the events kurtkode lacks;
  - reading Claude Code's own installed plugins.

### U17 as built (2026-11-15)

The spec was read first: see "U17: the spec, as read" and "U17 design" under U17 above.

- **Where.** `KurtkodeCLI/ACP/`, in three files:
  - `ACPWire.swift`: JSON-RPC lines, our requests to the client and their answers, the log, and a serializer that
    writes integers as integers;
  - `ACPMapping.swift`: tool kinds, results, diffs, permission options and decisions, plans, stop reasons, modes,
    prompt blocks; it is pure, so the tests read it directly;
  - `ACPServer.swift`: sessions, turns, commands, startup approvals, and the relay from events to updates.

  `ACPMain` is `kurtkode acp`. It moves stdout and stdin to private descriptors and points fd 1 at stderr and fd 0 at
  /dev/null.
- **Changes outside it.**
  - `MCPScope.client`, a public `MCPServerEntry` init, and `MCPHub.extra`: the editor's servers, joined after the
    config files' servers, a name already taken skipped.
  - `CLISession.startMCP(extra:)`.
  - The `acp` line in `kurtkode --help`.
- **As designed, with these details.**
  - Session ids are kurtkode's session UUIDs, so `session/load` finds the same file the app and CLI use.
  - A session's commands are sent after its `session/new` or `session/load` answer: a client may drop updates for a
    session it hasn't heard of yet. On a load, the replay comes before the answer.
  - Diffs in a permission request are the whole file, old and new. The new text comes from applying kurtkode's own
    unified diff to the file on disk (`ACPDiffApply`); if a hunk doesn't fit, the request shows the unified diff as
    text. When the edit is done, the update shows the old text, read when the call was announced, and the file as
    the edit left it.
  - A command's live output goes out as the call's content, the last 4,000 characters, at most every 0.3 s.
  - An agent error becomes a `notice` when the client takes notices; otherwise it's quoted in the reply. Status
    lines become notices, or are dropped.
  - `usage_update` carries the session's spending (`spentSoFar`) at the end of each turn.
- **Tests.** `U17ACPTests`, 14 tests. An `Editor` harness plays the client against an `ACPServer` on a mock model:
  - the wire: one line a message, integers, escapes, credentials blanked;
  - the editor's MCP servers, SSE refused;
  - diff round trips on `LineDiff.unified`;
  - prompt blocks;
  - stops, modes, plans, kinds, and an unknown outcome or error refusing;
  - requests before `initialize`, unknown methods and sessions, a relative cwd;
  - an edit asked about with its diff, then done with one;
  - a reject that changes nothing;
  - cancel while a request waits, which answers `cancelled`;
  - commands: custom, refused, unknown, rename;
  - list and load in a new server: replay before the answer, commands after;
  - plan approval as a mode switch to Full Auto;
  - project hooks asked about before the first message, run for it, and not asked again.

  Related suites (CLI, MCP, approvals, U8, U16, U18): 164 tests pass. `MCPConfigTests` needs `HOME` spelled the same
  way as `CFFIXED_USER_HOME` when both are set.
- **Live** (`spike/functest/cli/live_u17.py`, qwen3-coder-30b, 16 of 16). A client written from the spec runs
  `kurtkode acp` in drive.py's isolated home:
  - initialize, then a session with modes, then the commands;
  - an edit asked about with a whole-file diff, allowed, shown done with a diff, the file changed, the reply
    streamed, usage reported;
  - `rm` asked about as `execute`, rejected, nothing run;
  - cancelled in the middle of an essay: `cancelled`, within seconds;
  - stdout held only JSON-RPC lines;
  - a second process lists the session and replays it;
  - the log has the traffic; the env value of an editor MCP server that fails to start is blanked, and the session
    went on without it.

  Nothing reached the real `~/Library/Application Support/kurtkode`.
- **Zed, by hand (Kurt, 2026-11-15).** He worked in a throwaway project (`spike/acp/zedproj`); the traffic log had
  217 messages and no errors:
  - the edit was asked about with a diff, allowed, and `calc.py` changed;
  - a `python3 -c` check was asked about and allowed;
  - "Run ls" ran without asking (U0's read-only commands); a later command was rejected, failed, and the turn ended;
  - `/context` answered in the reply;
  - usage went out each step (9k of 32k).

  Zed's `initialize` advertises `elicitation` (form and url), `notices`, `session.compaction`, boolean config options,
  `fs` and `terminal`. So `ask_user` through elicitation, and compaction updates, would work in Zed today. Mode
  switching, cancel and history weren't tried in Zed; the live script covers them.
- **Zed setup.** 1.28.1 was installed (notarized, Zed Industries) for the gate. Driving it was declined, so the check
  was Kurt's. `~/.config/zed/settings.json` has an `agent_servers` entry, "kurtkode (test)": the usability
  build, `-m lmstudio:qwen/qwen3-coder-30b`, the isolated home, with traffic logged to
  `spike/acp/zed-traffic.jsonl`. The toy agent is in `spike/acp/toy_agent.py`.
- **App.** Nothing new in the app: sessions made over ACP are ordinary session files, listed by the same
  `SessionStore.list()` that `session/list` used in the live run. The app wasn't opened for this item.
- **Left.**
  - The client's `fs/*` (unsaved buffers) and `terminal/*`.
  - `elicitation` for `ask_user`.
  - Model choice as a session config option.
  - `session/delete`; v2.

### U9 as built (2026-11-17)

- **Catalog** (`AgentCore/Plugins/Recommended.swift`): `Recommended.all`, four entries fixed in the code, as
  designed: Context7 and GitHub as MCP servers, superpowers as a plugin, spec-kit as a project setup pinned to
  `specify-cli==1.4.2`.
  - `addServer` writes the user's `~/.kurtkode/mcp.json` through `JSONSerialization`, so other servers, `${…}`
    values and keys of the user's own stay as written. A file that isn't valid JSON, or a different server by that
    name, is refused with the file untouched; the same server again, or the same URL by another name, says so.
  - `withSignInApp` puts GitHub's client id and callback port in `"oauth"` when given.
  - `state` reads the user's file, the plugin store, or the project's `.specify/` and
    `.claude/skills/speckit-specify/SKILL.md`.
  - `runSetup` finds the program on the login shell's PATH (or says how to install uv), runs it in the folder through
    `Subprocess` with a 10-minute limit, streams its output, and reports how it ended.
- **CLI** (`KurtkodeCLI/RecommendedCommands.swift`): `kurtkode recommended [list]`, `kurtkode recommended add NAME
  [--yes]`, and for GitHub `--client-id ID --callback-port PORT`. A plugin goes through `PluginCommands.report`, so
  its hook asks at the terminal as `plugin add` does. spec-kit runs in the current folder, after showing the command
  and the folder and asking (`--yes` skips that; with no terminal and no `--yes`, nothing runs).
- **App** (`App/Sources/Views/RecommendedSettings.swift`): a Recommended section at the top of Settings → Plugins.
  Add for Context7 and superpowers; Add… for GitHub (a sheet for the optional client id and port); Set Up in a
  Project… for spec-kit (a sheet with the project, the command, the output while it runs, and Stop). Each row shows
  "Added: …" and, after an add, its next step. Adding a server reloads the running projects' MCP hubs.
- **Differs from the design.**
  - spec-kit's sheet starts with the first open chat's project chosen. The pop-up and the folder panel still change
    it, and the folder and command show before Run.
  - A failed setup says how it ended ("exit 3", "stopped after 10 minutes").
- **Found and fixed: commands inherited a blocked signal mask** (`Tools/Subprocess.swift`). Every command kurtkode
  runs through `Subprocess`, the bash tool's included, is spawned from a thread that blocks signals, and `posix_spawn`
  passes the mask on. `POSIX_SPAWN_SETSIGDEF` reset the handlers but not the mask. uv (tokio) never saw SIGCHLD and
  waited for good after spec-kit had finished, and it ignored SIGTERM. `Background.swift` already cleared the mask
  for background jobs (for SIGTERM); `Subprocess` now does too. Any `uv run`/`uvx` started from the bash tool had the
  same hang.
- **Unit** (`U9RecommendedTests`, 8 tests): the catalog; writing the user's file (kept content, an invalid file left
  alone, a name clash, the same URL); GitHub's sign-in app; the command's list and adds, and its argument errors; a
  plugin added with its hook waiting; spec-kit through a stand-in `uvx` (shown and refused without confirmation, run
  with `--yes` in the folder with the exact arguments, its skill found by `Skills.load`, "already"); its failures (no
  `uvx`, a nonzero exit, nothing written); and a command spawned from a thread with SIGCHLD and SIGTERM blocked starts
  with neither blocked (perl reads its own mask; this test fails without the fix). Related suites (plugins, MCP
  config, OAuth, CLI) 68 of 68. The full suite: 1,312 tests; the failures were timing tests under load (the model,
  an app build and the suite at once) and the eval fixtures not copied into this worktree; the 14 failed tests pass
  run alone.
- **Live, CLI** (`spike/functest/cli/live_u9.py`, qwen3-coder-30b, drive.py's isolated home; spec-kit's real
  installer run with Kurt's OK):
  - the list, nothing added; Context7 added to the isolated home's file;
  - GitHub added; `kurtkode mcp login github` without an app stopped with how to register one, and the stand-in
    browser wasn't opened;
  - superpowers cloned from GitHub (7.0.2, 15 skills, 1 hook), its hook not approved;
  - spec-kit: refused with no terminal and no `--yes`; with `--yes`, spec-kit 1.4.2 wrote nine `speckit-*` skills;
    `kurtkode -p "/speckit-specify A command-line tool that counts the words…"` loaded the skill and wrote
    `specs/…/spec.md` ("Feature Specification: word-counter-cli");
  - the list then showed all four added.

  The first run failed only at spec-kit's setup, which hung until the 10-minute limit: the signal-mask bug above.
  After the fix, the rerun passed every step but Context7's: that time qwen listed MCP resources and stopped without
  calling a tool or answering. (The check had passed on the tool names in the server's instructions; it now looks for
  real calls.) Three more runs of the same question each called `resolve-library-id` then `query-docs` and answered
  `requests.get`: qwen used Context7 in 4 of 5 command-line chats.
- **Live, app** (the Debug app, bundle id `…kurtkode.u3a`, an empty home, qwen3-coder-30b):
  - the section showed the four entries; Add wrote Context7; GitHub's sheet wrote the client id and port typed in;
    superpowers was added ("15 skills, 1 hook") and the next chat showed its hook's approval banner (Not Now was
    chosen: running the hook wasn't asked for);
  - a chat asked to use Context7 had both its tools and the server's instructions, but qwen answered from a Python
    probe instead of calling them;
  - spec-kit's sheet, after the fix, ran the real installer in the chat's project and said "spec-kit is set up in
    appproj", with nine skills written; a second run in another project checked that the sheet fits the window with
    the output showing (it didn't at first; the output area is shorter now).
  - The folder panel (Choose Folder…) is another process, which the computer-use grant didn't cover, so it wasn't
    driven.
- **Left.** Removing from the list (the MCP tab and the plugin's Remove do it); updating spec-kit's pin; a list
  fetched from anywhere.
