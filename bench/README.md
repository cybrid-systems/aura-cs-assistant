# 合成压测

纯合成数据，不读取客户内容，不需要任何密钥。覆盖四类负载：

1. 多并发会话读写：开始通话、连续写转写、读快照。
2. 长连接 WS 推送：50-200 路 `/live?call_id=...`，逐帧计数断连/丢失。
3. BM25 + pgvector + RRF：先灌入合成知识文档，再并发 `/api/v1/kb/search`。
4. 流量下的 `lib/evo`/规则 `mutate:rebind` 与回滚：通过 HTTP 触发审批/回滚或规则 upsert，同时保持会话流量。

## 一键运行

需要 Aura nightly（含 `a76213c`）、PostgreSQL 19 + pgvector、以及一个可写数据库（默认 `cs_bench`;`CS_TOKENS` 默认 `bench:agent:admin:bench-token`）：

```sh
export PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=aura
export AURA_BIN=/path/to/aura
bench/run.sh --smoke      # 约 15 秒
bench/run.sh              # 标准模式
```

标准模式会把最近一次真实数据写进本文件的“最近一次标准压测”，并输出：

- `bench/out/summary.json`：结构化摘要（总请求、成功率、QPS、P50/P95/P99、RSS、PG 连接峰值、WS 丢帧）。
- `bench/out/report.md`：可读 Markdown。
- `bench/out/server.log`、`bench/out/last.txt`：服务端/客户端原始输出，便于复核。

服务端以 `--preset prod --grant mutate:rebind,network,ffi` 启动，端口默认 18080（`CS_BENCH_HTTP_PORT` 可改），不会占用 8080。压测会 `CS_RESET=1` 清空目标库的合成数据；不要指向生产库。

## 最近一次标准压测

<!-- bench:latest:start -->
模式：`standard`，时长 95.2s，总请求 829，成功率 100.0%，总 QPS 8.7。

| 负载 | 请求 | 成功 | 失败 | 成功率 | QPS | P50 | P95 | P99 | 平均 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 多并发会话读写 | 385 | 385 | 0 | 100.0% | 19.2 | 815.0 | 1545.0 | 1819.0 | 878.0 |
| rebind 下混合流量 | 250 | 250 | 0 | 100.0% | 16.7 | 1013.0 | 1877.0 | 2438.0 | 1100.0 |
| BM25+pgvector+RRF | 61 | 61 | 0 | 100.0% | 6.1 | 1811.0 | 3024.0 | 3028.0 | 2119.0 |
| evo/规则 rebind/rollback | 5 | 5 | 0 | 100.0% | 0.3 | 3157.0 | 3208.0 | 3208.0 | 3175.0 |
| mock LLM 摘要 | 128 | 128 | 0 | 100.0% | 16.0 | 158.0 | 212.0 | 397.0 | 166.0 |

| 指标 | 值 |
|---|---|
| 服务 RSS 起始/结束/峰值 | 453184 / 3736612 / 3771812 KB |
| PG 活跃连接峰值 | 2（连接峰值 10） |
| WS 连接 | 50 |
| WS 帧 收到/期望/丢失 | 4098 / 4100 / 2 |
| WS 空闲超时 / 打开失败 | 1548 / 0 |
| rebind 成功来源 | evo 0 / rules 5 |

全部数据由 `bench/run.aura` 的纯合成请求产生。
<!-- bench:latest:end -->
