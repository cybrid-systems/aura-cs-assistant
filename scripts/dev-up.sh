#!/usr/bin/env bash
# 一条命令拉起本地演示：检查工具链 → 准备本地包 → 临时端口启动 → 灌合成知识/通话。
#   scripts/dev-up.sh            # 启动并打印地址/令牌
#   scripts/dev-up.sh --stop     # 停止上次启动的进程
# 默认端口 18080 起找空闲端口，绝不占用宿主机 8080。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
STATE="$ROOT/.dev"; mkdir -p "$STATE"

stop_server() {
  if [ -f "$STATE/server.pid" ]; then
    pid="$(cat "$STATE/server.pid")"
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -f "$STATE/server.pid"
    echo "dev-up: stopped pid $pid"
  else
    echo "dev-up: no .dev/server.pid"
  fi
}
if [ "${1:-}" = "--stop" ]; then stop_server; exit 0; fi

AURA_BIN="${AURA_BIN:-$(command -v aura || true)}"
[ -n "$AURA_BIN" ] || { echo "dev-up: 缺少 aura。设置 AURA_BIN 或把 aura 放进 PATH（需要包含 a76213c）。" >&2; exit 1; }
for cmd in psql createdb curl python3; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "dev-up: 缺少 $cmd；Debian: apt install postgresql-client curl python3" >&2; exit 1; }
done
: "${PGHOST:=127.0.0.1}"
: "${PGPORT:=5432}"
: "${PGUSER:=postgres}"
: "${PGDATABASE:=cs_dev}"
: "${CS_TOKENS:=dev:agent:admin:dev-token,dev:sup:supervisor:sup-token}"
export PGHOST PGPORT PGUSER PGDATABASE CS_TOKENS
export CS_HTTP_HOST="${CS_HTTP_HOST:-127.0.0.1}"
export AURA_PATH="$ROOT/vendor" AURA_PKG_PROJECT="$ROOT"
export GLIBC_TUNABLES="${GLIBC_TUNABLES:-glibc.pthread.stack_cache_size=0}"

if ! psql -d postgres -tAc 'SELECT 1' >/dev/null 2>&1; then
  echo "dev-up: 连不上 PostgreSQL ($PGUSER@$PGHOST:$PGPORT)。" >&2
  echo "  docker run --rm -p 5432:5432 -e POSTGRES_USER=$PGUSER -e POSTGRES_PASSWORD=... -e POSTGRES_DB=$PGDATABASE pgvector/pgvector:pg19" >&2
  exit 1
fi
. scripts/prepare-packages.sh >/dev/null
. .local-packages/env

if ! psql -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname='$PGDATABASE'" | grep -q 1; then
  createdb "$PGDATABASE"
fi
psql -d "$PGDATABASE" -v ON_ERROR_STOP=1 -c 'CREATE EXTENSION IF NOT EXISTS vector' >/dev/null

pick_port() {
  python3 - <<'PY'
import socket
for p in range(18080, 18100):
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        s.bind(("127.0.0.1", p)); print(p); break
    except OSError:
        pass
    finally:
        s.close()
PY
}
PORT="${CS_DEV_PORT:-$(pick_port)}"
[ -n "$PORT" ] || { echo "dev-up: 18080-18099 没有空闲端口" >&2; exit 1; }
export CS_HTTP_PORT="$PORT" CS_METRICS_PORT=0 CS_RESET=1

setsid "$AURA_BIN" run --preset prod --grant mutate:rebind,network,ffi >"$STATE/server.log" 2>&1 < /dev/null &
echo $! >"$STATE/server.pid"
trap 'echo "dev-up: 启动失败，日志在 $STATE/server.log" >&2; tail -20 "$STATE/server.log" >&2 || true; stop_server >/dev/null 2>&1 || true' ERR

ready=0
for _ in $(seq 1 120); do
  if curl -fsS "http://127.0.0.1:$PORT/api/v1/readyz" >/dev/null 2>&1; then ready=1; break; fi
  sleep 0.5
done
[ "$ready" = 1 ] || { echo "dev-up: 服务未就绪" >&2; exit 1; }

CS_BASE="http://127.0.0.1:$PORT" CS_TOKEN=dev-token bash sim/seed-demo.sh

cat <<EOF
dev-up: 已启动
  工作台: http://127.0.0.1:$PORT/
  演示令牌: dev-token（admin） / sup-token（supervisor）
  演示通话: call-dev-001
  日志: .dev/server.log    PID: $(cat "$STATE/server.pid")
  停止: scripts/dev-up.sh --stop
  诊断: scripts/doctor.sh
EOF
