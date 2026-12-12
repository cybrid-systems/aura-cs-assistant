#!/usr/bin/env bash
# 一键输出「Aura 差异化」对照表：分阶段延迟、策略热生效/回滚、影子回放、RSS/线程。
# 纯合成数据；临时端口 18153，不占用 8080。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
AURA_BIN="${AURA_BIN:-$(command -v aura || true)}"
[ -n "$AURA_BIN" ] || { echo "set AURA_BIN" >&2; exit 1; }
PORT="${COMPARE_PORT:-18153}"
DB="${COMPARE_PGDATABASE:-cs_compare}"
ADMIN="dev-token"
. scripts/prepare-packages.sh >/dev/null
. .local-packages/env
export PGDATABASE="$DB" CS_TOKENS="dev:agent:admin:$ADMIN"
export CS_HTTP_PORT="$PORT" CS_METRICS_PORT=0 CS_RESET=1
export AURA_PATH="$ROOT/vendor" AURA_PKG_PROJECT="$ROOT"
unset AURA_SANDBOX AURA_ONNX_EXT CS_EMBED_ENGINE CS_PIPELINE_SYNC DEEPSEEK_API_KEY
MOCK_LOG=$(mktemp); APP_LOG=$(mktemp)
psql -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname='$DB'" 2>/dev/null | grep -q 1 || createdb "$DB"
psql -d "$DB" -c 'CREATE EXTENSION IF NOT EXISTS vector' >/dev/null 2>&1 || true
python3 scripts/mock_llm.py --port 0 >"$MOCK_LOG" 2>/dev/null &
MOCK=$!
for _ in $(seq 1 50); do [ -s "$MOCK_LOG" ] && break; sleep 0.1; done
export LLM_BASE_URL="http://127.0.0.1:$(head -1 "$MOCK_LOG")/v1"
export LLM_MODEL="mock" LLM_API_KEY="mock" LLM_TIMEOUT_MS=8000
"$AURA_BIN" run --preset prod --grant mutate:rebind,network,ffi >"$APP_LOG" 2>&1 &
APP=$!
cleanup() { kill "$APP" "$MOCK" 2>/dev/null || true; wait "$APP" 2>/dev/null || true; wait "$MOCK" 2>/dev/null || true; rm -f "$MOCK_LOG" "$APP_LOG"; }
trap cleanup EXIT
ready=0
for _ in $(seq 1 120); do
  if curl -fsS "http://127.0.0.1:$PORT/api/v1/readyz" >/dev/null 2>&1; then ready=1; break; fi
  sleep 0.5
done
[ "$ready" = 1 ] || { echo "compare: server not ready" >&2; tail -20 "$APP_LOG" >&2; exit 1; }
tok() { curl -sS -H "Authorization: Bearer $ADMIN" "$@"; }
BASE="http://127.0.0.1:$PORT"
CALL="call-compare"
tok -X POST "$BASE/api/v1/sessions" -H 'Content-Type: application/json' \
  -d "{\"call_id\":\"$CALL\",\"agent_id\":\"agent-c\",\"started_at_ms\":1000}" >/dev/null
# 历史句，供回放展示新增命中。
tok -X POST "$BASE/api/v1/sessions/$CALL/segments" -H 'Content-Type: application/json' \
  -d '{"segment_index":0,"speaker":"customer","text":"我要对比围堵方案","start_ms":1000,"end_ms":2000,"is_final":true}' >/dev/null
# 新句走异步三阶段。
T0=$(date +%s%3N)
tok -X POST "$BASE/api/v1/sessions/$CALL/segments" -H 'Content-Type: application/json' \
  -d '{"segment_index":1,"speaker":"customer","text":"退款多久到账","start_ms":2000,"end_ms":3000,"is_final":true}' >/dev/null
T1=$(date +%s%3N)
for _ in $(seq 1 80); do
  STAGE=$(tok "$BASE/api/v1/sessions/$CALL" | jq -r '.last_stage.stage // empty')
  [ "$STAGE" = "llm" ] && break
  sleep 0.25
done
STATS=$(tok "$BASE/api/v1/pipeline/stats")
POL=$(tok "$BASE/api/v1/policy")
CUR=$(printf '%s' "$POL" | jq -r '.active.version')
SEXPR=$(printf '%s' "$POL" | jq -r '.active.sexpr')
NEW=$(python3 - "$SEXPR" "$CUR" <<'PY'
import re, sys
s, v = sys.argv[1], int(sys.argv[2])
s = re.sub(r'\(version \d+\)', f'(version {v + 1})', s, count=1)
s = s.replace('  )\n  (risk', '    ("对比围堵" important auto #t)\n  )\n  (risk', 1)
print(s, end='')
PY
)
NEWV=$(jq -n --arg s "$NEW" '{sexpr:$s,source:"compare"}' | tok -X POST "$BASE/api/v1/policy" -H 'Content-Type: application/json' -d @- | jq -r '.version')
REPLAY=$(tok -X POST "$BASE/api/v1/policy/versions/$NEWV/replay" -H 'Content-Type: application/json' -d '{}')
APPLY=$(tok -X POST "$BASE/api/v1/policy/versions/$NEWV/apply" -H 'Content-Type: application/json' -d '{}')
ROLL=$(tok -X POST "$BASE/api/v1/policy/versions/$CUR/rollback" -H 'Content-Type: application/json' -d '{}')
FB=$(tok "$BASE/api/v1/feedback/summary?from=0&to=$(date +%s%3N)")
python3 - "$STATS" "$REPLAY" "$APPLY" "$ROLL" "$T0" "$T1" "$FB" <<'PY'
import json, sys
s, rp, ap, rb, t0, t1, fb = (json.loads(x) for x in sys.argv[1:8])
def ms(v): return f"{v} ms"
print("| 指标 | 实测 |")
print("|---|---:|")
print(f"| 规则快路径 avg（{s['rules_samples']} 次） | {ms(s['rules_ms_avg'])} |")
print(f"| 知识检索 avg（{s['kb_samples']} 次） | {ms(s['kb_ms_avg'])} |")
print(f"| AI 话术 avg（{s['llm_samples']} 次） | {ms(s['llm_ms_avg'])} |")
print(f"| 转写接口 HTTP | {int(t1)-int(t0)} ms |")
print(f"| 队列深度 / 丢弃 | {s['queue_depth']} / {s['queue_dropped']} |")
print(f"| 过期丢弃（kb/llm） | {s['kb_stale']} / {s['llm_stale']} |")
print(f"| RSS / 线程 | {round(s['rss_kb']/1024)} MB / {s['threads']} |")
print(f"| 策略热生效 | {ms(ap.get('latency_ms', 0))} |")
print(f"| 策略回滚 | {ms(rb.get('latency_ms', 0))} |")
print(f"| 影子回放新增/消除 | {rp['sensitive']['added']} / {rp['sensitive']['removed']} |")
srcs = {x['source']: x for x in (fb.get('sources') or [])}
kb = srcs.get('kb', {})
llm = srcs.get('llm', {})
print(f"| 知识采纳率 / LLM 采纳率 | {kb.get('adopt_rate', 0)}% / {llm.get('adopt_rate', 0)}% |")
PY
