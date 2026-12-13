#!/usr/bin/env bash
# One-click traditional Java baseline: sidecar + Spring Boot on a temporary
# port, against the PostgreSQL database selected by PG* (default cs).
#   bench/java-baseline/run.sh [--build]
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

bash "$ROOT/bootstrap-toolchain.sh" >/dev/null
. "$ROOT/.toolchain.env"

PORT="${CS_HTTP_PORT:-18081}"
SIDE_PORT="${CS_SIDECAR_PORT:-19091}"
BUILD=0
[ "${1:-}" = "--build" ] && BUILD=1

# Same 512-d bge-small-zh-v1.5 model and tokenizer as the Aura bench.
if [ -z "${CS_EMBED_MODEL_PATH:-}" ]; then
  CS_ONNX_PYTHON="$BASELINE_PYTHON" eval "$(bash "$ROOT/../../scripts/fetch-onnx-model.sh")"
  export CS_EMBED_MODEL_PATH CS_EMBED_VOCAB_PATH CS_EMBED_DIM
fi
export CS_SIDECAR_URL="http://127.0.0.1:$SIDE_PORT" CS_SIDECAR_PORT="$SIDE_PORT"
export CS_HTTP_HOST="${CS_HTTP_HOST:-127.0.0.1}" CS_HTTP_PORT="$PORT"

if [ "$BUILD" = "1" ] || [ ! -f target/cs-java-baseline.jar ]; then
  "$MVN" -q -DskipTests package
fi

SIDE_PID=""
APP_PID=""
cleanup() {
  [ -n "$APP_PID" ] && kill "$APP_PID" 2>/dev/null || true
  [ -n "$SIDE_PID" ] && kill "$SIDE_PID" 2>/dev/null || true
  [ -n "$APP_PID" ] && wait "$APP_PID" 2>/dev/null || true
  [ -n "$SIDE_PID" ] && wait "$SIDE_PID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

"$BASELINE_PYTHON" sidecar/main.py > sidecar.log 2>&1 &
SIDE_PID=$!
for _ in $(seq 1 200); do
  if curl -fsS --max-time 1 "$CS_SIDECAR_URL/health" >/dev/null 2>&1; then break; fi
  sleep 0.1
done
curl -fsS --max-time 2 "$CS_SIDECAR_URL/health" >/dev/null || {
  echo "sidecar did not start; see $ROOT/sidecar.log" >&2; exit 1; }

JAVA_OPTS="${JAVA_OPTS:--Xms256m -Xmx1g -XX:+UseG1GC -XX:MaxGCPauseMillis=200}"
# shellcheck disable=SC2086
"$JAVA_HOME/bin/java" $JAVA_OPTS -jar target/cs-java-baseline.jar > app.log 2>&1 &
APP_PID=$!
echo "sidecar pid=$SIDE_PID app pid=$APP_PID port=$PORT"
for _ in $(seq 1 300); do
  if curl -fsS --max-time 1 "http://127.0.0.1:$PORT/api/v1/readyz" >/dev/null 2>&1; then
    echo "ready"
    wait "$APP_PID"
    exit 0
  fi
  sleep 0.1
done
echo "app did not become ready; see $ROOT/app.log" >&2
tail -40 app.log >&2 || true
exit 1
