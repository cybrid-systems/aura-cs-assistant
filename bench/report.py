#!/usr/bin/env python3
"""Extract the bench JSON/Markdown and write the report / README section."""
from __future__ import annotations
import argparse
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent
OUT = ROOT / "out"
README = ROOT / "README.md"
START = "<!-- bench:latest:start -->"
END = "<!-- bench:latest:end -->"


def fmt(x: float, digits: int = 1) -> str:
    if isinstance(x, (int, float)):
        return f"{x:.{digits}f}"
    return str(x)


def markdown(doc: dict) -> str:
    w = doc["workloads"]
    lines = [
        f"模式：`{doc['mode']}`，时长 {doc['duration_ms'] / 1000:.1f}s，"
        f"总请求 {doc['total_requests']}，成功率 {fmt(doc['success_rate'])}%，"
        f"总 QPS {fmt(doc['qps'])}。",
        "",
        "| 负载 | 请求 | 成功 | 失败 | 成功率 | QPS | P50 | P95 | P99 | 平均 |",
        "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for name, label in (
        ("session", "多并发会话读写"),
        ("mixed", "rebind 下混合流量"),
        ("search", "BM25+pgvector+RRF"),
        ("rebind", "evo/规则 rebind/rollback"),
        ("llm", "mock LLM 摘要"),
    ):
        x = w[name]
        lines.append(
            f"| {label} | {x['requests']} | {x['ok']} | {x['failed']} | "
            f"{fmt(x['success_rate'])}% | {fmt(x['qps'])} | {fmt(x['p50_ms'])} | "
            f"{fmt(x['p95_ms'])} | {fmt(x['p99_ms'])} | {fmt(x['avg_ms'])} |"
        )
    ws = doc["ws"]
    lines += [
        "",
        "| 指标 | 值 |",
        "|---|---|",
        f"| 服务 RSS 起始/结束/峰值 | {doc['rss_kb']['start']} / {doc['rss_kb']['end']} / {doc['rss_kb']['peak']} KB |",
        f"| PG 活跃连接峰值 | {doc['pg_active_peak']}（连接峰值 {doc.get('pg_connections_peak', '?')}） |",
        f"| WS 连接 | {ws['connections']} |",
        f"| WS 帧 收到/期望/丢失 | {ws['received']} / {ws['expected']} / {ws['lost']} |",
        f"| WS 空闲超时 / 打开失败 | {ws['timeouts']} / {ws['open_failures']} |",
        f"| rebind 成功来源 | evo {doc.get('rebind_evo_ok', '?')} / rules {doc.get('rebind_rules_ok', '?')} |",
        "",
        "全部数据由 `bench/run.aura` 的纯合成请求产生。",
    ]
    return "\n".join(lines)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("input", type=pathlib.Path)
    ap.add_argument("--mode", choices=("smoke", "standard", "ws"), default="standard")
    args = ap.parse_args()
    text = args.input.read_text()
    m = re.search(r"=== BENCH JSON ===\s*(\{.*?\})\s*=== BENCH MARKDOWN ===", text, re.S)
    if not m:
        print("no BENCH JSON section", file=sys.stderr)
        return 1
    try:
        doc = json.loads(m.group(1))
    except json.JSONDecodeError as exc:
        print(f"bad BENCH JSON: {exc}", file=sys.stderr)
        return 1
    OUT.mkdir(parents=True, exist_ok=True)
    suffix = "-smoke" if args.mode == "smoke" else ("-ws" if args.mode == "ws" else "")
    (OUT / f"summary{suffix}.json").write_text(json.dumps(doc, ensure_ascii=False, indent=2) + "\n")
    if args.mode == "ws":
        print(json.dumps(doc, ensure_ascii=False, indent=2))
        return 0
    md = markdown(doc)
    (OUT / f"report{suffix}.md").write_text(md + "\n")
    print(md)
    if args.mode == "standard":
        section = f"{START}\n{md}\n{END}"
        body = README.read_text()
        if START in body and END in body:
            body = re.sub(re.escape(START) + r".*?" + re.escape(END), section, body, flags=re.S)
        else:
            body = body.rstrip() + "\n\n## 最近一次标准压测\n\n" + section + "\n"
        README.write_text(body)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
