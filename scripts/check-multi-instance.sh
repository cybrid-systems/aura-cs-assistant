#!/usr/bin/env bash
# 双实例 LISTEN/NOTIFY WS 推送 e2e。需要 PostgreSQL 19 + 已启动过 schema 的库。
# 纯合成数据。默认端口 18082/18083,不与 8080 冲突。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$ROOT/bench/out"
cd "$ROOT"
AURA_BIN="${AURA_BIN:-$(command -v aura || true)}"
[ -n "$AURA_BIN" ] || { echo "set AURA_BIN" >&2; exit 1; }
. scripts/prepare-packages.sh >/dev/null
. .local-packages/env
export PGHOST="${PGHOST:-127.0.0.1}" PGPORT="${PGPORT:-5432}" PGUSER="${PGUSER:-cs_app}" \
       PGPASSWORD="${PGPASSWORD:-cs_app}" PGDATABASE="${PGDATABASE:-cs_rls}"
export AURA_PATH="$ROOT/vendor" AURA_PKG_PROJECT="$ROOT"
export CS_TOKENS="${CS_TOKENS:-demo:agent:admin:admin-token,other:agent:admin:other-token}"
export CS_BENCH_A_PORT="${CS_BENCH_A_PORT:-18082}" CS_BENCH_B_PORT="${CS_BENCH_B_PORT:-18083}"
unset AURA_SANDBOX
CS_HTTP_PORT="$CS_BENCH_A_PORT" CS_INSTANCE_ID=inst-a CS_RESET=1 \
  "$AURA_BIN" run --preset prod --grant mutate:rebind,network,ffi > bench/out/multi-a.log 2>&1 &
PA=$!
CS_HTTP_PORT="$CS_BENCH_B_PORT" CS_INSTANCE_ID=inst-b CS_RESET=0 \
  "$AURA_BIN" run --preset prod --grant mutate:rebind,network,ffi > bench/out/multi-b.log 2>&1 &
PB=$!
cleanup() { kill "$PA" "$PB" 2>/dev/null || true; wait "$PA" "$PB" 2>/dev/null || true; }
trap cleanup EXIT
for port in "$CS_BENCH_A_PORT" "$CS_BENCH_B_PORT"; do
  ok=0
  for _ in $(seq 1 120); do
    if curl -fsS "http://127.0.0.1:$port/api/v1/health" >/dev/null 2>&1; then ok=1; break; fi
    sleep 0.5
  done
  [ "$ok" = 1 ] || { echo "server $port not healthy" >&2; exit 1; }
done
env -u AURA_SANDBOX MULTI_A_PORT="$CS_BENCH_A_PORT" MULTI_B_PORT="$CS_BENCH_B_PORT" \
  MULTI_TOKEN=admin-token MULTI_OTHER_TOKEN=other-token \
  "$AURA_BIN" --preset prod --grant network scripts/multi_instance_client.aura
