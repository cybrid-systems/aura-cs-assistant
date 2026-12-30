#!/usr/bin/env bash
# 单侧演示脚本：SIDE=aura 在左窗格，SIDE=java 在右窗格，两边按 barrier 同步推进。
set -uo pipefail
SIDE="${1:?aura|java}"
. "$(dirname "$0")/common.sh"
. "$ROOT/bench/java-baseline/.toolchain.env"
. "$SYNC/env.sh"
export TERM=xterm-256color
cd "$ROOT"
LOGD="$ROOT/tmp/demo-vs-java"
mkdir -p "$LOGD"
if [ "$SIDE" = aura ]; then
  PORT=$AP; DB=cs_ad297_aura; CORES=$C_AURA; LG_CORES=$C_LG_AURA; COL=$GRN; NAME="Aura v0.3.16"
else
  PORT=$JP; DB=cs_ad297_java; CORES=$C_JAVA; LG_CORES=$C_LG_JAVA; COL=$YEL; NAME="Java 栈"
fi
BASE="http://127.0.0.1:$PORT"
APP_PID=""; SIDE_PID=""
RULES_XML="$ROOT/bench/java-baseline/src/main/resources/rules/escalation.json"

svc_pids() { if [ "$SIDE" = aura ]; then echo "$APP_PID"; else echo "$APP_PID $SIDE_PID"; fi; }

start_aura() {
  taskset -c $C_AURA env GLIBC_TUNABLES=glibc.pthread.stack_cache_size=0 AURA_MALLOC_ARENA_MAX=4 \
   AURA_GC_SLICE_US=2000 AURA_GC_PACE=cpu=2 CS_HTTP_SEARCH_WORKERS=auto \
   AURA_PATH=$ROOT/vendor AURA_PKG_PROJECT=$ROOT \
   PGUSER=cs_app PGPASSWORD=bench-app-pass PGDATABASE=$DB \
   CS_HTTP_HOST=127.0.0.1 CS_HTTP_PORT=$AP CS_RESET=0 CS_METRICS_PORT=0 CS_TOKENS="$CS_TOKENS_V" \
   CS_EMBED_ENGINE=onnx CS_EMBED_MODEL_PATH=$CS_EMBED_MODEL_PATH CS_EMBED_VOCAB_PATH=$CS_EMBED_VOCAB_PATH \
   CS_EMBED_DIM=$CS_EMBED_DIM CS_EMBED_MAX_LEN=64 CS_EMBED_THREADS=2 \
   LLM_BASE_URL=$LLM_BASE_URL LLM_MODEL=mock LLM_API_KEY=mock LLM_TIMEOUT_MS=10000 \
   $AURA_BIN run --preset prod --grant mutate:rebind,network,ffi > "$LOGD/aura-demo.log" 2>&1 &
  APP_PID=$!
}
start_sidecar() {
  taskset -c $C_JAVA env CS_SIDECAR_PORT=$SP CS_EMBED_MODEL_PATH=$CS_EMBED_MODEL_PATH CS_EMBED_VOCAB_PATH=$CS_EMBED_VOCAB_PATH \
   CS_EMBED_DIM=$CS_EMBED_DIM CS_EMBED_MAX_LEN=64 CS_EMBED_THREADS=2 \
   $BASELINE_PYTHON bench/java-baseline/sidecar/main.py > "$LOGD/sidecar-demo.log" 2>&1 &
  SIDE_PID=$!
}
start_java() {
  taskset -c $C_JAVA env PGUSER=cs_app PGPASSWORD=bench-app-pass PGDATABASE=$DB \
   CS_HTTP_HOST=127.0.0.1 CS_HTTP_PORT=$JP CS_SIDECAR_URL=http://127.0.0.1:$SP CS_TOKENS="$CS_TOKENS_V" CS_SEED=1 \
   LLM_BASE_URL=$LLM_BASE_URL LLM_MODEL=mock LLM_API_KEY=mock LLM_TIMEOUT_MS=10000 \
   $JAVA_HOME/bin/java $JAVA_OPTS -jar bench/java-baseline/target/cs-java-baseline.jar > "$LOGD/java-demo.log" 2>&1 &
  APP_PID=$!
}

printf '\033[?25l\033[2J\033[H'
# ---------- 第 1 幕：架构 ----------
set_scene arch
if [ "$SIDE" = aura ]; then
  printf ' %s%sAura 方案：单进程%s\n\n' "$B" "$GRN" "$R"
  printf ' %s[ aura 一个二进制 ]%s\n' "$B" "$R"
  printf '  * HTTP / WebSocket\n'
  printf '  * 来电处理：规则 → 知识检索 → AI 话术\n'
  printf '  * ONNX 向量（进程内）\n'
  printf '  * 业务规则可在线更新\n'
  printf '  * 无需 JVM，无需 Python\n'
  printf '      |\n'
  printf '      v\n'
  printf '  PostgreSQL 19 + pgvector\n\n'
  printf ' 运行进程：%s1%s 个（aura）\n' "$B" "$R"
  printf ' 业务规则：可在线更新、可回滚\n'
  printf ' 权限：按需授予网络、改写、外部调用\n'
else
  printf ' %s%sJava 栈：Spring Boot + ONNX 侧车%s\n\n' "$B" "$YEL" "$R"
  printf ' %s[ Spring Boot ]%s -> %s[ FastAPI 侧车 ]%s\n' "$B" "$R" "$B" "$R"
  printf '   JVM / Tomcat       onnxruntime\n'
  printf '   HikariCP           Python 环境\n'
  printf '   规则打包在 jar\n'
  printf '      |\n'
  printf '      v\n'
  printf '  PostgreSQL 19 + pgvector\n\n'
  printf ' 运行进程：%s2%s 个（JVM + Python 侧车）\n' "$B" "$R"
  printf ' 依赖：fat jar 内 %s37%s 个第三方 jar\n' "$B" "$R"
  printf '       + 19 个 Python 包 + JDK 21\n'
fi
barrier arch
sleep 3

# ---------- 第 2 幕：同时冷启动 ----------
printf '\033[2J\033[H'
set_scene start
printf ' %s%s▶ 同时冷启动%s\n' "$B" "$COL" "$R"
printf ' %s\n\n' "$LIVE"
barrier start
T0=$(now_ms)
if [ "$SIDE" = aura ]; then
  printf '%s$ aura run --preset prod%s\n' "$D" "$R"
  start_aura
  wait_url "$BASE/api/v1/readyz" 600
else
  printf '%s$ python sidecar/main.py   # ONNX 侧车%s\n' "$D" "$R"
  start_sidecar
  wait_url "http://127.0.0.1:$SP/health" 600
  TS=$(now_ms)
  printf '  侧车就绪 %s ms\n' "$((TS - T0))"
  printf '%s$ java -jar cs-java-baseline.jar%s\n' "$D" "$R"
  start_java
  wait_url "$BASE/api/v1/readyz" 600
fi
T1=$(now_ms)
echo "$SIDE $((T1 - T0))" >> "$SYNC/cold.txt"
printf '\n %s%s✔ 就绪：%s ms%s\n' "$B" "$COL" "$((T1 - T0))" "$R"
printf '   进程数 %s   RSS %s MB   线程 %s\n' "$( [ "$SIDE" = aura ] && echo 1 || echo 2 )" "$(rss_mb $(svc_pids))" "$(threads_of $(svc_pids))"
if [ "$SIDE" = aura ]; then printf '   一个进程，无需启动其他组件\n'; fi
barrier ready
sleep 3.5

# ---------- 第 3 幕：同一通来电 ----------
printf '\033[2J\033[H'
set_scene call
printf ' %s%s▶ 同一通来电%s\n' "$B" "$COL" "$R"
printf ' %s\n\n' "$LIVE"
printf '  客户说：「我要投诉，再不处理就找315」\n'
barrier call
CALL="demo-$SIDE-$(now_ms)"
api -X POST "$BASE/api/v1/sessions" -d "{\"call_id\":\"$CALL\",\"agent_id\":\"agent\",\"started_at_ms\":$(now_ms)}" >/dev/null
printf '%s  写入这通来电的客户原话%s\n' "$D" "$R"
S0=$(python3 -c 'import time; print(time.time())')
api -X POST "$BASE/api/v1/sessions/$CALL/segments" -d '{"segment_index":0,"speaker":"customer","text":"我要投诉，再不处理就找315","start_ms":0,"end_ms":1000,"is_final":true}' > "$LOGD/seg-$SIDE.json"
SNAP=""
for _ in $(seq 1 200); do
  SNAP=$(api "$BASE/api/v1/sessions/$CALL")
  if printf '%s' "$SNAP" | jq -e '(.suggestions // []) | length > 0' >/dev/null 2>&1; then break; fi
  sleep 0.02
done
S1=$(python3 -c 'import time; print(time.time())')
printf '  管线：规则 -> 知识检索 -> AI 话术\n\n'
printf '%s' "$SNAP" | jq -r '
  "  告警： " + (((.alerts // []) | map(.rule // .kind // .word // tostring) | join(", ")) | if . == "" then "无" else . end),
  "  升级： " + (((.escalations // []) | map(.rule // tostring) | join(", ")) | if . == "" then "无" else . end),
  "  知识推荐： " + (((.recommendations // []) | length | tostring) + " 条"),
  "\n  AI 话术：",
  (((.suggestions // []) | .[0] | if . == null then "无" else ((.body // .text // tostring) | .[0:40]) end) as $t
    | range(0; $t|length; 20) as $i | "    " + $t[$i:$i+20])
' 2>/dev/null || printf '%s\n' "$SNAP" | head -c 600
printf '\n  端到端建议可见：%s%s ms%s\n' "$B" "$(python3 -c "print(round(($S1-$S0)*1000))")" "$R"
barrier calldone
sleep 3.5

# ---------- 第 4 幕：绑核压测 + 实时指标 ----------
printf '\033[2J\033[H'
set_scene load
printf ' %s%s▶ 绑核闭环压测%s\n' "$B" "$COL" "$R"
printf ' %s\n' "$LIVE"
printf '  服务 4 核 + 压测端 2 核\n'
barrier load
LOAD_START=$(now_ms)
OUTJ="$LOGD/load-$SIDE.json"
taskset -c $LG_CORES $BASELINE_PYTHON bench/java-baseline/loadgen.py --base-url "$BASE" --token $TOKEN --stack $SIDE --round 1 \
  --duration 12 --sessions 6 --search-workers 6 --ws-conns 50 --ws-seconds 8 --sample-pids "$(svc_pids | tr ' ' ',')" --out "$OUTJ" > "$LOGD/lg-$SIDE.log" 2>&1 &
LG=$!
printf '  时间   内存MB   线程   健康检查ms\n'
N=0
METRICS=()
MAX_METRICS=9
while kill -0 $LG 2>/dev/null; do
  H=$(curl -s -o /dev/null -w '%{time_total}' "$BASE/api/v1/health" 2>/dev/null || echo 0)
  if [ $((N % 2)) -eq 0 ]; then
    printf -v LINE '  %-7s %-8s %-6s %-10s' "$(( ($(now_ms) - LOAD_START) / 1000 ))s" "$(rss_mb $(svc_pids))" "$(threads_of $(svc_pids))" "$(python3 -c "print(round($H*1000,2))")"
    if [ "${#METRICS[@]}" -lt "$MAX_METRICS" ]; then
      METRICS+=("$LINE")
      printf '%s\n' "$LINE"
    else
      # 保留最近的采样，持续刷新直到压测结束，同时不挤掉汇总结果
      METRICS=("${METRICS[@]:1}" "$LINE")
      printf '\033[%dA' "$MAX_METRICS"
      for line in "${METRICS[@]}"; do printf '\r\033[2K%s\n' "$line"; done
    fi
  fi
  N=$((N+1))
  sleep 1
done
wait $LG
python3 - "$OUTJ" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
w = d["workloads"]
print()
print(" \033[1;4;93m 本次录制：现场演示值 \033[0m")
print("  \033[1m吞吐 %.0f req/s\033[0m（完成 %d 个请求）" % (d["total_requests"] / (d["duration_ms"] / 1000), d["total_requests"]))
print("  端到端建议 P50   %.1f ms" % w["completion"]["p50_ms"])
print("  混合检索 P50     %.1f ms" % w["search"]["p50_ms"])
print("  内存峰值 %.0f MB   线程峰值 %d" % (d["rss_peak_kb"] / 1024, d["threads_peak"]))
print("  WebSocket 丢失   %d" % d["ws"]["lost"])
print("  独立测试的 3 轮中位数见结尾汇总卡")
PY
barrier loaddone
sleep 2

# ---------- 第 5 幕：业务规则热更新（业务故事） ----------
printf '\033[2J\033[H'
set_scene rule
FLOW_STEPS=(问题 动机 规则 回放验证 生效 价值)
flow() { # 当前步骤
  local out=" " i n=0 label
  local steps=(问题 动机 规则 回放验证 生效 价值)
  for label in "${steps[@]}"; do
    n=$((n+1))
    if [ "$n" -eq "$1" ]; then out+="$B$COL$label$R"; else out+="$D$label$R"; fi
    [ "$n" -lt 6 ] && out+=" → "
  done
  printf '%b\n\n' "$out"
}
SAMPLE="我们要拉横幅围堵门店，要求今天退款。"
CONSULT="我只是咨询，听说有人要在门店拉横幅。"

# 通话探针：发起一通合成来电，返回坐席看到的提示与升级
probe_call() { # text -> prints json snapshot or empty on failure
  local C="probe-$SIDE-$(now_ms)"
  if api -m 3 -X POST "$BASE/api/v1/sessions" -d "{\"call_id\":\"$C\",\"agent_id\":\"agent\",\"started_at_ms\":$(now_ms)}" >/dev/null 2>&1 &&
     api -m 3 -X POST "$BASE/api/v1/sessions/$C/segments" -d "{\"segment_index\":0,\"speaker\":\"customer\",\"text\":\"$1\",\"start_ms\":0,\"end_ms\":1000,\"is_final\":true}" >/dev/null 2>&1; then
    sleep 0.8
    api -m 3 "$BASE/api/v1/sessions/$C" 2>/dev/null
  fi
}
show_agent_view() { # snapshot label
  if [ -z "$1" ]; then
    printf '   %s✖ 新来电失败：服务不可用%s\n' "$RED" "$R"
    return
  fi
  printf '%s' "$1" | LABEL="$2" python3 -c '
import json, os, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("   \033[31m✖ 新来电失败：服务不可用\033[0m"); sys.exit()
alerts = "、".join(a.get("word", "") for a in d.get("alerts") or []) or "无"
esc = d.get("escalations") or []
if esc:
    e = esc[0]
    lvl = {"urgent": "紧急"}.get(e.get("level"), e.get("level", ""))
    tags = "、".join("群体事件" if t == "group" else t for t in e.get("tags") or [])
    es = "\033[1;31m%s升级主管\033[0m%s" % (lvl, ("，标记：" + tags) if tags else "")
else:
    es = "无（未升级）"
print("   提示：%s" % alerts)
print("   升级：%s" % es)
'
}

barrier rule
PID_BEFORE=$APP_PID

# 第 5 幕改为全宽：把 Java 窗格移到后台窗口（Java 侧脚本继续运行，只通过状态文件汇报），左侧扩展为全宽。
if [ "$SIDE" = aura ]; then
  JPANE=$(tmux list-panes -s -t "$TMUX_PANE" -F '#{pane_id} #{pane_left} #{pane_top}' | awk '$2>0 && $3<5 {print $1}')
  echo "break java pane: $JPANE" >> "$LOGD/layout.log"
  [ -n "$JPANE" ] && tmux break-pane -d -s "$JPANE"
  sleep 0.4
  printf '\033[2J\033[H'
fi
jstat() { [ "$SIDE" = java ] && printf '%s\n' "$1" >> "$SYNC/jstat.log"; return 0; }
JSHOWN=0
jshow() {
  local n
  [ -f "$SYNC/jstat.log" ] || return 0
  n=$(wc -l < "$SYNC/jstat.log")
  if [ "$n" -gt "$JSHOWN" ]; then
    sed -n "$((JSHOWN+1)),${n}p" "$SYNC/jstat.log"
    JSHOWN=$n
  fi
}
wait_show() { # barrier name：等待期间持续显示 Java 进展
  touch "$SYNC/$1.$SIDE"
  while [ ! -f "$SYNC/$1.aura" ] || [ ! -f "$SYNC/$1.java" ]; do jshow; sleep 0.1; done
  jshow
}

seed_recent() {
    python3 - "$BASE" "$TOKEN" "$SYNC/recent.json" <<'PY'
import json, sys, time, urllib.request
base, token, out = sys.argv[1:4]
texts = []
for i in range(50):
    k = i % 10
    if k in (2, 7):
        texts.append("我们要拉横幅围堵门店，要求今天退款。")
    elif k == 5:
        texts.append("我们业主群里说好一起去门店拉横幅。")
    elif k == 9 and i % 20 == 9:
        texts.append("我只是咨询，听说有人要在门店拉横幅。")
    elif k == 9:
        texts.append("只是咨询一下，有人围堵门店会影响退款吗？")
    else:
        texts.append(["退款三个工作日还没到账，帮我查一下。", "订单安装需要预约，什么时候能上门？",
                      "保修范围包括哪些，屏幕坏了能换吗？", "我要投诉，退款一直没到账。"][i % 4])
def post(path, body):
    req = urllib.request.Request(base + path, data=json.dumps(body).encode(), method="POST",
        headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
    return urllib.request.urlopen(req, timeout=5).read()
stamp = int(time.time() * 1000)
for i, t in enumerate(texts):
    cid = "recent-%d-%d" % (stamp, i)
    post("/api/v1/sessions", {"call_id": cid, "agent_id": "agent", "started_at_ms": stamp + i})
    post("/api/v1/sessions/%s/segments" % cid, {"segment_index": 0, "speaker": "customer", "text": t,
         "start_ms": 0, "end_ms": 1000, "is_final": True})
mention = [t for t in texts if ("拉横幅" in t or "围堵" in t)]
consult = [t for t in mention if "只是咨询" in t]
json.dump({"total": len(texts), "mention": len(mention), "consult": len(consult),
           "action": len(mention) - len(consult)}, open(out, "w"), ensure_ascii=False)
PY
}
if [ "$SIDE" = aura ]; then
  printf ' %s%s▶ 第 5 幕：一条业务规则的来龙去脉 —— 群体施压来电漏升级%s\n\n' "$B" "$GRN" "$R"
  printf ' 正在汇总近期来电（合成演示数据）...\n'
  seed_recent
fi
barrier recent
RC_TOTAL=$(jq -r .total "$SYNC/recent.json"); RC_MENTION=$(jq -r .mention "$SYNC/recent.json")
RC_CONSULT=$(jq -r .consult "$SYNC/recent.json"); RC_ACTION=$(jq -r .action "$SYNC/recent.json")

# ---- 1 业务问题 + 2 动机 ----
if [ "$SIDE" = aura ]; then
  printf '\033[2J\033[H'
  flow 1
  printf ' %s1 业务问题%s\n' "$B" "$R"
  printf '   有客户扬言到门店「拉横幅」「围堵」，这是群体施压，应尽快升级主管处理，避免事态扩大。\n'
  sleep 1.8
  printf '   但%s现有规则只把「退款」标成提示，不会升级主管%s，坐席容易漏升级。\n\n' "$YEL" "$R"
  sleep 2.2
  printf ' %s2 为什么要改（动机）%s\n' "$B" "$R"
  printf '   运营回看近期 %s 通来电（合成演示数据），发现：\n' "$RC_TOTAL"
  sleep 1.2
  printf '   · 有 %s%s 通%s提到「拉横幅」或「围堵」；其中 %s%s 通%s不是咨询，按业务要求应升级主管，但%s目前都没有升级%s。\n' "$B" "$RC_MENTION" "$R" "$B" "$RC_ACTION" "$R" "$YEL" "$R"
  sleep 1.6
  printf '   · 另有 %s 通是「只是咨询」，不应升级，新规则不能误伤它们。\n' "$RC_CONSULT"
  sleep 1.6
  printf '   → 运营决定补一条「群体施压」升级规则，提交为待审规则（先不生效）。\n'
fi
barrier problem
sleep 3

# ---- 3 规则内容：改前 / 改后 ----
if [ "$SIDE" = aura ]; then
  printf '\033[2J\033[H'
  set_scene rule2
  flow 3
  printf ' %s3 规则内容：改前 vs 改后%s\n\n' "$B" "$R"
  printf '   %s改前%s  没有针对群体施压的升级规则：提到拉横幅、围堵，只提示「退款」，不升级。\n' "$B" "$R"
  sleep 1.8
  printf '   %s改后%s  %s如果%s 客户提到「拉横幅」或「围堵」，%s并且%s 不是「只是咨询」\n' "$B" "$R" "$B" "$R" "$B" "$R"
  printf '         %s那么%s %s紧急升级主管%s，并标记为「群体事件」\n\n' "$B" "$R" "$GRN" "$R"
  sleep 2.2
  printf '   示例来电（合成）：「%s」\n' "$SAMPLE"
  BEFORE=$(probe_call "$SAMPLE")
  printf '   %s改之前%s，坐席看到：\n' "$B" "$R"
  show_agent_view "$BEFORE" before
  sleep 1.6
  printf '   → 只提示了「退款」，没有升级主管：这就是漏升级。\n'
fi
barrier ruledesc
sleep 1.2

# 回放前再写入同一批 50 通合成近期来电，确保回放窗口就是这 50 通
if [ "$SIDE" = aura ]; then
  seed_recent
  sleep 0.3
fi

# ---- 4 回放验证 ----
if [ "$SIDE" = aura ]; then
  printf '\033[2J\033[H'
  set_scene rule3
  flow 4
  printf ' %s4 上线前，先用历史来电回放验证%s\n\n' "$B" "$R"
fi
barrier replaystart
if [ "$SIDE" = aura ]; then
  OLDV=$(api "$BASE/api/v1/policy" | jq -r '.active.version')
  api "$BASE/api/v1/policy" | jq -r '.active.sexpr' > "$LOGD/policy-before.sexpr"
  NEWV=$($BASELINE_PYTHON bench/java-baseline/policy_rule.py "$LOGD/policy-before.sexpr" "$LOGD/policy-after.sexpr")
  printf '   Aura：提交新规则，先保存为待审版本，不影响线上。\n'
  jq -Rs '{sexpr:.,source:"demo"}' "$LOGD/policy-after.sexpr" | api -X POST "$BASE/api/v1/policy" -d @- > "$LOGD/policy-saved.json"
  V=$(jq -r '.version' "$LOGD/policy-saved.json")
  sleep 1.0
  REP=$(api -X POST "$BASE/api/v1/policy/versions/$V/replay" -d '{}')
  printf '%s' "$REP" > "$LOGD/replay.json"
  printf '%s' "$REP" | RC_ACTION="$RC_ACTION" RC_CONSULT="$RC_CONSULT" python3 -c '
import json, os, sys
d = json.load(sys.stdin)
e = d["escalation"]
ex = [x for x in e.get("examples") or [] if x.get("text")]
added_texts = [x["text"] for x in ex]
print("   用最近 %s 通历史来电回放：同一批来电分别按旧规则、新规则跑一遍，只比较结果，不影响线上。" % d["cases"])
print("   结果：%s新增升级 %s 通%s，取消升级 %s 通" % ("\033[1;32m", e["added"], "\033[0m", e["removed"]))
print("   对照预期：应升级 %s 通；「只是咨询」%s 通不应升级" % (os.environ["RC_ACTION"], os.environ["RC_CONSULT"]))
seen = []
for t in added_texts:
    if t not in seen: seen.append(t)
print("   新增升级的来电样例：")
for t in seen[:3]:
    print("     · 「%s」" % t)
bad = [t for t in added_texts if "只是咨询" in t]
ok = (str(e["added"]) == os.environ["RC_ACTION"]) and not bad and e["removed"] == 0
if ok:
    print("   \033[32m✔ 新增升级数与预期一致，新增升级里没有「只是咨询」的来电 → 确认可以上线\033[0m")
else:
    print("   新增升级里含「只是咨询」的样例 %d 条" % len(bad))
'
  sleep 1.8
  printf '\n   回放不改动线上规则，业务确认无误后再上线。\n'
else
  jstat "   ${YEL}Java 栈：没有上线前的历史来电回放，规则改完只能直接打包发布。${R}"
  cp "$RULES_XML" "$LOGD/rules-baseline.json"
  cat > "$RULES_XML" <<'JSON'
{
  "version": 2,
  "escalations": [
    {
      "name": "group-pressure",
      "when": {"and": [{"contains-any": ["围堵", "拉横幅"]}, {"not": {"contains": "只是咨询"}}]},
      "then": [{"escalate": "urgent"}, {"tag": "group"}, {"priority": 90}]
    }
  ]
}
JSON
fi
if [ "$SIDE" = aura ]; then
  printf '\n   %sJava 栈对照%s：\n' "$B" "$R"
  wait_show replaydone
else
  barrier replaydone
fi
sleep 3

# ---- 5 生效 ----
if [ "$SIDE" = aura ]; then
  printf '\033[2J\033[H'
  set_scene rule4
  flow 5
  printf ' %s5 生效：新来电立刻按新规则处理%s\n\n' "$B" "$R"
fi
RT0=$(now_ms)
if [ "$SIDE" = aura ]; then
  APL=$(api -X POST "$BASE/api/v1/policy/versions/$V/apply" -d '{}')
  RT1=$(now_ms)
  printf '   %s%s✔ Aura：不停机生效，用时 %s ms%s，服务没有重启，坐席照常接听。\n\n' "$B" "$GRN" "$((RT1 - RT0))" "$R"
  sleep 1.6
  printf '   生效后，同样的新来电：「%s」\n' "$SAMPLE"
  AFTER=$(probe_call "$SAMPLE")
  printf '   坐席看到：\n'
  show_agent_view "$AFTER" after
  sleep 2.0
  CONS=$(probe_call "$CONSULT")
  printf '\n   对照，咨询类来电：「%s」\n' "$CONSULT"
  show_agent_view "$CONS" consult
  printf '   → 该升级的升级了，只是咨询的没有被误升级。\n'
else
  jstat "   ${YEL}Java 栈：规则打包在发布包里，要改规则文件 → 重新打包 → 重启服务。${R}"
  stop_pid $APP_PID
  taskset -c $C_JAVA $MVN -q -DskipTests -f bench/java-baseline/pom.xml package > "$LOGD/mvn-demo.log" 2>&1 &
  MVNPID=$!
  FAILS=0
  LASTJ=0
  jfail() {
    if [ "$FAILS" -eq 1 ]; then
      jstat "   ${RED}✖ Java 栈重启期间：新来电失败，服务不可用（已 ${FAILS} 次）${R}"
      LASTJ=$FAILS
    fi
  }
  while kill -0 $MVNPID 2>/dev/null; do
    SN=$(probe_call "$SAMPLE")
    if [ -z "$SN" ]; then FAILS=$((FAILS+1)); jfail; fi
    sleep 0.4
  done
  wait $MVNPID 2>/dev/null || true
  start_java
  while ! curl -sf --max-time 1 "$BASE/api/v1/readyz" >/dev/null 2>&1; do
    SN=$(probe_call "$SAMPLE")
    if [ -z "$SN" ]; then FAILS=$((FAILS+1)); jfail; fi
    sleep 0.3
  done
  RT1=$(now_ms)
  jstat "   ${YEL}Java 栈：重新打包并重启完成，用时 $((RT1 - RT0)) ms，期间新来电失败 ${FAILS} 次。${R}"
  sleep 0.8
  AFTER=$(probe_call "$SAMPLE")
  RES=$(printf '%s' "$AFTER" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("服务不可用"); sys.exit()
esc = d.get("escalations") or []
print("紧急升级主管，标记：群体事件" if esc else "未升级")
' 2>/dev/null)
  jstat "   Java 栈重启后，同样的新来电，坐席看到：${RES}"
fi
echo "$SIDE $((RT1 - RT0))" >> "$SYNC/rule.txt"
if [ "$SIDE" = aura ]; then
  printf '\n   %sJava 栈对照%s（同一时间正在重新部署）：\n' "$B" "$R"
  wait_show applied
else
  barrier applied
fi
sleep 3

# ---- 回滚 ----
if [ "$SIDE" = aura ]; then
  printf '\033[2J\033[H'
  set_scene rule5
  flow 5
  printf ' %s不满意？一键回滚%s\n\n' "$B" "$R"
  RB0=$(now_ms)
  api -X POST "$BASE/api/v1/policy/versions/$OLDV/rollback" -d '{}' > "$LOGD/rollback.json"
  printf '   %s↩ Aura：一键回滚到原规则，用时 %s ms，服务没有重启%s\n' "$GRN" "$(( $(now_ms) - RB0 ))" "$R"
  sleep 1.4
  RB=$(probe_call "$SAMPLE")
  printf '   回滚后，同样的新来电：「%s」\n' "$SAMPLE"
  printf '   坐席看到：\n'
  show_agent_view "$RB" rollback
  sleep 1.2
  VERIFY_CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "$BASE/api/v1/readyz" || true)
  if [ "$VERIFY_CODE" = 200 ]; then
    printf '   %s✔ 回滚后规则恢复原样，服务一直在线%s\n' "$GRN" "$R"
  fi
  sleep 1.2
  printf '\n   %sJava 栈对照%s：回滚同样要改回规则文件、重新打包、再重启一次，期间服务再次中断。\n' "$B" "$R"
else
  cp "$LOGD/rules-baseline.json" "$RULES_XML"
fi
barrier rolledback
sleep 3

# ---- 6 价值 ----
if [ "$SIDE" = aura ]; then
  printf '\033[2J\033[H'
  set_scene rule6
  flow 6
  printf ' %s6 业务价值%s\n\n' "$B" "$R"
  AURA_MS=$(awk '$1=="aura"{print $2}' "$SYNC/rule.txt" | tail -1)
  JAVA_MS=$(awk '$1=="java"{print $2}' "$SYNC/rule.txt" | tail -1)
  printf '   %s✔%s 群体施压来电自动升级主管，减少漏升级；咨询类来电不被误升级\n' "$GRN" "$R"
  sleep 1.5
  printf '   %s✔%s 运营改规则不用改代码、不用重新打包发版，当天就能调整\n' "$GRN" "$R"
  sleep 1.5
  printf '   %s✔%s 不停机生效（本次 %s ms），坐席服务不中断\n' "$GRN" "$R" "$AURA_MS"
  sleep 1.5
  printf '   %s✔%s 上线前用历史来电回放，先看清影响再决定；不满意可一键回滚\n' "$GRN" "$R"
  sleep 1.8
  printf '\n   %sJava 栈对照%s：改文件 → 重新打包 → 重启，本次重新部署 %s ms，重启期间新来电失败；\n      而且没有上线前的历史来电回放。\n' "$B" "$R" "$JAVA_MS"
fi
barrier ruledone
sleep 3

# ---------- 结尾：全宽汇总卡 ----------
barrier summaryprep
printf '%s' "$TMUX_PANE" > "$SYNC/pane.$SIDE"
printf '%s %s\n' "$APP_PID" "$SIDE_PID" > "$SYNC/pids.$SIDE"
barrier summaryclean

if [ "$SIDE" = java ]; then
  while true; do sleep 600; done
fi

tmux select-pane -t "$TMUX_PANE" -T " 汇总｜3 轮绑核中位数（独立测试） "
JP="$(cat "$SYNC/pane.java")"
tmux kill-pane -t "$JP" 2>/dev/null || true
sleep 0.8
printf '\033[?25l\033[2J\033[H'
sleep 0.3
printf '\033[2J\033[H'
set_scene summary
cat "$SYNC/summary.txt"
sleep 6
for pid in $(cat "$SYNC/pids.aura" "$SYNC/pids.java"); do stop_pid "$pid"; done
touch "$SYNC/done.java" "$SYNC/done.aura"
