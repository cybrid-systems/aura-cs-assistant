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

## 性能回归门槛

`bench/run.sh` 标准模式结束时运行 `bench/gate.py bench/out/summary.json`，任一门槛
超限就以非零退出；`BENCH_GATE=0` 只用于定位问题，不能作为合入依据。门槛在
`bench/thresholds.json`，参考值来自 `d45c1a2` 旧运行时记录，门槛取新运行时实测
留出余量后的上限：

| 门槛 | 值 | 依据 |
|---|---:|---|
| HTTP 成功率 | 100% | 合成压测不允许业务错误；客户端超时也算失败 |
| WS 丢失帧 | 0 | 50 路 `/live` 帧计数，`bench/ws-check.sh` 同时逐轮断言 |
| RSS 峰值 | 2 GB | 旧运行时 5.29 GB（空闲回收前）；2026-12-12 新运行时实测峰值约 0.88–0.93 GB |
| 检索 P50 | 7000 ms | 旧记录 1889 ms；新运行时实测 1910–6236 ms。ONNX 会话串行推理，P50 受同机其他负载影响明显；7000 ms 拦住此前的 8991 ms 停滞，又不把正常抖动误判为回归 |
| 会话读写 P50 | 3000 ms | 旧记录 766 ms；新运行时干净轮次 694–2543 ms |
| 线程峰值 | 200 | 旧记录 116；有界 worker/notifier 不应随请求数增长 |

阈值文件可以覆盖：`python3 bench/gate.py bench/out/summary.json --thresholds /tmp/low.json`
（或 `BENCH_GATE_THRESHOLDS=/tmp/low.json`），把某个上限调低即可验证门槛会失败。

## 运行时对齐（2026-12-12）

旧记录来自升级前的 `bench/README.md`（`d45c1a2`）；新运行时是本机 `nightly 56273bf`
（含 #5915 的 `0bce2bf`、`56273bf`），装在独立前缀 `~/.local/bin-56273bf`，
`dev:1` soak 仍用 `build-soak/soakbin-r8`，没有被重启或替换。

| 指标 | 旧记录 | 新运行时（本轮干净轮次） |
|---|---:|---:|
| Aura 版本 | 升级前 nightly | nightly 56273bf |
| 标准压测 RSS 峰值 | 5,288,884 KB | 898,284 / 905,412 / 930,232 KB（最终轮 939,216 KB） |
| 检索 P50 / P95 | 1889 / 3310 ms | 1976–2486 / 2416–2845 ms（最终轮 2123 / 2587 ms） |
| 会话读写 P50 / P95 | 766 / 1484 ms | 776–958 / 1091–1362 ms（最终轮 755 / 1013 ms） |
| keep-alive `/health` P50 / P95 | #5915 记录中位 42.4 ms | 本机 500 次复用连接：1.89 / 7.13 ms |
| WS 丢失帧 | 0 | 3 轮标准压测 0；`bench/ws-check.sh` 3/3 `lost=0` |
| 线程峰值 | 116 | 114–116 |
| 错误 | 0 | 4 轮干净轮次 0；另 1 轮出现 1 次已知 `500 handler failed`（约 1/1000），无 CellHeap |

`AURA_ARENA_MOVING_COMPACT=0` 仍是 `aura test` 的建议值：轻载无变量可过，但重复 WS-heavy e2e 在 Moving compaction 下偶发丢帧；`aura run` 默认关闭。
之前 e2e 偶发失败的主因是主管 WS 快照与 `risk:scan!` 自己发布的 risk 帧竞争，
现在先订阅、暂存 hub 帧、发完快照再补发；同时把请求路径的租户 RLS 上下文改为
每次事务显式 `db:with-tenant-fixed`，避免并发 fiber 共享进程级上下文导致偶发 404。
连接池从 8 调到 16，检索向量在取连接前计算，避免 ONNX 推理占住池连接。

5 轮 Chromium E2E 全部通过，未出现 `CellHeap: cell capacity exceeded`。

## 最近一次标准压测

<!-- bench:latest:start -->
模式：`standard`，时长 99.0s，总请求 1271，成功率 100.0%，总 QPS 12.8。

| 负载 | 请求 | 成功 | 失败 | 成功率 | QPS | P50 | P95 | P99 | 平均 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 多并发会话读写 | 590 | 590 | 0 | 100.0% | 29.5 | 363.0 | 1242.0 | 1319.0 | 564.0 |
| rebind 下混合流量 | 425 | 425 | 0 | 100.0% | 28.3 | 405.0 | 1259.0 | 1358.0 | 589.0 |
| BM25+pgvector+RRF | 61 | 61 | 0 | 100.0% | 6.1 | 2169.0 | 2869.0 | 2891.0 | 2219.0 |
| evo/规则 rebind/rollback | 5 | 5 | 0 | 100.0% | 0.3 | 3448.0 | 3659.0 | 3659.0 | 3294.0 |
| mock LLM 摘要 | 190 | 190 | 0 | 100.0% | 23.8 | 181.0 | 315.0 | 349.0 | 186.0 |

| 指标 | 值 |
|---|---|
| 服务 RSS 起始/结束/峰值 | 777200 / 1018164 / 1304104 KB |
| PG 活跃连接峰值 | 2（连接峰值 18） |
| WS 连接 | 50 |
| WS 帧 收到/期望/丢失 | 4784 / 2550 / 0 |
| WS 空闲超时 / 打开失败 | 13822 / 0 |
| rebind 成功来源 | evo 0 / rules 5 |

全部数据由 `bench/run.aura` 的纯合成请求产生。
<!-- bench:latest:end -->
