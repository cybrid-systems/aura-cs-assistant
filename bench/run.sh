#!/usr/bin/env bash
# 一键合成压测。见 bench/README.md。
#   bench/run.sh            # 标准模式
#   bench/run.sh --smoke    # 约 15 秒
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
MODE="standard"
if [ "${1:-}" = "--smoke" ]; then MODE="smoke"; fi
AURA_BIN="${AURA_BIN:-$(command -v aura || true)}"
[ -n "$AURA_BIN" ] || { echo "set AURA_BIN to an Aura nightly including a76213c" >&2; exit 1; }

. scripts/prepare-packages.sh >/dev/null
. .local-packages/env
export PGDATABASE="${BENCH_PGDATABASE:-${PGDATABASE:-cs_bench}}"
export CS_TOKENS="${CS_TOKENS:-bench:agent:admin:bench-token}"
export CS_HTTP_PORT="${CS_BENCH_HTTP_PORT:-18080}"
export AURA_PATH="$ROOT/vendor" AURA_PKG_PROJECT="$ROOT"
export GLIBC_TUNABLES="${GLIBC_TUNABLES:-glibc.pthread.stack_cache_size=0}"
export CS_RESET=1
unset AURA_SANDBOX AURA_ONNX_EXT CS_EMBED_ENGINE

if command -v psql >/dev/null 2>&1; then
  if ! psql -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname='$PGDATABASE'" 2>/dev/null | grep -q 1; then
    createdb "$PGDATABASE"
  fi
fi

mkdir -p bench/out
SERVER_LOG=bench/out/server.log
"$AURA_BIN" run --preset prod --grant mutate:rebind,network,ffi >"$SERVER_LOG" 2>&1 &
SERVER_PID=$!
cleanup() {
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
}
trap cleanup EXIT

for _ in $(seq 1 120); do
  if curl -fsS "http://127.0.0.1:$CS_HTTP_PORT/api/v1/health" >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done
if ! curl -fsS "http://127.0.0.1:$CS_HTTP_PORT/api/v1/health" >/dev/null 2>&1; then
  echo "server did not become healthy; see $SERVER_LOG" >&2
  tail -20 "$SERVER_LOG" >&2 || true
  exit 1
fi

env -u AURA_SANDBOX CS_SERVER_PID="$SERVER_PID" CS_BENCH_HTTP_PORT="$CS_HTTP_PORT" \
  BENCH_MODE="$MODE" "$AURA_BIN" --preset prod --grant network bench/run.aura | tee bench/out/last.txt

python3 bench/report.py bench/out/last.txt --mode "$MODE"
