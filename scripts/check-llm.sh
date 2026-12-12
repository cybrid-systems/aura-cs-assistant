#!/usr/bin/env bash
# Offline LLM degradation matrix. No network, no real key, no key logging.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
AURA_BIN="${AURA_BIN:-$(command -v aura || true)}"
[ -n "$AURA_BIN" ] || { echo "set AURA_BIN" >&2; exit 1; }
. scripts/prepare-packages.sh >/dev/null
. .local-packages/env
export AURA_PATH="$ROOT/vendor" AURA_PKG_PROJECT="$ROOT"
LOG="$(mktemp)"
python3 scripts/mock_llm.py --port 0 >"$LOG" 2>/dev/null &
MOCK=$!
trap 'kill "$MOCK" 2>/dev/null || true; rm -f "$LOG"' EXIT
for _ in $(seq 1 50); do [ -s "$LOG" ] && break; sleep 0.1; done
PORT="$(head -1 "$LOG")"
KEY="sk-test-secret-do-not-log"
run_case() {
  local name="$1" expect="$2" base="$3" key="$4"
  local out
  out=$(env -u AURA_SANDBOX -u LLM_API_KEY -u DEEPSEEK_API_KEY \
        LLM_TEST=1 LLM_EXPECT="$expect" LLM_BASE_URL="$base" LLM_API_KEY="$key" \
        LLM_TIMEOUT_MS="${LLM_TIMEOUT_MS:-1000}" \
        "$AURA_BIN" --preset dev --grant network tests/llm_test.aura 2>&1)
  printf '%s\n' "$out"
  if printf '%s' "$out" | grep -q "$KEY"; then
    echo "FAIL: key leaked in $name" >&2; exit 1
  fi
}
run_case ok ok "http://127.0.0.1:$PORT/ok" "$KEY"
run_case 401 fallback "http://127.0.0.1:$PORT/401" "$KEY"
run_case 429 fallback "http://127.0.0.1:$PORT/429" "$KEY"
run_case 500 fallback "http://127.0.0.1:$PORT/500" "$KEY"
run_case slow fallback "http://127.0.0.1:$PORT/slow" "$KEY"
# no key at all
run_case nokey fallback "http://127.0.0.1:$PORT/ok" ""
echo "llm mock matrix ok"
