#!/usr/bin/env bash
# 录制 tmux 左右分屏实测：左 Aura v0.3.16，右 Java 栈（Spring Boot + ONNX 侧车），底部中文字幕。
# 绑核：0-1 系统/PostgreSQL/mock LLM/录屏；2-5 Aura；6-9 Java 栈；10-11 Aura 压测端；12-13 Java 压测端。
# 输出 tmp/demo-vs-java/aura-vs-java.cast（视频文件不入库）。
#   PGPORT=54401 PGUSER=aura PGPASSWORD=aura AURA_BIN=/path/to/aura-0.3.16/bin/aura scripts/demo-vs-java/record-vs-java-tmux.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/common.sh"
cd "$ROOT"
export TERM=xterm-256color
export PATH="${PG_BIN:-/home/parallels/pg19env-v0312/bin}:$PATH"
export PGHOST="${PGHOST:-127.0.0.1}" PGPORT="${PGPORT:-54401}"
DEMO_OUT="$ROOT/tmp/demo-vs-java"
COLS=${COLS:-176}; ROWS=${ROWS:-46}
SESSION=ad297demo
rm -rf "$DEMO_OUT"; mkdir -p "$SYNC"
. scripts/prepare-packages.sh >/dev/null
. .local-packages/env
. bench/java-baseline/.toolchain.env
eval "$(CS_ONNX_PYTHON=$BASELINE_PYTHON bash scripts/fetch-onnx-model.sh)"
export CS_EMBED_MODEL_PATH CS_EMBED_VOCAB_PATH CS_EMBED_DIM

PG_PID=$(pgrep -u "$(id -un)" -f 'bin/postgres -D' | head -1)
PG_AFF=$(taskset -pc "$PG_PID" | sed 's/.*：//')
restore_pg() { for p in $(pgrep -u "$(id -un)" -f 'postgres'); do taskset -pc "$PG_AFF" $p >/dev/null; done; }
MOCK_PID=""
cleanup() {
  stop_pid "$MOCK_PID"
  for p in $(pgrep -f 'libexec/aura'); do :; done
  restore_pg
  tmux kill-session -t $SESSION 2>/dev/null || true
  cp bench/java-baseline/src/main/resources/rules/escalation.json.demo-bak bench/java-baseline/src/main/resources/rules/escalation.json 2>/dev/null || true
}
trap cleanup EXIT
cp bench/java-baseline/src/main/resources/rules/escalation.json bench/java-baseline/src/main/resources/rules/escalation.json.demo-bak
if [ -f bench/java-baseline/src/main/resources/rules/escalation.json.demo-bak ]; then
  cp bench/java-baseline/src/main/resources/rules/escalation.json.demo-bak bench/java-baseline/src/main/resources/rules/escalation.json
fi


for p in $(pgrep -u "$(id -un)" -f 'postgres'); do taskset -pc $C_SYS $p >/dev/null; done
taskset -c $C_SYS python3 scripts/mock_llm.py --port 0 > "$DEMO_OUT/mock-llm.log" 2>/dev/null &
MOCK_PID=$!
for _ in $(seq 1 100); do [ -s "$DEMO_OUT/mock-llm.log" ] && break; sleep 0.1; done
export LLM_BASE_URL="http://127.0.0.1:$(head -1 "$DEMO_OUT/mock-llm.log")"
printf "export CS_EMBED_MODEL_PATH=%q CS_EMBED_VOCAB_PATH=%q CS_EMBED_DIM=%q LLM_BASE_URL=%q PGHOST=%q PGPORT=%q\nexport AURA_PKG_CATALOG=%q\nexport AURA_PKG_INDEX=%q\n" "$CS_EMBED_MODEL_PATH" "$CS_EMBED_VOCAB_PATH" "$CS_EMBED_DIM" "$LLM_BASE_URL" "$PGHOST" "$PGPORT" "$AURA_PKG_CATALOG" "$AURA_PKG_INDEX" > "$SYNC/env.sh"

# 用 Aura 建库并灌 40 条合成知识 + 50 通合成历史，再克隆成两边各自的库
adm() { PGPASSWORD=aura psql -h "$PGHOST" -p "$PGPORT" -U aura -d postgres -v ON_ERROR_STOP=1 "$@" >/dev/null; }
adm -c 'DROP DATABASE IF EXISTS cs_ad297_tpl WITH (FORCE)' -c 'DROP DATABASE IF EXISTS cs_ad297_aura WITH (FORCE)' -c 'DROP DATABASE IF EXISTS cs_ad297_java WITH (FORCE)'
PGPASSWORD=aura PGUSER=aura CS_DB=cs_ad297_tpl CS_APP_USER=cs_app CS_APP_PASSWORD=bench-app-pass bash scripts/init-prod-db.sh >/dev/null
taskset -c $C_AURA env AURA_PATH=$ROOT/vendor AURA_PKG_PROJECT=$ROOT PGUSER=cs_app PGPASSWORD=bench-app-pass PGDATABASE=cs_ad297_tpl \
  CS_HTTP_PORT=18540 CS_RESET=1 CS_METRICS_PORT=0 CS_TOKENS="$CS_TOKENS_V" CS_EMBED_ENGINE=onnx \
  CS_EMBED_MODEL_PATH=$CS_EMBED_MODEL_PATH CS_EMBED_VOCAB_PATH=$CS_EMBED_VOCAB_PATH CS_EMBED_DIM=$CS_EMBED_DIM \
  $AURA_BIN run --preset prod --grant mutate:rebind,network,ffi > "$DEMO_OUT/seed.log" 2>&1 &
SEED_PID=$!
wait_url http://127.0.0.1:18540/api/v1/readyz 600 || { echo "seed failed"; cat "$DEMO_OUT/seed.log"; exit 1; }
for i in $(seq 0 39); do
  jq -n --arg id "bench-doc-$i" --arg title "合成知识 $i" \
    --arg content "客户咨询退款、安装和保修。合成条目 $i，退款三个工作日到账，安装前确认地址和型号。" \
    '{doc_id:$id,title:$title,category:"压测",tags:["压测","退款","安装"],content:$content}' \
   | api -X POST http://127.0.0.1:18540/api/v1/kb/docs -d @- >/dev/null
done
api -X POST http://127.0.0.1:18540/api/v1/policy/scenarios/seed -d '{}' >/dev/null
sleep 2
stop_pid $SEED_PID
adm -c 'CREATE DATABASE cs_ad297_aura TEMPLATE cs_ad297_tpl' -c 'CREATE DATABASE cs_ad297_java TEMPLATE cs_ad297_tpl'

[ -f "$HERE/summary.txt" ] && cp "$HERE/summary.txt" "$SYNC/summary.txt"
printf '%s' "坐席助手：Aura 极简架构 vs Java 栈 ｜ 同一台 Parallels ARM64 VM，绑核同时运行" > "$SYNC/caption"

tmux kill-session -t $SESSION 2>/dev/null || true
PA=$(tmux new-session -d -s $SESSION -x $COLS -y $ROWS -P -F "#{pane_id}" "bash $HERE/side.sh aura; sleep 600")
tmux set-option -t $SESSION status off
tmux set-option -t $SESSION pane-border-status top
tmux set-option -t $SESSION pane-border-format " #{pane_title} "
tmux set-option -t $SESSION pane-border-style "fg=colour240"
tmux set-option -t $SESSION pane-active-border-style "fg=colour240"
PJ=$(tmux split-window -h -t $PA -P -F "#{pane_id}" "bash $HERE/side.sh java; sleep 600")
tmux select-pane -t $PA -T " 左：Aura v0.3.16 单进程 "
tmux select-pane -t $PJ -T " 右：Java 栈（Spring Boot + ONNX 侧车） "
PC=$(tmux split-window -v -f -l 3 -t $PA -P -F "#{pane_id}" "bash $HERE/caption.sh")
tmux select-pane -t $PC -T " 说明 "

# 字幕调度：按 barrier 文件推进
(
  cap() { printf '%s' "$2" > "$SYNC/caption"; }
  waitf() { while [ ! -f "$SYNC/$1" ]; do sleep 0.1; done; }
  waitf arch.aura
  cap x "第 1 幕｜架构对比：Aura 一个进程内置 HTTP/WS、多 Fiber 管线、ONNX 向量与活规则；Java 栈 = JVM + Python 向量侧车"
  waitf start.aura
  cap x "第 2 幕｜同时冷启动：两边同时拉起，计时到 /api/v1/readyz 就绪"
  waitf call.aura
  cap x "第 3 幕｜同一通来电：客户说「我要投诉，再不处理就找315」，看告警、知识推荐与 AI 话术"
  waitf load.aura
  cap x "第 4 幕｜绑核压测：Aura 用 2-5 核，Java 栈用 6-9 核，压测端 10-11 / 12-13 核。屏幕上的吞吐和延迟是本次录制的现场演示值"
  waitf rule.aura
  cap x "第 5 幕｜Aura 独有：服务在线时热更新业务规则，影子回放 → 零重启生效 → 一键回滚；Java 要改文件、重新打包、重启"
  waitf evostart.aura
  cap x "第 6 幕｜Aura 独有：AI-native Lisp「代码自己进化」，运行中提议新源码，试验后保留或回滚"
  waitf summarystart.aura
  cap x "结尾汇总卡：同机绑核、两边同时运行的 3 轮中位数（不是第 4 幕的现场演示值），详见配套说明"
) &
CAP_PID=$!

# 两侧结束后保持窗格不退出，避免某一侧先退出导致布局塌掉；汇总卡停留后由这里结束会话
(
  while [ ! -f "$SYNC/done.aura" ] || [ ! -f "$SYNC/done.java" ]; do sleep 0.2; done
  sleep 3
  tmux kill-session -t $SESSION 2>/dev/null || true
) &
sleep 1
ASCIINEMA="${ASCIINEMA:-asciinema}"
$ASCIINEMA rec --overwrite --cols $COLS --rows $ROWS -c "tmux attach -t $SESSION" "$DEMO_OUT/aura-vs-java.cast" < /dev/null
kill $CAP_PID 2>/dev/null || true
echo "cast: $DEMO_OUT/aura-vs-java.cast"
echo "cold:"; cat "$SYNC/cold.txt"; echo "rule:"; cat "$SYNC/rule.txt"
