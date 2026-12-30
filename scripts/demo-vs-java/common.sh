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
B=$'\033[1m'; D=$'\033[2m'; R=$'\033[0m'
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
