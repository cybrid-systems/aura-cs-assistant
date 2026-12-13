#!/usr/bin/env python3
"""Aggregate 3-round Java vs Aura results into JSON + Markdown."""
from __future__ import annotations

import argparse
import glob
import json
import pathlib
import statistics
from collections import defaultdict


def med(xs):
    xs = [x for x in xs if x is not None]
    return round(statistics.median(xs), 1) if xs else 0.0


def load(pattern: str) -> list[dict]:
    out = []
    for p in sorted(glob.glob(pattern)):
        out.append(json.loads(pathlib.Path(p).read_text(encoding="utf-8")))
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out-dir", default="bench/java-baseline/out")
    ap.add_argument("--write-docs", default="")
    args = ap.parse_args()
    d = pathlib.Path(args.out_dir)
    docs = {}
    for stack in ("java", "aura"):
        rounds = load(str(d / f"{stack}-r*.json"))
        docs[stack] = rounds
    cold = defaultdict(list)
    rules = defaultdict(list)
    for p in sorted(d.glob("cold.jsonl")):
        for line in p.read_text(encoding="utf-8").splitlines():
            if line.strip():
                x = json.loads(line)
                cold[x["stack"]].append(x)
    for p in sorted(d.glob("rules.jsonl")):
        for line in p.read_text(encoding="utf-8").splitlines():
            if line.strip():
                x = json.loads(line)
                rules[x["stack"]].append(x)

    def w(stack, name, field):
        return med([(r.get("workloads", {}).get(name) or {}).get(field) for r in docs[stack]])

    def peak(stack, field):
        return med([r.get(field, 0) for r in docs[stack]])

    summary = {"stacks": {}, "cold": {}, "rules": {}}
    for stack in ("java", "aura"):
        summary["stacks"][stack] = {
            "rounds": len(docs[stack]),
            "cold_start_ms": med([x.get("app_ms", 0) for x in cold[stack]]),
            "cold_start_total_ms": med([x.get("total_ms", 0) for x in cold[stack]]),
            "rss_peak_kb": peak(stack, "rss_peak_kb"),
            "threads_peak": peak(stack, "threads_peak"),
            "health_p50_ms": w(stack, "health", "p50_ms"),
            "session_start_p50_ms": w(stack, "session_start", "p50_ms"),
            "segment_p50_ms": w(stack, "segment", "p50_ms"),
            "segment_p95_ms": w(stack, "segment", "p95_ms"),
            "completion_p50_ms": w(stack, "completion", "p50_ms"),
            "completion_p95_ms": w(stack, "completion", "p95_ms"),
            "snapshot_p50_ms": w(stack, "session_snapshot", "p50_ms"),
            "search_p50_ms": w(stack, "search", "p50_ms"),
            "ws_lost": med([(r.get("ws") or {}).get("lost") for r in docs[stack]]),
            "ws_received": med([(r.get("ws") or {}).get("received") for r in docs[stack]]),
            "errors": sum(len(r.get("errors") or []) for r in docs[stack]),
        }
        summary["cold"][stack] = cold[stack]
        summary["rules"][stack] = {
            "edit_apply_ms": med([x.get("edit_apply_ms") for x in rules[stack]]),
            "build_ms": med([x.get("build_ms") for x in rules[stack]]),
            "restart_ms": med([x.get("restart_ms") for x in rules[stack]]),
            "rollback_ms": med([x.get("rollback_ms") for x in rules[stack]]),
            "replay_added": med([x.get("replay_added") for x in rules[stack]]),
        }

    (d / "summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n",
                                    encoding="utf-8")
    j, a = summary["stacks"]["java"], summary["stacks"]["aura"]
    jr, ar = summary["rules"]["java"], summary["rules"]["aura"]
    md = f"""# Java baseline vs Aura (median of {j['rounds']} rounds)

| 指标 | Java 基线 | Aura |
|---|---:|---:|
| 冷启动到 `/health` 就绪 (ms) | {j['cold_start_ms']} | {a['cold_start_ms']} |
| 多进程 RSS 峰值 (KB) | {j['rss_peak_kb']} | {a['rss_peak_kb']} |
| 线程峰值 | {j['threads_peak']} | {a['threads_peak']} |
| keep-alive `/health` P50 (ms) | {j['health_p50_ms']} | {a['health_p50_ms']} |
| 会话创建 P50 (ms) | {j['session_start_p50_ms']} | {a['session_start_p50_ms']} |
| 转写 HTTP P50 / P95 (ms) | {j['segment_p50_ms']} / {j['segment_p95_ms']} | {a['segment_p50_ms']} / {a['segment_p95_ms']} |
| 端到端建议可见 P50 / P95 (ms) | {j['completion_p50_ms']} / {j['completion_p95_ms']} | {a['completion_p50_ms']} / {a['completion_p95_ms']} |
| 快照 P50 (ms) | {j['snapshot_p50_ms']} | {a['snapshot_p50_ms']} |
| 混合检索 P50 (ms) | {j['search_p50_ms']} | {a['search_p50_ms']} |
| WS 丢失帧 | {j['ws_lost']} | {a['ws_lost']} |
| 规则变更生效 (ms) | {jr['edit_apply_ms']} | {ar['edit_apply_ms']} |
| 规则回滚 (ms) | {jr['rollback_ms']} | {ar['rollback_ms']} |
| 规则影子回放新增命中 | n/a | {ar['replay_added']} |
"""
    (d / "summary.md").write_text(md, encoding="utf-8")
    print(md)
    if args.write_docs:
        pathlib.Path(args.write_docs).write_text(md, encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
