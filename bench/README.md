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
模式：`standard`，时长 69.0s，总请求 792，成功率 99.9%，总 QPS 11.5。

| 负载 | 请求 | 成功 | 失败 | 成功率 | QPS | P50 | P95 | P99 | 平均 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 多并发会话读写 | 435 | 434 | 1 | 99.8% | 21.8 | 730.0 | 1308.0 | 1682.0 | 769.0 |
| rebind 下混合流量 | 270 | 270 | 0 | 100.0% | 18.0 | 939.0 | 1633.0 | 1995.0 | 970.0 |
| BM25+pgvector+RRF | 80 | 80 | 0 | 100.0% | 8.0 | 1433.0 | 2412.0 | 3147.0 | 1628.0 |
| evo/规则 rebind/rollback | 7 | 7 | 0 | 100.0% | 0.5 | 2247.0 | 2632.0 | 2632.0 | 2260.0 |

| 指标 | 值 |
|---|---|
| 服务 RSS 起始/结束/峰值 | 250472 / 2663740 / 2663740 KB |
| PG 活跃连接峰值 | 2（连接峰值 12） |
| WS 连接 | 50 |
| WS 帧 收到/期望/丢失 | 4100 / 4100 / 0 |
| WS 空闲超时 / 打开失败 | 50 / 0 |
| rebind 成功来源 | evo 0 / rules 7 |

全部数据由 `bench/run.aura` 的纯合成请求产生。

> 本轮 rules 热更新走数据路径(`sensitive-words` 返回 `rules:rows`),`rebind` 使用 5s 超时且不再重试;7/7 成功,P50/P95/P99 2247/2632/2632 ms。Aura 需包含 #5907(本次用 `296a11c35` 构建);旧 nightly `a76213c` 仍会在长跑后卡 health。多并发会话有 1/435 次瞬态失败。
<!-- bench:latest:end -->
