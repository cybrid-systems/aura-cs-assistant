#!/usr/bin/env bash
# End-to-end console/backend contract: static page, roles, KB/evo/admin,
# ticket summary, LLM suggestion feedback and WebSocket subprotocol auth.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
AURA_BIN="${AURA_BIN:-$(command -v aura || true)}"
[ -n "$AURA_BIN" ] || { echo "set AURA_BIN" >&2; exit 1; }
PORT="${CONSOLE_PORT:-18150}"
ADMIN="bench-token"
AGENT="agent-token"
SUP="sup-token"
DB="${CONSOLE_PGDATABASE:-cs_console}"
. scripts/prepare-packages.sh >/dev/null
. .local-packages/env
export PGDATABASE="$DB" CS_TOKENS="bench:agent:admin:$ADMIN,bench:agent:agent:$AGENT,bench:sup:supervisor:$SUP"
export CS_HTTP_PORT="$PORT" CS_METRICS_PORT=0 CS_RESET=1 CS_PIPELINE_SYNC=1
export AURA_PATH="$ROOT/vendor" AURA_PKG_PROJECT="$ROOT"
unset AURA_SANDBOX AURA_ONNX_EXT DEEPSEEK_API_KEY LLM_API_KEY CS_EMBED_ENGINE
LOG="$(mktemp)"; JS="$(mktemp)"
python3 - <<'PY' >/dev/null 2>&1
import os, subprocess
# Database creation is best-effort; the app also creates its own tables.
PY
psql -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname='$DB'" 2>/dev/null | grep -q 1 || createdb "$DB"
psql -d "$DB" -c 'CREATE EXTENSION IF NOT EXISTS vector' >/dev/null 2>&1 || true
"$AURA_BIN" run --preset prod --grant mutate:rebind,network,ffi >"$LOG" 2>&1 &
APP=$!
cleanup() { kill "$APP" 2>/dev/null || true; wait "$APP" 2>/dev/null || true; rm -f "$LOG" "$JS"; }
trap cleanup EXIT
for _ in $(seq 1 120); do curl -fsS "http://127.0.0.1:$PORT/api/v1/readyz" >/dev/null 2>&1 && break; sleep 0.5; done
curl -fsS "http://127.0.0.1:$PORT/api/v1/healthz" >/dev/null
curl -fsS "http://127.0.0.1:$PORT/" > /tmp/console-page.html
for id in llm-suggestions ticket-summary kb-tools evo-gen ws-state ready-state me-role sessions transcript drawer kb-manager kb-ingest kb-doc-list feedback-summary kb-gaps feedback-refresh supervisor-sessions risk-events qa-reports coach-banner ops-view ops-cards ops-chart ops-feedback demo-view demo-start demo-close demo-sync-steps demo-aura-steps demo-stale demo-metric-ratio theater-view theater-open th-run-all th-code th-propose th-replay th-apply th-verify th-rollback; do
  grep -q "id=\"$id\"" /tmp/console-page.html || { echo "FAIL: missing $id" >&2; exit 1; }
done
if grep -Eq '<script[^>]+src=|<link[^>]+href="https?://' /tmp/console-page.html; then echo "FAIL: external asset" >&2; exit 1; fi
if grep -q '&token=' /tmp/console-page.html; then echo "FAIL: token in URL" >&2; exit 1; fi
grep -q 'new WebSocket(url, \[protocol\])' /tmp/console-page.html || { echo "FAIL: WS protocol socket" >&2; exit 1; }
grep -q '"bearer." + token()' /tmp/console-page.html || { echo "FAIL: WS subprotocol token" >&2; exit 1; }
python3 - <<'PY'
from pathlib import Path
import re
s=Path('/tmp/console-page.html').read_text()
m=re.search(r'<script>(.*)</script>', s, re.S)
assert m
Path('/tmp/console-check.js').write_text(m.group(1))
PY
node --check /tmp/console-check.js
tok() { local t="$1"; shift; curl -sS -H "Authorization: Bearer $t" "$@"; }
me_admin=$(tok "$ADMIN" "http://127.0.0.1:$PORT/api/v1/me")
me_agent=$(tok "$AGENT" "http://127.0.0.1:$PORT/api/v1/me")
[ "$(printf '%s' "$me_admin" | jq -r .role)" = admin ]
[ "$(printf '%s' "$me_agent" | jq -r .role)" = agent ]
# KB admin vs agent
doc='{"doc_id":"console-doc-1","title":"退款到账","category":"退款","content":"退款审核通过后原路退回，银行卡1-3个工作日到账。","tags":["console"]}'
[ "$(tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/kb/docs" -H 'Content-Type: application/json' -d "$doc" -o /dev/null -w '%{http_code}')" = 200 ]
[ "$(tok "$AGENT" -X POST "http://127.0.0.1:$PORT/api/v1/kb/docs" -H 'Content-Type: application/json' -d "$doc" -o /dev/null -w '%{http_code}')" = 403 ]
[ "$(tok "$AGENT" -X POST "http://127.0.0.1:$PORT/api/v1/kb/search" -H 'Content-Type: application/json' -d '{"query":"退款多久到账","top_k":3}' -o /dev/null -w '%{http_code}')" = 200 ]
tok "$AGENT" "http://127.0.0.1:$PORT/api/v1/kb/docs/console-doc-1" | jq -e '.chunks | length >= 1' >/dev/null
[ "$(tok "$AGENT" "http://127.0.0.1:$PORT/api/v1/kb/docs/console-doc-1" | jq -r .title)" = 退款到账 ]
MD=$'# 退款速查\n\n客户申请退款先核对订单。\n\n## 到账时间\n\n审核通过后银行卡 1-3 个工作日到账。'
PAYLOAD=$(jq -n --arg c "$MD" '{format:"md",filename:"policy.md",content:$c,dry_run:true}')
DRY=$(printf '%s' "$PAYLOAD" | tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/kb/import" -H 'Content-Type: application/json' -d @-)
[ "$(printf '%s' "$DRY" | jq -r '.chunks > 1')" = true ]
[ "$(tok "$ADMIN" "http://127.0.0.1:$PORT/api/v1/kb/docs/import-doc" -o /dev/null -w '%{http_code}')" = 404 ]
WET=$(printf '%s' "$PAYLOAD" | jq '.dry_run=false | .doc_id="import-doc"' | tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/kb/import" -H 'Content-Type: application/json' -d @-)
[ "$(printf '%s' "$WET" | jq -r '.docs[0].version')" = 1 ]
[ "$(printf '%s' "$WET" | jq -r --argjson n "$(printf '%s' "$DRY" | jq '.chunks')" '.chunks == $n')" = true ]
[ "$(tok "$AGENT" -X POST "http://127.0.0.1:$PORT/api/v1/kb/import" -H 'Content-Type: application/json' -d "$PAYLOAD" -o /dev/null -w '%{http_code}')" = 403 ]
[ "$(tok "$ADMIN" "http://127.0.0.1:$PORT/api/v1/kb/docs/import-doc/versions" | jq -r '.versions | length')" = 1 ]
[ "$(tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/kb/docs" -H 'Content-Type: application/json' -d '{"doc_id":"import-doc","title":"退款速查","content":"退款加急需要主管审批。"}' | jq -r .version)" = 2 ]
[ "$(tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/kb/docs/import-doc/rollback" -H 'Content-Type: application/json' -d '{"version":1}' | jq -r .restored_version)" = 1 ]
[ "$(tok "$ADMIN" "http://127.0.0.1:$PORT/api/v1/kb/docs/import-doc" | jq -r '.version')" = 3 ]
[ "$(tok "$ADMIN" "http://127.0.0.1:$PORT/api/v1/kb/docs/import-doc" | jq -r '.content')" = "$MD" ]
# session, suggestion, summary and feedback
CALL="call-console-$(date +%s)"
tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/sessions" -H 'Content-Type: application/json' -d "{\"call_id\":\"$CALL\",\"agent_id\":\"agent\",\"started_at_ms\":1000}" >/dev/null
tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/sessions/$CALL/segments" -H 'Content-Type: application/json' -d '{"segment_index":0,"speaker":"customer","text":"退款一直没到账，怎么办？","start_ms":1001,"end_ms":2500,"is_final":true}' >/dev/null
SNAP=""
SID=""
for _ in $(seq 1 40); do
  SNAP=$(tok "$ADMIN" "http://127.0.0.1:$PORT/api/v1/sessions/$CALL")
  SID=$(printf '%s' "$SNAP" | jq -r '.suggestions[0].id // empty')
  if [ -n "$SID" ]; then break; fi
  sleep 0.25
done
[ -n "$SID" ]
printf '%s' "$SNAP" | jq -e '.suggestions[0].refs | length >= 1' >/dev/null
ACTIVE=$(tok "$ADMIN" "http://127.0.0.1:$PORT/api/v1/sessions?state=active&mine=1&limit=20")
printf '%s' "$ACTIVE" | jq -e --arg c "$CALL" '[.sessions[].call_id] | index($c)' >/dev/null
[ "$(tok "$AGENT" "http://127.0.0.1:$PORT/api/v1/sessions?state=active&limit=20" | jq -r '.sessions | length > 0')" = true ]
[ "$(tok "$AGENT" -X POST "http://127.0.0.1:$PORT/api/v1/llm/suggestions/$SID/feedback" -H 'Content-Type: application/json' -d '{"action":"adopt"}' -o /dev/null -w '%{http_code}')" = 200 ]
EDIT=$(tok "$AGENT" -X POST "http://127.0.0.1:$PORT/api/v1/llm/suggestions/$SID/feedback" -H 'Content-Type: application/json' -d '{"action":"edit","final_text":"先核对订单，再承诺 1-3 个工作日到账。"}')
[ "$(printf '%s' "$EDIT" | jq -r .feedback)" = edit ]
[ "$(printf '%s' "$EDIT" | jq -r .final_text)" = '先核对订单，再承诺 1-3 个工作日到账。' ]
[ "$(tok "$AGENT" -X POST "http://127.0.0.1:$PORT/api/v1/llm/suggestions/$SID/feedback" -H 'Content-Type: application/json' -d '{"action":"edit"}' -o /dev/null -w '%{http_code}')" = 400 ]
[ "$(tok "$AGENT" -X POST "http://127.0.0.1:$PORT/api/v1/tickets/$CALL/summary" -H 'Content-Type: application/json' -d '{}' -o /dev/null -w '%{http_code}')" = 200 ]
# supervisor role, risk events, coach, escalation and QA
[ "$(tok "$SUP" "http://127.0.0.1:$PORT/api/v1/supervisor/sessions" -o /dev/null -w '%{http_code}')" = 200 ]
[ "$(tok "$AGENT" "http://127.0.0.1:$PORT/api/v1/supervisor/sessions" -o /dev/null -w '%{http_code}')" = 403 ]
[ "$(tok "$AGENT" "http://127.0.0.1:$PORT/api/v1/risk/events" -o /dev/null -w '%{http_code}')" = 403 ]
[ "$(tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/risk/rules" -H 'Content-Type: application/json' -d '{"rule_key":"agent_timeout","kind":"agent_timeout","threshold":20,"level":"important","enabled":true}' -o /dev/null -w '%{http_code}')" = 200 ]
[ "$(tok "$SUP" -X POST "http://127.0.0.1:$PORT/api/v1/risk/rules" -H 'Content-Type: application/json' -d '{"rule_key":"agent_timeout","kind":"agent_timeout","threshold":20,"level":"important","enabled":true}' -o /dev/null -w '%{http_code}')" = 403 ]
tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/rules" -H 'Content-Type: application/json' -d '{"word":"升级投诉","level":"urgent","group":"risk","enabled":true}' >/dev/null
RISK="call-risk-$(date +%s)"
tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/sessions" -H 'Content-Type: application/json' -d "{\"call_id\":\"$RISK\",\"agent_id\":\"agent\",\"started_at_ms\":1000}" >/dev/null
tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/sessions/$RISK/segments" -H 'Content-Type: application/json' -d '{"segment_index":0,"speaker":"customer","text":"我要升级投诉","start_ms":1001,"end_ms":1500,"is_final":true}' >/dev/null
EV=$(tok "$SUP" "http://127.0.0.1:$PORT/api/v1/risk/events?status=open&limit=50")
EID=$(printf '%s' "$EV" | jq -r --arg c "$RISK" '.events[] | select(.call_id==$c and .rule_key=="urgent_alert") | .id' | head -1)
[ -n "$EID" ]
[ "$(tok "$SUP" -X POST "http://127.0.0.1:$PORT/api/v1/risk/events/$EID/handle" -H 'Content-Type: application/json' -d '{}' | jq -r .status)" = handled ]
[ "$(tok "$SUP" -X POST "http://127.0.0.1:$PORT/api/v1/sessions/$RISK/coach" -H 'Content-Type: application/json' -d '{"text":"先安抚客户"}' -o /dev/null -w '%{http_code}')" = 200 ]
ESC=$(tok "$SUP" -X POST "http://127.0.0.1:$PORT/api/v1/tickets/$RISK/escalate" -H 'Content-Type: application/json' -d '{"to_agent":"sup","reason":"客户要求升级"}')
[ "$(printf '%s' "$ESC" | jq -r .status)" = open ]
[ "$(tok "$SUP" "http://127.0.0.1:$PORT/api/v1/ticket/escalations?call_id=$RISK" | jq -r '.escalations | length')" = 1 ]
tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/sessions/$RISK/segments" -H 'Content-Type: application/json' -d '{"segment_index":1,"speaker":"agent","text":"我马上处理","start_ms":1600,"end_ms":2000,"is_final":true}' >/dev/null
tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/sessions/$RISK/end" -H 'Content-Type: application/json' -d '{"ended_at_ms":3000}' >/dev/null
[ "$(tok "$SUP" "http://127.0.0.1:$PORT/api/v1/qa/reports/$RISK" | jq -r '.score >= 0')" = true ]
[ "$(tok "$AGENT" "http://127.0.0.1:$PORT/api/v1/qa/reports/$RISK" -o /dev/null -w '%{http_code}')" = 403 ]

# ops overview (admin)
[ "$(tok "$ADMIN" "http://127.0.0.1:$PORT/api/v1/ops/overview" | jq -r '.calls.total >= 0')" = true ]
[ "$(tok "$ADMIN" "http://127.0.0.1:$PORT/api/v1/ops/overview" | jq -r '.feedback.sources | length')" = 3 ]
[ "$(tok "$AGENT" "http://127.0.0.1:$PORT/api/v1/ops/overview" -o /dev/null -w '%{http_code}')" = 403 ]

# feedback summary and gaps (admin)
GAPCALL="call-gap-$(date +%s)"
tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/sessions" -H 'Content-Type: application/json' -d "{\"call_id\":\"$GAPCALL\",\"agent_id\":\"agent\",\"started_at_ms\":1000}" >/dev/null
tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/sessions/$GAPCALL/segments" -H 'Content-Type: application/json' -d '{"segment_index":0,"speaker":"customer","text":"量子纠缠和黑洞蒸发完全无关","start_ms":1001,"end_ms":1500,"is_final":true}' >/dev/null
[ "$(tok "$ADMIN" "http://127.0.0.1:$PORT/api/v1/kb/gaps?limit=10" | jq -r '.gaps | length > 0')" = true ]
[ "$(tok "$AGENT" "http://127.0.0.1:$PORT/api/v1/kb/gaps" -o /dev/null -w '%{http_code}')" = 403 ]
[ "$(tok "$ADMIN" "http://127.0.0.1:$PORT/api/v1/feedback/summary" | jq -r '.sources | length')" = 3 ]
[ "$(tok "$AGENT" "http://127.0.0.1:$PORT/api/v1/feedback/summary" -o /dev/null -w '%{http_code}')" = 403 ]
# evo admin vs agent
[ "$(tok "$AGENT" -X POST "http://127.0.0.1:$PORT/api/v1/evo/proposals/generate" -H 'Content-Type: application/json' -d '{}' -o /dev/null -w '%{http_code}')" = 403 ]
[ "$(tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/evo/proposals/generate" -H 'Content-Type: application/json' -d '{}' -o /dev/null -w '%{http_code}')" = 200 ]
# 同屏对比：真实后端同步/渐进双路径，supervisor/admin 可启动，agent 403。
[ "$(tok "$AGENT" -X POST "http://127.0.0.1:$PORT/api/v1/compare/runs" -H 'Content-Type: application/json' -d '{}' -o /dev/null -w '%{http_code}')" = 403 ]
CMP=$(tok "$ADMIN" -X POST "http://127.0.0.1:$PORT/api/v1/compare/runs" -H 'Content-Type: application/json' -d '{}')
[ "$(printf '%s' "$CMP" | jq -r .status)" = done ]
printf '%s' "$CMP" | jq -e '.sync.first_ms >= 0 and .progressive.first_ms >= 0' >/dev/null
printf '%s' "$CMP" | jq -e '.events | length >= 10' >/dev/null
printf '%s' "$CMP" | jq -e '.metrics.ws_lost == 0' >/dev/null
printf '%s' "$CMP" | jq -e '.progressive.stale_dropped >= 0' >/dev/null

# WS with Sec-WebSocket-Protocol bearer token (not in URL)
python3 - "$PORT" "$CALL" "$ADMIN" <<'PY'
import socket,sys
port,call,token=sys.argv[1],sys.argv[2],sys.argv[3]
s=socket.create_connection(("127.0.0.1",int(port)),5)
req=(f"GET /api/v1/live?call_id={call} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
     "Upgrade: websocket\r\nConnection: Upgrade\r\n"
     "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n"
     f"Sec-WebSocket-Protocol: bearer.{token}\r\n\r\n")
s.sendall(req.encode())
head=s.recv(4096).decode('latin1')
s.close()
assert head.startswith("HTTP/1.1 101"), head.split("\r\n")[0]
assert ("Sec-WebSocket-Protocol: bearer." + token).lower() in head.lower(), head
PY
echo "console contract ok"
