#!/usr/bin/env bash
# 一键 1080p 对比 Demo 录屏。临时端口 + 纯合成数据，不碰 8080 / dev:1 soak。
# 输出：tmp/demo-video/aura-stage4-demo.webm（已 gitignore，不提交）。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
AURA_BIN="${AURA_BIN:-$(command -v aura || true)}"
[ -n "$AURA_BIN" ] || { echo "set AURA_BIN" >&2; exit 1; }
PORT="${DEMO_VIDEO_PORT:-18197}"
DB="${DEMO_VIDEO_DB:-cs_demo_video}"
. scripts/prepare-packages.sh >/dev/null
. .local-packages/env
VIDEO_DIR="${DEMO_VIDEO_DIR:-$ROOT/tmp/demo-video}"
mkdir -p "$VIDEO_DIR"
rm -f "$VIDEO_DIR/aura-stage4-demo.webm"
export PGHOST="${PGHOST:-127.0.0.1}" PGPORT="${PGPORT:-5432}"
export PGUSER="${PGUSER:-aura}" PGPASSWORD="${PGPASSWORD:-aura}" PGDATABASE="$DB"
export CS_TOKENS="dev:agent:admin:dev-token,dev:sup:supervisor:sup-token"
export CS_HTTP_PORT="$PORT" CS_METRICS_PORT=0 CS_RESET=1
export AURA_PATH="$ROOT/vendor" AURA_PKG_PROJECT="$ROOT"
export GLIBC_TUNABLES="${GLIBC_TUNABLES:-glibc.pthread.stack_cache_size=0}"
unset AURA_SANDBOX AURA_ONNX_EXT CS_EMBED_ENGINE DEEPSEEK_API_KEY LLM_API_KEY

psql -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname='$DB'" 2>/dev/null | grep -q 1 || createdb "$DB"
psql -d "$DB" -c 'CREATE EXTENSION IF NOT EXISTS vector' >/dev/null 2>&1 || true

if curl -fsS "http://127.0.0.1:$PORT/api/v1/healthz" >/dev/null 2>&1; then
  echo "record-demo-video: 端口 $PORT 已有服务，换 DEMO_VIDEO_PORT" >&2
  exit 1
fi
LOG="$VIDEO_DIR/server.log"
"$AURA_BIN" run --preset prod --grant mutate:rebind,network,ffi >"$LOG" 2>&1 &
APP=$!
cleanup() { kill "$APP" 2>/dev/null || true; wait "$APP" 2>/dev/null || true; }
trap cleanup EXIT
ready=0
for _ in $(seq 1 180); do
  if curl -fsS "http://127.0.0.1:$PORT/api/v1/readyz" >/dev/null 2>&1; then ready=1; break; fi
  sleep 0.5
done
[ "$ready" = 1 ] || { echo "record-demo-video: 服务未就绪，日志 $LOG" >&2; tail -30 "$LOG" >&2; exit 1; }

CS_BASE="http://127.0.0.1:$PORT" CS_TOKEN=dev-token bash sim/seed-demo.sh >/dev/null
CS_BASE="http://127.0.0.1:$PORT" CS_TOKEN=dev-token CS_SUP_TOKEN=sup-token \
  DEMO_VIDEO_DIR="$VIDEO_DIR" node scripts/browser-e2e/record-demo.mjs
echo "record-demo-video: 完成 -> $VIDEO_DIR/aura-stage4-demo.webm"
