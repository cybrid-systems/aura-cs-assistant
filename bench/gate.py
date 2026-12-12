#!/usr/bin/env python3
"""Check a bench summary against the committed regression thresholds.

Exit 0 when every gate passes, 1 otherwise. Thresholds live in
bench/thresholds.json; override the file with --thresholds or
BENCH_GATE_THRESHOLDS for a deliberate failure drill.
"""
from __future__ import annotations
import argparse
import json
import os
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent
DEFAULT = ROOT / "thresholds.json"


def load(path: pathlib.Path) -> dict:
    try:
        doc = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError) as exc:
        raise SystemExit(f"gate: cannot read {path}: {exc}")
    if not isinstance(doc.get("gate"), dict):
        raise SystemExit(f"gate: {path} has no gate object")
    return doc


def value(doc: dict, path: list[str]) -> float:
    cur = doc
    for key in path:
        if not isinstance(cur, dict) or key not in cur:
            return 0.0
        cur = cur[key]
    return cur if isinstance(cur, (int, float)) else 0.0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("summary", type=pathlib.Path)
    ap.add_argument("--thresholds", type=pathlib.Path,
                    default=pathlib.Path(os.environ.get("BENCH_GATE_THRESHOLDS", DEFAULT)))
    ap.add_argument("--label", default="")
    args = ap.parse_args()
    try:
        doc = json.loads(args.summary.read_text())
    except (OSError, json.JSONDecodeError) as exc:
        print(f"gate: cannot read {args.summary}: {exc}", file=sys.stderr)
        return 1
    cfg = load(args.thresholds)
    gate = cfg["gate"]
    checks = [
        ("HTTP 成功率", value(doc, ["success_rate"]), ">=", float(gate["min_success_rate"])),
        ("WS 丢失帧", value(doc, ["ws", "lost"]), "<=", float(gate["max_ws_lost"])),
        ("RSS 峰值 KB", value(doc, ["rss_kb", "peak"]), "<=", float(gate["max_rss_peak_kb"])),
        ("检索 P50 ms", value(doc, ["workloads", "search", "p50_ms"]), "<=", float(gate["max_search_p50_ms"])),
        ("会话读写 P50 ms", value(doc, ["workloads", "session", "p50_ms"]), "<=", float(gate["max_session_p50_ms"])),
        ("线程峰值", value(doc, ["threads", "peak"]), "<=", float(gate["max_threads_peak"])),
    ]
    failed = 0
    print(f"gate: thresholds={args.thresholds}" + (f" label={args.label}" if args.label else ""))
    for name, got, op, limit in checks:
        ok = got >= limit if op == ">=" else got <= limit
        print(f"gate: {'ok  ' if ok else 'FAIL'} {name}: {got:g} {op} {limit:g}")
        if not ok:
            failed += 1
    if failed:
        print(f"gate: {failed} check(s) failed", file=sys.stderr)
        return 1
    print("gate: all checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
