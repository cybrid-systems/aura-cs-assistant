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

## 稠密检索索引（生产建议）

`kb_chunks.embedding` 是可变维度 `vector`，pgvector 的 HNSW/IVFFlat 不能直接建在
无维度列上（`ERROR: column does not have dimensions`）。512 维（ONNX）部署可用
表达式部分索引：

```sql
CREATE INDEX idx_kb_chunks_vec512 ON kb_chunks
  USING hnsw ((embedding::vector(512)) vector_cosine_ops)
  WHERE vector_dims(embedding) = 512;
-- 多租户 WHERE 过滤需要继续扫描，否则可能少于 LIMIT 条
SET hnsw.iterative_scan = relaxed_order;
```

查询需用同一表达式排序：`ORDER BY (embedding::vector(512)) <=> $2`。
合成 10k × 512 维实测：旧 `MATERIALIZED` 查询 310 ms，去 CTE 后 302 ms；
建表达式 HNSW 后 1.3 ms（10% 选择性租户 + `iterative_scan` 仍返回 5 条，
同查询走 tenant bitmap 为 34 ms）。bench 规模（40 chunks）SQL 合计 <2 ms，
检索 P50 由 ONNX 推理与运行时分配主导。

## 最近一次标准压测

<!-- bench:latest:start -->
模式：`standard`，时长 131.5s，总请求 858，成功率 100.0%，总 QPS 6.5。

| 负载 | 请求 | 成功 | 失败 | 成功率 | QPS | P50 | P95 | P99 | 平均 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 多并发会话读写 | 420 | 420 | 0 | 100.0% | 21.0 | 766.0 | 1484.0 | 1875.0 | 835.0 |
| rebind 下混合流量 | 250 | 250 | 0 | 100.0% | 16.7 | 969.0 | 1721.0 | 2231.0 | 1023.0 |
| BM25+pgvector+RRF | 60 | 60 | 0 | 100.0% | 6.0 | 1889.0 | 3310.0 | 3506.0 | 2207.0 |
| evo/规则 rebind/rollback | 5 | 5 | 0 | 100.0% | 0.3 | 2595.0 | 4449.0 | 4449.0 | 3223.0 |
| mock LLM 摘要 | 123 | 123 | 0 | 100.0% | 15.4 | 166.0 | 249.0 | 359.0 | 171.0 |

| 指标 | 值 |
|---|---|
| 服务 RSS 起始/结束/峰值 | 409476 / 5275388 / 5288884 KB |
| PG 活跃连接峰值 | 3（连接峰值 10） |
| WS 连接 | 50 |
| WS 帧 收到/期望/丢失 | 1300 / 1300 / 0 |
| WS 空闲超时 / 打开失败 | 31430 / 0 |
| rebind 成功来源 | evo 0 / rules 5 |

全部数据由 `bench/run.aura` 的纯合成请求产生。
<!-- bench:latest:end -->
