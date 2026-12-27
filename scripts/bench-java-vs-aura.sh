#!/usr/bin/env bash
# Same-hardware / same-PostgreSQL synthetic database / same-load comparison:
#   Spring Boot 3 + ONNX sidecar (traditional) vs Aura single binary.
#
# It never touches 8080 or the dev:1 soak on 18912. All stacks use temporary
# ports in 181xx/182xx/183xx. The database is created for the run and dropped
# afterwards unless KEEP_DB=1.
#
#   PG_BIN=/tmp/pg19env/bin PGPORT=54401 PGUSER=aura PGPASSWORD=aura \
#     scripts/bench-java-vs-aura.sh
#
# Env: ROUNDS, BENCH_DURATION, BENCH_WS_SECONDS, BENCH_SESSIONS,
#      BENCH_SEARCH_WORKERS, BENCH_WS_CONNS, AURA_BIN, JAVA_OPTS, KEEP_DB.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
if [ -n "${PG_BIN:-}" ]; then PATH="$PG_BIN:$PATH"; export PATH; fi
if ! command -v psql >/dev/null 2>&1; then
  for d in /tmp/pg19env/bin /usr/lib/postgresql/*/bin; do
    if [ -x "$d/psql" ]; then PATH="$d:$PATH"; export PATH; break; fi
  done
fi
command -v psql >/dev/null 2>&1 || { echo "need PostgreSQL 19 psql (set PG_BIN)" >&2; exit 1; }

ROUNDS="${ROUNDS:-3}"
DURATION="${BENCH_DURATION:-12}"
WS_SECONDS="${BENCH_WS_SECONDS:-8}"
SESSIONS="${BENCH_SESSIONS:-6}"
SEARCH_WORKERS="${BENCH_SEARCH_WORKERS:-6}"
WS_CONNS="${BENCH_WS_CONNS:-50}"
OPEN_LOOP="${BENCH_OPEN_LOOP:-0}"
OPEN_LOOP_RATE="${BENCH_OPEN_LOOP_RATE:-8}"
OPEN_LOOP_SESSION_SHARE="${BENCH_OPEN_LOOP_SESSION_SHARE:-0.12}"
OPEN_LOOP_HEALTH_RATE="${BENCH_OPEN_LOOP_HEALTH_RATE:-10}"
OPEN_LOOP_CONCURRENCY="${BENCH_OPEN_LOOP_CONCURRENCY:-64}"
OPEN_LOOP_MIN_SESSIONS="${BENCH_OPEN_LOOP_MIN_SESSIONS:-0}"
BENCH_OUT="${BENCH_OUT_DIR:-$ROOT/bench/java-baseline/out}"
mkdir -p "$BENCH_OUT"
rm -f "$BENCH_OUT"/java-r*.json "$BENCH_OUT"/aura-r*.json "$BENCH_OUT"/cold.jsonl "$BENCH_OUT"/rules.jsonl "$BENCH_OUT"/summary.json "$BENCH_OUT"/summary.md
: > "$BENCH_OUT/cold.jsonl"
: > "$BENCH_OUT/rules.jsonl"
LOADGEN_MODE=()
if [ "$OPEN_LOOP" = "1" ]; then
  LOADGEN_MODE=(--open-loop-rate "$OPEN_LOOP_RATE"
                --open-loop-session-share "$OPEN_LOOP_SESSION_SHARE"
                --open-loop-health-rate "$OPEN_LOOP_HEALTH_RATE"
                --open-loop-concurrency "$OPEN_LOOP_CONCURRENCY"
                --open-loop-min-sessions "$OPEN_LOOP_MIN_SESSIONS")
fi

PGHOST="${PGHOST:-127.0.0.1}"
PGPORT="${PGPORT:-5432}"
ADMIN_USER="${BENCH_PG_ADMIN_USER:-${PGUSER:-postgres}}"
ADMIN_PASSWORD="${BENCH_PG_ADMIN_PASSWORD:-${PGPASSWORD:-}}"
APP_USER="${BENCH_CS_APP_USER:-cs_app}"
APP_PASSWORD="${BENCH_CS_APP_PASSWORD:-bench-app-pass}"
DB="${BENCH_DB:-cs_bench_java74}"
TOKEN="bench-token"
CS_TOKENS="bench:agent:admin:${TOKEN}"
JAVA_OPTS="${JAVA_OPTS:--Xms256m -Xmx1g -XX:+UseG1GC -XX:MaxGCPauseMillis=200}"
KEEP_DB="${KEEP_DB:-0}"
if [ -z "${AURA_BIN:-}" ] && [ -x "$HOME/.local/bin-56273bf/aura" ]; then
  AURA_BIN="$HOME/.local/bin-56273bf/aura"
fi
AURA_BIN="${AURA_BIN:-$(command -v aura || true)}"
[ -n "$AURA_BIN" ] || { echo "set AURA_BIN to an Aura nightly" >&2; exit 1; }

JAVA_PID=""; SIDE_PID=""; AURA_PID=""; MOCK_PID=""
MOCK_PORT=""

now_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }

stop_pid() {
  local p="${1:-}"
  [ -n "$p" ] || return 0
  kill "$p" 2>/dev/null || true
  wait "$p" 2>/dev/null || true
}

drop_db() {
  PGPASSWORD="$ADMIN_PASSWORD" psql -h "$PGHOST" -p "$PGPORT" -U "$ADMIN_USER" -d postgres \
    -v ON_ERROR_STOP=0 -c "DROP DATABASE IF EXISTS \"$DB\" WITH (FORCE)" >/dev/null 2>&1 || true
}

cleanup() {
  stop_pid "$JAVA_PID"; JAVA_PID=""
  stop_pid "$AURA_PID"; AURA_PID=""
  stop_pid "$SIDE_PID"; SIDE_PID=""
  stop_pid "$MOCK_PID"; MOCK_PID=""
  # Restore the Java rule resource if a run aborted mid-change.
  if [ -f "$BENCH_OUT/rules-baseline.json" ]; then
    cp "$BENCH_OUT/rules-baseline.json" "$ROOT/bench/java-baseline/src/main/resources/rules/escalation.json" 2>/dev/null || true
  fi
  if [ "$KEEP_DB" != "1" ]; then drop_db; fi
}
trap cleanup EXIT INT TERM

wait_url() {
  local url="$1" timeout="${2:-60}" i=0
  while [ "$i" -lt $((timeout * 5)) ]; do
    if curl -fsS --max-time 1 "$url" >/dev/null 2>&1; then return 0; fi
    i=$((i + 1)); sleep 0.2
  done
  return 1
}

start_sidecar() {
  local port="$1"
  CS_SIDECAR_PORT="$port" CS_EMBED_MODEL_PATH="$CS_EMBED_MODEL_PATH" \
  CS_EMBED_VOCAB_PATH="$CS_EMBED_VOCAB_PATH" CS_EMBED_DIM="$CS_EMBED_DIM" \
  CS_EMBED_MAX_LEN=64 CS_EMBED_THREADS=2 \
    "$BASELINE_PYTHON" bench/java-baseline/sidecar/main.py > "$BENCH_OUT/sidecar-$port.log" 2>&1 &
  SIDE_PID=$!
  wait_url "http://127.0.0.1:$port/health" 60 || {
    echo "sidecar on $port did not become ready; see $BENCH_OUT/sidecar-$port.log" >&2; exit 1; }
}

start_java() {
  local port="$1" side="$2"
  # shellcheck disable=SC2086
  CS_HTTP_HOST=127.0.0.1 CS_HTTP_PORT="$port" \
  CS_SIDECAR_URL="http://127.0.0.1:$side" CS_TOKENS="$CS_TOKENS" CS_SEED=1 \
  LLM_BASE_URL="$LLM_BASE_URL" LLM_MODEL="mock" LLM_API_KEY="mock" LLM_TIMEOUT_MS=10000 \
    "$JAVA_HOME/bin/java" $JAVA_OPTS -jar bench/java-baseline/target/cs-java-baseline.jar \
    > "$BENCH_OUT/java-$port.log" 2>&1 &
  JAVA_PID=$!
}

ensure_pg_native() {
  if [ -n "${AURA_PG_EXT:-}" ] || [ -f "$ROOT/native/libaura_pg_ext.so" ]; then
    return 0
  fi
  if [ -x "$ROOT/scripts/build-native.sh" ]; then
    AURA_BIN="$AURA_BIN" "$ROOT/scripts/build-native.sh" >/dev/null 2>&1 || true
  fi
}

start_aura() {
  ensure_pg_native
  local port="$1" reset="$2"
  GLIBC_TUNABLES="${GLIBC_TUNABLES:-glibc.pthread.stack_cache_size=0}" \
  AURA_MALLOC_ARENA_MAX="${AURA_MALLOC_ARENA_MAX:-4}" \
  AURA_GC_SLICE_US="${AURA_GC_SLICE_US:-2000}" \
  AURA_GC_PACE="${AURA_GC_PACE:-cpu=2}" \
  CS_SEG_TIMING="${CS_SEG_TIMING:-0}" \
  CS_HTTP_SEARCH_WORKERS="${CS_HTTP_SEARCH_WORKERS:-auto}" \
  CS_HTTP_SEARCH_MIN_WORKERS="${CS_HTTP_SEARCH_MIN_WORKERS:-1}" \
  CS_HTTP_SEARCH_MAX_WORKERS="${CS_HTTP_SEARCH_MAX_WORKERS:-3}" \
  CS_HTTP_SEARCH_PRESSURE_THRESHOLD="${CS_HTTP_SEARCH_PRESSURE_THRESHOLD:-2}" \
  CS_HTTP_SEARCH_RATE="${CS_HTTP_SEARCH_RATE:-200}" \
  AURA_PATH="$ROOT/vendor" AURA_PKG_PROJECT="$ROOT" \
  CS_HTTP_HOST=127.0.0.1 CS_HTTP_PORT="$port" CS_RESET="$reset" CS_METRICS_PORT=0 \
  CS_TOKENS="$CS_TOKENS" CS_EMBED_ENGINE=onnx \
  CS_EMBED_MODEL_PATH="$CS_EMBED_MODEL_PATH" CS_EMBED_VOCAB_PATH="$CS_EMBED_VOCAB_PATH" \
  CS_EMBED_DIM="$CS_EMBED_DIM" CS_EMBED_MAX_LEN=64 CS_EMBED_THREADS=2 \
  LLM_BASE_URL="$LLM_BASE_URL" LLM_MODEL="mock" LLM_API_KEY="mock" LLM_TIMEOUT_MS=10000 \
    "$AURA_BIN" run --preset prod --grant mutate:rebind,network,ffi \
    > "$BENCH_OUT/aura-$port.log" 2>&1 &
  AURA_PID=$!
}

warm_stack() {
  local base="$1"
  curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "$base/api/v1/kb/search" -d '{"query":"退款多久到账","top_k":5}' >/dev/null
  curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "$base/api/v1/kb/search" -d '{"query":"安装需要预约","top_k":5}' >/dev/null
  local call="warm-$(now_ms)"
  curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "$base/api/v1/sessions" \
    -d "{\"call_id\":\"$call\",\"agent_id\":\"agent\",\"started_at_ms\":$(now_ms)}" >/dev/null
  curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "$base/api/v1/sessions/$call/segments" \
    -d '{"segment_index":0,"speaker":"customer","text":"退款多久到账","start_ms":0,"end_ms":1000,"is_final":true}' \
    >/dev/null
  sleep 0.8
}

jsonl_cold() {
  local stack="$1" round="$2" side="$3" app="$4" total="$5"
  cat >> "$BENCH_OUT/cold.jsonl" <<EOF
{"stack":"$stack","round":$round,"sidecar_ms":$side,"app_ms":$app,"total_ms":$total}
EOF
}

# ---------------------------------------------------------------- toolchain
echo "== toolchain =="
bash bench/java-baseline/bootstrap-toolchain.sh
. bench/java-baseline/.toolchain.env
JDK_DESC="$("$JAVA_HOME/bin/java" -version 2>&1 | head -1)"
"$MVN" -q -DskipTests -f bench/java-baseline/pom.xml package
jq -n \
  --arg kernel "$(uname -a)" \
  --arg host "$(hostname)" \
  --arg cpu "$(nproc)" \
  --arg mem "$(free -h | awk 'NR==2{print $2}')" \
  --arg jdk "$JDK_DESC" \
  --arg jvm "$JAVA_OPTS" \
  --arg maven "$("$MVN" -v | head -1)" \
  --arg aura "$("$AURA_BIN" --version 2>&1 | head -1)" \
  --arg pg "$(psql --version)" \
  --arg date "$(date -Iseconds)" \
  '{kernel:$kernel,host:$host,cpu:$cpu,mem:$mem,jdk:$jdk,jvm_opts:$jvm,maven:$maven,aura:$aura,postgres:$pg,date:$date}' \
  > "$BENCH_OUT/env.json"
cat "$BENCH_OUT/env.json"

# ---------------------------------------------------------------- database
echo "== database $DB =="
export PGHOST PGPORT
drop_db
PGPASSWORD="$ADMIN_PASSWORD" PGUSER="$ADMIN_USER" PGHOST="$PGHOST" PGPORT="$PGPORT" \
  CS_DB="$DB" CS_APP_USER="$APP_USER" CS_APP_PASSWORD="$APP_PASSWORD" \
  bash scripts/init-prod-db.sh >/dev/null
export PGUSER="$APP_USER" PGPASSWORD="$APP_PASSWORD" PGDATABASE="$DB"

# ---------------------------------------------------------------- ONNX/mock
eval "$(CS_ONNX_PYTHON="$BASELINE_PYTHON" bash scripts/fetch-onnx-model.sh)"
export CS_EMBED_MODEL_PATH CS_EMBED_VOCAB_PATH CS_EMBED_DIM

python3 scripts/mock_llm.py --port 0 > "$BENCH_OUT/mock-llm.log" 2>/dev/null &
MOCK_PID=$!
for _ in $(seq 1 100); do [ -s "$BENCH_OUT/mock-llm.log" ] && break; sleep 0.1; done
MOCK_PORT="$(head -1 "$BENCH_OUT/mock-llm.log")"
[ -n "$MOCK_PORT" ] || { echo "mock LLM did not start" >&2; exit 1; }
export LLM_BASE_URL="http://127.0.0.1:$MOCK_PORT" LLM_MODEL=mock LLM_API_KEY=mock LLM_TIMEOUT_MS=10000

# Aura package catalog and ONNX native extension.
. scripts/prepare-packages.sh >/dev/null
. .local-packages/env
unset AURA_SANDBOX AURA_ONNX_EXT DEEPSEEK_API_KEY || true

# ---------------------------------------------------------------- seed Aura
# Aura creates the full schema and the canonical 40 KB docs + 50 historical
# sessions. Java then reads the exact same database.
echo "== seed canonical data =="
SEED_PORT=18100
start_aura "$SEED_PORT" 1
wait_url "http://127.0.0.1:$SEED_PORT/api/v1/readyz" 120 || {
  echo "seed Aura did not become ready; see $BENCH_OUT/aura-$SEED_PORT.log" >&2; exit 1; }
BASE="http://127.0.0.1:$SEED_PORT"
for i in $(seq 0 39); do
  jq -n --arg id "bench-doc-$i" --arg title "合成知识 $i" \
    --arg content "客户咨询退款、安装和保修。合成条目 $i，退款三个工作日到账，安装前确认地址和型号。" \
    '{doc_id:$id,title:$title,category:"压测",tags:["压测","退款","安装"],content:$content}' \
    | curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
        -X POST "$BASE/api/v1/kb/docs" -d @- >/dev/null
done
sleep 3
stop_pid "$AURA_PID"; AURA_PID=""

RULES_XML="$ROOT/bench/java-baseline/src/main/resources/rules/escalation.json"
cp "$RULES_XML" "$BENCH_OUT/rules-baseline.json"

new_rule_json() {
  cat > "$RULES_XML" <<'JSON'
{
  "version": 2,
  "escalations": [
    {
      "name": "group-pressure",
      "when": {
        "and": [
          {"contains-any": ["围堵", "拉横幅"]},
          {"not": {"contains": "只是咨询"}}
        ]
      },
      "then": [
        {"escalate": "urgent"},
        {"tag": "group"},
        {"priority": 90}
      ]
    }
  ]
}
JSON
}

java_rule_change() {
  local r="$1" port="$2" side="$3"
  stop_pid "$JAVA_PID"; JAVA_PID=""
  local t0; t0=$(now_ms)
  new_rule_json
  "$MVN" -q -DskipTests -f bench/java-baseline/pom.xml package
  local t_build; t_build=$(now_ms)
  start_java "$port" "$side"
  wait_url "http://127.0.0.1:$port/api/v1/readyz" 120 || {
    echo "Java after rule change did not become ready; see $BENCH_OUT/java-$port.log" >&2; exit 1; }
  local t_ready; t_ready=$(now_ms)
  local call="rule-java-$r-apply"
  curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "http://127.0.0.1:$port/api/v1/sessions" \
    -d "{\"call_id\":\"$call\",\"agent_id\":\"agent\",\"started_at_ms\":$(now_ms)}" >/dev/null
  curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "http://127.0.0.1:$port/api/v1/sessions/$call/segments" \
    -d '{"segment_index":0,"speaker":"customer","text":"我们要拉横幅围堵门店，要求今天退款。","start_ms":0,"end_ms":1000,"is_final":true}' \
    >/dev/null
  local snap; snap=$(curl -fsS -H "Authorization: Bearer $TOKEN" \
    "http://127.0.0.1:$port/api/v1/sessions/$call")
  if ! printf '%s' "$snap" | jq -e '.escalations[]? | select(.rule=="group-pressure")' >/dev/null; then
    echo "Java rule change did not take effect" >&2
    printf '%s\n' "$snap" >&2
    exit 1
  fi
  local t_verify; t_verify=$(now_ms)

  # Rollback: restore the baseline rule, rebuild, restart, verify no hit.
  local t1; t1=$(now_ms)
  cp "$BENCH_OUT/rules-baseline.json" "$RULES_XML"
  stop_pid "$JAVA_PID"; JAVA_PID=""
  "$MVN" -q -DskipTests -f bench/java-baseline/pom.xml package
  start_java "$port" "$side"
  wait_url "http://127.0.0.1:$port/api/v1/readyz" 120 || {
    echo "Java after rollback did not become ready; see $BENCH_OUT/java-$port.log" >&2; exit 1; }
  local call2="rule-java-$r-rollback"
  curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "http://127.0.0.1:$port/api/v1/sessions" \
    -d "{\"call_id\":\"$call2\",\"agent_id\":\"agent\",\"started_at_ms\":$(now_ms)}" >/dev/null
  curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "http://127.0.0.1:$port/api/v1/sessions/$call2/segments" \
    -d '{"segment_index":0,"speaker":"customer","text":"我们要拉横幅围堵门店，要求今天退款。","start_ms":0,"end_ms":1000,"is_final":true}' \
    >/dev/null
  local snap2; snap2=$(curl -fsS -H "Authorization: Bearer $TOKEN" \
    "http://127.0.0.1:$port/api/v1/sessions/$call2")
  if printf '%s' "$snap2" | jq -e '.escalations[]? | select(.rule=="group-pressure")' >/dev/null; then
    echo "Java rollback still hits group-pressure" >&2
    exit 1
  fi
  local t_rverify; t_rverify=$(now_ms)
  cat >> "$BENCH_OUT/rules.jsonl" <<EOF
{"stack":"java","round":$r,"edit_apply_ms":$((t_verify - t0)),"build_ms":$((t_build - t0)),"restart_ms":$((t_ready - t_build)),"rollback_ms":$((t_rverify - t1)),"verified":true,"replay_added":null}
EOF
  echo "java rule change: edit+apply $((t_verify - t0)) ms, rollback $((t_rverify - t1)) ms"
}

seed_history() {
  local base="$1"
  # Replay reads the newest 50 active sessions. Seed them immediately before
  # the replay so the 50 historical cases are the ones the shadow run sees.
  for i in $(seq 0 49); do
    local call="hist-$(now_ms)-$i"
    curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
      -X POST "$base/api/v1/sessions" \
      -d "{\"call_id\":\"$call\",\"agent_id\":\"agent\",\"started_at_ms\":$(now_ms)}" >/dev/null
    curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
      -X POST "$base/api/v1/sessions/$call/segments" \
      -d '{"segment_index":0,"speaker":"customer","text":"我们准备拉横幅围堵门店，要求今天退款。","start_ms":0,"end_ms":1000,"is_final":true}' \
      >/dev/null
  done
  sleep 1.5
}

aura_rule_change() {
  local r="$1" port="$2"
  local base="http://127.0.0.1:$port"
  seed_history "$base"
  local t0; t0=$(now_ms)
  curl -fsS -H "Authorization: Bearer $TOKEN" "$base/api/v1/policy" > "$BENCH_OUT/policy-$r.json"
  local oldv; oldv=$(jq -r '.active.version' "$BENCH_OUT/policy-$r.json")
  jq -r '.active.sexpr' "$BENCH_OUT/policy-$r.json" > "$BENCH_OUT/policy-before-$r.sexpr"
  local newv; newv=$("$BASELINE_PYTHON" bench/java-baseline/policy_rule.py \
    "$BENCH_OUT/policy-before-$r.sexpr" "$BENCH_OUT/policy-after-$r.sexpr")
  jq -Rs --arg src "bench-java-vs-aura" '{sexpr:.,source:$src}' "$BENCH_OUT/policy-after-$r.sexpr" \
    > "$BENCH_OUT/policy-$r-body.json"
  local saved; saved=$(curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "$base/api/v1/policy" -d @"$BENCH_OUT/policy-$r-body.json")
  local v; v=$(printf '%s' "$saved" | jq -r '.version')
  local replay; replay=$(curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "$base/api/v1/policy/versions/$v/replay" -d '{}')
  local added; added=$(printf '%s' "$replay" | jq -r '.escalation.added // 0')
  local applied; applied=$(curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "$base/api/v1/policy/versions/$v/apply" -d '{}')
  local apply_ms; apply_ms=$(printf '%s' "$applied" | jq -r '.latency_ms // 0')
  local call="rule-aura-$r-apply"
  curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "$base/api/v1/sessions" \
    -d "{\"call_id\":\"$call\",\"agent_id\":\"agent\",\"started_at_ms\":$(now_ms)}" >/dev/null
  curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "$base/api/v1/sessions/$call/segments" \
    -d '{"segment_index":0,"speaker":"customer","text":"我们要拉横幅围堵门店，要求今天退款。","start_ms":0,"end_ms":1000,"is_final":true}' \
    >/dev/null
  local snap="" matched=0 attempt=0
  while [ "$attempt" -lt 50 ]; do
    snap=$(curl -fsS -H "Authorization: Bearer $TOKEN" "$base/api/v1/sessions/$call")
    if printf '%s' "$snap" | jq -e '.escalations[]? | select(.rule=="group-pressure")' >/dev/null; then
      matched=1
      break
    fi
    attempt=$((attempt + 1))
    sleep 0.01
  done
  if [ "$matched" -ne 1 ]; then
    echo "Aura hot apply did not take effect (v$v)" >&2
    printf '%s\n' "$snap" >&2
    exit 1
  fi
  local t_verify; t_verify=$(now_ms)

  local t1; t1=$(now_ms)
  local rb; rb=$(curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "$base/api/v1/policy/versions/$oldv/rollback" -d '{}')
  local rb_ms; rb_ms=$(printf '%s' "$rb" | jq -r '.latency_ms // 0')
  local call2="rule-aura-$r-rollback"
  curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "$base/api/v1/sessions" \
    -d "{\"call_id\":\"$call2\",\"agent_id\":\"agent\",\"started_at_ms\":$(now_ms)}" >/dev/null
  curl -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "$base/api/v1/sessions/$call2/segments" \
    -d '{"segment_index":0,"speaker":"customer","text":"我们要拉横幅围堵门店，要求今天退款。","start_ms":0,"end_ms":1000,"is_final":true}' \
    >/dev/null
  local snap2; snap2=$(curl -fsS -H "Authorization: Bearer $TOKEN" "$base/api/v1/sessions/$call2")
  if printf '%s' "$snap2" | jq -e '.escalations[]? | select(.rule=="group-pressure")' >/dev/null; then
    echo "Aura rollback still hits group-pressure" >&2
    exit 1
  fi
  local t_rverify; t_rverify=$(now_ms)
  cat >> "$BENCH_OUT/rules.jsonl" <<EOF
{"stack":"aura","round":$r,"edit_apply_ms":$((t_verify - t0)),"apply_api_ms":$apply_ms,"rollback_ms":$((t_rverify - t1)),"rollback_api_ms":$rb_ms,"replay_added":$added,"verified":true}
EOF
  echo "aura rule change: edit+replay+apply+verify $((t_verify - t0)) ms, rollback $((t_rverify - t1)) ms, replay added=$added"
}

echo "== rounds =="
for r in $(seq 1 "$ROUNDS"); do
  echo "-- round $r: Java --"
  SIDE_PORT=$((18380 + r))
  JAVA_PORT=$((18280 + r))
  s0=$(now_ms)
  start_sidecar "$SIDE_PORT"
  s1=$(now_ms)
  side_ms=$((s1 - s0))
  t0=$(now_ms)
  start_java "$JAVA_PORT" "$SIDE_PORT"
  wait_url "http://127.0.0.1:$JAVA_PORT/api/v1/readyz" 120 || {
    echo "Java did not become ready; see $BENCH_OUT/java-$JAVA_PORT.log" >&2; exit 1; }
  t1=$(now_ms)
  jsonl_cold java "$r" "$side_ms" "$((t1 - t0))" "$((side_ms + t1 - t0))"
  warm_stack "http://127.0.0.1:$JAVA_PORT"
  "$BASELINE_PYTHON" bench/java-baseline/loadgen.py \
    --base-url "http://127.0.0.1:$JAVA_PORT" --token "$TOKEN" --stack java --round "$r" \
    --duration "$DURATION" --sessions "$SESSIONS" --search-workers "$SEARCH_WORKERS" \
    --ws-conns "$WS_CONNS" --ws-seconds "$WS_SECONDS" \
    "${LOADGEN_MODE[@]}" \
    --sample-pids "$JAVA_PID,$SIDE_PID" --out "$BENCH_OUT/java-r$r.json"
  java_rule_change "$r" "$JAVA_PORT" "$SIDE_PORT"
  stop_pid "$JAVA_PID"; JAVA_PID=""
  stop_pid "$SIDE_PID"; SIDE_PID=""

  echo "-- round $r: Aura --"
  AURA_PORT=$((18180 + r))
  t0=$(now_ms)
  start_aura "$AURA_PORT" 0
  wait_url "http://127.0.0.1:$AURA_PORT/api/v1/readyz" 120 || {
    echo "Aura did not become ready; see $BENCH_OUT/aura-$AURA_PORT.log" >&2; exit 1; }
  t1=$(now_ms)
  jsonl_cold aura "$r" 0 "$((t1 - t0))" "$((t1 - t0))"
  warm_stack "http://127.0.0.1:$AURA_PORT"
  "$BASELINE_PYTHON" bench/java-baseline/loadgen.py \
    --base-url "http://127.0.0.1:$AURA_PORT" --token "$TOKEN" --stack aura --round "$r" \
    --duration "$DURATION" --sessions "$SESSIONS" --search-workers "$SEARCH_WORKERS" \
    --ws-conns "$WS_CONNS" --ws-seconds "$WS_SECONDS" \
    "${LOADGEN_MODE[@]}" \
    --sample-pids "$AURA_PID" --out "$BENCH_OUT/aura-r$r.json"
  aura_rule_change "$r" "$AURA_PORT"
  stop_pid "$AURA_PID"; AURA_PID=""
done

echo "== summary =="
"$BASELINE_PYTHON" bench/java-baseline/summarize.py --out-dir "$BENCH_OUT"
echo "raw data: $BENCH_OUT"
