# 共用函数：绑核的 Aura v0.3.16 与 Java 栈（Spring Boot + ONNX 侧车）演示。
# 核布局（14 核 Parallels ARM64 VM）：
#   0-1   系统 / PostgreSQL / mock LLM / 录屏
#   2-5   Aura 单进程
#   6-9   Java 栈（JVM + ONNX 侧车 + mvn）
#   10-11 Aura 侧压测端      12-13 Java 侧压测端
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
AURA_BIN="${AURA_BIN:-$HOME/code/ad297/aura-0.3.16-linux-arm64/bin/aura}"
SYNC="${SYNC:-$ROOT/tmp/demo-vs-java/sync}"
C_SYS=0-1; C_AURA=2-5; C_JAVA=6-9; C_LG_AURA=10-11; C_LG_JAVA=12-13
TOKEN=bench-token
CS_TOKENS_V="bench:agent:admin:${TOKEN}"
JAVA_OPTS="-Xms256m -Xmx1g -XX:+UseG1GC -XX:MaxGCPauseMillis=200"
AP=18541; JP=18542; SP=18543
B=$'\033[1m'; D=$'\033[36m'; R=$'\033[0m'
GRN=$'\033[32m'; YEL=$'\033[33m'; CYA=$'\033[36m'; RED=$'\033[31m'; MAG=$'\033[35m'
now_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }
wait_url() { local url=$1 n=${2:-300} i=0; while [ $i -lt $n ]; do curl -fsS --max-time 1 "$url" >/dev/null 2>&1 && return 0; i=$((i+1)); sleep 0.1; done; return 1; }
stop_pid() {
  local p="${1:-}"
  [ -n "$p" ] || return 0
  kill -TERM "$p" 2>/dev/null || true
  for _ in $(seq 1 30); do kill -0 "$p" 2>/dev/null || break; sleep 0.1; done
  kill -KILL "$p" 2>/dev/null || true
}
barrier() { # name
  touch "$SYNC/$1.$SIDE"
  while [ ! -f "$SYNC/$1.aura" ] || [ ! -f "$SYNC/$1.java" ]; do sleep 0.05; done
}
caption() { printf '%s' "$1" > "$SYNC/caption"; }
rss_mb() { # pids...
  local t=0 p
  for p in "$@"; do
    [ -n "$p" ] && [ -r "/proc/$p/status" ] || continue
    t=$((t + $(awk '/VmRSS/{print $2}' /proc/$p/status)))
  done
  echo $((t / 1024))
}
threads_of() {
  local t=0 p
  for p in "$@"; do
    [ -n "$p" ] && [ -r "/proc/$p/status" ] || continue
    t=$((t + $(awk '/Threads/{print $2}' /proc/$p/status)))
  done
  echo $t
}
api() { curl -sS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' "$@"; }

# 左边 Aura 切换场景时同步更新字幕；原子替换，避免字幕读到半行。
set_scene() {
  [ "$SIDE" = aura ] || return 0
  local first second
  case "$1" in
    arch) first='第 1 幕｜架构对比'; second='Aura 一个进程内置通话接入、规则、知识检索、AI 话术、向量检索与可在线更新的业务规则；Java 栈需要 JVM 和 Python 向量侧车。' ;;
    start) first='第 2 幕｜同时冷启动（现场演示值）'; second='两边同时启动，计时到 /api/v1/readyz 就绪。结尾汇总卡来自另一组独立测试。' ;;
    call) first='第 3 幕｜同一通来电（现场演示值）'; second='客户说「我要投诉，再不处理就找315」。观察告警、知识推荐与 AI 话术（本演示使用模拟 LLM）。' ;;
    load) first='第 4 幕｜绑核压测（现场演示值）'; second='Aura 用 2-5 核，Java 栈用 6-9 核，压测端用 10-11 / 12-13 核。此处为录屏时的单次短测。' ;;
    rule) first='第 5 幕｜一条业务规则的来龙去脉：群体施压来电漏升级'; second='业务问题 → 为什么要改 → 规则内容 → 历史来电回放验证 → 不停机生效 → 一键回滚 → 业务价值。' ;;
    rule2) first='第 5 幕｜新规则：提到拉横幅或围堵，且不是咨询'; second='如果客户提到「拉横幅」或「围堵」，并且不是「只是咨询」，那么紧急升级主管，并标记为群体事件。' ;;
    rule3) first='第 5 幕｜上线前，用近期来电回放验证'; second='Aura 先回放历史来电，看会新增升级多少通、有没有误升级；确认后再上线。Java 栈没有这一步。' ;;
    rule4) first='第 5 幕｜不停机生效，新来电立刻按新规则处理'; second='Aura 在线生效，进程不重启。Java 栈要改文件、重新打包、重启，重启期间新来电失败。' ;;
    rule5) first='第 5 幕｜不满意可以一键回滚'; second='Aura 回滚不重启，回滚后规则恢复原样。Java 栈回滚同样要重新打包并重启。' ;;
    rule6) first='第 5 幕｜业务价值'; second='减少漏升级；不用重新打包发版；不停机；上线前可回放，不满意可回滚。' ;;
    summary) first='结尾汇总卡｜3 轮绑核中位数（独立测试）'; second='来自录屏前的独立压测，不是第 2、3、4 幕的现场演示值。完整测试条件见配套说明。' ;;
  esac
  printf '%s\n%s' "$first" "$second" > "$SYNC/caption.tmp" && mv "$SYNC/caption.tmp" "$SYNC/caption"
}
LIVE=$'\033[1;4;93m 本次录制：现场演示值 \033[0m'
