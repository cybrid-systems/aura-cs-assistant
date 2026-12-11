#!/usr/bin/env bash
# 多角色 HTTP/WS 握手鉴权。需要已运行的 app(或由调用方启动),端口 18081,
# CS_TOKENS 含 admin/agent/readonly 与 other 租户。纯合成请求。
set -euo pipefail
BASE="${CS_AUTH_URL:-http://127.0.0.1:18081}"
ADMIN="${CS_ADMIN_TOKEN:-admin-token}"
AGENT="${CS_AGENT_TOKEN:-agent-token}"
RO="${CS_RO_TOKEN:-ro-token}"
OTHER="${CS_OTHER_TOKEN:-other-token}"
code() { curl -sS -o /tmp/cs-auth.body -w '%{http_code}' --max-time 5 "$@"; }
ws() {
  curl -sS -o /dev/null -w '%{http_code}' --max-time 5 --http1.1 \
    -H 'Upgrade: websocket' -H 'Connection: Upgrade' \
    -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' -H 'Sec-WebSocket-Version: 13' \
    "$@" || true
}
expect() { [ "$1" = "$2" ] || { echo "FAIL $3: got $1 want $2"; exit 1; }; }
expect "$(code -X POST "$BASE/api/v1/sessions" -H 'Content-Type: application/json' -d '{"call_id":"auth-x","agent_id":"a","started_at_ms":1}')" 401 no-token
expect "$(code -X POST "$BASE/api/v1/sessions" -H "Authorization: Bearer $ADMIN" -H 'Content-Type: application/json' -d '{"call_id":"auth-a","agent_id":"a","started_at_ms":1}')" 200 admin-session
expect "$(code "$BASE/api/v1/sessions/auth-a" -H "Authorization: Bearer $AGENT")" 200 agent-read
expect "$(code "$BASE/api/v1/sessions/auth-a" -H "Authorization: Bearer $RO")" 200 readonly-read
expect "$(code -X POST "$BASE/api/v1/sessions" -H "Authorization: Bearer $RO" -H 'Content-Type: application/json' -d '{"call_id":"auth-ro","agent_id":"a","started_at_ms":1}')" 403 readonly-write
expect "$(code -X POST "$BASE/api/v1/rules" -H "Authorization: Bearer $AGENT" -H 'Content-Type: application/json' -d '{"word":"越权","level":"important","group":"sensitive","enabled":true}')" 403 agent-rules
expect "$(code -X POST "$BASE/api/v1/rules" -H "Authorization: Bearer $ADMIN" -H 'Content-Type: application/json' -d '{"word":"鉴权","level":"important","group":"sensitive","enabled":true}')" 200 admin-rules
expect "$(code "$BASE/api/v1/sessions/auth-a" -H "Authorization: Bearer $OTHER")" 404 cross-tenant
expect "$(ws "$BASE/live?call_id=auth-a" -H "Authorization: Bearer $RO")" 101 ws-good
expect "$(ws "$BASE/live?call_id=auth-a" -H 'Authorization: Bearer bad')" 401 ws-bad
echo "auth ok"
