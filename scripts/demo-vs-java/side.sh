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

printf '\033[2J\033[H'
# ---------- 第 1 幕：架构 ----------
if [ "$SIDE" = aura ]; then
  printf '%s%s  Aura 方案：单进程%s\n\n' "$B" "$GRN" "$R"
  printf '   %s[ aura  一个二进制 ]%s\n' "$B" "$R"
  printf '     * HTTP / WebSocket\n'
  printf '     * 多 Fiber 渐进管线\n'
  printf '         rules -> kb -> llm\n'
  printf '     * ONNX 向量（进程内）\n'
  printf '     * S-expr 活规则引擎\n'
  printf '     * 无需 JVM，无需 Python\n'
  printf '            |\n'
  printf '            v\n'
  printf '        PostgreSQL 19 + pgvector\n\n'
  printf '   运行进程：%s1%s 个（aura）\n' "$B" "$R"
  printf '   启动参数：--grant mutate:rebind,network,ffi\n'
  printf '   业务代码：Aura 语言（AI-native Lisp）\n'
else
  printf '%s%s  Java 栈：Spring Boot + ONNX 侧车%s\n\n' "$B" "$YEL" "$R"
  printf '   %s[ Spring Boot ]%s ----> %s[ FastAPI 侧车 ]%s\n' "$B" "$R" "$B" "$R"
  printf '     JVM/Tomcat              onnxruntime\n'
  printf '     HikariCP                Python 环境\n'
  printf '     规则打包在 jar\n'
  printf '            |\n'
  printf '            v\n'
  printf '   PostgreSQL 19 + pgvector\n\n'
  printf '   运行进程：%s2%s 个（JVM + Python 侧车）\n' "$B" "$R"
  printf '   依赖：Spring Boot fat jar 内 %s37%s 个第三方 jar\n' "$B" "$R"
  printf '        + 侧车 Python 包 19 个 + JDK 21\n'
fi
barrier arch
sleep 7

# ---------- 第 2 幕：同时冷启动 ----------
printf '\033[2J\033[H'
printf '%s%s▶ 同时冷启动%s\n\n' "$B" "$COL" "$R"
barrier start
T0=$(now_ms)
if [ "$SIDE" = aura ]; then
  printf '%s$ aura run --preset prod --grant mutate:rebind,network,ffi%s\n' "$D" "$R"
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
printf '\n%s%s✔ 就绪：%s ms%s   PID %s\n' "$B" "$COL" "$((T1 - T0))" "$R" "$APP_PID"
printf '  进程数 %s   RSS %s MB   线程 %s\n' "$( [ "$SIDE" = aura ] && echo 1 || echo 2 )" "$(rss_mb $(svc_pids))" "$(threads_of $(svc_pids))"
if [ "$SIDE" = aura ]; then grep -m1 'caps=' "$LOGD/aura-demo.log" | sed 's/^/  /'; fi
barrier ready
sleep 4

# ---------- 第 3 幕：同一通来电 ----------
printf '\033[2J\033[H'
printf '%s%s▶ 同一通来电：客户说「我要投诉，再不处理就找315」%s\n\n' "$B" "$COL" "$R"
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
printf '  转写已接收，管线：rules → kb → llm\n\n'
printf '%s' "$SNAP" | jq -r '
  "  告警 alerts: " + (((.alerts // []) | map(.rule // .kind // .word // tostring) | join(", ")) | if . == "" then "无" else . end),
  "  升级 escalations: " + (((.escalations // []) | map(.rule // tostring) | join(", ")) | if . == "" then "无" else . end),
  "  知识推荐: " + (((.recommendations // []) | length | tostring) + " 条"),
  "  AI 话术: " + (((.suggestions // []) | .[0] | if . == null then "无" else ((.body // .text // tostring) | .[0:40]) end))
' 2>/dev/null || printf '%s\n' "$SNAP" | head -c 600
printf '\n  端到端建议可见：%s%s ms%s\n' "$B" "$(python3 -c "print(round(($S1-$S0)*1000))")" "$R"
barrier calldone
sleep 6

# ---------- 第 4 幕：绑核压测 + 实时指标 ----------
printf '\033[2J\033[H'
printf '%s%s▶ 绑核闭环压测（服务 4 核，压测端 2 核）%s\n\n' "$B" "$COL" "$R"
barrier load
OUTJ="$LOGD/load-$SIDE.json"
taskset -c $LG_CORES $BASELINE_PYTHON bench/java-baseline/loadgen.py --base-url "$BASE" --token $TOKEN --stack $SIDE --round 1 \
  --duration 12 --sessions 6 --search-workers 6 --ws-conns 50 --ws-seconds 8 --sample-pids "$(svc_pids | tr ' ' ',')" --out "$OUTJ" > "$LOGD/lg-$SIDE.log" 2>&1 &
LG=$!
printf '  %-5s %-10s %-8s %-12s\n' "时间" "RSS(MB)" "线程" "health(ms)"
N=0
while kill -0 $LG 2>/dev/null; do
  H=$(curl -s -o /dev/null -w '%{time_total}' "$BASE/api/v1/health" 2>/dev/null || echo 0)
  if [ $((N % 2)) -eq 0 ] && [ "$N" -lt 24 ]; then
    printf '  %-6s %-10s %-8s %-12s\n' "$(date +%S)s" "$(rss_mb $(svc_pids))" "$(threads_of $(svc_pids))" "$(python3 -c "print(round($H*1000,2))")"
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
print("  完成请求 %d   吞吐 %.0f req/s" % (d["total_requests"], d["total_requests"] / (d["duration_ms"] / 1000)))
print("  端到端建议可见 P50 %.1f ms   混合检索 P50 %.1f ms" % (w["completion"]["p50_ms"], w["search"]["p50_ms"]))
print("  RSS 峰值 %.0f MB   线程峰值 %d   WS 丢失 %d" % (d["rss_peak_kb"] / 1024, d["threads_peak"], d["ws"]["lost"]))
PY
barrier loaddone
sleep 7

# ---------- 第 5 幕：Aura 独有 —— 活规则热生效 vs Java 重新打包重启 ----------
printf '\033[2J\033[H'
printf '%s%s▶ 改一条业务规则：不停机热生效 vs 重新打包重启%s\n\n' "$B" "$COL" "$R"
barrier rule
PID_BEFORE=$APP_PID
( while [ ! -f "$SYNC/rule-stop.$SIDE" ]; do
    C="bg-$SIDE-$(now_ms)"
    if api -m 2 -X POST "$BASE/api/v1/sessions" -d "{\"call_id\":\"$C\",\"agent_id\":\"agent\",\"started_at_ms\":$(now_ms)}" >/dev/null 2>&1 &&
       api -m 2 -X POST "$BASE/api/v1/sessions/$C/segments" -d '{"segment_index":0,"speaker":"customer","text":"我们要拉横幅围堵门店，要求今天退款。","start_ms":0,"end_ms":1000,"is_final":true}' >/dev/null 2>&1; then
      sleep 0.3
      SN=$(api -m 2 "$BASE/api/v1/sessions/$C" 2>/dev/null)
      if printf '%s' "$SN" | jq -e '.escalations[]? | select(.rule=="group-pressure")' >/dev/null 2>&1; then
        printf '  %s● 在线请求：服务正常，命中新规则 group-pressure%s\n' "$GRN" "$R"
      else
        printf '  ● 在线请求：服务正常，未命中 group-pressure\n'
      fi
    else
      printf '  %s✖ 在线请求：服务不可用（重启中）%s\n' "$RED" "$R"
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
  printf '%s$ 提交 S-expr 规则 group-pressure（纯数据）%s\n' "$D" "$R"
  jq -Rs '{sexpr:.,source:"demo"}' "$LOGD/policy-after.sexpr" | api -X POST "$BASE/api/v1/policy" -d @- > "$LOGD/policy-saved.json"
  V=$(jq -r '.version' "$LOGD/policy-saved.json")
  REP=$(api -X POST "$BASE/api/v1/policy/versions/$V/replay" -d '{}')
  printf '  影子回放 50 通历史：新增命中 %s 通\n' "$(printf '%s' "$REP" | jq -r '.escalation.added // 0')"
  APL=$(api -X POST "$BASE/api/v1/policy/versions/$V/apply" -d '{}')
  RT1=$(now_ms)
  printf '%s%s✔ 热生效完成：%s ms，进程 PID %s 未变，无重启%s\n' "$B" "$GRN" "$((RT1 - RT0))" "$APP_PID" "$R"
else
  printf '%s$ 修改 rules/escalation.json → mvn package → 重启%s\n' "$D" "$R"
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
  stop_pid $APP_PID
  taskset -c $C_JAVA $MVN -q -DskipTests -f bench/java-baseline/pom.xml package > "$LOGD/mvn-demo.log" 2>&1
  printf '  mvn package 完成 %s ms\n' "$(( $(now_ms) - RT0 ))"
  start_java
  wait_url "$BASE/api/v1/readyz" 600
  RT1=$(now_ms)
  printf '%s%s✔ 重新部署完成：%s ms，PID %s → %s（重启）%s\n' "$B" "$YEL" "$((RT1 - RT0))" "$PID_BEFORE" "$APP_PID" "$R"
fi
echo "$SIDE $((RT1 - RT0))" >> "$SYNC/rule.txt"
sleep 3
touch "$SYNC/rule-stop.$SIDE"
wait $BG 2>/dev/null
if [ "$SIDE" = aura ]; then
  RB0=$(now_ms)
  api -X POST "$BASE/api/v1/policy/versions/$OLDV/rollback" -d '{}' > "$LOGD/rollback.json"
  printf '  ↩ 一键回滚到 v%s：%s ms，API latency_ms=%s\n' "$OLDV" "$(( $(now_ms) - RB0 ))" "$(jq -r '.latency_ms // "?"' "$LOGD/rollback.json")"
else
  cp "$LOGD/rules-baseline.json" "$RULES_XML"
  printf '  ↩ 回滚同样要改文件、重新打包、再重启\n'
fi
barrier ruledone
sleep 5

# ---------- 第 6 幕：Aura 独有 —— 代码自己进化 ----------
touch "$SYNC/evostart.$SIDE"
printf '\033[2J\033[H'
if [ "$SIDE" = aura ]; then
  printf '%s%s▶ Aura 独有：AI-native Lisp，代码自己进化%s\n\n' "$B" "$GRN" "$R"
  printf '%s$ aura demo%s\n' "$D" "$R"
  taskset -c $C_AURA $AURA_BIN demo 2>&1 | grep -v '^aura: preset' | while IFS= read -r line; do printf '  %s\n' "$line"; sleep 0.8; done
  printf '\n  运行中的代码提出新源码，evo:trial 决定保留或回滚，全程不重启。\n'
else
  printf '%s%s▶ Java 栈：没有对应能力%s\n\n' "$B" "$YEL" "$R"
  printf '  规则与逻辑写在 Java 源码 / jar 资源里。\n'
  printf '  变更路径：改代码 → 编译打包 → 重启。\n'
  printf '  没有运行中提议、试验、保留/回滚代码的机制。\n'
fi
barrier evo
sleep 8

# ---------- 结尾：3 轮中位数 ----------
touch "$SYNC/summarystart.$SIDE"
printf '\033[2J\033[H'
if [ "$SIDE" = aura ]; then
  [ -f "$SYNC/summary.txt" ] && cat "$SYNC/summary.txt"
else
  printf '\n\n'
  printf '   %s%sJava 栈对照%s\n\n' "$B" "$YEL" "$R"
  printf '   运行进程：JVM + Python ONNX 侧车\n'
  printf '   规则变更：改文件 → mvn package → 重启\n'
  printf '   没有运行中热生效，也没有代码自己进化。\n\n'
  printf '   左侧是同机绑核 3 轮中位数。\n'
  printf '   完整条件见配套说明。\n'
fi
sleep 12
stop_pid $APP_PID; stop_pid $SIDE_PID
touch "$SYNC/done.$SIDE"
