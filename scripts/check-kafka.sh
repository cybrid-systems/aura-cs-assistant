#!/usr/bin/env bash
# Kafka contract/mock gate. No broker/native is needed by default; a real
# broker is used only when CS_KAFKA_SMOKE=1 and CS_KAFKA_BROKERS is set.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
AURA_BIN="${AURA_BIN:-$(command -v aura || true)}"
[ -n "$AURA_BIN" ] || { echo "set AURA_BIN" >&2; exit 1; }
. scripts/prepare-packages.sh >/dev/null
. .local-packages/env
export PGHOST="${PGHOST:-127.0.0.1}"
export PGPORT="${PGPORT:-5432}"
export PGUSER="${PGUSER:-aura}"
export PGPASSWORD="${PGPASSWORD:-aura}"
export PGDATABASE="${KAFKA_PGDATABASE:-cs_kafka_check}"
export CS_TOKENS="${CS_TOKENS:-bench:agent:admin:test}"
export AURA_PATH="$ROOT/vendor" AURA_PKG_PROJECT="$ROOT"
unset AURA_SANDBOX DEEPSEEK_API_KEY LLM_API_KEY
if [ "${CS_KAFKA_SMOKE:-0}" = "1" ] && [ -n "${CS_KAFKA_BROKERS:-}" ] && [ "${CS_KAFKA_BROKERS:-}" != "mock" ]; then
  echo "kafka real smoke"
  "$AURA_BIN" --preset prod --grant network,ffi scripts/kafka_real_smoke.aura
  exit 0
fi
export CS_KAFKA_MOCK=1 CS_KAFKA_BROKERS=mock
createdb "$PGDATABASE" 2>/dev/null || true
psql -d "$PGDATABASE" -v ON_ERROR_STOP=1 -c "CREATE EXTENSION IF NOT EXISTS vector" >/dev/null
env -u AURA_SANDBOX CS_KAFKA_TEST=1 CS_KAFKA_MOCK=1 CS_KAFKA_BROKERS=mock \
  AURA_PATH="$ROOT/vendor" AURA_PKG_PROJECT="$ROOT" \
  "$AURA_BIN" test --preset prod --grant mutate:rebind,network,ffi tests/kafka_test.aura
# Start the app with the mock bus to prove /readyz and /metrics integration.
LOG="$(mktemp)"; PORT="${KAFKA_HTTP_PORT:-18162}"
(
  export CS_KAFKA_MOCK=1 CS_KAFKA_BROKERS=mock CS_HTTP_PORT="$PORT" CS_METRICS_PORT=0 CS_RESET=1
  exec env -u AURA_SANDBOX "$AURA_BIN" run --preset prod --grant mutate:rebind,network,ffi
) >"$LOG" 2>&1 &
APP=$!
trap 'kill "$APP" 2>/dev/null || true; wait "$APP" 2>/dev/null || true; rm -f "$LOG"' EXIT
for _ in $(seq 1 120); do
  if curl -fsS "http://127.0.0.1:$PORT/api/v1/healthz" >/dev/null 2>&1; then break; fi
  sleep 0.5
done
READY=0
for _ in $(seq 1 60); do
  if curl -sS "http://127.0.0.1:$PORT/api/v1/readyz" | jq -e '.checks.kafka == true and .ok == true' >/dev/null 2>&1; then
    READY=1; break
  fi
  sleep 0.5
done
[ "$READY" = 1 ] || { echo "kafka readyz not true" >&2; exit 1; }
curl -fsS "http://127.0.0.1:$PORT/api/v1/metrics" | grep -Eq '^kafka_(consumed|consume_errors|produced|produce_errors|duplicates)_total '
echo "kafka contract/mock ok"
