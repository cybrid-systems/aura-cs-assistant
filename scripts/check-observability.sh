#!/usr/bin/env bash
# End-to-end probes for healthz/readyz/metrics and the PROM text format.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
AURA_BIN="${AURA_BIN:-$(command -v aura || true)}"
[ -n "$AURA_BIN" ] || { echo "set AURA_BIN" >&2; exit 1; }
: "${PGHOST:=127.0.0.1}" "${PGPORT:=5432}" "${PGUSER:=aura}" "${PGPASSWORD:=aura}" "${PGDATABASE:=cs_bench}"
export PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE
. scripts/prepare-packages.sh >/dev/null
. .local-packages/env
export AURA_PATH="$ROOT/vendor" AURA_PKG_PROJECT="$ROOT"
export CS_TOKENS="obs:agent:admin:obs-token" CS_RESET=1 CS_HTTP_PORT=18130 CS_METRICS_PORT=18131
export CS_METRICS_HOST=127.0.0.1 CS_LOG_JSON=1 GLIBC_TUNABLES=glibc.pthread.stack_cache_size=0
LOG="$(mktemp)"
env -u AURA_SANDBOX "$AURA_BIN" run --preset prod --grant mutate:rebind,network,ffi >"$LOG" 2>&1 &
PID=$!
cleanup() { kill "$PID" 2>/dev/null || true; wait "$PID" 2>/dev/null || true; }
trap cleanup EXIT
for _ in $(seq 1 120); do curl -fsS "http://127.0.0.1:18130/api/v1/healthz" >/dev/null 2>&1 && break; sleep 0.5; done
for _ in $(seq 1 120); do curl -fsS "http://127.0.0.1:18130/api/v1/readyz" >/dev/null 2>&1 && break; sleep 0.5; done
curl -fsS "http://127.0.0.1:18130/api/v1/health" | grep -q '"ok":true'
curl -fsS "http://127.0.0.1:18130/api/v1/healthz" | grep -q '"ok":true'
ready="$(curl -fsS "http://127.0.0.1:18130/api/v1/readyz")"
printf '%s\n' "$ready" | grep -q '"pg":true'
printf '%s\n' "$ready" | grep -q '"listen":true'
curl -fsS -D - -o /dev/null "http://127.0.0.1:18130/api/v1/metrics" | grep -qi 'text/plain; version=0.0.4'
H="Authorization: Bearer obs-token"
curl -fsS -X POST "http://127.0.0.1:18130/api/v1/sessions" -H "$H" -H 'Content-Type: application/json' \
  -d '{"call_id":"call-obs","agent_id":"a1","started_at_ms":1}' >/dev/null
curl -fsS -X POST "http://127.0.0.1:18130/api/v1/sessions/call-obs/segments" -H "$H" -H 'Content-Type: application/json' \
  -d '{"segment_index":1,"speaker":"customer","text":"我要退款,空调也不制冷","start_ms":1,"end_ms":2,"is_final":true}' >/dev/null
curl -fsS -X POST "http://127.0.0.1:18130/api/v1/kb/search" -H "$H" -H 'Content-Type: application/json' \
  -d '{"query":"退款到账","top_k":3}' >/dev/null
M="$(curl -fsS "http://127.0.0.1:18131/metrics")"
printf '%s\n' "$M" | grep -q '^http_requests_total '
printf '%s\n' "$M" | grep -q '^http_request_duration_ms_count '
printf '%s\n' "$M" | grep -q '^kb_search_duration_ms_count '
printf '%s\n' "$M" | grep -q '^ws_active '
printf '%s\n' "$M" | grep -q '^llm_fallbacks_total '
printf '%s\n' "$M" | grep -q '^rules_installs_total '
if [ "$(printf '%s\n' "$M" | grep -c '')" -lt 10 ]; then echo "metrics too short" >&2; exit 1; fi
# Structured JSON fallback log is enabled only for deployment; this local run
# keeps stdout clean; assert no token shape leaked regardless.
grep -q '"event":"llm_fallback"' "$LOG"
if grep -q 'obs-token' "$LOG"; then echo "FAIL: token in log" >&2; exit 1; fi
echo "observability ok"
