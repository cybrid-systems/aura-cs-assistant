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

## WS 零丢帧回归

`bench/run.sh --ws` 只跑 50 路 WebSocket 推送（其余负载跳过，约 30 秒），
逐连接记录 snapshot/update/error 计数，并把“期望帧数”取自服务端
`ws_snapshot_ok_total + push_frames_total` 的增量，避免把客户端未读的
缓冲帧误报为丢失。收尾时所有 socket 再做一次 drain，收回排队在
内核缓冲里的帧。

```sh
bench/ws-check.sh             # 连续 3 轮，逐轮断言 lost == 0
WS_ROUNDS=5 bench/ws-check.sh
```

诊断开关：`BENCH_WS_DIAG=1` 在丢帧时按连接打印明细；`BENCH_WS_CONNS`、
`BENCH_WS_MS` 调整连接数与推送时长；`BENCH_SKIP_WS=1` 跳过 WS 阶段。

## 最近一次标准压测

<!-- bench:latest:start -->
模式：`standard`，时长 132.5s，总请求 866，成功率 100.0%，总 QPS 6.5。

| 负载 | 请求 | 成功 | 失败 | 成功率 | QPS | P50 | P95 | P99 | 平均 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 多并发会话读写 | 430 | 430 | 0 | 100.0% | 21.5 | 721.0 | 1520.0 | 2030.0 | 803.0 |
| rebind 下混合流量 | 260 | 260 | 0 | 100.0% | 17.3 | 1004.0 | 1806.0 | 2053.0 | 1044.0 |
| BM25+pgvector+RRF | 56 | 56 | 0 | 100.0% | 5.6 | 2089.0 | 3462.0 | 4493.0 | 2298.0 |
| evo/规则 rebind/rollback | 5 | 5 | 0 | 100.0% | 0.3 | 3085.0 | 3781.0 | 3781.0 | 3364.0 |
| mock LLM 摘要 | 115 | 115 | 0 | 100.0% | 14.4 | 187.0 | 268.0 | 372.0 | 190.0 |

| 指标 | 值 |
|---|---|
| 服务 RSS 起始/结束/峰值 | 436144 / 5104328 / 5126336 KB |
| PG 活跃连接峰值 | 2（连接峰值 10） |
| WS 连接 | 50 |
| WS 帧 收到/期望/丢失 | 1147 / 1145 / 0 |
| WS 空闲超时 / 打开失败 | 18931 / 0 |
| rebind 成功来源 | evo 0 / rules 5 |

全部数据由 `bench/run.aura` 的纯合成请求产生。
<!-- bench:latest:end -->
