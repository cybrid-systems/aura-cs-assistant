#!/usr/bin/env bash
# 真实 Chromium 生命周期回归。仅开发/测试依赖，不进运行时。
#   AURA_BIN=/path/to/aura PGHOST=... scripts/browser-e2e/run.sh
# 失败时截图与 trace 保存在 .browser-e2e/<时间>/。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"; cd "$ROOT"
BASE="${CS_BASE:-http://127.0.0.1:${CS_E2E_PORT:-18096}}"
TOKEN="${CS_TOKEN:-dev-token}"
SUP="${CS_SUP_TOKEN:-sup-token}"
ARTIFACTS="${BROWSER_E2E_ARTIFACTS:-$ROOT/.browser-e2e/$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$ARTIFACTS"

command -v node >/dev/null || { echo "browser-e2e: 需要 node"; exit 1; }
npm install --prefix scripts/browser-e2e --no-audit --no-fund >/dev/null 2>&1
(cd scripts/browser-e2e && npx playwright install chromium >/dev/null 2>&1) || true

STARTED=0
if ! curl -fsS "$BASE/api/v1/readyz" >/dev/null 2>&1; then
  echo "browser-e2e: 启动临时服务 $BASE"
  : "${AURA_BIN:=$(command -v aura || true)}"
  [ -n "$AURA_BIN" ] || { echo "browser-e2e: 设置 AURA_BIN"; exit 1; }
  export AURA_BIN
  export CS_DEV_PORT="${CS_E2E_PORT:-18096}"
  export CS_TOKENS="dev:agent:admin:dev-token,dev:sup:supervisor:sup-token"
  export PGDATABASE="${BROWSER_E2E_DB:-cs_browser_e2e}"
  scripts/dev-up.sh >"$ARTIFACTS/dev-up.log" 2>&1
  STARTED=1
  trap 'if [ "$STARTED" = 1 ]; then scripts/dev-up.sh --stop >/dev/null 2>&1 || true; fi' EXIT
fi

export CS_BASE="$BASE" CS_TOKEN="$TOKEN" CS_SUP_TOKEN="$SUP" BROWSER_E2E_ARTIFACTS="$ARTIFACTS"
node scripts/browser-e2e/lifecycle.mjs
