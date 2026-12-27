#!/usr/bin/env bash
# 一键合成全栈压测。见 bench/README.md。
#   bench/run.sh            # 标准模式（PG19 RLS + ONNX + mock LLM + WS 子协议）
#   bench/run.sh --smoke    # 约 15 秒
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
MODE="standard"
case "${1:-}" in
  --smoke) MODE="smoke" ;;
  --ws) MODE="ws" ;;    # WS-only 丢帧定位,不写 README
esac
AURA_BIN="${AURA_BIN:-$(command -v aura || true)}"
[ -n "$AURA_BIN" ] || { echo "set AURA_BIN to an Aura nightly including a76213c" >&2; exit 1; }

. scripts/prepare-packages.sh >/dev/null
. .local-packages/env
export PGHOST="${PGHOST:-127.0.0.1}"
export PGPORT="${PGPORT:-5432}"
BENCH_DB="${BENCH_PGDATABASE:-cs_bench}"
ADMIN_USER="${BENCH_PG_ADMIN_USER:-${PGUSER:-postgres}}"
ADMIN_PASSWORD="${BENCH_PG_ADMIN_PASSWORD:-${PGPASSWORD:-}}"
APP_USER="${BENCH_CS_APP_USER:-cs_app}"
APP_PASSWORD="${BENCH_CS_APP_PASSWORD:-bench-app-pass}"
export CS_TOKENS="${CS_TOKENS:-bench:agent:admin:bench-token}"
export CS_HTTP_PORT="${CS_BENCH_HTTP_PORT:-18080}"
export AURA_PATH="$ROOT/vendor" AURA_PKG_PROJECT="$ROOT"
export GLIBC_TUNABLES="${GLIBC_TUNABLES:-glibc.pthread.stack_cache_size=0}"
export AURA_MALLOC_ARENA_MAX="${AURA_MALLOC_ARENA_MAX:-16}"
export AURA_GC_SLICE_US="${AURA_GC_SLICE_US:-2000}"
export AURA_GC_PACE="${AURA_GC_PACE:-cpu=2}"
export CS_HTTP_SEARCH_WORKERS="${CS_HTTP_SEARCH_WORKERS:-1}"
export CS_HTTP_SEARCH_RATE="${CS_HTTP_SEARCH_RATE:-200}"
export CS_RESET=1 CS_METRICS_PORT="${CS_METRICS_PORT:-0}"
unset AURA_SANDBOX AURA_ONNX_EXT CS_EMBED_ENGINE DEEPSEEK_API_KEY LLM_API_KEY

# PG19 + non-superuser cs_app RLS. The admin only provisions; the app runs as
# cs_app and creates its own tables/policies.
export CS_DB="$BENCH_DB" CS_APP_USER="$APP_USER" CS_APP_PASSWORD="$APP_PASSWORD"
PGUSER="$ADMIN_USER" PGPASSWORD="$ADMIN_PASSWORD" bash scripts/init-prod-db.sh >/dev/null
export PGUSER="$APP_USER" PGPASSWORD="$APP_PASSWORD" PGDATABASE="$BENCH_DB"

# Offline mock LLM for suggestion/summary concurrency.
MOCK_LOG=bench/out/mock-llm.log
mkdir -p bench/out
python3 scripts/mock_llm.py --port 0 >"$MOCK_LOG" 2>/dev/null &
MOCK_PID=$!
for _ in $(seq 1 50); do [ -s "$MOCK_LOG" ] && break; sleep 0.1; done
MOCK_PORT="$(head -1 "$MOCK_LOG")"
export LLM_BASE_URL="http://127.0.0.1:$MOCK_PORT"
export LLM_MODEL="mock" LLM_API_KEY="mock" LLM_TIMEOUT_MS=10000

# Real Chinese ONNX unless BENCH_ONNX=0. The model/ORT are never committed.
if [ "${BENCH_ONNX:-1}" = "1" ]; then
  CS_ONNX_PYTHON="${CS_ONNX_PYTHON:-python3}" eval "$(CS_ONNX_PYTHON="${CS_ONNX_PYTHON:-python3}" scripts/fetch-onnx-model.sh)"
  export CS_EMBED_MODEL_PATH CS_EMBED_VOCAB_PATH CS_EMBED_DIM
  export CS_EMBED_ENGINE=onnx CS_EMBED_MAX_LEN=64 CS_EMBED_THREADS=2
fi

SERVER_LOG=bench/out/server.log
"$AURA_BIN" run --preset prod --grant mutate:rebind,network,ffi >"$SERVER_LOG" 2>&1 &
SERVER_PID=$!
cleanup() {
  kill "$SERVER_PID" "$MOCK_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  wait "$MOCK_PID" 2>/dev/null || true
}
trap cleanup EXIT

READY=0
for _ in $(seq 1 180); do
  if curl -sS --max-time 5 "http://127.0.0.1:$CS_HTTP_PORT/api/v1/readyz" | grep -q '"ok":true'; then
    READY=1; break
  fi
  sleep 0.5
done
if [ "$READY" != 1 ]; then
  echo "server did not become ready; see $SERVER_LOG" >&2
  tail -30 "$SERVER_LOG" >&2 || true
  exit 1
fi
curl -fsS --max-time 10 "http://127.0.0.1:$CS_HTTP_PORT/api/v1/metrics" > bench/out/metrics-before.txt || true
curl -fsS --max-time 5 "http://127.0.0.1:$CS_HTTP_PORT/api/v1/readyz" > bench/out/readyz.json || true

env -u AURA_SANDBOX CS_SERVER_PID="$SERVER_PID" CS_BENCH_HTTP_PORT="$CS_HTTP_PORT" \
  BENCH_MODE="$MODE" "$AURA_BIN" --preset prod --grant network bench/run.aura | tee bench/out/last.txt

curl -fsS --max-time 10 "http://127.0.0.1:$CS_HTTP_PORT/api/v1/metrics" > bench/out/metrics-after.txt || true
curl -fsS --max-time 5 "http://127.0.0.1:$CS_HTTP_PORT/api/v1/readyz" > bench/out/readyz-after.json || true
python3 bench/report.py bench/out/last.txt --mode "$MODE"
# 性能回归门槛：标准模式必须过 HTTP/WS/RSS/检索/会话/线程门槛。
# BENCH_GATE=0 只用于定位问题，不能作为合入依据。
if [ "$MODE" = "standard" ] && [ "${BENCH_GATE:-1}" != "0" ]; then
  python3 bench/gate.py bench/out/summary.json --label "$MODE"
fi
