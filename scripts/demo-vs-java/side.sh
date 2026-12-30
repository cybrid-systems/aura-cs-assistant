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
  local steps=(现状 信号 提炼 回放评估 生效 价值)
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
    tags = "、".join("群体事件" if t == "group" else ("自动提炼" if t == "auto-combo" else t) for t in e.get("tags") or [])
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
json.dump({"total": len(texts)}, open(out, "w"), ensure_ascii=False)
PY
}

seed_signals() {
  local cid
  cid=$(PGPASSWORD=aura psql -h "$PGHOST" -p "$PGPORT" -U aura -d cs_ad297_aura -Atc "SELECT call_id FROM call_sessions WHERE tenant_id='bench' ORDER BY started_at_ms DESC LIMIT 1")
  PGPASSWORD=aura psql -h "$PGHOST" -p "$PGPORT" -U aura -d cs_ad297_aura -v ON_ERROR_STOP=1 >/dev/null <<SQL
DELETE FROM llm_suggestions WHERE tenant_id='bench' AND feedback='edit';
DELETE FROM kb_miss_log WHERE tenant_id='bench';
INSERT INTO llm_suggestions (tenant_id,call_id,segment_index,source,model,body,created_at_ms,feedback,final_text) VALUES
 ('bench','$cid',0,'fallback','mock','建议安抚',10,'edit','扬言拉横幅，先登记'),
 ('bench','$cid',1,'fallback','mock','建议安抚',11,'edit','说要拉横幅，请跟进'),
 ('bench','$cid',2,'fallback','mock','建议安抚',12,'edit','表示拉横幅，转人工'),
 ('bench','$cid',3,'fallback','mock','建议安抚',13,'edit','扬言围堵，先回电'),
 ('bench','$cid',4,'fallback','mock','建议安抚',14,'edit','说要围堵，请记录'),
 ('bench','$cid',5,'fallback','mock','建议安抚',15,'edit','表示围堵，已备注');
INSERT INTO kb_miss_log (tenant_id,call_id,segment_index,query_text,top_score,created_at_ms) VALUES
 ('bench','$cid',0,'拉横幅后续',0,10),
 ('bench','$cid',1,'拉横幅原因',0,11),
 ('bench','$cid',2,'围堵后续',0,12),
 ('bench','$cid',3,'围堵原因',0,13);
SQL
}

if [ "$SIDE" = aura ]; then
  printf ' %s%s▶ 第 5 幕：规则自动变换的来龙去脉 —— 从坐席修改和知识缺口到新规则%s\n\n' "$B" "$GRN" "$R"
  printf ' 正在准备近期来电、坐席改写和知识缺口（合成演示数据）...\n'
  seed_recent
  seed_signals
fi
barrier recent

# ---- 1 业务现状 + 2 触发信号 ----
if [ "$SIDE" = aura ]; then
  printf '\033[2J\033[H'
  set_scene rule
  flow 1
  printf ' %s1 业务现状%s\n' "$B" "$R"
  printf '   有客户扬言到门店「拉横幅」「围堵」。现有规则只把「退款」标成提示，%s不会升级主管%s。\n' "$YEL" "$R"
  BEFORE=$(probe_call "$SAMPLE")
  printf '   例如：「%s」\n' "$SAMPLE"
  printf '   改之前，坐席看到：\n'
  show_agent_view "$BEFORE" before
  sleep 2.0
  NEDIT=$(PGPASSWORD=aura psql -h "$PGHOST" -p "$PGPORT" -U aura -d cs_ad297_aura -Atc "SELECT count(*) FROM llm_suggestions WHERE tenant_id='bench' AND feedback='edit'")
  NGAP=$(PGPASSWORD=aura psql -h "$PGHOST" -p "$PGPORT" -U aura -d cs_ad297_aura -Atc "SELECT count(*) FROM kb_miss_log WHERE tenant_id='bench'")
  printf '\n %s2 触发信号%s（合成演示数据）\n' "$B" "$R"
  printf '   坐席反复改写系统建议，改写内容里反复出现「拉横幅」「围堵」：%s%s 条%s。\n' "$B" "$NEDIT" "$R"
  printf '     · 「扬言拉横幅，先登记」    · 「说要围堵，请记录」\n'
  sleep 1.5
  printf '   知识库没有对应处理说明，留下知识缺口：%s%s 条%s。\n' "$B" "$NGAP" "$R"
  printf '     · 「拉横幅后续」    · 「围堵原因」\n'
  sleep 1.3
  printf '   → 坐席在补系统没提示到位的处理，知识库也答不上这类问题。\n'
fi
barrier problem
sleep 2.0

# ---- 3 系统自动提炼 ----
if [ "$SIDE" = aura ]; then
  printf '\033[2J\033[H'
  set_scene rule2
  flow 3
  printf ' %s3 系统自动提炼候选规则%s\n\n' "$B" "$R"
  OLDV=$(api "$BASE/api/v1/policy" | jq -r '.active.version')
  GEN=$(api -X POST "$BASE/api/v1/policy/proposals/generate" -d '{}')
  printf '%s' "$GEN" > "$LOGD/generate.json"
  V=$(printf '%s' "$GEN" | jq -r '.version')
  printf '%s' "$GEN" | jq -c '.candidates' > "$SYNC/candidates.json"
  printf '   本次由管理端发起提炼。系统读取坐席改写 %s 条、知识缺口 %s 条，\n' "$(printf '%s' "$GEN" | jq -r '.edits')" "$(printf '%s' "$GEN" | jq -r '.gaps')"
  printf '   找出反复出现、而现有提示和知识库里都还没有的说法。\n'
  sleep 1.3
  CANDS=$(printf '%s' "$GEN" | jq -r '.candidates | map("「" + . + "」") | join("、")')
  printf '   %s系统自动生成的候选说法%s：%s%s%s\n' "$B" "$R" "$GRN" "$CANDS" "$R"
  printf '   同时保存为待审版本，%s先不生效%s。\n\n' "$YEL" "$R"
  sleep 1.3
  printf '   %s改前%s  没有针对这些说法的升级规则：提到拉横幅、围堵，只提示「退款」，不升级。\n' "$B" "$R"
  printf '   %s改后%s  %s如果%s 客户这句话出现上述候选说法，%s并且%s 不少于 6 个字\n' "$B" "$R" "$B" "$R" "$B" "$R"
  printf '         %s那么%s %s紧急升级主管%s\n' "$B" "$R" "$GRN" "$R"
  sleep 1.5
  printf '\n   规则内容由系统根据信号自动生成；上线仍要主管确认，不会自己直接生效。\n'
fi
barrier ruledesc
sleep 1.4

if [ "$SIDE" = aura ]; then
  seed_recent
  sleep 0.2
fi

# ---- 4 回放 ----
if [ "$SIDE" = aura ]; then
  printf '\033[2J\033[H'
  set_scene rule3
  flow 4
  printf ' %s4 上线前，自动用历史来电回放评估%s\n\n' "$B" "$R"
fi
barrier replaystart
if [ "$SIDE" = aura ]; then
  REP=$(api -X POST "$BASE/api/v1/policy/versions/$V/replay" -d '{}')
  printf '%s' "$REP" > "$LOGD/replay.json"
  python3 - "$LOGD/replay.json" "$SYNC/candidates.json" <<'PY' > "$SYNC/replay-view.txt"
import json, os, subprocess, sys
rep = json.load(open(sys.argv[1]))
cands = json.load(open(sys.argv[2]))
sql = """
WITH top_calls AS (
  SELECT call_id FROM call_sessions WHERE tenant_id='bench'
  ORDER BY (state='active') DESC, started_at_ms DESC LIMIT 50
)
SELECT ts.body FROM transcript_segments ts
JOIN top_calls tc ON tc.call_id = ts.call_id
WHERE ts.tenant_id='bench' AND ts.is_final AND ts.speaker='customer'
"""
env = os.environ.copy()
env["PGPASSWORD"] = "aura"
out = subprocess.check_output(["psql","-h",env.get("PGHOST","127.0.0.1"),"-p",env.get("PGPORT","54401"),"-U","aura","-d","cs_ad297_aura","-Atc",sql], env=env, text=True)
texts = [ln for ln in out.splitlines() if ln]
matched = [t for t in texts if len(t) >= 6 and any(w in t for w in cands)]
consult = [t for t in matched if "只是咨询" in t]
e = rep["escalation"]
print("cases", rep["cases"])
print("added", e["added"])
print("removed", e["removed"])
print("matched", len(matched))
print("consult", len(consult))
PY
  CASES=$(awk '$1=="cases"{print $2}' "$SYNC/replay-view.txt")
  ADDED=$(awk '$1=="added"{print $2}' "$SYNC/replay-view.txt")
  REMOVED=$(awk '$1=="removed"{print $2}' "$SYNC/replay-view.txt")
  CONS_HIT=$(awk '$1=="consult"{print $2}' "$SYNC/replay-view.txt")
  printf '   用最近 %s 通历史来电回放：同一批来电分别按旧规则、新规则跑一遍，不影响线上。\n' "$CASES"
  sleep 0.9
  printf '   结果：%s新增升级 %s 通%s，取消升级 %s 通。\n' "$GRN" "$ADDED" "$R" "$REMOVED"
  sleep 1.1
  if [ "$REMOVED" = 0 ]; then
    printf '   取消升级为 0：原来会升级的来电，没有被新规则取消。\n'
  else
    printf '   有 %s 通原来的升级被取消。\n' "$REMOVED"
  fi
  sleep 0.9
  if [ "${CONS_HIT:-0}" != 0 ]; then
    printf '   %s注意：生成的条件不区分「只是咨询」。本次回放里，有 %s 通咨询来电也被新增升级。%s\n' "$YEL" "$CONS_HIT" "$R"
  else
    printf '   本次回放里，没有「只是咨询」的来电被新增升级。\n'
  fi
  sleep 1.2
  printf '   回放只评估、不改线上。主管看过结果后，再决定是否生效。\n'
else
  jstat "   ${YEL}Java 栈：不会从坐席改写和知识缺口里自动提炼规则，也没有上线前的历史来电回放。${R}"
  cp "$RULES_XML" "$LOGD/rules-baseline.json"
  for _ in $(seq 1 80); do [ -s "$SYNC/candidates.json" ] && break; sleep 0.1; done
  python3 - "$SYNC/candidates.json" "$RULES_XML" <<'PY'
import json, sys
cands = json.load(open(sys.argv[1]))
rule = {
  "version": 2,
  "escalations": [{
    "name": "auto-combo",
    "when": {"and": [{"contains-any": cands}, {">=": [{"var": "text-length"}, 6]}]},
    "then": [{"escalate": "urgent"}, {"tag": "auto-combo"}, {"priority": 75}]
  }]
}
json.dump(rule, open(sys.argv[2], "w"), ensure_ascii=False, indent=2)
PY
fi
if [ "$SIDE" = aura ]; then
  printf '\n   %sJava 栈对照%s：\n' "$B" "$R"
  wait_show replaydone
else
  barrier replaydone
fi
sleep 1.8

# ---- 5 生效 ----
if [ "$SIDE" = aura ]; then
  printf '\033[2J\033[H'
  set_scene rule4
  flow 5
  printf ' %s5 主管确认后，不停机生效%s\n\n' "$B" "$R"
fi
RT0=$(now_ms)
if [ "$SIDE" = aura ]; then
  printf '   主管看过回放结果后确认上线。\n'
  APL=$(api -X POST "$BASE/api/v1/policy/versions/$V/apply" -d '{}')
  RT1=$(now_ms)
  printf '%s' "$APL" > "$LOGD/apply.json"
  printf '   %s%s✔ Aura：不停机生效，用时 %s ms%s，服务没有重启，坐席照常接听。\n\n' "$B" "$GRN" "$((RT1 - RT0))" "$R"
  sleep 1.1
  printf '   生效后，同样的新来电：「%s」\n' "$SAMPLE"
  AFTER=$(probe_call "$SAMPLE")
  printf '   坐席看到：\n'
  show_agent_view "$AFTER" after
  sleep 1.4
  CONS=$(probe_call "$CONSULT")
  printf '\n   对照，咨询类来电：「%s」\n' "$CONSULT"
  show_agent_view "$CONS" consult
else
  jstat "   ${YEL}Java 栈：规则打包在发布包里，要改规则文件 → 重新打包 → 重启服务。${R}"
  stop_pid $APP_PID
  taskset -c $C_JAVA $MVN -q -DskipTests -f bench/java-baseline/pom.xml package > "$LOGD/mvn-demo.log" 2>&1 &
  MVNPID=$!
  FAILS=0
  jfail() {
    if [ "$FAILS" -eq 1 ]; then
      jstat "   ${RED}✖ Java 栈重启期间：新来电失败，服务不可用（已 ${FAILS} 次）${R}"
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
  sleep 0.6
  AFTER=$(probe_call "$SAMPLE")
  RES=$(printf '%s' "$AFTER" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("服务不可用"); sys.exit()
esc = d.get("escalations") or []
print("紧急升级主管" if esc else "未升级")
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
sleep 1.8

# ---- 回滚 ----
if [ "$SIDE" = aura ]; then
  printf '\033[2J\033[H'
  set_scene rule5
  flow 5
  printf ' %s不满意？一键回滚%s\n\n' "$B" "$R"
  RB0=$(now_ms)
  api -X POST "$BASE/api/v1/policy/versions/$OLDV/rollback" -d '{}' > "$LOGD/rollback.json"
  printf '   %s↩ Aura：一键回滚到原规则，用时 %s ms，服务没有重启%s\n' "$GRN" "$(( $(now_ms) - RB0 ))" "$R"
  sleep 1.0
  RB=$(probe_call "$SAMPLE")
  printf '   回滚后，同样的新来电：「%s」\n' "$SAMPLE"
  printf '   坐席看到：\n'
  show_agent_view "$RB" rollback
  sleep 1.0
  printf '   %s✔ 回滚后规则恢复原样，服务一直在线%s\n' "$GRN" "$R"
  sleep 0.8
  printf '\n   %sJava 栈对照%s：回滚同样要改回规则文件、重新打包、再重启一次，期间服务再次中断。\n' "$B" "$R"
else
  cp "$LOGD/rules-baseline.json" "$RULES_XML"
fi
barrier rolledback
sleep 1.8

# ---- 价值 ----
if [ "$SIDE" = aura ]; then
  printf '\033[2J\033[H'
  set_scene rule6
  flow 6
  printf ' %s6 业务价值%s\n\n' "$B" "$R"
  AURA_MS=$(awk '$1=="aura"{print $2}' "$SYNC/rule.txt" | tail -1)
  JAVA_MS=$(awk '$1=="java"{print $2}' "$SYNC/rule.txt" | tail -1)
  printf '   %s✔%s 系统从坐席改写和知识缺口中自动找出反复出现的说法，生成候选规则\n' "$GRN" "$R"
  sleep 1.0
  printf '   %s✔%s 上线前用历史来电回放，先看清会新增或取消多少升级\n' "$GRN" "$R"
  sleep 1.0
  printf '   %s✔%s 主管确认后不停机生效（本次 %s ms），不满意可一键回滚\n' "$GRN" "$R" "$AURA_MS"
  sleep 1.2
  printf '\n   %sJava 栈对照%s：不能从这些信号自动提炼规则；改规则要改文件、重新打包、重启。\n' "$B" "$R"
  printf '      本次重新部署 %s ms，重启期间新来电失败。\n' "$JAVA_MS"
fi
barrier ruledone
sleep 1.8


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
