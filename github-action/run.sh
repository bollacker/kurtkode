#!/bin/bash
# The GitHub Action's step (U16): kurtkode -p with --output json, in a home folder of its own, its key from the
# environment only. Runs locally too: set GITHUB_ACTION_PATH, GITHUB_WORKSPACE, GITHUB_OUTPUT, RUNNER_TEMP and the KK_*
# variables action.yml sets.
set -euo pipefail
: "${KK_PROMPT:?prompt is required}" "${KK_LIMIT:?limit is required}" "${KK_MODEL:?model is required}" "${KK_API_KEY:?api-key is required}"
here="$(cd "$(dirname "$0")" && pwd)"
bin="${KK_BIN:-}"
if [ -z "$bin" ]; then
  (cd "$here/../AgentCore" && swift build -c release --product kurtkode >&2)
  bin="$here/../AgentCore/.build/release/kurtkode"
fi
home="${RUNNER_TEMP:-/tmp}/kurtkode-home"
mkdir -p "$home"
export CFFIXED_USER_HOME="$home" KURTKODE_NO_KEYCHAIN=1 KURTKODE_NO_NOTIFY=1
"$bin" endpoint remove ci >/dev/null 2>&1 || true
"$bin" endpoint add ci "${KK_ENDPOINT_URL:-https://openrouter.ai/api/v1}" --key-from-env >&2
args=(-p --output json --limit "$KK_LIMIT" --mode "${KK_MODE:-edits}" -C "${GITHUB_WORKSPACE:-$PWD}" -m "ci:$KK_MODEL" --no-mcp)
[ -n "${KK_MAX_STEPS:-}" ] && args+=(--max-steps "$KK_MAX_STEPS")
[ -n "${KK_TIME:-}" ] && args+=(--time "$KK_TIME")
set +e
result="$(KURTKODE_API_KEY_CI="$KK_API_KEY" "$bin" "${args[@]}" -- "$KK_PROMPT")"
code=$?
set -e
printf '%s\n' "$result"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  delimiter="kurtkode_$RANDOM$RANDOM"
  { echo "exit-code=$code"; echo "result<<$delimiter"; printf '%s\n' "$result"; echo "$delimiter"; } >> "$GITHUB_OUTPUT"
fi
exit $code
