# kurtkode GitHub Action

Runs `kurtkode -p` once on a prompt in the checked-out repository, with a dollar limit, and returns its JSON result.
It needs a macOS runner: kurtkode builds with Swift 6 and runs commands under `sandbox-exec`.

```yaml
jobs:
  tidy:
    runs-on: macos-15
    steps:
      - uses: actions/checkout@v4
      - id: kk
        uses: bollacker/kurtkode/github-action@main
        with:
          prompt: Fix the failing unit test in Tests/, run the tests, and stop when they pass.
          limit: '1.50'
          model: anthropic/claude-sonnet-4.5
          api-key: ${{ secrets.OPENROUTER_API_KEY }}
      - run: echo '${{ steps.kk.outputs.result }}' | jq .
```

- **`limit` is required.** Nobody watches a CI run, so it can't start without one. A `/goal` or `/loop` prompt
  (`/goal --limit 2 --check "swift test" get the tests passing`) runs as a goal or loop with its own `--limit`.
- **The key** reaches kurtkode only as `KURTKODE_API_KEY_CI` in its environment; nothing is saved. Commands the agent
  runs don't see it (kurtkode removes `KURTKODE_API_KEY_*` from their environment).
- **Approvals:** nobody approves anything. In `mode: ask`, edits and commands that need approval are refused; the
  default `edits` allows edits; `auto` runs commands in the sandbox.
- **Outputs:** `result` (kurtkode's `--output json`) and `exit-code` (0 done, 1 stopped or failed, 130 the time limit).
  The step fails when kurtkode does; add `continue-on-error: true` to look at the result anyway.
- **`kurtkode-bin`** points at a kurtkode already on the runner, to skip the build.
