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
  printf '  * 多 Fiber 渐进管线\n'
  printf '      规则 -> 知识检索 -> AI 话术\n'
  printf '  * ONNX 向量（进程内）\n'
  printf '  * S-expr 活规则引擎\n'
  printf '  * 无需 JVM，无需 Python\n'
  printf '      |\n'
  printf '      v\n'
  printf '  PostgreSQL 19 + pgvector\n\n'
  printf ' 运行进程：%s1%s 个（aura）\n' "$B" "$R"
  printf ' 业务代码：AI-native Lisp\n'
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
sleep 7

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
printf '\n %s%s✔ 就绪：%s ms%s\n   PID %s\n' "$B" "$COL" "$((T1 - T0))" "$R" "$APP_PID"
printf '   进程数 %s   RSS %s MB   线程 %s\n' "$( [ "$SIDE" = aura ] && echo 1 || echo 2 )" "$(rss_mb $(svc_pids))" "$(threads_of $(svc_pids))"
if [ "$SIDE" = aura ]; then printf '   一个进程，无需启动其他组件\n'; fi
barrier ready
sleep 5

# ---------- 第 3 幕：同一通来电 ----------
printf '\033[2J\033[H'
set_scene call
printf ' %s%s▶ 同一通来电%s\n' "$B" "$COL" "$R"
printf ' %s\n\n' "$LIVE"
printf '  客户说：「我要投诉，再不处理就找315」\n'
barrier call
CALL="demo-$SIDE-$(now_ms)"
api -X POST "$BASE/api/v1/sessions" -d "{\"call_id\":\"$CALL\",\"agent_id\":\"agent\",\"started_at_ms\":$(now_ms)}" >/dev/null
printf '%s$ POST /api/v1/sessions/CALL/segments%s\n' "$D" "$R"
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
sleep 6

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
sleep 7

# ---------- 第 5 幕：Aura 独有 —— 活规则热生效 vs Java 重新打包重启 ----------
printf '\033[2J\033[H'
set_scene rule
if [ "$SIDE" = aura ]; then
  printf ' %s%s▶ Aura 独有：改规则，不停机%s\n\n' "$B" "$GRN" "$R"
else
  printf ' %s%s▶ Java 栈：改规则要重新部署%s\n\n' "$B" "$YEL" "$R"
fi
barrier rule
PID_BEFORE=$APP_PID
( while [ ! -f "$SYNC/rule-stop.$SIDE" ]; do
    C="bg-$SIDE-$(now_ms)"
    if api -m 2 -X POST "$BASE/api/v1/sessions" -d "{\"call_id\":\"$C\",\"agent_id\":\"agent\",\"started_at_ms\":$(now_ms)}" >/dev/null 2>&1 &&
       api -m 2 -X POST "$BASE/api/v1/sessions/$C/segments" -d '{"segment_index":0,"speaker":"customer","text":"我们要拉横幅围堵门店，要求今天退款。","start_ms":0,"end_ms":1000,"is_final":true}' >/dev/null 2>&1; then
      sleep 0.3
      SN=$(api -m 2 "$BASE/api/v1/sessions/$C" 2>/dev/null)
      if printf '%s' "$SN" | jq -e '.escalations[]? | select(.rule=="group-pressure")' >/dev/null 2>&1; then
        printf '  %s● 在线请求正常，已命中新规则%s\n' "$GRN" "$R"
      else
        printf '  ● 在线请求正常，尚未命中新规则\n'
      fi
    else
      printf '  %s✖ 在线请求失败：服务不可用（重启中）%s\n' "$RED" "$R"
    fi
    sleep 0.6
  done ) &
BG=$!
sleep 1.5
RT0=$(now_ms)
if [ "$SIDE" = aura ]; then
  OLDV=$(api "$BASE/api/v1/policy" | jq -r '.active.version')
  api "$BASE/api/v1/policy" | jq -r '.active.sexpr' > "$LOGD/policy-before.sexpr"
  NEWV=$($BASELINE_PYTHON bench/java-baseline/policy_rule.py "$LOGD/policy-before.sexpr" "$LOGD/policy-after.sexpr")
  printf '%s$ 提交新规则 group-pressure（纯数据）%s\n' "$D" "$R"
  jq -Rs '{sexpr:.,source:"demo"}' "$LOGD/policy-after.sexpr" | api -X POST "$BASE/api/v1/policy" -d @- > "$LOGD/policy-saved.json"
  V=$(jq -r '.version' "$LOGD/policy-saved.json")
  REP=$(api -X POST "$BASE/api/v1/policy/versions/$V/replay" -d '{}')
  printf '  影子回放 50 通历史，新增命中 %s 通\n' "$(printf '%s' "$REP" | jq -r '.escalation.added // 0')"
  APL=$(api -X POST "$BASE/api/v1/policy/versions/$V/apply" -d '{}')
  RT1=$(now_ms)
  printf ' %s%s✔ 热生效完成：%s ms\n  PID %s 未变，没有重启%s\n' "$B" "$GRN" "$((RT1 - RT0))" "$APP_PID" "$R"
else
  printf '%s$ 改规则文件 -> mvn package -> 重启%s\n' "$D" "$R"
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
  printf '  Java 正在重新打包并等待重启...\n'
  stop_pid $APP_PID
  taskset -c $C_JAVA $MVN -q -DskipTests -f bench/java-baseline/pom.xml package > "$LOGD/mvn-demo.log" 2>&1
  printf '  mvn package 完成 %s ms\n' "$(( $(now_ms) - RT0 ))"
  start_java
  wait_url "$BASE/api/v1/readyz" 600
  RT1=$(now_ms)
  printf ' %s%s✔ 重新部署完成：%s ms\n  PID %s -> %s（已重启）%s\n' "$B" "$YEL" "$((RT1 - RT0))" "$PID_BEFORE" "$APP_PID" "$R"
fi
echo "$SIDE $((RT1 - RT0))" >> "$SYNC/rule.txt"
sleep 3
touch "$SYNC/rule-stop.$SIDE"
wait $BG 2>/dev/null
if [ "$SIDE" = aura ]; then
  RB0=$(now_ms)
  api -X POST "$BASE/api/v1/policy/versions/$OLDV/rollback" -d '{}' > "$LOGD/rollback.json"
  printf '  ↩ 一键回滚到 v%s：%s ms\n' "$OLDV" "$(( $(now_ms) - RB0 ))"
else
  cp "$LOGD/rules-baseline.json" "$RULES_XML"
  printf '  ↩ 回滚也要改文件、打包、再重启\n'
fi
# 回滚或重新部署后，实际检查进程和服务状态
sleep 1
VERIFY_CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "$BASE/api/v1/readyz" || true)
if [ "$SIDE" = aura ]; then
  if [ "$APP_PID" = "$PID_BEFORE" ] && kill -0 "$PID_BEFORE" 2>/dev/null; then
    printf '  %s✔ 回滚后验证：PID %s 未变，没有重启%s\n' "$GRN" "$APP_PID" "$R"
  else
    printf '  %s✖ 回滚后验证：Aura 进程状态异常%s\n' "$RED" "$R"
  fi
  sleep 1.2
  CUR_POLICY=$(api -m 2 "$BASE/api/v1/policy" | jq -r '.active.sexpr // empty')
  if [ -n "$CUR_POLICY" ] && ! printf '%s\n' "$CUR_POLICY" | grep -q 'group-pressure'; then
    printf '  %s✔ 原规则已恢复；就绪检查 HTTP %s%s\n' "$GRN" "$VERIFY_CODE" "$R"
  else
    printf '  %s✖ 回滚后规则或就绪检查需要确认（HTTP %s）%s\n' "$RED" "$VERIFY_CODE" "$R"
  fi
else
  printf '  %s新进程 PID %s；就绪检查 HTTP %s%s\n' "$YEL" "$APP_PID" "$VERIFY_CODE" "$R"
fi
barrier ruledone
sleep 2

# ---------- 第 6 幕：Aura 独有 —— 代码自己进化 ----------
set_scene evo
touch "$SYNC/evostart.$SIDE"
printf '\033[2J\033[H'
if [ "$SIDE" = aura ]; then
  printf ' %s%s▶ Aura 独有：代码自己进化%s\n\n' "$B" "$GRN" "$R"
  printf ' %s$ aura demo%s\n' "$D" "$R"
  taskset -c $C_AURA $AURA_BIN demo 2>&1 | grep -v '^aura: preset' |
  python3 -u -c '
import sys, time, re
for line in sys.stdin:
    line=line.rstrip("\n")
    m=re.match(r"\s*(\d+)\s+(ROLLBACK|KEEP)\s+(.*?)\s+live\s+(.*)",line)
    if m:
        n,kind,cand,live=m.groups()
        color="32" if kind=="KEEP" else "33"
        label="保留" if kind=="KEEP" else "回滚"
        print("  第 %s 次试验：\033[1;%sm%s\033[0m" % (n,color,label))
        print("    候选：%s" % cand)
        print("    当前：%s" % live)
    else:
        print()
        print("  \033[1;32m最终结果：%s\033[0m" % line)
    time.sleep(1.2)
  '
else
  printf ' %s%s▶ Java 栈：没有对应能力%s\n\n' "$B" "$YEL" "$R"
  printf '  规则与逻辑写在 Java 源码或 jar 资源里。\n'
  sleep 2
  printf '\n  变更路径：改代码 -> 编译打包 -> 重启。\n'
  sleep 2
  printf '\n  没有运行中提议、试验、\n'
  printf '  保留或回滚代码的机制。\n'
fi
barrier evo
if [ "$SIDE" = aura ]; then
  printf '\n  运行中提议新源码，试验后保留或回滚。\n'
  sleep 2
  printf '  %s%s服务 PID %s 仍在运行，没有重启。%s\n' "$B" "$GRN" "$APP_PID" "$R"
else
  sleep 2
  printf '\n  部署期间仍需重新构建并重启服务。\n'
fi
barrier evodone
sleep 1

# ---------- 结尾：全宽汇总卡 ----------
barrier summaryprep
printf '%s' "$TMUX_PANE" > "$SYNC/pane.$SIDE"
printf '%s %s\n' "$APP_PID" "$SIDE_PID" > "$SYNC/pids.$SIDE"
barrier summaryclean

if [ "$SIDE" = java ]; then
  while true; do sleep 600; done
fi

tmux select-pane -t "$TMUX_PANE" -T " 汇总｜3 轮绑核中位数（独立测试） "
tmux kill-pane -t "$(cat "$SYNC/pane.java")"
sleep 0.1
printf '\033[?25l\033[2J\033[H'
set_scene summary
cat "$SYNC/summary.txt"
sleep 10
for pid in $(cat "$SYNC/pids.aura" "$SYNC/pids.java"); do stop_pid "$pid"; done
touch "$SYNC/done.java" "$SYNC/done.aura"
