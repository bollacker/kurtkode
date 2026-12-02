# I8: warm-pair step routing — plan

Status: plan, 2026-11-07. Nothing built yet. Background: COST_IDEAS.md I8 and §6 "I8 probe".

## Why

The bill that matters is long interactive sessions on a frontier model, where each request re-reads the whole context. At
370k tokens, an Opus 5.5 request costs $0.074 just for the cache read. The same step on Haiku 5.5 costs $0.0185: $0.05/M
above 100k against $0.20/M. Output is $2.50/M against $20/M.

The I8 probe showed that two models can share one session without rewriting it:
- A model that comes back reads its cache up to where it last stopped.
- It pays only for the tokens added since.
- This holds with thinking blocks in the history, and in the middle of a tool loop.

So sending some steps of a session to Haiku, with the same context, cuts the dominant term for those steps by 4×.

Sonnet is no use as the cheap model here: it reads the cache at the same $0.20/M as Opus. Haiku 5.5 takes 1M tokens
(OpenRouter's listing), so long sessions fit.

**Costs of the pair:**
- Haiku's first visit writes the whole context once: 1h writes at $1/M above 100k, so about $0.37 at 370k. That pays back
  after about 7 routed steps.
- Each later switch writes only the delta.
- Both caches have to stay warm: each model needs a request within the TTL.

**The question the build answers:** which steps can go to Haiku without losing quality. The probe could not answer that.

## What exists

- **`AgentLoop.turn(on: FallbackModel?)`** already sends one step to another client and model, with its own history
  shape. The fallback path uses it when the main model's tool call is lost.
  - Thinking from the other model is stripped (`AnthropicWire.assistantBlocks`), and the probe showed that is
    cache-stable.
  - Only the main model gets the reasoning setting, the forced `task` call, provider routing and the prompt print
    (`PromptPrint`, `lastKept`). The fallback gets none of these.
- **`ModelPool`** has tiers (local, cheap, standard, frontier) and roles (main, subagent, judge, summarizer, reviewer),
  but no role for a step worker.
- **`PriceList.switchNote`** says "switching back costs as much again". The probe showed that is wrong while the old
  model's cache is warm.
- **The cascade** (`EvalKit/Cascade.swift`) drives multi-prompt CLI sessions, but every task gets a new session.
- **No long sessions to measure on.** The eval runs are 20–30 steps at under 100k tokens, and the app's sessions are
  tests. The long sessions are Claude Code's own logs.

## Design

### Mechanism (one build, policies plug in)

- **`AgentConfig.worker: WorkerModel?`**
  - The cheap model: client, model, history shape, reasoning setting and endpoint.
  - A new pool role, `worker`.
  - Reasoning stays fixed for the session, because an effort change resets that model's message cache (CACHING_PLAN 1.6).
- **`AgentConfig.routing: StepRouting`**, a policy, `.off` by default.
  - Before each step, the loop asks the policy main or worker, given what it knows: the last reply's calls and results,
    errors, the step number in the turn, both models' last-visit times, and the context size.
- **One request builder for both models.**
  - Generalize `turn(on:)` so a worker step gets the full treatment: reasoning, cache TTL and cache key, provider routing,
    and a prompt print kept *per model*. Today `lastKept` is the main model's only; the cache predictor and
    `kurtkode cost cache` need one per model.
  - The forced `task` call and the delegation threshold stay with the main model.
- **Accounting.**
  - `CostEntry.purpose` gains `.workerReply`.
  - The run record carries the worker model, routed steps, escalations, and cost by model.
  - `kurtkode inspect` already shows each request's model.
  - `kurtkode cost cache` gains a miss cause: "the pair's other model's first visit".
- **No warmth rule.** Phase 0 dropped it. The worker's cold visits (first visits and re-warms after a pause) cost only
  about 3% of what routing saves. A rule that keeps a cold worker away from big prompts stops it from ever warming in the
  sessions that matter most. Keep the worker's first visit early anyway: it is cheapest then.
- **Escalation.** These signals send the next step back to the main model:
  - a tool error;
  - a non-zero test or build exit after the worker's edit;
  - an edit refused;
  - the same call repeated;
  - the worker calling `hand_back(reason)`;
  - a worker step budget.

  The main model sees a short note saying why.
- **Display.** The CLI's live screen and the app's timeline show which model ran each step. The status line adds the
  pair's spend.
- **Fix `switchNote`.** It should say that switching back to a model costs only the new tokens if that model was asked
  within the cache's TTL.

### Policies to compare

| policy | rule | for |
|---|---|---|
| R0 off | main model only | baseline |
| R1 alternate | worker every other step | reference: mini-swe-agent's "roulette" result |
| R2 follow-through | main on a human turn's first step and after any escalation signal; worker after a step whose calls all succeeded (reads, passing tests, applied edits) | no extra calls, no prompt change |
| R3 hand-off | the main model calls `hand_off(instructions)` when the next steps are mechanical; the worker continues with the full context until it ends the turn, calls `hand_back`, or escalates. Optionally the main model writes the final answer | the main model decides what it can delegate |

R2 and R3 are the candidates. R1 is the reference.

R3 differs from the existing `task` subagent: the subagent starts from a fresh, small context (good for exploring), while
the hand-off keeps the whole context warm. That suits steps that need the conversation, such as applying a settled
edit, iterating on tests or following up on a review.

## Measurement

**Long sessions, made from the bank: `--chain`.**
- One CLI session runs 4–6 tasks from one upstream repo in a row: cel01→05, or opa01→06.
- Before each prompt, the harness puts that task's snapshot into the project folder. A user pulling new commits does the
  same thing.
- Each task is checked by its own gold check.
- The context carries every earlier task, so it grows into the 100–300k range: the "context from a finished task" that
  makes real sessions expensive.
- This builds on the cascade's CLI-session driver.

**Metrics:**
- per-task pass rate;
- cost per chain, with cost by model;
- share of steps routed;
- escalations;
- requests per task;
- prompt tokens at each task's start.

**Main model for the A/B: Sonnet 5.5.**
- It has the same $0.20/M cache-read price as Opus, so routing's saving on the read term is the same.
- Its writes and output cost half as much, so an arm costs about half.
- One Opus confirmation run comes at the end.

**Gate:**
- R2 or R3 cuts cost per chain by at least 20% against R0.
- Pass rate is not lower beyond noise.
- Chains are paired by task.
- Watch the repair rate. Phase 0 puts break-even at 0.58 extra main-model requests per routed request (below).

## Phases

| # | what | cost | output |
|---|---|---|---|
| 0 | **Done 2026-11-07, free:** ceilings on Claude Code's logs (results below) | free | go for phase 1 |
| 1 | **Done 2026-11-07 (below). Mechanism:** `WorkerModel`, `StepRouting` (R0–R3), the per-model prompt print, accounting, escalation, the `switchNote` fix, `--worker` and `--routing` on the CLI and in the eval. MockServer tests: each policy's choices; each model's prefix stays byte-stable across a switch; escalation; the warmth rule | free (local tests) | a branch with tests passing |
| 2 | **Done 2026-11-07/08 ($3.69 + $1.99 re-pilot with the cache fix, below).** `--chain` in kurtkode-eval, and a pilot: one cel chain on Haiku alone, Sonnet alone, and Sonnet+Haiku with R2 | about $2 | the chain runs; context reaches 100k+; records show the routed steps |
| 3 | **The A/B:** Sonnet main, R0/R2/R3, cel and opa chains, 3 trials each | about $70 for 18 chains: a baseline Sonnet chain of 5 tasks is about $5 (125 requests at about 110k average context: $2.75 reads, $1.75 output, $0.80 writes), and routed arms should cost less. Asked first: over the $20 step rule. A cheaper first cut is R0 against the better of R2/R3 from the pilot, on cel only: about $25 | §6 result in COST_IDEAS.md |
| 4 | **If it passes:** one Opus+Haiku confirmation, the app UI, and a default (off, or R2 for frontier main models) | about $20 (an Opus chain costs about twice a Sonnet one) | a decision on defaults |

## Phase 1: what was built (2026-11-07)

Where it is: worktree `~/git/kurtkode-routing`, branch `step-routing` (from main 4fd9536), uncommitted.

**Code:**
- `Agent/StepRouting.swift`:
  - `WorkerModel`;
  - `StepRouting` (off, alternate, follow-through, hand-off);
  - `StepOutcome.of(messages)`, which turns what came after the last reply into start, ok or trouble;
  - `StepRouter`, a pure state machine with a 12-step worker streak limit;
  - the `hand_off` and `hand_back` tools.
- `AgentLoop`:
  - `AgentConfig.worker` and `.routing`;
  - a per-step choice before each request (`turn(on:routed:)`), which gives the worker its own reasoning setting and prompt print;
  - a second cache ledger (`lastKeptWorker`) and cost purpose `.workerReply`;
  - hand-off calls answered by the loop.
  - Delegation and the plan-limit fallback keep their steps on the main model. Subagents never route.
- Run record:
  - `RunSetup.workerModel` and `.routing`;
  - `RunOutcome.workerSteps` and `.escalations`.
  - `Spending` counts worker steps under the worker's model.
  - `kurtkode inspect` lists worker spend.
- `PriceList.switchNote` now says a warm model comes back for the new tokens only.
- CLI: `--worker SPEC` and `--routing POLICY`; follow-through when only `--worker` is given.
- kurtkode-eval: the same two flags, for the turn runner and bank runs. Both go into the config fingerprint.

**Tests:** `StepRoutingTests` has 8 tests:
- the outcome classifier;
- each policy's choices;
- the loop with follow-through and with hand-off on a mock server. Request models come out as main, worker, main. The tool list is byte-identical for both models. Cost purposes are right.
- off-with-a-worker;
- the new `switchNote`.

Full suite: 1,127 tests. The only failures are:
- timing tests that pass when rerun alone (load);
- the real-fixture consistency test, because the fixtures aren't in the worktree.

**Changes from the design above:**
- **No warmth rule** (phase 0).
- **Escalation notes go on the reply's notes,** not into the conversation. The main model already sees the failing result, and an added message would only cost tokens.
- **In hand-off, the worker's final answer ends the turn.** The main model doesn't rewrite it. Phase 3 can test a "main model answers" variant if quality calls for it.

**Not done yet:**
- **Display:** the CLI's live screen and the app's timeline don't show which model ran a step yet. `kurtkode inspect` and the reply notes do.
- **App settings:** the app has no setting for this; only the CLI and the eval have flags.
- **`kurtkode cost cache`:** it has no separate miss cause for a worker's first visit. Worker misses are classified against the worker's own previous request.

## Phase 2 results (2026-11-07, $3.69)

`--chain` is built: `Chain.swift` and `kurtkode-eval --chain`, with `ChainTests`. Pilot on cel01→05, one trial each:

| arm | passed | $ | requests |
|---|---|---|---|
| Haiku alone | 5/5 | 0.25 | 67 |
| Sonnet alone | 5/5 | 1.48 | 67 |
| Sonnet + Haiku, R2 | 5/5 | 1.96 | 105 (78% on Haiku) |

R2 cost 32% more. Details are in COST_IDEAS.md §6 ("I8 pilot"). In short:

- **A cache bug.** Sonnet's returns after 18 or more new messages missed its cache: the server's lookup doesn't reach back to its last request's mark. It rewrote 245k tokens, about $0.41.
  - **Fix to build:** on a return, mark a breakpoint at the end of the model's own last request (`lastKept`, `lastKeptWorker`).
- **The trajectory grew.** Mixing models took 105 requests against 67, and a larger context. Every token Haiku adds is still written at Sonnet's price when Sonnet comes back. Fixed, R2 would still be about even.

**Re-pilot with the fix (2026-11-08, $1.99), set `i8-pilot2`:**
- **R2 fixed:** 5/5 for **$0.62**, against $1.48 for Sonnet alone (−58%). It took 70 requests, 61 of them on Haiku, and none of Sonnet's 8 returns missed its cache.
- **R3:** 5/5 for $1.37, but Sonnet never called `hand_off`, so the arm was Sonnet alone. It needs a system-prompt nudge before it can be tested.
- **Haiku alone also passes cel 5/5, for $0.25.** So cel can't show whether R2 keeps Sonnet's quality.

**Next, a redesigned phase 3, asked first (over $20):**
- Arms: Haiku alone, Sonnet alone, and R2, on sets where Haiku alone fails some tasks.
- R3 only after a nudge in the system prompt.
- 3 trials each.
- R2 is worth shipping if its pass rate is near Sonnet's and its cost is well under it.
- Sets where Haiku alone failed in earlier evals (Haiku / Sonnet pass rates):
  - sqg: 8/12, with sqg01 at 0/3.
  - rd: 19/23 against Sonnet's 10/10, with rd04 at 0/3.
  - opa: 65/72, with opa06 at 7/12.
  - kk: 13/15 against Sonnet's 5/5.
- **Proposed:** chains on sqg01–04, rd01–05 and opa01–06; 3 arms × 3 trials. At the pilot's prices, about $3.5 a set per trial, so **about $30–35**.

## Phase 3, sqg only (2026-11-08, $16.28)

| sqg01–04, 3 trials | passed | $ a chain |
|---|---|---|
| Sonnet alone | 11/12 | 3.50 |
| Haiku alone | 7/12 | 0.94 |
| R2 | 6/12 | 0.99 |

R2 fails the gate: its quality is Haiku's. rd and opa were not run.

**Correction (2026-11-08): sqg01 is not Haiku stopping early.** All 8 sqg01 failures in the Haiku, R2 and R2v arms
ended `truncated`: a Haiku reply spent the whole 16,384-token output limit on adaptive thinking (12–16k characters of
summary, no text, no call), and the loop ends a run on a cut-off reply with no calls. Sonnet never hit it.

### R2v, the main model ends the turn (2026-11-08, $4.70)

`--routing checked`: a worker reply with no tool calls is kept (paid, noted) but not sent; the main model takes that
step on the same history, and only it ends the turn. A reply cut off at the output limit is not set aside, so it still
ends the run.

| sqg01–04 | passed | $ a chain | requests a chain |
|---|---|---|---|
| Sonnet alone | 11/12 | 3.50 | 72 |
| R2v checked (2 chains; the $10 cap stopped the third) | 4/8 | 2.35 | 124 (83% on Haiku) |
| R2 | 6/12 | 0.99 | 68 |
| Haiku alone | 7/12 | 0.94 | 106 |

R2v also fails the gate: same tasks as R2 (sqg02 and sqg04 pass, sqg01 and sqg03 fail), at 2.4× R2's cost. Sonnet
coming back at each finish made the runs longer (sqg01 went to the 60-step limit once, 49 steps on Haiku), not better.
Checking the finish isn't enough when the steps before it are Haiku's.

**What's open:** the truncation. A thinking-only reply cut at the limit could get one nudge (as a repeating reply does),
or the worker could run with a lower effort or a larger output limit. That would raise Haiku alone and R2 on sqg01, and
Haiku alone at $0.94 is the bar any routing has to beat.

### The thinking-cut fix, Haiku alone again (2026-11-09, $3.30)

The loop now answers a reply that spent the whole output limit thinking (no text, no call) with a nudge, twice in a row
at most, instead of ending the run (`AgentLoop`, `thinkingCut`; test `aReplyCutOffWhileThinkingIsAskedAgainTwiceInARow`).
Set `i8-phase3-fix`, log `spike/cost-ideas/i8-p3fix-sqg-haiku.log`.

| Haiku alone, sqg01–04 | passed | $ a chain | runs ended truncated |
|---|---|---|---|
| before the fix | 7/12 | 0.94 | 3 (all sqg01) |
| with the fix | 6/12 | 1.10 | 0 (4 nudges, in one chain) |

The fix works, and it's worth keeping for every model: no run ended cut off. But it doesn't change Haiku's quality on
sqg. With room to finish, sqg01 still fails 3/3, in 32–60 steps: Haiku changes the existing tests in
`tests/dialects/test_dialect.py` to fit its change, and misses the hidden `APPROX_PERCENTILE(col, 2, 0.5, 0.01)` case.
So the truncation was hiding a real failure, not causing one.

**I8 conclusion:** on a set Haiku fails, no routing policy tried here keeps Sonnet's quality (R2 6/12, R2v 4/8, Sonnet
11/12). Step routing to Haiku is a saving only where Haiku alone would do (cel), and there Haiku alone is cheaper still.

## Risks

- **Haiku's mistakes cost more than its steps save.** A bad edit costs main-model steps to repair. R2's escalation rules
  and the pass-rate gate are the guard.
- **The router's own overhead.** R3 adds `hand_off`/`hand_back` calls and tool definitions. The tool list must be the
  same for both models from the session's start, or the first switch rewrites the context.
- **Cold worker caches in interactive use.** A human pause longer than the TTL makes Haiku's next visit a full write.
  Phase 0 found this cheap: $62 of cold visits against about $2,000 saved.
- **Chain realism.** Swapping snapshots between prompts leaves stale file contents in the context, and so does real use
  after a pull. It's still not a recorded real session. A real-session check comes in phase 4.
