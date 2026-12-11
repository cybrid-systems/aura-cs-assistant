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
模式：`standard`，时长 84.8s，总请求 660，成功率 100.0%，总 QPS 7.8。

| 负载 | 请求 | 成功 | 失败 | 成功率 | QPS | P50 | P95 | P99 | 平均 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 多并发会话读写 | 415 | 415 | 0 | 100.0% | 20.8 | 775.0 | 1427.0 | 1693.0 | 814.0 |
| rebind 下混合流量 | 170 | 170 | 0 | 100.0% | 11.3 | 1044.0 | 6495.0 | 7238.0 | 1565.0 |
| BM25+pgvector+RRF | 74 | 74 | 0 | 100.0% | 7.4 | 1511.0 | 2500.0 | 2715.0 | 1734.0 |
| evo/规则 rebind/rollback | 1 | 1 | 0 | 100.0% | 0.1 | 32466.0 | 32466.0 | 32466.0 | 32466.0 |

| 指标 | 值 |
|---|---|
| 服务 RSS 起始/结束/峰值 | 261068 / 4845796 / 4845796 KB |
| PG 活跃连接峰值 | 2（连接峰值 10） |
| WS 连接 | 50 |
| WS 帧 收到/期望/丢失 | 4044 / 4050 / 6 |
| WS 空闲超时 / 打开失败 | 50 / 0 |
| rebind 成功来源 | evo 0 / rules 1 |

全部数据由 `bench/run.aura` 的纯合成请求产生。

> Issue #15:本次 `rules-on 压测词0号` 第一次返回 status=0(`http-request: timeout`),按新逻辑重试后 200;最终 evo/规则 rebind 1/1。32.5s 的 rebind 延迟包含一次 15s 超时和重试。Aura 为 `92d5ba245`(修复 #5907 的二进制)。
<!-- bench:latest:end -->
