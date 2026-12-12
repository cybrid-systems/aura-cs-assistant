#!/usr/bin/env bash
# 合成演示数据：两篇知识 + 一通进行中通话（+ 一通已结束通话）。
#   CS_BASE=http://127.0.0.1:18080 CS_TOKEN=dev-token sim/seed-demo.sh
set -euo pipefail
BASE="${CS_BASE:-http://127.0.0.1:18080}"
TOKEN="${CS_TOKEN:-dev-token}"
AUTH="Authorization: Bearer $TOKEN"
JSON="Content-Type: application/json"
now() { python3 -c 'import time; print(int(time.time()*1000))'; }
post() { curl -fsS -H "$AUTH" -H "$JSON" -X POST "$BASE$1" -d "$2" >/dev/null; }

post /api/v1/kb/docs '{"doc_id":"dev-refund","title":"退款到账说明","category":"退款","content":"客户申请退款时先核对订单号。审核通过后款项原路退回，银行卡一般 1-3 个工作日到账。超过三个工作日未到账，登记工单并转财务核查。"}'
post /api/v1/kb/docs '{"doc_id":"dev-install","title":"安装预约流程","category":"安装","content":"预约安装需要确认地址、机型和期望上门时间。安装师傅上门前 30 分钟电话联系客户。"}'

T="$(now)"
post /api/v1/sessions "{\"call_id\":\"call-dev-001\",\"agent_id\":\"agent\",\"started_at_ms\":$T}"
t=0
for spec in "0|agent|您好，请问需要什么帮助？" "1|customer|我上周申请的退款到现在还没收到，我要投诉。" "2|agent|非常抱歉，我先帮您核对订单和退款进度。" "3|customer|订单号是 OD202612120001，请尽快处理。"; do
  IFS='|' read -r i sp text <<<"$spec"
  post "/api/v1/sessions/call-dev-001/segments" "{\"segment_index\":$i,\"speaker\":\"$sp\",\"text\":\"$text\",\"start_ms\":$((T+t)),\"end_ms\":$((T+t+1000)),\"is_final\":true}"
  t=$((t+1500))
done

C="$(now)"
post /api/v1/sessions "{\"call_id\":\"call-dev-closed\",\"agent_id\":\"agent\",\"started_at_ms\":$C}"
post /api/v1/sessions/call-dev-closed/segments "{\"segment_index\":0,\"speaker\":\"customer\",\"text\":\"发票什么时候能开？\",\"start_ms\":$C,\"end_ms\":$((C+1000)),\"is_final\":true}"
post /api/v1/sessions/call-dev-closed/end "{\"ended_at_ms\":$((C+2000))}"
echo "sim/seed-demo.sh: call-dev-001 (active), call-dev-closed (closed), 2 docs"
