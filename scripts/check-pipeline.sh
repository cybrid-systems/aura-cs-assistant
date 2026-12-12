#!/usr/bin/env bash
# 渐进管线契约：快路径响应、分阶段 WS 帧、慢路径防抖/过期丢弃与指标。
# 纯合成数据；临时端口 18152，不占用 8080。LLM 用本仓 mock 的 /slow（5s）。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
AURA_BIN="${AURA_BIN:-$(command -v aura || true)}"
[ -n "$AURA_BIN" ] || { echo "set AURA_BIN" >&2; exit 1; }
PORT="${PIPELINE_PORT:-18152}"
DB="${PIPELINE_PGDATABASE:-cs_pipeline_check}"
ADMIN="dev-token"
. scripts/prepare-packages.sh >/dev/null
. .local-packages/env
export PGDATABASE="$DB" CS_TOKENS="dev:agent:admin:$ADMIN"
export CS_HTTP_PORT="$PORT" CS_METRICS_PORT=0 CS_RESET=1
export AURA_PATH="$ROOT/vendor" AURA_PKG_PROJECT="$ROOT"
unset AURA_SANDBOX AURA_ONNX_EXT CS_EMBED_ENGINE CS_PIPELINE_SYNC DEEPSEEK_API_KEY
MOCK_LOG=$(mktemp); APP_LOG=$(mktemp); WS_LOG=$(mktemp)
WS_SCRIPT=$(mktemp --suffix=.aura)
psql -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname='$DB'" 2>/dev/null | grep -q 1 || createdb "$DB"
psql -d "$DB" -c 'CREATE EXTENSION IF NOT EXISTS vector' >/dev/null 2>&1 || true
python3 scripts/mock_llm.py --port 0 >"$MOCK_LOG" 2>/dev/null &
MOCK=$!
for _ in $(seq 1 50); do [ -s "$MOCK_LOG" ] && break; sleep 0.1; done
MOCK_PORT=$(head -1 "$MOCK_LOG")
export LLM_BASE_URL="http://127.0.0.1:$MOCK_PORT/slow"
export LLM_MODEL="mock" LLM_API_KEY="mock" LLM_TIMEOUT_MS=15000
"$AURA_BIN" run --preset prod --grant mutate:rebind,network,ffi >"$APP_LOG" 2>&1 &
APP=$!
cat >"$WS_SCRIPT" <<'AURA'
(require "lib/http/wsclient" all:)
(define (main)
  (let ((ws (ws:client-open "127.0.0.1" 18152 "/live?call_id=call-pipe" "dev-token")))
    (if (not ws) (error "ws open failed") #f)
    (let loop ()
      (let ((m (ws:client-recv ws 15000)))
        (if (string? m) (begin (display m) (newline) (loop)) #f)))))
(main)
AURA
cleanup() {
  kill "$APP" "$MOCK" "${WS:-0}" 2>/dev/null || true
  wait "$APP" 2>/dev/null || true
  wait "$MOCK" 2>/dev/null || true
  rm -f "$MOCK_LOG" "$APP_LOG" "$WS_LOG" "$WS_SCRIPT"
}
trap cleanup EXIT
ready=0
for _ in $(seq 1 120); do
  if curl -fsS "http://127.0.0.1:$PORT/api/v1/readyz" >/dev/null 2>&1; then ready=1; break; fi
  sleep 0.5
done
[ "$ready" = 1 ] || { echo "pipeline check: server not ready" >&2; tail -20 "$APP_LOG" >&2; exit 1; }
tok() { curl -sS -H "Authorization: Bearer $ADMIN" "$@"; }
BASE="http://127.0.0.1:$PORT"
tok -X POST "$BASE/api/v1/sessions" -H 'Content-Type: application/json' \
  -d '{"call_id":"call-pipe","agent_id":"agent-p","started_at_ms":1000}' >/dev/null
# 先连 WS，再发客户 final，收集分阶段帧。
timeout 30 "$AURA_BIN" --preset prod --grant network "$WS_SCRIPT" >"$WS_LOG" 2>&1 &
WS=$!
for _ in $(seq 1 40); do grep -q '"type":"snapshot"' "$WS_LOG" 2>/dev/null && break; sleep 0.1; done

T=$(mktemp)
code=$(curl -sS -o "$T" -w '%{http_code} %{time_total}' -H "Authorization: Bearer $ADMIN" \
  -X POST "$BASE/api/v1/sessions/call-pipe/segments" -H 'Content-Type: application/json' \
  -d '{"segment_index":0,"speaker":"customer","text":"我想申请退款，钱什么时候退回？","start_ms":1000,"end_ms":2000,"is_final":true}')
CODE=${code%% *}; FAST=${code##* }
[ "$CODE" = 200 ]
echo "fast-path segment response=${FAST}s"
python3 - "$FAST" <<'PY'
import sys
t=float(sys.argv[1])
print(f"fast-path under 50ms: {'yes' if t < 0.050 else 'no'} ({t*1000:.1f} ms)")
PY

# 等知识 + 慢路径完成，快照带 last_stage。
STAGE=""
for _ in $(seq 1 80); do
  SNAP=$(tok "$BASE/api/v1/sessions/call-pipe")
  REC=$(printf '%s' "$SNAP" | jq -r '.recommendations | length')
  SUG=$(printf '%s' "$SNAP" | jq -r '.suggestions | length')
  STAGE=$(printf '%s' "$SNAP" | jq -r '.last_stage.stage // empty')
  if [ "$REC" -ge 1 ] && [ "$SUG" -ge 1 ] && [ "$STAGE" = "llm" ]; then break; fi
  sleep 0.25
done
[ "$REC" -ge 1 ] && [ "$SUG" -ge 1 ] && [ "$STAGE" = "llm" ]
grep -q '"stage":"rules"' "$WS_LOG"
grep -q '"stage":"kb"' "$WS_LOG"
grep -q '"stage":"llm"' "$WS_LOG"
grep -q '"recommendations"' "$WS_LOG"
echo "staged ws frames: rules/kb/llm present"

# 同会话快速连发 3 句；只有最新一句的 AI 建议应落库，旧的计入 stale。
for i in 1 2 3; do
  C=$(curl -sS -o /dev/null -w '%{http_code} %{time_total}' -H "Authorization: Bearer $ADMIN" \
    -X POST "$BASE/api/v1/sessions/call-pipe/segments" -H 'Content-Type: application/json' \
    -d "{\"segment_index\":$i,\"speaker\":\"customer\",\"text\":\"第 $i 句：退款安装投诉\",\"start_ms\":$((2000 + i * 1000)),\"end_ms\":$((3000 + i * 1000)),\"is_final\":true}")
  [ "${C%% *}" = 200 ]
  echo "warm segment $i response=${C##* }s"
done
for _ in $(seq 1 100); do
  SNAP=$(tok "$BASE/api/v1/sessions/call-pipe")
  LAST=$(printf '%s' "$SNAP" | jq -r '.suggestions[0].segment_index // -1')
  if [ "$LAST" = "3" ]; then break; fi
  sleep 0.25
done
echo "latest suggestion segment=$LAST"
[ "$LAST" = "3" ]
OLD=$(tok "$BASE/api/v1/sessions/call-pipe" | jq -r '[.suggestions[].segment_index] | map(select(. == 1 or . == 2)) | length')
echo "old suggestions (1,2)=$OLD"
[ "$OLD" = 0 ]
M=$(tok "$BASE/api/v1/metrics")
STALE_KB=$(printf '%s' "$M" | awk '$1=="kb_stale_dropped_total"{print $2}')
STALE_LLM=$(printf '%s' "$M" | awk '$1=="llm_stale_dropped_total"{print $2}')
STALE=$(( ${STALE_KB:-0} + ${STALE_LLM:-0} ))
echo "stale_dropped kb=${STALE_KB:-0} llm=${STALE_LLM:-0}"
[ "$STALE" -ge 1 ]
METRICS=$(tok "$BASE/api/v1/metrics")
RULE_SUM=$(printf '%s' "$METRICS" | awk '$1=="pipeline_rules_ms_sum"{print $2}')
RULE_N=$(printf '%s' "$METRICS" | awk '$1=="pipeline_rules_ms_count"{print $2}')
python3 - "$RULE_SUM" "$RULE_N" <<'PY'
import sys
s, n = float(sys.argv[1] or 0), float(sys.argv[2] or 0)
print(f"pipeline_rules_ms avg={s/n:.1f} ms over {int(n)} segments" if n else "pipeline_rules_ms no samples")
PY
echo "debounce: latest=3 stale_dropped=$STALE old_suggestions=$OLD"
python3 - "$WS_LOG" <<'PY'
import json, sys
vals = []
for line in open(sys.argv[1], errors="replace"):
    try:
        d = json.loads(line)
    except Exception:
        continue
    st = d.get("stage") or {}
    if isinstance(st, dict) and isinstance(st.get("rules_ms"), (int, float)):
        vals.append(st["rules_ms"])
vals.sort()
if vals:
    n = len(vals)
    print(f"rules stage P50={vals[n//2]} ms P95={vals[min(n-1,int(n*0.95))]} ms max={vals[-1]} ms n={n}")
else:
    print("rules stage no samples")
PY
echo "pipeline ok"
