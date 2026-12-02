# Usability research: what Claude Code, Codex, opencode, Antigravity and others offer that kurtkode lacks

2026-11-09. Research for making kurtkode comparable to Claude Code, Codex, opencode and Antigravity on usability
for coding and research. The plan that follows from it is USABILITY_PLAN.md.

## How this was produced, and how far to trust it

- **kurtkode inventory:** one read-only pass over the docs and source at 048e750. Nothing was run. The "missing"
  claims for LSP, repo map, ACP, plugins and a browser tool were re-checked with a grep over the Swift sources.
- **Outside research:** four web passes (Claude Code and Codex; open-source agents; agent-first IDEs and research
  products; plugins, MCP servers and skills). Weak spots:
  - the Claude Code and Codex changelogs were readable only for about the last month (Claude Code 2.1.311–2.1.321,
    Codex CLI 0.163–0.167);
  - plugin popularity is GitHub stars only, some counts looked implausibly high, and no first-hand endorsement
    quotes were found;
  - nothing was retrieved from Thorsten Ball, Geoffrey Huntley, Latent Space or specific HN threads;
  - the Claude Code plugin manifest format, the ACP spec and the MCP OAuth flow were **not read**. Each plan item
    that depends on one starts by reading it.
- **Not checked in kurtkode:** whether read-only shell commands are auto-approved outside plan mode
  (`Permissions.swift:138` has a `readOnly` check for plan mode), and which of `edit_file` / `apply_patch` each model
  is offered.

## Where kurtkode stands

**Has already** (so not in the plan): plan mode with `present_plan`, four permission modes, allow/ask/deny rules,
seatbelt sandbox, dangerous-command detection, checkpoints and `/rewind`, `task` subagents (custom, parallel,
background, worktree-isolated), worktree sessions, eight hook events, skills (30 built in, plus `.agents/skills`,
`.claude/skills`), custom slash commands, AGENTS.md / CLAUDE.md, per-project memory, @-mentions, compaction,
`/context`, session resume/fork/search/export, queued messages and steering, `-p` with `json` / `stream-json`,
cross-vendor `/review`, after-run test check, background shell commands, image and PDF reading, notifications.

**Ahead of the field:** per-request cost accounting, the model pool with a cheap-first cascade and escalation, the
skill router for small models, the eval harness, and the wire log / replay / journal debug tooling. No surveyed
tool has these as a set.

**Missing or partial:**

| Area | State in kurtkode |
|---|---|
| Web search | Provider-native only (Anthropic, Gemini, OpenAI Responses), behind a Settings toggle. Other models get none |
| Research mode, citations | None |
| Per-edit feedback (LSP diagnostics, lint) | None. Tests are checked after the run (`Agent/TestSuite.swift`) |
| MCP | stdio and Streamable HTTP work. No OAuth, no legacy SSE, no prompts as commands, image results are a placeholder, every tool's schema is always sent |
| Plugins, marketplaces | None |
| Diff review | Inline line comments and revert on snapshot scopes. No per-hunk accept/reject, no review on git bases |
| Browser / visual verification | None |
| Repo map, symbol search | None |
| Editor integration (ACP) | None (only open-at-line) |
| Scheduled and looping runs | None; `/goal` and `/loop` wait on a decision about limits (TODO.md) |
| Notebook editing | None |
| CLI polish | No syntax highlighting or tables; untested in Terminal.app and iTerm2 |

## What the other tools do

### Claude Code (Anthropic)

- One engine across terminal, IDE extensions, desktop app, web and mobile.
- **Agent view** (`claude agents`): one screen of background sessions grouped by state, each in its own worktree,
  with peek, reply and notifications. Research preview.
- **Auto permission mode**: a server-side check replaces per-action prompts; default since 2026-08. Willison:
  "Confirmation fatigue is real", but he cites about an 11% miss rate on harmful cases and still advises a sandbox.
- Hooks, skills, plugins with marketplaces, subagents and agent teams.
- MCP with tool search (schemas deferred and loaded on demand), background MCP tasks, form and link cards.
- `/code-review` with a findings-by-severity card; a multi-pass cloud review; GitHub review on every PR.
- `/loop`, desktop scheduled tasks, cloud scheduled tasks.
- Remote control from phone or browser, cloud sessions, Slack.
- Chrome integration for debugging live web apps.
- Hold-space voice dictation.

### Codex (OpenAI)

- `codex --search` for live web search; image paste with previews.
- Git checkpoints before and after tasks.
- Subagents; an agent command center (`codex agents`) with unread markers and a repo filter.
- `/review` against uncommitted changes, a commit or a base branch, without touching the tree.
- Mid-response steering, `/side` conversations, `/presets`, `/keymap` with a leader key, transcript search.
- Memory v2 with import from other agents.
- `codex exec` for CI; `codex cloud` submits work and applies results locally.
- Plugins browsable in the CLI from marketplaces; skills; AGENTS.md.

### Open-source agents

- **opencode:** built-in LSP client that feeds diagnostics back after edits; Tab between `plan` and `build` agents;
  client/server design (the TUI is one client of an HTTP+SSE server) with pairing links; session share links; ACP
  mode.
- **Aider:** tree-sitter repo map fitted to a token budget; architect/editor model split; per-model edit formats;
  auto lint and test, then fix; auto-commit and `/undo`; watch mode (`AI!` comments); a public edit benchmark.
- **Cline:** Plan/Act, checkpoints, memory bank, browser use, MCP marketplace, Kanban for parallel agents.
- **Goose:** recipes (parameterised YAML workflows). One review reports Block's red team compromised a laptop
  through a poisoned recipe with invisible-Unicode injection: shared recipes, skills and plugins are code.
- **Crush:** parsed bash safety (read-only commands auto-approve, mutating ones ask); mid-session model switch;
  auto-discovery of local models; LSP; MCP with OAuth; `crush serve` shares sessions across clients.
- **Amp:** *handoff* replaced compaction (a new thread with a stated goal and reviewable selected context); the
  *oracle*, a stronger model called for planning and review; shareable threads.
- **Pi (Mario Zechner):** four tools and a system prompt under about 1k tokens; deliberately no MCP, no plan mode,
  no subagents; full token and cost tracking; session branching.
- **Gemini CLI:** checkpointing, headless JSON, sandbox and trusted folders.

### Agent-first IDEs and managers

- **Antigravity:** agents emit *artifacts* (task lists, implementation plans, screenshots, browser recordings)
  that the user comments on inline before execution. Reviewers call comment-on-plan the best part. Complaints:
  quota exhaustion with no top-up, and concurrent conversations editing one file with no per-conversation tracking.
- **Cursor:** up to 8 parallel agents per prompt, each in a worktree, to compare attempts; plan mode with one model
  planning and another building; in-editor browser; Bugbot PR review with rules learned from feedback.
- **Kiro:** spec-driven (requirements, design, tasks before code); steering files; event hooks.
- **Zed:** one multibuffer of all agent edits for review; ACP so any agent plugs into the editor.
- **Warp:** the agent drives interactive terminal programs (REPLs, debuggers); `/plan` checkpoint.
- **Conductor, Claude Squad, Vibe Kanban:** parallel-agent managers; all isolate in worktrees; diff review with
  comments back to the agent. Vibe Kanban is sunsetting.

### Research features

- Deep-research products run plan, then minutes of browsing, then a cited report.
- Anthropic's multi-agent research: a lead plans and parallel subagents search. Reported 90% better than a single
  agent on an internal eval at about 15× the tokens of chat. Early failure: 50 subagents for a simple query.
- A 2026-04 preprint (arxiv.org/pdf/2604.03173) found deep-research agents hallucinate 3–13% of URLs and 5–18% do
  not resolve. Advice across sources: check every citation against its source.
- Willison's Showboat and Rodney (2026-02): the agent builds a Markdown demo of commands, output and screenshots,
  because passing tests do not prove the software works.

## Plugins, MCP servers and skills

Stars as seen on GitHub on 2026-11-09; check before quoting.

| Item | What it does | Evidence | Note |
|---|---|---|---|
| Context7 | Version-specific library docs | 64.4k stars | Now also ships a CLI and skills |
| GitHub MCP | PRs, issues, repos | 34.4k | Hosted with OAuth; `--toolsets` and read-only mode to limit context |
| Chrome DevTools MCP | Traces, network, console, automation | 55k | About 18k tokens of tool schemas; has a CLI |
| Playwright MCP | Browser automation | 39.4k | Its README says CLI-plus-skills is more token-efficient for coding agents |
| Serena | LSP-based semantic retrieval and editing | 31.2k | GPL-3.0 |
| superpowers (Jesse Vincent) | Brainstorm, plan, TDD, review skills | 315.2k | Installs on Claude Code, Codex, Cursor, Gemini CLI |
| spec-kit (GitHub) | Spec-driven development | 149k | |
| compound-engineering (Every) | Plan, work, review, record learnings | 26k | 37 skills |
| wshobson/agents | 94 plugins, 202 agents, 185 skills | 42.4k | Markdown with per-tool adapters |
| anthropics/skills | Document skills, spec, template | 191k | |
| beads (Steve Yegge) | Dependency-graph issue tracker for agents | 28.6k | |
| claude-mem | Memory through hooks and MCP search | 115.4k | |
| ccusage | Usage and cost from local logs | 19.4k | kurtkode's cost reporting already exceeds it |
| sandbox-runtime (Anthropic) | Seatbelt / bubblewrap plus domain-allowlist proxy | 7.1k | Beta |

**The MCP criticism.** Zechner measured Playwright MCP at about 13.7k tokens and Chrome DevTools MCP at about 18k,
against about 225 for a README plus a CLI. Ronacher argues skills add no tool definitions and reuse bash.
Anthropic's "Code execution with MCP" post reports 150k tokens cut to 2k by loading only the tools needed.
Mitigations in the field: deferred tool loading (Claude Code's tool search), toolsets (GitHub MCP), per-agent tool
scoping.

**Standards:** AGENTS.md (over 60k projects, Linux Foundation); SKILL.md (agentskills.io, `.agents/skills/`
convergence); MCP (the 2026-07-28 revision adds a stateless core, MCP Apps, Tasks, tighter OAuth; seen only as a
release candidate); ACP (editor-to-agent).

## What reviewers value most, and the pitfalls

**Valued:**

1. Context control and visibility (Pi, Amp's handoff, session branching). kurtkode's debug tooling is strong here.
2. A git safety net (checkpoints, undo). kurtkode has it.
3. Mechanical feedback loops: lint, tests and LSP diagnostics after edits. **kurtkode's largest coding gap.**
4. Plans as editable, commentable artifacts.
5. Relief from permission prompts without giving up a sandbox.
6. Parallel agents with a review inbox; review is the bottleneck (one source: PR review time up 91% on AI-assisted
   teams).
7. Verifiable artifacts (screenshots, demos) over raw logs.
8. Cost transparency. kurtkode leads.

**Pitfalls:**

- MCP tool bloat.
- Auto-compaction losing instructions.
- Shared recipes, skills and plugins as an injection vector.
- Memory-bank files and mode proliferation: no evidence of value found.
- Subagents are contested (Zechner: black boxes with poor context transfer).

## Recommendations

In priority order; USABILITY_PLAN.md turns these into items U1–U18.

1. **Web search for every model**, not only the provider-native tool.
2. **Research mode**: lead plans, cheap subagents search in parallel, a separate pass fetches and checks every cited
   URL. The citation check is the differentiator.
3. **Per-edit feedback**: a configured check command first, then LSP diagnostics. Also a grounded failure signal
   for the escalation cascade.
4. **Finish MCP**: OAuth, deferred tool loading that keeps the prompt cache, prompts as commands, image results.
5. **Claude Code plugin and marketplace compatibility**, with plugins treated as untrusted code.
6. **Review flow**: per-hunk accept/reject, review on git bases, comments on the plan before execution.
7. **Browser verification through a CLI skill**, screenshots read back as images.
8. **Handoff** as an alternative to compaction; measure it.
9. **Repo map** for weak and local models; measure it.
10. **ACP server mode** for editor integration.
11. **Budget-capped `/goal`, `/loop` and scheduled runs**; a GitHub Action.
12. **Smaller:** notebook editing, CLI syntax highlighting and tables, optional auto-commit, voice dictation.

**Not recommended:** a large bundled MCP set; memory-bank files and many custom modes; cloud agents (against the
local, pay-as-you-go design); a server-side auto-permission classifier.

## Sources

- Claude Code: code.claude.com/docs/en/overview, /changelog, /agent-view
- Codex: learn.chatgpt.com/docs/codex/cli, /docs/changelog
- opencode.ai/docs; aider.chat/docs; docs.cline.bot; github.com/charmbracelet/crush;
  github.com/google-gemini/gemini-cli; ampcode.com/manual; zed.dev/acp
- mariozechner.at/posts/2025-11-30-pi-coding-agent, /posts/2025-11-02-what-if-you-dont-need-mcp
- lucumr.pocoo.org/2025/12/13/skills-vs-mcp, /2025/12/17/what-is-plan-mode
- anthropic.com/engineering/code-execution-with-mcp
- simonwillison.net/tags/claude-code, /2026/Feb/10/showboat-and-rodney, /2025/Jun/14/multi-agent-research-system,
  /2025/oct/5/parallel-coding-agents
- developers.googleblog.com/build-with-google-antigravity-our-new-agentic-development-platform
- cursor.com/changelog/2-0; kiro.dev/blog/introducing-kiro; zed.dev/docs/ai/agent-panel
- arxiv.org/pdf/2604.03173
- agents.md; agentskills.io; blog.modelcontextprotocol.io/posts/2026-07-28-release-candidate
- GitHub: upstash/context7, github/github-mcp-server, ChromeDevTools/chrome-devtools-mcp, microsoft/playwright-mcp,
  oraios/serena, obra/superpowers, github/spec-kit, EveryInc/compound-engineering-plugin, wshobson/agents,
  anthropics/skills, anthropics/claude-plugins-official, steveyegge/beads, anthropic-experimental/sandbox-runtime
