#!/usr/bin/env bash
# WS 零丢帧回归：连续跑 N 轮 50 路 WS-only 推送，逐轮断言 lost == 0。
# 需要在 bench/run.sh 同样的环境下运行（PG + 可选 ONNX）。
#   bench/ws-check.sh            # 3 轮
#   WS_ROUNDS=5 bench/ws-check.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
ROUNDS="${WS_ROUNDS:-3}"
for i in $(seq 1 "$ROUNDS"); do
  bench/run.sh --ws >/dev/null
  python3 - "$i" <<'PY'
import json, sys
doc = json.load(open("bench/out/summary-ws.json"))
w = doc["ws"]
print(f"round {sys.argv[1]}: connections={w['connections']} received={w['received']} "
      f"expected={w['expected']} lost={w['lost']} open_failures={w['open_failures']}")
if w["lost"] != 0 or w["open_failures"] != 0:
    sys.exit(1)
PY
done
echo "ws zero-loss ok ($ROUNDS rounds)"
