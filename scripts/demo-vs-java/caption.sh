#!/usr/bin/env bash
# 底部字幕窗格：跟随 sync/caption 文件显示当前步骤说明。
. "$(dirname "$0")/common.sh"
export TERM=xterm-256color
last=""
while [ ! -f "$SYNC/done.aura" ] || [ ! -f "$SYNC/done.java" ]; do
  cur="$(cat "$SYNC/caption" 2>/dev/null)"
  if [ "$cur" != "$last" ]; then
    printf '\033[2J\033[H'
    printf '\n   %s%s%s\n' "$B" "$cur" "$R"
    last="$cur"
  fi
  sleep 0.2
done
printf '\033[2J\033[H'
printf '\n   %s%s%s\n' "$B" "$(cat "$SYNC/caption" 2>/dev/null)" "$R"
# 结束后保持字幕，直到录制会话被关闭
while true; do sleep 5; done
