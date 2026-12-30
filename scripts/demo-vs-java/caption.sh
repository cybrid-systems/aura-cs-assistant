#!/usr/bin/env bash
# 底部字幕窗格：跟随 sync/caption 文件显示当前步骤说明（标题加一行说明，自动换行）。
. "$(dirname "$0")/common.sh"
export TERM=xterm-256color
tmux select-pane -t "$TMUX_PANE" -T " 说明 " 2>/dev/null || true
printf "\033]2;说明\033\\"
show_caption() {
  printf '\033[?25l\033[2J\033[H'
  CAP="$1" COLS_NOW="$(tput cols 2>/dev/null || echo 100)" python3 - <<'PY'
import os, re, unicodedata
text=os.environ["CAP"]
width=max(20,int(os.environ["COLS_NOW"])-3)
def cw(c):
    return 2 if unicodedata.east_asian_width(c) in "WF" else 1
for n,para in enumerate(text.split("\n")):
    lines=[]; cur=""; used=0
    for tok in re.findall(r"[A-Za-z0-9_./:+-]+|.",para):
        tw=sum(cw(c) for c in tok)
        if used+tw>width and cur:
            lines.append(cur); cur=""; used=0
        cur+=tok; used+=tw
    lines.append(cur)
    color="93" if n==0 else "97"
    for line in lines:
        print(" \033[1;%sm%s\033[0m" % (color,line))
PY
}
last=""
while [ ! -f "$SYNC/done.aura" ] || [ ! -f "$SYNC/done.java" ]; do
  cur="$(cat "$SYNC/caption" 2>/dev/null)"
  if [ "$cur" != "$last" ]; then
    show_caption "$cur"
    last="$cur"
  fi
  sleep 0.1
done
# 结束后保持字幕，直到录制会话被关闭
while true; do sleep 5; done
