#!/usr/bin/env bash
# 演示剧本：启动（或复用）本地服务，按时序回放一通合成通话，并打印关键步骤。
#   sim/demo.sh
#   CS_BASE=http://127.0.0.1:18080 CS_TOKEN=dev-token sim/demo.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
PORT="${CS_DEMO_PORT:-18088}"
BASE="${CS_BASE:-http://127.0.0.1:$PORT}"
TOKEN="${CS_TOKEN:-dev-token}"
SUP="${CS_SUP_TOKEN:-sup-token}"
STARTED=0

if ! curl -fsS "$BASE/api/v1/readyz" >/dev/null 2>&1; then
  : "${AURA_BIN:=$(command -v aura || true)}"
  [ -n "$AURA_BIN" ] || { echo "demo: 设置 AURA_BIN，或先运行 scripts/dev-up.sh" >&2; exit 1; }
  export AURA_BIN CS_DEV_PORT="$PORT" PGDATABASE="${CS_DEMO_DB:-cs_demo}"
  export CS_TOKENS="dev:agent:admin:dev-token,dev:sup:supervisor:sup-token"
  scripts/dev-up.sh >/dev/null
  STARTED=1
fi

AUTH="Authorization: Bearer $TOKEN"; JSON="Content-Type: application/json"
post() { curl -fsS -H "$AUTH" -H "$JSON" -X POST "$BASE$1" -d "$2" >/dev/null; }
now() { python3 -c 'import time; print(int(time.time()*1000))'; }
say() { printf '\n== %s ==\n' "$*"; }

say "1/10 接入：打开 $BASE/，令牌 $TOKEN，选择 call-demo-live"
T="$(now)"
post /api/v1/sessions "{\"call_id\":\"call-demo-live\",\"agent_id\":\"agent\",\"started_at_ms\":$T}"
sleep 1

say "2/10 转写与告警：客户说「我要投诉，退款一直没到账」"
post /api/v1/sessions/call-demo-live/segments "{\"segment_index\":0,\"speaker\":\"customer\",\"text\":\"我要投诉，退款一直没到账。\",\"start_ms\":$((T+1000)),\"end_ms\":$((T+3000)),\"is_final\":true}"
sleep 1.5

say "3/10 渐进三阶段：规则 → 知识 → AI"
for _ in $(seq 1 40); do
  STAGE="$(curl -fsS -H "$AUTH" "$BASE/api/v1/sessions/call-demo-live" | jq -r '.last_stage.stage // empty')"
  [ "$STAGE" = "llm" ] && break
  sleep 0.25
done
curl -fsS -H "$AUTH" "$BASE/api/v1/sessions/call-demo-live" | jq '{last_stage:.last_stage}'

say "4/10 活规则：影子回放 → 热生效 → 回滚"
POL="$(curl -fsS -H "$AUTH" "$BASE/api/v1/policy")"
CUR="$(printf '%s' "$POL" | jq -r '.active.version')"
SEXPR="$(printf '%s' "$POL" | jq -r '.active.sexpr')"
NEW="$(python3 - "$SEXPR" "$CUR" <<'PY'
import re, sys
s, v = sys.argv[1], int(sys.argv[2])
s = re.sub(r'\(version \d+\)', f'(version {v + 1})', s, count=1)
s = s.replace('  )\n  (risk', '    ("围堵" important auto #t)\n  )\n  (risk', 1)
print(s, end='')
PY
)"
NEWV="$(jq -n --arg s "$NEW" '{sexpr:$s,source:"demo"}' | curl -fsS -H "$AUTH" -H "$JSON" -X POST "$BASE/api/v1/policy" -d @- | jq -r '.version')"
curl -fsS -H "$AUTH" -H "$JSON" -X POST "$BASE/api/v1/policy/versions/$NEWV/replay" -d '{}' | jq '{from:.from_version,to:.to_version,sensitive:.sensitive}'
APPLY_MS="$(curl -fsS -H "$AUTH" -H "$JSON" -X POST "$BASE/api/v1/policy/versions/$NEWV/apply" -d '{}' | jq -r '.latency_ms')"
echo "热生效 v$NEWV：${APPLY_MS} ms"
post /api/v1/sessions/call-demo-live/segments "{\"segment_index\":2,\"speaker\":\"customer\",\"text\":\"他们准备围堵门店\",\"start_ms\":$((T+7000)),\"end_ms\":$((T+8000)),\"is_final\":true}"
ROLL_MS="$(curl -fsS -H "$AUTH" -H "$JSON" -X POST "$BASE/api/v1/policy/versions/$CUR/rollback" -d '{}' | jq -r '.latency_ms')"
echo "回滚到 v$CUR：${ROLL_MS} ms"
post /api/v1/sessions/call-demo-live/segments "{\"segment_index\":3,\"speaker\":\"customer\",\"text\":\"继续围堵\",\"start_ms\":$((T+8000)),\"end_ms\":$((T+9000)),\"is_final\":true}"
echo "回滚后同一句不再命中「围堵」"

say "5/10 坐席回应：知识召回与话术建议"
post /api/v1/sessions/call-demo-live/segments "{\"segment_index\":1,\"speaker\":\"agent\",\"text\":\"我先帮您核对订单和退款进度。\",\"start_ms\":$((T+4000)),\"end_ms\":$((T+6000)),\"is_final\":true}"
sleep 1.2

say "6/10 采纳建议（也可在页面按 Enter / E / X）"
SID="$(curl -fsS -H "$AUTH" "$BASE/api/v1/sessions/call-demo-live" | jq -r '.suggestions[0].id // empty')"
if [ -n "$SID" ]; then
  curl -fsS -H "$AUTH" -H "$JSON" -X POST "$BASE/api/v1/llm/suggestions/$SID/feedback" -d '{"action":"adopt"}' >/dev/null
  echo "已采纳 suggestion $SID"
else
  echo "暂无建议（无 LLM Key 时会走本地兜底；稍后刷新页面）"
fi
sleep 1

say "7/10 工单：补齐必填、结束通话、确认"
TICKET="$(curl -fsS -H "$AUTH" "$BASE/api/v1/tickets/call-demo-live")"
for key in $(printf '%s' "$TICKET" | jq -r '.missing_required[]?'); do
  VALUE="$(printf '%s' "$TICKET" | jq -r --arg k "$key" '.fields[] | select(.field_key==$k) | (.enum_values[0] // "演示数据")')"
  curl -fsS -H "$AUTH" -H "$JSON" -X POST "$BASE/api/v1/tickets/call-demo-live/fields" -d "{\"field_key\":\"$key\",\"value\":\"$VALUE\"}" >/dev/null
done
post /api/v1/sessions/call-demo-live/end "{\"ended_at_ms\":$((T+8000))}"
sleep 0.5
curl -fsS -H "$AUTH" -H "$JSON" -X POST "$BASE/api/v1/tickets/call-demo-live/confirm" -d '{}' >/dev/null
echo "工单已确认"
sleep 1

say "8/10 复盘：质检报告"
curl -fsS -H "$AUTH" "$BASE/api/v1/qa/reports/call-demo-live" | jq '{call_id,score,items:[.items[]|{label,score,max}]}'

say "9/10 主管/运营：风险事件与租户指标"
curl -fsS -H "Authorization: Bearer $SUP" "$BASE/api/v1/supervisor/sessions" | jq '{active:(.sessions|length),open_events:(.events|length)}'
curl -fsS -H "$AUTH" "$BASE/api/v1/ops/overview" | jq '{calls:.calls,kb:.kb,llm:.llm}'

say "10/10 Aura 差异：分阶段与策略"
curl -fsS -H "$AUTH" "$BASE/api/v1/pipeline/stats" | jq '{rules_ms_avg,kb_ms_avg,llm_ms_avg,queue_depth,queue_dropped,kb_stale,llm_stale,rss_kb,threads}'
curl -fsS -H "$AUTH" "$BASE/api/v1/policy" | jq '{active:.active.version,versions:(.versions|length),audit:(.audit|map({action,version})|.[0:5])}'

echo
echo "演示完成。工作台：$BASE/  令牌：$TOKEN（supervisor：$SUP）"
if [ "$STARTED" = 1 ]; then
  echo "服务仍在运行；停止：scripts/dev-up.sh --stop"
else
  echo "复用了已运行的服务。"
fi
