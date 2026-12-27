#!/usr/bin/env bash
# Long-running RSS / smaps_rollup / GC heap / pipeline tracked-calls soak monitor.
# Usage:
#   scripts/soak-rss.sh --base-url http://127.0.0.1:8080 --token <token> \
#     [--duration 1800] [--interval 10] [--out soak-rss.csv]
set -euo pipefail

BASE_URL="http://127.0.0.1:8080"
TOKEN="${CS_TOKEN:-bench-token}"
DURATION=1800
INTERVAL=10
OUT="soak-rss.csv"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --base-url) BASE_URL="$2"; shift 2 ;;
    --token) TOKEN="$2"; shift 2 ;;
    --duration) DURATION="$2"; shift 2 ;;
    --interval) INTERVAL="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

echo "ts_s,rss_kb,pss_kb,anonymous_kb,private_dirty_kb,shared_heap_bytes,total_alloc_bytes,tracked_calls,calls_evicted,threads" > "$OUT"

START=$(date +%s)
END=$((START + DURATION))

while true; do
  NOW=$(date +%s)
  ELAPSED=$((NOW - START))
  BODY=$(curl -fsS --max-time 5 -H "Authorization: Bearer $TOKEN" "$BASE_URL/api/v1/pipeline/stats" 2>/dev/null || echo "{}")
  ROW=$(python3 - "$ELAPSED" "$BODY" <<'PY'
import json, sys
elapsed = sys.argv[1]
try:
    d = json.loads(sys.argv[2])
except Exception:
    d = {}
sm = d.get("smaps_rollup") or {}
al = d.get("alloc_stats") or {}
vals = [
    elapsed,
    d.get("rss_kb", 0),
    sm.get("pss_kb", 0),
    sm.get("anonymous_kb", 0),
    sm.get("private_dirty_kb", 0),
    al.get("shared_heap_bytes", 0),
    al.get("total_alloc_bytes", 0),
    d.get("tracked_calls", 0),
    d.get("calls_evicted", 0),
    d.get("threads", 0),
]
print(",".join(str(v) for v in vals))
PY
)
  echo "$ROW" | tee -a "$OUT"
  if [ "$NOW" -ge "$END" ]; then
    break
  fi
  sleep "$INTERVAL"
done

python3 - "$OUT" <<'PY'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
if len(rows) >= 2:
    first, mid, last = rows[0], rows[len(rows)//2], rows[-1]
    drss = int(last["rss_kb"]) - int(first["rss_kb"])
    dt = max(1, int(last["ts_s"]) - int(first["ts_s"]))
    slope = drss / (dt / 60.0)
    print(f"soak summary: samples={len(rows)} start_rss_kb={first['rss_kb']} mid_rss_kb={mid['rss_kb']} end_rss_kb={last['rss_kb']} delta_kb={drss} slope_kb_per_min={slope:.1f} tracked_calls_end={last['tracked_calls']} evicted_total={last['calls_evicted']}")
PY
