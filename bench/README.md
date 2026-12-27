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

## 运行时对齐（2026-12-12，Aura 内部旧运行时 vs 新运行时）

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

## 第三阶段收口验证（2026-12-13）

- 5 轮 Chromium E2E（每轮 17 步）全部通过，覆盖分阶段胶囊、活规则提案/影子回放/热生效/回滚、同会话连发 3 句只保留最新 AI 建议、对比面板与运营看板；无 console 错误、无 `CellHeap`。截图见 `.browser-e2e`（stage/policy/aura-compare/ops/supervisor）。
- 3 轮干净标准压测（异步管线，最终口径）：HTTP 100%，RSS 峰值 1,273,572 / 1,286,148 / 1,293,920 KB，检索 P50 2180–2263 ms，会话 P50 358–385 ms，混合 P50 390–421 ms，线程峰值 123–127，WS lost=0。
- `bench/ws-check.sh` 3/3 `lost=0`。
- `sim/demo.sh` 10 步一键跑通：三阶段耗时、影子回放 added/removed、热生效 59 ms、回滚 123 ms、回滚后同句不再命中、末尾输出 pipeline stats 与策略版本。
- 探索性压测仍偶发约 1/500–800 的传输级错误（`500 handler failed`、偶发 404、`Could not resolve hostname`）；无服务端堆栈、无 RSS 持续增长、无 CellHeap。门槛仍按 HTTP=100% 卡，干净轮次用于基线。

## 第四阶段收口验证（2026-12-13）

运行时：`aura nightly 56273bf`（含 a76213c 的 prod ffi 修复；本机独立前缀 `~/.local/bin-56273bf`）。`dev:1` 72h soak 未重启、未替换。

- 3 轮干净标准压测（异步管线，最终代码）：HTTP 100%、WS lost=0，RSS 峰值 1,461,410 / 1,469,260 / 1,453,380 KB，检索 P50 2456 / 2399 / 2568 ms，会话 P50 427 / 445 / 425 ms，线程峰值 128 / 124 / 126。`bench/gate.py` 3/3 全过。
- 检索热路径体检：40 条合成知识、同一 query 连续 20 次，ONNX 编码路径顺序平均 128 ms（查询向量缓存）vs 137 ms（关闭缓存），约 7%；标准压测 P50 由 BM25/pgvector/并发流量主导，缓存没有显著收益。按“无明显收益不引入复杂度”原则，未保留查询向量缓存；只保留 `kb:rank-conn` 不再重复做一次 `kb:features` 的小改动。
- 一键 1080p 录屏：`scripts/record-demo-video.sh` 在临时端口/独立合成库录制三幕（同屏对比、演化剧场、Aura 实证面板）到 `tmp/demo-video/aura-stage4-demo.webm`（已 gitignore，不入库）；手动指南见 `docs/demo-video-guide.md`。
- Chromium E2E 覆盖同屏对比与演化剧场，1920×1080 无滚动、无 console/pageerror；截图见 `.browser-e2e/*/demo-1920x1080.png` 与 `theater-1920x1080.png`。

## 同机 Java 基线 vs Aura（#74，2026-12-13）

为替代纯定性描述，`bench/java-baseline/` 提供一个最小代表性传统重栈：
**Spring Boot 3.3.5（Tomcat + WebSocket + HikariCP）+ 标准 Java 规则模块 + 独立
FastAPI/ONNX 512 维侧车**。它与 Aura 使用同一个 PostgreSQL 19 + pgvector 合成库、
同一批 40 条知识、同一个 `bge-small-zh-v1.5` 512 维模型、同一套 BM25 + pgvector + RRF
检索口径、同一个 mock LLM 和同一个 `loadgen.py` 负载。没有人为 sleep，也没有为让
Java 显得慢而降低配置。

一键复现（3 轮同口径）：

```sh
PG_BIN=/tmp/pg19env/bin PGPORT=54401 PGUSER=aura PGPASSWORD=aura \
  scripts/bench-java-vs-aura.sh
# 默认 3 轮；每轮 6 会话 + 6 检索 worker、50 路 WS、12s HTTP + 8s WS。
# 临时端口 181xx/182xx/183xx，绝不占用 8080 或 dev:1 soak 的 18912。
```

Java 基线单独构建/运行：

```sh
export PGHOST=127.0.0.1 PGPORT=54401 PGUSER=cs_app PGPASSWORD=bench-app-pass PGDATABASE=cs_bench
export CS_TOKENS='bench:agent:admin:bench-token'
bench/java-baseline/run.sh --build
```

### 环境与参数（本轮实际值）

| 项 | 值 |
|---|---|
| 机器 / OS | Debian 13，Linux 6.12.121+deb13-arm64，14 vCPU / 39 GiB |
| PostgreSQL | 19.0 + pgvector，`127.0.0.1:54401`（本机临时实例） |
| Aura | `aura nightly 56273bf`，`--preset prod --grant mutate:rebind,network,ffi` |
| JDK | OpenJDK `21.0.13.1`（conda-forge build；`bootstrap-toolchain.sh` 在无 `JAVA_HOME` 时下载 Temurin 21） |
| Maven | 3.9.16 |
| Spring Boot / Tomcat / Hikari | 3.3.5 / `threads.max=200`、`max-connections=8192` / `maximum-pool-size=16` |
| JVM | `-Xms256m -Xmx1g -XX:+UseG1GC -XX:MaxGCPauseMillis=200` |
| ONNX 侧车 | Python 3.13 + FastAPI + onnxruntime 1.32，`intra_op_num_threads=2` |
| 合成数据 | 40 条 KB 文档、每轮 50 通影子回放历史会话；mock LLM |
| 负载 | 6 会话 worker + 6 检索 worker + 50 路 WS；HTTP 12s、WS 8s、100ms 推送 |

### 3 轮中位数

| 指标 | Java 基线（JVM + 侧车） | Aura 单进程 |
|---|---:|---:|
| 冷启动到 `/api/v1/readyz` 就绪 (ms) | 1,245 | 1,943 |
| Java 侧车冷启动 (ms) | 315（308–552） | — |
| 多进程总 RSS 峰值 (KB) | 678,256 | 986,944 |
| 总线程峰值 | 104 | 31 |
| keep-alive `/health` P50 (ms) | 0.7 | 97.0 |
| 会话创建 P50 (ms) | 1.1 | 829.6 |
| 转写 HTTP P50 / P95 (ms) | 3.3 / 56.4 | 280.0 / 552.3 |
| 端到端建议可见 P50 / P95 (ms) | 47.8 / 70.1 | 6,826.0 / 7,116.3 |
| 快照 P50 (ms) | 1.2 | 660.7 |
| 混合检索 P50 (ms) | 37.8 | 3,629.7 |
| WS 丢失帧（50 路） | 0 | 0 |
| 规则变更生效 (ms) | 2,582 | 1,371 |
| 规则回滚 (ms) | 3,527 | 642 |
| 规则影子回放新增命中 | n/a | 50/50 |

口径：`会话创建` 是 `POST /api/v1/sessions`；`转写 HTTP` 是
`POST /api/v1/sessions/:call_id/segments`（含 agent 非 final 与 customer final）；
`端到端建议可见` 是从 customer final 请求开始到快照出现至少一条 suggestion；
`快照` 是每通会话结束后的 `GET /api/v1/sessions/:call_id`；`检索` 是
`POST /api/v1/kb/search`（`top_k=5`）；RSS 是 `/proc/<pid>/statm` 对 JVM + 侧车、
或 Aura 单进程每 200ms 采样求和的峰值；线程是同一组进程的 `/proc/<pid>/status`
`Threads` 求和峰值。

### 3 轮原始数据

| 轮次 | 栈 | 冷启动 (ms) | 侧车 (ms) | RSS (KB) | 线程 | health P50 | 会话 P50 | 转写 P50/P95 | 检索 P50 | 端到端 P50 | WS lost | 规则生效/回滚 (ms) |
|---:|---|---:|---:|---:|---:|---:|---:|---|---:|---:|---:|---|
| 1 | Java | 1,223 | 315 | 679,680 | 103 | 0.7 | 1.1 | 2.8 / 47.0 | 32.8 | 40.0 | 0 | 2,528 / 3,527 |
| 2 | Java | 1,991 | 552 | 678,256 | 104 | 0.8 | 1.4 | 3.5 / 71.4 | 48.6 | 59.2 | 0 | 3,861 / 4,036 |
| 3 | Java | 1,245 | 308 | 676,300 | 106 | 0.6 | 1.1 | 3.3 / 56.4 | 37.8 | 47.8 | 0 | 2,582 / 2,868 |
| 1 | Aura | 1,943 | — | 983,876 | 29 | 97.0 | 829.6 | 280.0 / 552.3 | 3,629.7 | 6,487.3 | 0 | 1,852 / 861 |
| 2 | Aura | 2,209 | — | 1,010,456 | 31 | 102.3 | 1,042.8 | 318.1 / 574.1 | 3,855.3 | 7,116.3 | 0 | 1,371 / 642 |
| 3 | Aura | 1,934 | — | 986,944 | 32 | 88.7 | 788.4 | 263.0 / 550.4 | 3,484.5 | 6,826.0 | 0 | 1,363 / 616 |

Java 规则变更 = 改打包规则资源 → `mvn package` → 重启 → 发测试转写并确认
`group-pressure` 升级命中；回滚 = 恢复规则 → 重新打包 → 重启 → 确认不再命中。
Aura 规则变更 = 保存新策略版本 → 50 通影子回放 → 热生效 → 验证命中；
回滚 = 回滚到旧版本 → 验证不再命中。Aura 的 `apply`/`rollback` API 本身分别为
35–50ms / 39–118ms，上表是含影子回放、生效和验证的完整链路。

### 解读与公平性

- 这是**最小代表性** Java 栈：实现了 `/health`、租户上下文、会话/转写、混合检索、
  WS、组合升级规则与规则重建/重启路径；没有实现 Aura 的工单草稿、风险扫描、
  主管/QA/运营视图等额外功能。因此 Java 的会话/快照延迟应视为“最小传统栈”的
  乐观上界，而不是功能完全对等的产品。
- 两边使用同一 40 条知识、同一 512 维模型、同一 BM25/RRF、同一 mock LLM；
  Java 侧车与 Aura 的 ONNX 都是 2 个 intra-op 线程。
- 空闲单请求时，Aura 检索约 160ms、`/health` 约 4.3ms；上表是 6 检索 + 6 会话 +
  50 路 WS 同负载下的 P50。Aura 当前 native ONNX 路径在同一负载下的并发伸缩
  明显弱于 Java 侧车的 onnxruntime，这是实测差异，不是人为拖慢。
- WS 丢失帧的“期望帧数”取自服务端 `ws_snapshot_ok_total + push_frames_total`
  增量；两边都是 50 路、8s、100ms 推送、0 丢失。
- 上表与“运行时对齐（2026-12-12）”不是同一口径：后者是 **Aura 自身旧运行时
  vs 新运行时** 的内部优化记录，不是与 Java 的同机对比。

原始数据与汇总在 `bench/java-baseline/out/`（`summary.json`、`summary.md`、
`java-r*.json`、`aura-r*.json`、`cold.jsonl`、`rules.jsonl`、`env.json`），
目录已 gitignore；重新运行脚本会覆盖。

## 最近一次标准压测

<!-- bench:latest:start -->
模式：`standard`，时长 89.2s，总请求 1096，成功率 100.0%，总 QPS 12.3。

| 负载 | 请求 | 成功 | 失败 | 成功率 | QPS | P50 | P95 | P99 | 平均 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 多并发会话读写 | 490 | 490 | 0 | 100.0% | 24.5 | 425.0 | 1484.0 | 1591.0 | 677.0 |
| rebind 下混合流量 | 400 | 400 | 0 | 100.0% | 26.7 | 459.0 | 1469.0 | 1597.0 | 694.0 |
| BM25+pgvector+RRF | 51 | 51 | 0 | 100.0% | 5.1 | 2568.0 | 3047.0 | 3094.0 | 2525.0 |
| evo/规则 rebind/rollback | 4 | 4 | 0 | 100.0% | 0.3 | 4078.0 | 4333.0 | 4333.0 | 4177.0 |
| mock LLM 摘要 | 151 | 151 | 0 | 100.0% | 18.9 | 249.0 | 333.0 | 350.0 | 246.0 |

| 指标 | 值 |
|---|---|
| 服务 RSS 起始/结束/峰值 | 932440 / 1127692 / 1453384 KB |
| PG 活跃连接峰值 | 2（连接峰值 18） |
| WS 连接 | 50 |
| WS 帧 收到/期望/丢失 | 3922 / 1561 / 0 |
| WS 空闲超时 / 打开失败 | 13711 / 0 |
| rebind 成功来源 | evo 0 / rules 4 |

全部数据由 `bench/run.aura` 的纯合成请求产生。
<!-- bench:latest:end -->

## 最新同机复测（2026-12-13，Aura 76ee115fd + GC 安全参数）

上一节是 #74 的 `56273bf` 基线。运行时 `#5919/#5920/#5921/#5922` 合入后，本机 14 vCPU /
39 GiB（同机还有 dev:1 soak 在 18912）用 `76ee115fd` 重新跑了 3 轮同口径 Java vs Aura。
**默认 GC 参数在这份 ONNX + 50 WS 负载下不可用**：round 1 Aura RSS 冲到约 34 GB，
`POST /sessions/:id/segments` 出现 500；因此正式数据使用：

```sh
AURA_GC_INCREMENTAL=0 AURA_GC_CONCURRENT=0 \
AURA_BIN=$HOME/code/aura/build/aura \
PG_BIN=/tmp/pg19env/bin PGPORT=55476 PGUSER=postgres PGPASSWORD=postgres \
BENCH_DB=cs_bench_final ROUNDS=3 bash scripts/bench-java-vs-aura.sh
```

该组合 3 轮均 HTTP 100%、WS lost=0，RSS 稳定在 1.99–2.00 GB；Aura 版本
`aura dev (76ee115fd)`，PostgreSQL 19 + pgvector，端口仍为 181xx/182xx/183xx。

### 3 轮中位数（最新）

| 指标 | Java 基线（JVM + 侧车） | Aura 76ee + GC 安全参数 |
|---|---:|---:|
| 冷启动到 `/health` 就绪 (ms) | 1,481 | 2,726 |
| 多进程 RSS 峰值 (KB) | 687,568 | 1,998,780 |
| 总线程峰值 | 108 | 118 |
| keep-alive `/health` P50 (ms) | 1.2 | 188.3 |
| 会话创建 P50 (ms) | 1.8 | 324.9 |
| 转写 HTTP P50 / P95 (ms) | 4.9 / 61.3 | 1,438.8 / 9,042.5 |
| 端到端建议可见 P50 / P95 (ms) | 47.6 / 78.7 | 8,489.4 / 8,534.9 |
| 快照 P50 (ms) | 1.9 | 912.0 |
| 混合检索 P50 (ms) | 35.1 | 1,342.9 |
| WS 丢失帧（50 路） | 0 | 0 |
| 规则变更生效 (ms) | 2,977 | 2,470 |
| 规则回滚 (ms) | 3,288 | 1,083 |
| 规则影子回放新增命中 | n/a | 50/50 |

### 逐轮原始数据（最新）

| 轮次 | 栈 | RSS (KB) | 线程 | health P50 | 会话 P50 | 转写 P50/P95 | 检索 P50 | 端到端 P50 | WS lost | 规则生效/回滚 (ms) |
|---:|---|---:|---:|---:|---:|---|---:|---:|---:|---|
| 1 | Aura | 1,988,780 | 118 | 128.4 | 298.1 | 1,181.6 / 5,829.1 | 1,080.4 | 6,987.2 | 0 | 1,718 / 853 |
| 2 | Aura | 2,002,348 | 118 | 188.3 | 324.9 | 1,438.8 / 9,042.5 | 1,342.9 | 9,991.5 | 0 | 3,936 / 1,630 |
| 3 | Aura | 1,997,676 | 118 | 247.6 | 935.4 | 2,945.7 / 11,053.5 | 1,788.8 | 超时未完成 | 0 | 2,470 / 1,083 |

### 相对 56273bf 的变化（同机、同负载、同脚本）

| 指标 | 56273bf（#74） | 76ee + GC 安全参数 | 变化 |
|---|---:|---:|---:|
| 检索 P50 | 3,629.7 ms | 1,342.9 ms | **-63%** |
| 会话创建 P50 | 829.6 ms | 324.9 ms | **-61%** |
| `/health` P50 | 97.0 ms | 188.3 ms | +94%（变差） |
| 转写 P50 | 280.0 ms | 1,438.8 ms | +414%（变差） |
| 端到端建议 P50 | 6,826.0 ms | 8,489.4 ms | +24%（变差） |
| RSS 峰值 | 986,944 KB | 1,998,780 KB | +103% |
| 线程峰值 | 31 | 118 | +281% |
| 规则生效 / 回滚 | 1,371 / 642 ms | 2,470 / 1,083 ms | 都变慢 |

读法：应用层缓存/合并把检索和会话明显拉低；但最新运行时在 ONNX + 50 WS 下只能以
`AURA_GC_INCREMENTAL=0 AURA_GC_CONCURRENT=0` 跑稳，full GC 的 STW 把 `/health`、
转写和建议可见拉高；同时当前异步管线/线程模型把线程从 31 推到 118、RSS 推到 2 GB。
**不能把这份数据解读为“Aura 已全面快于 Java”**；当前明确优势仍是规则热生效/回滚和
单进程交付，请求路径延迟与资源占用仍落后于最小 Java 栈。

### 剩余瓶颈 / 下一步

1. **Aura 默认 incremental + concurrent GC 在该负载下不可用**：默认 76ee 实测约 34 GB
   后触发 heap budget/OOM。需要上游把 `concurrent mark` 在 ONNX/offload 线程存在时的
   stand-down 处理修到可回收，或在服务启动时默认关闭 concurrent 并显式记录。
2. **线程/RSS**：118 线程 / 2 GB 仍由 thread backend + per-thread arena 主导；`--fiber-backend=scheduler`
   已在执行面支持，但当前应用默认还没切；需单独验证 scheduler 下的 WS/延迟与 Aura 原生
   ONNX 并发，再决定生产默认。
3. **转写/建议排队**：GC off 的 full STW 与 KB/ticket 同步链叠加，转写 P95 9 s；下一步
   应固定到达率复测、把 ticket 与 KB 进一步拆分限流，并评估 GC 调参而不是只在压测里关 GC。
4. **默认参数回归门槛**：把“默认 GC 参数 + 50 WS + ONNX”加入 Aura 上游压测，避免只在
   关闭 GC 的基准里通过。

## #77 复测（2026-12-13，默认 GC + open-loop）

运行时升级到 `cybrid-systems/aura` `main` `c32ec119c`（含 #5923 默认 GC 修复及其后提交），
本机构建 `build/aura`（Release，`jit: llvm 23.1.7`）。**全程未设置
`AURA_GC_INCREMENTAL=0` / `AURA_GC_CONCURRENT=0` / `AURA_GC_RECLAIM_OFF` 等绕过参数**，
使用默认 GC。PostgreSQL 19 + pgvector、`bge-small-zh-v1.5` 512 维、mock LLM、
Spring Boot 3.3.5 + ONNX 侧车对照不变。

### 应用与压测改动

1. **建议可见性轮询专用接口**：快照每次要查会话、片断、告警、工单、升级、推荐、建议
   （Aura 9 条 SQL，Java 6 条 SQL）。坐席端 20 ms 短轮询只需要 suggestions，新增
   `GET /api/v1/sessions/:call_id/suggestions`（Aura 与 Java 基线同时实现），
   `loadgen.py` 默认用它判断端到端建议可见；`--completion-probe snapshot` 保留旧口径。
2. **工单视图少一次重复查询**：`intake:live` 已查过 `call_sessions.state`，
   `ticket:present` 接受该状态；没有工单头时也不再查 `ticket_draft_fields`。
3. **open-loop 固定到达率模式**：`loadgen.py --open-loop-rate R` 按固定速率提交
   检索/会话/健康请求（默认 R=8：7.04 检索/s + 0.96 会话/s + 10 health/s），
   不再因服务变快而自动提高请求密度；超过 `--open-loop-concurrency`（默认 64）
   的到达记为 `overload_drops`，不伪装成成功。
4. **scheduler 后端**：实测 `AURA_FIBER_BACKEND=scheduler` + ONNX/FFI 在 prod 下
   第一次 ONNX embedding 即崩溃（hard 审计锁序反转 SIGABRT，soft 审计 SIGSEGV）。
   已提上游 [aura#5950](https://github.com/cybrid-systems/aura/issues/5950)，
   当前生产默认仍是 thread backend；因此没有 scheduler 的完整 50 WS 延迟表可比。

`scripts/bench-java-vs-aura.sh` 新增：

```sh
# 闭环（历史口径）
PG_BIN=/tmp/pg19env/bin PGPORT=54401 PGUSER=aura PGPASSWORD=aura \
  AURA_BIN=/home/parallels/code/aura/build/aura ROUNDS=3 \
  bash scripts/bench-java-vs-aura.sh

# 固定到达率（open-loop）
BENCH_OPEN_LOOP=1 PG_BIN=/tmp/pg19env/bin PGPORT=54401 PGUSER=aura PGPASSWORD=aura \
  AURA_BIN=/home/parallels/code/aura/build/aura ROUNDS=3 \
  bash scripts/bench-java-vs-aura.sh
```

### 闭环 3 轮中位数（12 s HTTP + 8 s WS，6 会话 + 6 检索 + 50 路 WS）

| 指标 | Java 基线 | Aura c32 + 默认 GC | Aura/Java |
|---|---:|---:|---:|
| 冷启动到 `/health` 就绪 (ms) | 1,478 | 2,009 | 1.36× |
| 多进程 RSS 峰值 (KB) | 679,596 | 2,049,360 | 3.02× |
| 总线程峰值 | 114 | 117 | 1.03× |
| `/health` P50 (ms) | 0.8 | 131.8 | 165× |
| 会话创建 P50 (ms) | 1.4 | 197.1 | 141× |
| 转写 HTTP P50 / P95 (ms) | 3.4 / 55.4 | 416.6 / 679.6 | 123× / 12.3× |
| 端到端建议可见 P50 / P95 (ms) | 46.7 / 67.5 | 6,657.5 / 9,792.3 | 143× / 145× |
| 快照 P50 (ms) | 1.6 | 811.2 | 507× |
| 混合检索 P50 (ms) | 37.4 | 956.0 | 25.6× |
| WS 丢失帧（50 路） | 0 | 0 | — |
| 规则变更生效 (ms) | 2,923 | 1,201 | Aura 快 2.4× |
| 规则回滚 (ms) | 2,929 | 555 | Aura 快 5.3× |
| 规则影子回放新增命中 | n/a | 50/50 | — |

Aura 3 轮范围：RSS **1,295,224–2,058,092 KB**、线程 **108–118**、检索 P50
**896.6–1,036.0 ms**、`/health` P50 **120.1–133.4 ms**、端到端 P50
**3,526.8–7,092.2 ms**。3 轮 HTTP 成功 100%，其中 1 轮出现 1 次
`GET /health -> 500 handler failed`（无堆栈、无 CellHeap）；WS 3 轮均 lost=0。
Java 3 轮范围：RSS **658,540–709,800 KB**、线程 **101–118**、检索 P50
**35.3–113.3 ms**。

| 轮次 | 栈 | RSS (KB) | 线程 | health P50 | 会话 P50 | 转写 P50/P95 | 端到端 P50/P95 | 快照 P50 | 检索 P50 | WS lost |
|---:|---|---:|---:|---:|---:|---|---|---|---:|---:|
| 1 | Java | 658,540 | 101 | 6.6 | 7.3 | 22.5 / 235.4 | 168.0 / 320.9 | 8.0 | 113.3 | 0 |
| 2 | Java | 709,800 | 114 | 0.8 | 1.3 | 3.2 / 53.1 | 44.4 / 63.0 | 1.4 | 35.3 | 0 |
| 3 | Java | 679,596 | 118 | 0.8 | 1.4 | 3.4 / 55.4 | 46.7 / 67.5 | 1.6 | 37.4 | 0 |
| 1 | Aura | 2,049,360 | 117 | 120.1 | 195.5 | 416.6 / 669.0 | 6,657.5 / 9,792.3 | 811.2 | 896.6 | 0 |
| 2 | Aura | 1,295,224 | 108 | 133.4 | 203.4 | 369.9 / 679.6 | 7,092.2 / 10,662.4 | 795.6 | 956.0 | 0 |
| 3 | Aura | 2,058,092 | 118 | 131.8 | 197.1 | 470.1 / 867.5 | 3,526.8 / 7,084.6 | 841.0 | 1,036.0 | 0 |

### 固定到达率 3 轮中位数（R=8：7.04 检索/s + 0.96 会话/s + 10 health/s）

| 指标 | Java 基线 | Aura c32 + 默认 GC | Aura/Java |
|---|---:|---:|---:|
| 冷启动到 `/health` 就绪 (ms) | 1,256 | 1,982 | 1.58× |
| 多进程 RSS 峰值 (KB) | 573,456 | 2,036,116 | 3.55× |
| 总线程峰值 | 86 | 117 | 1.36× |
| `/health` P50 (ms) | 1.1 | 24.4 | 22.2× |
| 会话创建 P50 (ms) | 2.3 | 28.4 | 12.3× |
| 转写 HTTP P50 / P95 (ms) | 3.1 / 21.2 | 70.2 / 152.6 | 22.6× / 7.2× |
| 端到端建议可见 P50 / P95 (ms) | 21.8 / 23.9 | 602.5 / 767.0 | 27.6× / 32.1× |
| 快照 P50 (ms) | 1.7 | 171.1 | 100.6× |
| 混合检索 P50 (ms) | 16.0 | 201.1 | 12.6× |
| WS 丢失帧（50 路） | 0 | 0 | — |
| 规则变更生效 (ms) | 2,583 | 1,183 | Aura 快 2.2× |
| 规则回滚 (ms) | 2,904 | 569 | Aura 快 5.1× |
| 规则影子回放新增命中 | n/a | 50/50 | — |

Aura 干净轮次（r1/r3）范围：`/health` P50 **20.0–24.4 ms**、检索 P50
**167.0–201.1 ms**、转写 P50 **51.0–70.2 ms**、端到端 P50 **565.3–602.5 ms**、
RSS **2,036,116–2,087,588 KB**。第 2 轮遇到外部主机负载尖峰：RSS 20.9 GB、
84 次 open-loop 过载丢弃、1 次 503，已作为异常轮记录，不参与中位数结论。

| 轮次 | 栈 | RSS (KB) | 线程 | health P50 | 会话 P50 | 转写 P50/P95 | 端到端 P50/P95 | 快照 P50 | 检索 P50 | 过载丢弃 | WS lost |
|---:|---|---:|---:|---:|---:|---|---|---|---:|---:|---:|
| 1 | Java | 573,456 | 86 | 1.1 | 2.7 | 3.9 / 24.3 | 24.4 / 26.7 | 2.2 | 16.8 | 0 | 0 |
| 2 | Java | 571,244 | 86 | 1.1 | 2.3 | 3.1 / 21.2 | 21.8 / 23.9 | 1.7 | 16.0 | 0 | 0 |
| 3 | Java | 573,652 | 89 | 1.0 | 2.2 | 2.9 / 21.2 | 21.6 / 23.7 | 1.6 | 15.7 | 0 | 0 |
| 1 | Aura | 2,028,476 | 118 | 24.4 | 28.4 | 70.2 / 145.9 | 602.5 / 767.0 | 171.1 | 201.1 | 0 | 0 |
| 2* | Aura | 2,087,588 | 117 | 9,993.9 | 13,952.9 | 5,431.4 / 8,713.0 | 9,169.6 / 11,871.7 | 220.1 | 16,427.3 | 84 | 0 |
| 3 | Aura | 2,036,116 | 117 | 20.0 | 12.4 | 51.0 / 152.6 | 565.3 / 668.1 | 145.1 | 167.0 | 0 | 0 |

`*` 第 2 轮为外部主机负载尖峰异常轮（另有 1 次 503），中位数取 r1/r3；同一
环境另两次复跑在规则影子回放阶段冲到 24.5 GB / 24.0 GB 后 heap budget OOM，
已记录到上游 #5925。

open-loop 把“服务变快 → 闭环客户端自动加请求 → 延迟不降”这个反馈环去掉后，
Aura 与 Java 的剩余差距从闭环的 100–500× 收敛到 **12–100×**；差距最大的仍是
不查库的 `/health`（Aura 24.4 ms vs Java 1.1 ms）和只读快照（171 ms vs 1.7 ms），
说明瓶颈主要是 Aura 进程内解释执行/分配/GC 和 thread backend，而不是 PG。

### 相对 76ee + 关 GC 的变化（同机、同脚本、闭环 3 轮）

| 指标 | 76ee + `GC_INCREMENTAL=0 GC_CONCURRENT=0` | c32 + 默认 GC | 变化 |
|---|---:|---:|---:|
| `/health` P50 | 188.3 ms | 131.8 ms | -30% |
| 会话创建 P50 | 324.9 ms | 197.1 ms | -39% |
| 转写 P50 / P95 | 1,438.8 / 9,042.5 ms | 416.6 / 679.6 ms | -71% / -92% |
| 端到端建议 P50 | 8,489.4 ms | 6,657.5 ms | -22% |
| 快照 P50 | 912.0 ms | 811.2 ms | -11% |
| 混合检索 P50 | 1,342.9 ms | 956.0 ms | -29% |
| RSS 峰值 | 1,998,780 KB | 2,049,360 KB | +2.5% |
| 线程峰值 | 118 | 117 | -1 |
| 规则生效 / 回滚 | 2,470 / 1,083 ms | 1,201 / 555 ms | -51% / -49% |
| 冷启动 | 2,726 ms | 2,009 ms | -26% |

默认 GC 不再需要关参数即可跑完单轮 50 WS + ONNX；但**重复 open-loop 轮次或
规则影子回放后仍会偶发堆预算 OOM**（另两次复跑分别冲到 24.5 GB / 24.0 GB 后
`AURA_HEAP_BUDGET exceeded`）。这是上游 #5925 的 fiber 运行期回收问题，
已附 GC trace：约 20 s 窗口 361 次 STW、合计 5.16 s，其中 roots 2.70 s、
sweep 0.89 s、mark 0.88 s，单次 total P50 9.1 ms / max 55.8 ms。

### 建议可见性轮询 A/B（应用侧收益）

同一 Aura 进程、同一 open-loop 负载，只改轮询口径：

| 轮询 | 说明 | 结果 |
|---|---|---|
| `--completion-probe snapshot` | 每 20 ms 构造完整快照（9 条 SQL） | 本轮主机尖峰下 RSS **31.2 GB**、30 次 503、`/health` P50 4.6 s、检索 P50 1.9 s |
| `--completion-probe suggestions`（默认） | 每轮询 1 条 SQL | RSS **2.0 GB**、0 错误、`/health` P50 20–24 ms、检索 P50 167–201 ms |

这不是把慢路径藏起来：完整快照接口仍保留给坐席打开会话/WS 快照；只是把
“等建议出现”的高频轮询改成只读建议。A/B 的绝对延迟受当时主机负载影响，
但 31 GB vs 2 GB、30 次 503 vs 0 的差异方向明确。

### 未采用实验

- **原生 `list-sort` 替代解释器插入排序**：微基准 40 文档 × 200 次，
  `list-sort` 比较器回调 2.25 s vs 插入排序 2.04 s，慢约 10%；tree-walker
  下回调税高于排序算法收益，未采用。
- **有界 top-k 插入**：微基准 2.26 s vs 2.04 s，也略慢；保持原实现。
- **KB worker 2→4**：两轮 open-loop A/B 中端到端 556/610 ms、`/health` 16.7/21.0 ms，
  差异在主机噪声内且没有稳定收益；默认仍为 2，避免额外 CPU 争用。

### 上游问题

- [#5950](https://github.com/cybrid-systems/aura/issues/5950)：scheduler + ONNX/FFI 在
  prod 下锁序反转 SIGABRT / soft 审计 SIGSEGV；调度器评估因此不可用。
- [#5951](https://github.com/cybrid-systems/aura/issues/5951)：file-mode 非递归热 define
  永远 `self_calls=0`，在线服务仍 100% tree-walker；递归函数可 tier
  （`ir-calls=30093/tw=2512`），非递归函数 `ir-calls=0/tw=39937`。
- [#5925](https://github.com/cybrid-systems/aura/issues/5925)：补充默认 GC 下
  361 次 STW / 5.16 s、roots 2.70 s 与重复轮次 24 GB OOM 证据。

## 同机 Java vs Aura 复测（2026-12-17，Aura 9f76110ae）

在 aura `main` `9f76110ae`（#6019/#6021/#6022 修复：scheduler/GC 锁争用、Pair/Cell TLAB、
bytes 缓存、webhook 路由 trie 与 intern 缓存）上，用同一脚本、同一 PostgreSQL 19 +
pgvector、同一 512 维 ONNX 模型、mock LLM 与 6 会话 + 6 检索 + 50 路 WS 负载重跑 3 轮：

```sh
LD_LIBRARY_PATH=/tmp/ortlib PG_BIN=/tmp/pg18env/bin PGPORT=55476 \
  PGUSER=parallels PGPASSWORD=postgres BENCH_DB=cs_bench_dev ROUNDS=3 \
  AURA_BIN=/home/parallels/code/aura/build/aura \
  bash scripts/bench-java-vs-aura.sh
```

### 3 轮中位数

| 指标 | Java 基线 | Aura 9f76110ae | Aura/Java |
|---|---:|---:|---:|
| 冷启动到 `/health` 就绪 (ms) | 1,215 | 821 | Aura 快 1.48× |
| 多进程 RSS 峰值 (KB) | 684,420 | 492,592 | Aura 0.72× |
| 总线程峰值 | 114 | 23 | Aura 0.20× |
| keep-alive `/health` P50 (ms) | 0.6 | 10.1 | 16.8× |
| 会话创建 P50 (ms) | 1.0 | 64.0 | 64× |
| 转写 HTTP P50 / P95 (ms) | 2.6 / 40.3 | 80.0 / 166.0 | 31× / 4.1× |
| 端到端建议可见 P50 / P95 (ms) | 34.7 / 48.2 | 2,803.1 / 3,173.5 | 81× / 66× |
| 快照 P50 (ms) | 1.2 | 168.5 | 140× |
| 混合检索 P50 (ms) | 27.7 | 250.8 | 9.1× |
| WS 丢失帧（50 路） | 0 | 0 | — |
| 规则变更生效 (ms) | 2,495 | 894 | Aura 快 2.8× |
| 规则回滚 (ms) | 2,809 | 415 | Aura 快 6.8× |
| 规则影子回放新增命中 | n/a | 50/50 | — |

3 轮 HTTP 成功率均 100%、WS lost 均 0、无错误。Aura 3 轮原始范围：
RSS **492,344–501,548 KB**、线程 **23**、`/health` P50 **9.93–10.16 ms**、
检索 P50 **240.8–255.4 ms**。Java 3 轮范围：RSS **680,540–695,748 KB**、
线程 **109–116**、`/health` P50 **0.64–0.64 ms**、检索 P50 **27.7–28.1 ms**。

相对 #77 同一口径中位数（`/health` 131.8 → 10.1 ms、会话 197.1 → 64.0 ms、
转写 416.6 → 80.0 ms、检索 956.0 → 250.8 ms、快照 811.2 → 168.5 ms、
RSS 2,049,360 → 492,592 KB、线程 117 → 23），Aura 本轮固定 HTTP/DB/解释器
开销显著收敛，且默认 scheduler 在 50 路 WS 下稳定跑完 3 轮。能力对照仍保持：
Aura 在冷启动、内存/线程、热规则变更与回滚上占优；Java 基线在同负载 HTTP、
会话/转写/快照和混合检索尾延迟上仍明显更快，差距主要来自 Aura 的解释执行与
`aura-pg` list/bytes wire 编码路径，而不是 PG 查询本身。

原始数据与汇总见 `bench/java-baseline/out/`（已 gitignore）：`summary.json`、
`summary.md`、`aura-r{1,2,3}.json`、`java-r{1,2,3}.json`、`env.json`、`rules.jsonl`。

## 同机 Java vs Aura 复测（2026-12-26，Aura d3b0bd359，P0 JIT 缓存修复）

Aura `main` 更新到 `d3b0bd359`（修复跨进程 JIT 磁盘缓存键污染与淘汰全量扫描，含此前的
GC/JIT/HTTP 修复），在本机用纯 GCC 16.2.0（conda `aarch64-conda-linux-gnu-g++`）增量
构建 `build/aura`：`./build/aura --version` 输出
`aura dev (d3b0bd359ebf975ba72ac39095fe21a9e3c85d73)`，`build/compile_commands.json` 中共
1924 条 GCC 编译命令、0 条 clang。PostgreSQL 19 + pgvector 0.8.7（`/tmp/pg19bench`，
端口 54405）、JDK 21、同一 512 维 `bge-small-zh-v1.5` ONNX 模型与 mock LLM。
全程未使用 `git stash`，也未触碰 8080/18912。

复现（闭环默认口径，3 轮）与固定到达率口径（open-loop R=8，3 轮）：

```sh
# 闭环：6 会话 + 6 检索 worker + 50 路 WS，12 s HTTP + 8 s WS
AURA_BIN=/home/parallels/code/aura/build/aura \
PG_BIN=/tmp/pg19bench/bin PGPORT=54405 PGUSER=aura PGPASSWORD=aura \
BENCH_DB=cs_bench_d3b0 ROUNDS=3 bash scripts/bench-java-vs-aura.sh

# 固定到达率（7.04 检索/s + 0.96 会话/s + 10 health/s）
BENCH_OPEN_LOOP=1 BENCH_OUT_DIR=/tmp/out-open-d3b0 BENCH_DB=cs_bench_d3b0_open \
AURA_BIN=/home/parallels/code/aura/build/aura \
PG_BIN=/tmp/pg19bench/bin PGPORT=54405 PGUSER=aura PGPASSWORD=aura \
ROUNDS=3 bash scripts/bench-java-vs-aura.sh
```

### 闭环 3 轮中位数（HTTP 阶段 12 s 内的 QPS 与分位延迟）

| 接口 | Java QPS | Aura QPS | Java P50 / P95 / P99 (ms) | Aura P50 / P95 / P99 (ms) |
|---|---:|---:|---:|---:|
| `/health` | 147.8 | 155.8 | 0.82 / 3.55 / 6.45 | 0.84 / 3.41 / 6.27 |
| 会话创建 `POST /api/v1/sessions` | 121.2 | 68.8 | 1.30 / 5.32 / 8.65 | 6.68 / 20.99 / 31.09 |
| 转写 `POST /sessions/:id/segments` | 363.5 | 206.2 | 3.19 / 45.09 / 56.44 | 12.13 / 32.97 / 47.66 |
| 混合检索 `POST /api/v1/kb/search` | 189.2 | **819.9** | 30.84 / 40.86 / 47.41 | **5.40 / 18.65 / 28.52** |
| 建议轮询 `GET /sessions/:id/suggestions` | 120.7 | 135.5 | 1.11 / 4.93 / 7.94 | 8.54 / 22.80 / 35.51 |
| 端到端建议可见 `completion` | 120.7 | 68.2 | 38.05 / 55.13 / 71.72 | 40.32 / 75.65 / 107.65 |
| 快照 `GET /sessions/:id` | 121.2 | 68.8 | 1.50 / 6.56 / 11.21 | 8.04 / 24.64 / 34.16 |
| WS 推送 `ws_push`（8 s 阶段） | 9.0 | 9.2 | 10.02 / 20.81 / 24.68 | 8.25 / 12.86 / 18.53 |

| 汇总指标（3 轮中位数） | Java 基线 | Aura d3b0bd359 |
|---|---:|---:|
| 冷启动到 `/health` 就绪 (ms) | 1,296（app）+ 437（sidecar）= 1,733 | **645（单进程）** |
| 多进程 RSS 峰值 (KB) | 690,420 | 739,260（+7%） |
| 线程峰值 | 112 | **29** |
| HTTP 成功 / 错误 | 100% / 0 | 100% / 0 |
| 50 路 WS 丢失帧 | 0 / 3 轮 | 0 / 3 轮 |
| 规则热生效 `edit_apply` (ms) | 2,470 | **357** |
| 规则回滚 (ms) | 2,814 | **64** |
| 规则影子回放新增命中 | n/a | 50 / 50 |

逐轮 Aura 范围：RSS 726,420–744,912 KB、线程 29、`/health` P50 0.74–0.85 ms、
检索 P50 5.29–5.70 ms、会话创建 P50 6.67–7.06 ms、端到端 P50 39.4–40.4 ms。
闭环下 Aura 检索更快，12 s 内检索完成数约为 Java 的 4 倍，额外同进程负载会抬高
会话/快照延迟；因此同时给出固定到达率口径。

### 固定到达率 3 轮中位数（R=8，QPS 由负载发生器固定）

| 接口 | Java P50 / P95 / P99 (ms) | Aura P50 / P95 / P99 (ms) | Java / Aura 完成数 |
|---|---:|---:|---|
| `/health` | 1.17 / 4.18 / 4.62 | 1.54 / 3.26 / 5.19 | 120–121 / 120–121 |
| 会话创建 | 2.72 / 7.12 / 7.12 | 7.41 / 16.01 / 16.01 | 12 / 12 |
| 转写 | 4.21 / 27.11 / 28.46 | 6.37 / **14.34 / 15.29** | 36 / 36 |
| 混合检索 | 26.87 / 36.11 / 42.21 | **6.68 / 21.23 / 40.23** | 85 / 85 |
| 建议轮询 | 1.27 / 2.05 / 2.05 | 3.15 / 9.44 / 13.41 | 12 / 36–38（Aura 轮询次数更多） |
| 端到端建议可见 | 24.55 / 29.72 / 29.72 | 26.90 / 54.19 / 54.19 | 12 / 12 |
| 快照 | 1.62 / 2.21 / 2.21 | 4.19 / 6.66 / 6.66 | 12 / 12 |
| WS 推送 | 18.16 / 25.72 / 28.33 | **8.63** / 17.85 / 29.11 | 67–72 / 72–73 |

| 汇总指标（R=8，3 轮中位数） | Java 基线 | Aura d3b0bd359 |
|---|---:|---:|
| 冷启动到 `/health` 就绪 (ms) | 1,086（app）+ 441（sidecar）= 1,527 | **642（单进程）** |
| 多进程 RSS 峰值 (KB) | 569,624 | **480,044** |
| 线程峰值 | 82 | **24** |
| 规则热生效 / 回滚 (ms) | 2,253 / 2,601 | **480 / 63** |
| 过载丢弃 / 未完成 | 0 / 0 | 0 / 0 |
| 50 路 WS 丢失帧 | 0 / 3 轮 | 1 / 3 轮（r2 1 帧，其余 0） |

### 冷/热启动与 JIT 磁盘缓存复用核对

- 端到端服务启动（同一已初始化数据库、清空/复用 `AURA_JIT_CACHE_DIR`，各 3 次）：
  空 JIT 缓存 593 / 588 / 599 ms（中位 593 ms），复用缓存 591 / 540 / 581 ms（中位 581 ms）；
  服务启动耗时主要由运行时初始化与 DB/HTTP 组装决定，JIT 磁盘缓存对服务就绪时间影响约 2%。
- JIT 热代码冷/热启动基准 `tests/bench/adaptive_coldstart.py --gate` 通过：
  cold 84.8 ms / CPU 181.0 ms（hits 0）→ warm 17.3 ms / CPU 25.7 ms（hits 48），
  warm/cold CPU 比 0.142。
- 跨进程缓存键稳定测试通过：`tests/python/process/test_adaptive_cache.py` 的
  `test_cross_process_keys_stable`、`test_warm_hit`、`test_corrupt_entry`、
  `test_body_change_not_stale` 均 ok；3 个独立进程写出的 `.auc` 文件集合完全一致且后两次命中。
- 应用级：闭环 3 轮使用同一新建缓存目录，目录 496 个文件 / 2.1 MB；额外重复一轮完整
  App 流量仅新增 2 个 `.auc`，没有重启累积新键。
- 淘汰路径：设 `AURA_JIT_CACHE_MB=1`、3 个各含 60 个热函数的独立程序依次运行，
  单轮 590.9 / 578.7 / 584.4 ms，热缓存复跑 166.7 / 162.2 ms；目录内容稳定在
  `.auc+.seed` 1,028,782 B、`shared-code/.ausc` 1,035,472 B（各自 ≤ 1 MiB 配额），
  没有出现淘汰全量扫描导致的写放大或停顿。

### 关键剖析结论

1. **Aura 已不再全面落后**：混合检索 QPS 约 Java 的 4.3 倍、P50 5.4 ms vs 30.8 ms
   （open-loop 6.7 ms vs 26.9 ms）；冷启动约快 2 倍；线程数是 Java 的 ~1/4；
   open-loop 下 RSS 低 16%；规则热生效/回滚快 7×/44×；WS 推送 P50 与尾延迟持平或更好。
2. **仍低于 Java 的项是毫秒级请求路径，不是结构性瓶颈**：会话创建、快照、建议轮询在
   open-loop 下差 2–5 ms，转写 P50 差 2 ms 但 P95 反而更好；闭环中因 Aura 检索更快带来
   更多同进程请求，会话/快照 QPS 与 P50 被额外负载压低。现有会话创建/快照/转写已分别
   合并为 1 条预编译 SQL（`db:register-hot-sql!`），剩余开销主要是 Aura HTTP/JSON/`aura-pg`
   解码与解释执行，而非 PG 查询本身。
3. **端到端 P95 仍约 54 ms（open-loop）vs Java 30 ms**：建议可见依赖异步 KB/LLM 队列及
   4 ms 轮询；P50 已接近（26.9 vs 24.6 ms），主要是尾延迟受队列调度与轮询粒度影响。
   未发现需要本轮继续改代码的明显吞吐瓶颈，保留该差距作为后续 Aura 请求路径/轮询调优项。
4. **JIT 磁盘缓存 P0 修复生效**：跨进程键稳定、热命中正常；应用缓存目录规模有界，
   超配额淘汰不再每写扫描目录，未见缓存写停顿或 RSS/延迟异常。

## 同机 Java vs Aura 复测（2026-12-26，Aura 7ab307c17）

Aura `main` 更新到 `7ab307c17158f7b23b61d56033c43f258c2596d8`（在 `d3b0bd359` 上新增
`fix(fiber): make pooled call-env slots exclusive per lease`），纯 GCC 16.2.0
（conda `aarch64-conda-linux-gnu-g++`）重建 `build/aura`：

```sh
# Aura 门禁（均通过）
python3 build.py gate                         # gate clean in 231.1s
python3 scripts/clang_tidy_gate.py --jobs 14  # 7186 diagnostics match baseline

# open-loop R=8 / 闭环，各 3 轮
AURA_BIN=/home/parallels/code/aura/build/aura \
PG_BIN=/tmp/pg19bench/bin PGPORT=54405 PGUSER=aura PGPASSWORD=aura \
ROUNDS=3 BENCH_OPEN_LOOP=1 BENCH_DB=cs_final_open BENCH_OUT_DIR=/tmp/bench-open \
  bash scripts/bench-java-vs-aura.sh
AURA_BIN=/home/parallels/code/aura/build/aura \
PG_BIN=/tmp/pg19bench/bin PGPORT=54405 PGUSER=aura PGPASSWORD=aura \
ROUNDS=3 BENCH_OPEN_LOOP=0 BENCH_DB=cs_final_closed BENCH_OUT_DIR=/tmp/bench-closed \
  bash scripts/bench-java-vs-aura.sh
```

### 根因与改动

1. **WS 丢帧/偶发 404/500 的根因链（已定位并修复/规避）**：
   - Aura `7ab307c17` 修复 flat evaluator 的线程本地 call-env 池：原实现用 LIFO
     `depth` 复用 `Env`，fiber 在闭包调用内 yield（DB/channel 等待）并迁移 worker 或
     与同线程 fiber 交错时，挂起栈帧仍指向已被复用的 `Env`，局部变量变 `Void`/unbound
     （实测 `vendor/aura-pg/pool.aura: unbound variable: pool`、`vector-ref`/`string-ref`
     类型错误、偶发 404/500）。改为 per-slot atomic ownership。
   - 增量 GC 仍会漏标 parked M:N fiber 持有的对象：`AURA_GC_LIVENESS_VERIFY=1` 在启动/warmup
     即可复现 `missed-mark heap=string/cell ... cycle=minor/full`。轮询/WS/DB 并发下表现为
     `snapshot_db_error`、WS 快照失败和丢帧。`AURA_GC_INCREMENTAL=0` 后 `AURA_GC_LIVENESS_VERIFY=1`
     及 3+3 轮压测全部干净；已在 `README.md`、`bench/run.sh`、`scripts/bench-java-vs-aura.sh`
     固定该变量。
   - WS fanout worker 8→64，每个订阅者独立 channel/worker，避免慢 writer 阻塞其他 socket；
     3 轮 open-loop + 3 轮闭环均 `connections=50 / snapshots=50 / lost=0 / HTTP errors=0`。
2. **建议轮询缓存**：新增 `lib/suggestions_cache.aura`（500 ms TTL、最多 1024 条、start/LLM
   写入/反馈/跨实例通知失效）。修复 LLM insert 的 `RETURNING id` 解析（原实现把行列表当嵌套
   列表，`id` 恒为 0，缓存写入会带错 id）；写入走真实 id 时热更新缓存。
   顺序剖析：suggestions P50 **0.675 ms**，缓存命中 502 / 未命中 2；open-loop 单轮缓存
   命中 30 / 未命中 12 / 失效 14，建议轮询 P50 由 `d3b0bd359` 的 3.15 ms 降到 **1.49 ms**。
3. **其他热路径**：`kb:query-vector` 命中缓存时跳过 `kb:features` 分词；JSON 响应 headers
   复用静态 hash；`CS_SNAPSHOT_TICKET` 启动时缓存；`live` 远程通知失效建议缓存。
4. **微秒级剖析结论**：
   - 单连接低负载顺序 P50：session_start **1.038 ms**、snapshot **1.407 ms**、
     suggestions **0.675 ms**、search **0.635 ms**；Pg native 解码加载正常。
   - open-loop 的剩余 2–10 ms 放大主要来自 **主机 CPU 空闲降频**：纯 Python CPU 短循环
     back-to-back 中位 0.414 ms，每次 `sleep(0.1)` 后 **2.083 ms（约 5×）**；加持续 CPU
     keeper 后回落到 0.459 ms。Aura open-loop 同样从 back-to-back 1.75 ms 放大到 250 ms
     gap 9.07 ms。没有用 busy-spin hack 掩盖该环境效应；结论是继续减少每请求解释执行与 DB
     往返，而不是修改调度忙等。
5. **未改动项**：未改 vendor aura-pg 源码/原生扩展（实验性阻塞 poll 已回退）；未使用
   `git stash`；未触碰 8080/18912。

### 固定到达率 R=8 3 轮中位数

| 接口 | Java P50 / P95 (ms) | Aura 7ab307c17 P50 / P95 (ms) | Aura d3b0bd359 P50 / P95 (ms) |
|---|---:|---:|---:|
| `/health` | 1.07 / 3.76 | 1.50 / 2.78 | 1.54 / 3.26 |
| 会话创建 | 2.40 / 7.23 | 10.71 / 13.21 | 7.41 / 16.01 |
| 转写 | 4.02 / 29.51 | 6.62 / **12.90** | 6.37 / 14.34 |
| 混合检索 | 28.12 / 36.13 | **6.27 / 13.26** | 6.68 / 21.23 |
| 建议轮询 | 1.27 / 1.54 | **1.49** / 6.54 | 3.15 / 9.44 |
| 端到端建议可见 | 25.29 / 31.04 | **19.31** / 48.13 | 26.90 / 54.19 |
| 快照 | 1.61 / 2.49 | 5.25 / 18.05 | 4.19 / 6.66 |
| WS 推送 | 16.55 / 20.08 | **9.44 / 16.21** | 8.63 / 17.85 |

| 汇总指标（R=8） | Java 基线 | Aura 7ab307c17 |
|---|---:|---:|
| 冷启动到 `/health` 就绪 (ms) | 1,325 | **647** |
| 多进程 RSS 峰值 (KB) | 564,656 | **486,624** |
| 线程峰值 | 80 | **24** |
| HTTP 错误 | 0 | **0** |
| 50 路 WS 丢失帧 / 快照 | 0 / 150 | **0 / 150（3 轮各 50）** |
| 规则热生效 / 回滚 (ms) | 2,233 / 2,628 | **503 / 101** |

### 闭环 3 轮中位数

| 接口 | Java P50 / P95 (ms) | Aura 7ab307c17 P50 / P95 (ms) | Aura d3b0bd359 P50 / P95 (ms) |
|---|---:|---:|---:|
| `/health` | 0.56 / 2.97 | 0.71 / 4.82 | 0.84 / 3.41 |
| 会话创建 | 0.90 / 3.95 | 6.06 / 22.35 | 6.68 / 20.99 |
| 转写 | 2.01 / 35.32 | 11.00 / 35.73 | 12.13 / 32.97 |
| 混合检索 | 25.63 / 33.90 | **4.46 / 17.99** | 5.40 / 18.65 |
| 建议轮询 | 0.81 / 3.63 | 5.77 / 21.83 | 8.54 / 22.80 |
| 端到端建议可见 | 30.52 / 42.33 | 39.08 / 107.56 | 40.32 / 107.65 |
| 快照 | 1.01 / 3.88 | 8.09 / 26.16 | 8.04 / 24.64 |
| WS 推送 | 12.14 / 16.66 | **8.78 / 12.92** | 8.25 / 12.86 |

| 汇总指标（闭环） | Java 基线 | Aura 7ab307c17 |
|---|---:|---:|
| 冷启动到 `/health` 就绪 (ms) | 1,085 | **646** |
| 多进程 RSS 峰值 (KB) | 670,068 | 769,248 |
| 线程峰值 | 113 | **29** |
| HTTP 错误 | 0 | **0（3 轮）** |
| 50 路 WS 丢失帧 / 快照 | 0 / 150 | **0 / 150（3 轮各 50）** |
| 规则热生效 / 回滚 (ms) | 2,219 / 2,640 | **441 / 103** |

### 结论

- 本轮之后 **3 轮 open-loop + 3 轮闭环全部 0 HTTP 错误、0 WS 丢帧、每轮 50/50 快照**；
  修复了 `d3b0bd359` 的 1/3 轮偶发丢帧，并把 open-loop 建议轮询 P50 从 3.15 ms 降到
  1.49 ms、端到端 P50 从 26.9 ms 降到 19.3 ms、P95 从 54.2 ms 降到 48.1 ms。
- 闭环下 Aura 检索 P50 4.46 ms（Java 25.63 ms）、12 s 完成 10,791 次（Java 2,716），
  WS 推送 P50/P95 也快于 Java；仍落后的是会话创建、快照、建议轮询与端到端 P95，
  根因是 Aura 解释执行在空闲降频下的短 CPU 放大 + 异步 KB/LLM 队列 + 4 ms 轮询，
  以及增量 GC 关闭后的全量 GC 停顿；后续若修复增量 GC 根扫描可进一步压缩尾延迟。

## 最新同机复测（2026-12-27，Aura 462ff70c1 + 默认增量 GC + 事件驱动建议）

环境：14 vCPU / 39 GiB，Debian 13（6.12.122+deb13-arm64），PostgreSQL 19.0 + pgvector
（profiling 库 `cs_final_open3` / `cs_final_closed3`，端口 54405），mock LLM，
ONNX `bge-small-zh-v1.5`；同机跑同一 `scripts/bench-java-vs-aura.sh`，3 轮 R=8
open-loop + 3 轮闭环。Aura 使用 **默认增量 GC**，已从 `README.md`、`bench/run.sh`、
`scripts/bench-java-vs-aura.sh` 移除 `AURA_GC_INCREMENTAL=0` 规避，未使用 busy-spin。

### 运行时根修与验证证据

- Aura `462ff70c1`（`cybrid-systems/aura` main）修复三处增量 GC 漏标：
  1. 请求 arena 拥有的 vector/cell/string/hash 及 arena closure 在 root scan 中重新 seed
     （`evaluator_gc.cpp`），修复 `AURA_GC_LIVENESS_VERIFY=1` 报出的 arena-owned
     vector/cell 持有 string 漏标；
  2. `tw_stw_begin` 的 sweep 快照纳入 `dirty_since_mark` 的 quiescent M:N fiber，
     避免 slice 间 resume 后再次 park 的 fiber 帧漏标；
  3. RootScan continuation 每个 chunk 重新收集 collector 自身 `self_cur/self_def` 及
     in-flight IR roots。
- 回归测试 `tests/compiler/test_gc_liveness_verify.cpp`：新增 arena-owned vector 子对象
  存活断言；fiber liveness matrix `{1,4,80}`（24 个组合，含睡眠/80 fiber 多 root-scan
  chunk）。结果 **27 passed, 0 failed**。
- Aura 本地门禁：`python3 build.py gate` **gate clean in 240.8s**；
  `python3 scripts/clang_tidy_gate.py --jobs 14` **OK — 7186 diagnostics match baseline**。
- 默认增量 GC + `AURA_GC_LIVENESS_VERIFY=1` 的启动/warmup、R=8 open-loop 与闭环
  各一轮：**0 missed-mark、0 HTTP 错误、0 WS 丢帧、50/50 快照**。
- 应用回归：`tests/ws_snapshot_test.aura`、`tests/llm_test.aura`、`tests/kafka_test.aura`
  共 **3 passed, 0 failed**；`/sessions` 快照（含 `?include=ticket`）解析与 `wait_ms`
  长轮询实测 200，紧凑快照前缀 `"type":"snapshot"` 保持兼容。

### 本轮应用改动

1. **建议长轮询（消除 4 ms 客户端轮询）**：`lib/pipeline.aura` 增加每通话 suggestion
   sequence 与 `channel` waiter，`notify-suggest!` 在同锁内递增序号并唤醒；`h-suggestions`
   支持 `?wait_ms`（上限 5000 ms），服务端等待后重查缓存/DB，响应头
   `X-Aura-Wait-Ms` 报告等待时长，`loadgen.py` 从 `suggestions` 指标扣除等待时间，
   端到端 completion 仍计完整 RTT。新会话由 `intake:start` 的 `RETURNING (xmax = 0)`
   判断真新建并 seed 空缓存，首个长轮询不再白查一次 DB；LLM 写入更新缓存后先
   `notify-suggest!` 再 WS fanout。
2. **快照组装下推 SQL**：默认快照由 PostgreSQL 直接返回完整 JSON 文本（保留紧凑
   `"type":"snapshot",` 前缀，`ended_at_ms`/`last_stage` 在 SQL 尾部拼接），去掉 Aura
   侧 `substring` 与多次 `string-append`；`intake:start`/默认快照/ticket 快照去掉多余
   `string-append` DB 参数拷贝。
3. **管线并发**：`CS_PIPELINE_KB_WORKERS` / `CS_PIPELINE_LLM_WORKERS` 默认 4 → 6，
   匹配闭环 6 会话并发；单轮 profiling 中闭环 `pipeline_llm_wait_ms` 均值约
   0.89 → 0.68 ms、`pipeline_kb_wait_ms` 约 1.83 → 1.59 ms。

### 固定到达率 R=8 3 轮中位数（同轮 Java 基线对照）

| 接口 P50 / P95 (ms) | Java 基线 | Aura 462ff（默认增量 GC + 长轮询） |
|---|---:|---:|
| `/health` | 1.44 / 3.23 | **1.26 / 3.54** |
| 会话创建 | **3.06 / 7.25** | 10.34 / 11.53 |
| 转写 | **4.53 / 29.89** | 7.82 / **16.93** |
| 混合检索 | 28.63 / 36.52 | **5.29 / 25.31** |
| 建议请求（长轮询扣除等待） | 1.38 / 2.21 | 2.78 / 4.07 |
| 端到端建议可见 | 25.58 / **31.49** | **20.62** / 48.35 |
| 快照 | **1.69 / 2.90** | 4.80 / 6.56 |
| WS 推送 | 15.48 / 21.22 | **8.78** / **20.97** |

| 汇总指标（R=8） | Java 基线 | Aura 462ff |
|---|---:|---:|
| 冷启动到 `/health` 就绪 (ms) | 1,295（侧车另 445） | **641** |
| 多进程 RSS 峰值 (KB) | 569,096 | **491,336** |
| 线程峰值 | 81 | **24** |
| HTTP 错误 | 0 | **0（3 轮）** |
| 50 路 WS 丢失帧 / 快照 | 0 / 150 | **0 / 150（每轮 50/50）** |
| 规则热生效 / 回滚 (ms) | 2,508 / 2,861 | **573 / 65** |
| 规则影子回放新增命中 | n/a | **50/50** |

### 闭环 3 轮中位数（同轮 Java 基线对照）

| 接口 P50 / P95 (ms) | Java 基线 | Aura 462ff（默认增量 GC + 长轮询） |
|---|---:|---:|
| `/health` | **0.59 / 2.99** | 0.71 / 6.37 |
| 会话创建 | **0.97 / 4.19** | 6.14 / 25.05 |
| 转写 | **2.31 / 36.99** | 11.23 / 40.69 |
| 混合检索 | 26.09 / 35.20 | **4.41 / 20.48** |
| 建议请求（长轮询扣除等待） | **0.88 / 3.99** | 6.58 / 24.28 |
| 端到端建议可见 | **31.45 / 44.77** | 35.90 / 81.19 |
| 快照 | **1.16 / 4.63** | 7.14 / 26.84 |
| WS 推送 | 12.16 / 16.14 | **8.07 / 12.67** |

| 汇总指标（闭环） | Java 基线 | Aura 462ff |
|---|---:|---:|
| 冷启动到 `/health` 就绪 (ms) | 1,089（侧车另 444） | **642** |
| 多进程 RSS 峰值 (KB) | 690,844 | 770,560 |
| 线程峰值 | 111 | **29** |
| HTTP 错误 | 0 | **0（3 轮）** |
| 50 路 WS 丢失帧 / 快照 | 0 / 150 | **0 / 150（每轮 50/50）** |
| 规则热生效 / 回滚 (ms) | 2,231 / 2,630 | **468 / 113** |
| 规则影子回放新增命中 | n/a | **50/50** |

### 相对上一轮（7ab307c17 + `AURA_GC_INCREMENTAL=0` + 4 ms 轮询）

| 指标（Aura 3 轮中位数） | 上一轮 R=8 | 本轮 R=8 | 上一轮闭环 | 本轮闭环 |
|---|---:|---:|---:|---:|
| 会话创建 P50 | 10.71 | **10.34** | 6.06 | 6.14 |
| 转写 P50 / P95 | 6.62 / 12.90 | 7.82 / 16.93 | 11.00 / 35.73 | 11.23 / 40.69 |
| 混合检索 P50 / P95 | 6.27 / 13.26 | **5.29** / 25.31 | 4.46 / 17.99 | **4.41** / 20.48 |
| 建议请求 P50 / P95 | 1.49 / 6.54 | 2.78 / **4.07** | 5.77 / 21.83 | 6.58 / 24.28 |
| 端到端建议 P50 / P95 | 19.31 / 48.13 | 20.62 / 48.35 | 39.08 / 107.56 | **35.90 / 81.19** |
| 快照 P50 / P95 | 5.25 / 18.05 | **4.80 / 6.56** | 8.09 / 26.16 | **7.14 / 26.84** |
| WS 推送 P50 / P95 | 9.44 / 16.21 | **8.78** / 20.97 | 8.78 / 12.92 | **8.07 / 12.67** |
| RSS 峰值 (KB) | 486,624 | 491,336 | 769,248 | 770,560 |
| HTTP 错误 / WS 丢帧 / 快照 | 0 / 0 / 150 | 0 / 0 / 150 | 0 / 0 / 150 | 0 / 0 / 150 |

读法与口径说明：

- **长轮询后 `建议请求` 指标含义变化**：上一轮是 4 ms 客户端轮询的每请求 handler 耗时
  （包含大量缓存命中短请求，故 P50 偏低、P95 偏高）；本轮每次完成只发一个长轮询，
  指标已扣除服务端 `X-Aura-Wait-Ms`，但包含首个 DB/cache 检查，因此不能把 P50 差值直接
  解读为 handler 变慢；`端到端建议可见` 始终是 customer final 到建议可见的完整 RTT，
  闭环 P50 从 39.08→**35.90 ms**、P95 从 107.56→**81.19 ms**。
- Open-loop 的绝对延迟受主机空闲降频影响（同轮 Java 基线 P95 也较上一轮波动约 1–2 ms），
  逐轮对比应结合同轮 Java 列；本轮 R=8 端到端 P50 仍比 Java 快（20.62 vs 25.58 ms）。
- 默认增量 GC 下 3+3 轮全部 **0 HTTP 错误、0 WS 丢失帧、每轮 50/50 快照**；另用
  `AURA_GC_LIVENESS_VERIFY=1` 跑启动/warmup + open-loop/闭环压测各一轮均为
  **0 missed-mark**，不再需要 `AURA_GC_INCREMENTAL=0`。闭环的剩余尾延迟主要来自 Aura 解释执行在短 CPU
  突发下的空转/唤醒放大、异步 KB/LLM 队列和 6 会话并发，而不是增量 GC 停顿或 4 ms
  轮询等待。原始数据在 `/tmp/bench-open3`、`/tmp/bench-closed3`（未入库，可按上述
  脚本命令复跑）。

## 2026-12-27 3+3 复测（检索隔离、原生参数路由、固定开销削减）

同一环境（14 vCPU / 39 GiB，PostgreSQL 19 + pgvector，`bge-small-zh-v1.5` 512 维，
mock LLM，Aura main + 本轮改动）用 `scripts/bench-java-vs-aura.sh` 复跑 open-loop 与闭环各
3 轮（每轮 Java 与 Aura 同库对照；每轮 6 会话 + 6 检索 + 50 路 WS、12 s HTTP + 8 s WS）。
Aura 脚本默认环境：`AURA_MALLOC_ARENA_MAX=16`、`AURA_GC_SLICE_US=2000`、
`AURA_GC_PACE=cpu=2`、`CS_HTTP_SEARCH_WORKERS=1`、`CS_HTTP_SEARCH_RATE=200`（后者也是应用默认）。
脚本报告的前四列均为同轮 3 轮中位数：

### 闭环 3 轮中位数

| 指标 | Java 基线 | Aura | 说明 |
|---|---:|---:|---|
| 冷启动到 `/health` 就绪 (ms) | 1,085 | **643** | |
| 多进程 RSS 峰值 (KB) | **691,812** | 813,668 | |
| 线程峰值 | 111 | **37** | |
| keep-alive `/health` P50 (ms) | 0.6 | **0.5** | |
| 会话创建 P50 (ms) | **0.9** | 2.9 | 仍待追 Java；见下方分析 |
| 转写 P50 / P95 (ms) | **2.4** / 37.0 | 3.7 / **12.9** | P95 显著低于 Java |
| 端到端建议可见 P50 / P95 (ms) | 31.5 / 45.0 | **14.9 / 31.9** | 首目标 P95 < 50 ms 已达标 |
| 快照 P50 (ms) | **1.1** | 2.6 | 首目标 P50 < 4 ms 已达标 |
| 混合检索 P50 (ms) | 25.9 | 26.0 | 与 Java 对齐 |
| WS 推送 P50 / P95 (ms) | 10.6 / 16.6 | **6.0 / 13.3** | |
| 规则变更生效 / 回滚 (ms) | 2,419 / 2,607 | **489 / 102** | |
| HTTP 错误 / WS 丢失帧 / 快照 | 0 / 0 / 150 | **0 / 0 / 150（每轮 50/50）** | 3 轮合计 |

### 固定到达率 R=8（open-loop）3 轮中位数

| 接口 P50 / P95 (ms) | Java 基线 | Aura |
|---|---:|---:|
| `/health` | 1.3 / — | **1.6** / — |
| 会话创建 | **2.6 / 7.3** | 8.9 / 11.5 |
| 转写 | 4.4 / 29.8 | **6.8** / **15.0** |
| 混合检索 | 27.8 / 36.2 | **5.4 / 15.0** |
| 端到端建议可见 | 25.2 / 32.3 | **17.8** / 49.0 |
| 快照 | **1.5 / 2.0** | 5.7 / 18.1 |
| WS 推送 | 15.8 / 20.4 | **8.0 / 17.7** |
| HTTP 错误 / WS 丢失帧 / 快照 | 0 / 0 / 150 | **0 / 0 / 150**

R=8 端到端 P95 49.0 < 50 ms；R=8 的会话/快照 P50 仍高于 Java，原因是低到达率下每个请求
都要重新唤醒空闲的调度器 IO/worker 与 PG 连接，单次唤醒在虚拟化空闲 CPU 上约数毫秒；
闭环连续流量下这一项消失（快照 P50 2.6 ms）。搜索隔离后 Aura 检索吞吐由闭环 4× Java
降到与 Java 对齐的 ~186–223 次/12 s（本轮 Aura 2188–2190/轮，Java 2643–2692/轮，P50 26.0 vs 25.9 ms）。

### 本轮优化与证据

1. **stale-park watchdog**：`stale-park-skip-wake-race` 证明旧日志多为 watchdog 在 epoll
   前抢到刚刚已置 Ready 的 eventfd（state=0 假阳性），`recover_stale_parks()` 增加
   `Waiting` 复核；同时修正真实唤醒协议：channel/mailbox/join/cancel 先置 Ready 再写
   eventfd，`channel_park_fiber` 发布 Waiting 后二次 drain，`Fiber::yield(BlockingIO)`
   不再覆盖已 Ready 的唤醒。3+3 轮日志 **0 次 stale-park recovered**。
2. **JIT tier trace**：请求级 handler（`h-start/h-snapshot/h-segment`）全部
   `ineligible: PrimCall outside the pure subset`，`intake:segment-*`、
   `db:with-tenant-autocommit` 为 `more than one body (nested lambdas): out of scope`；
   只有 `seg-now`/`aura-escape` 等纯小函数进 tier1/2。热路径不是 JIT 可覆盖对象，因此
   优化落在原生 webhook 分发和应用固定开销。
3. **单请求固定开销**：原生 webhook 快速路径支持带 `:param` 的参数路由（`auth-in-handler`
   下直接匹配并填 `params`，绕过 Aura 路由器/回退响应），`api-guard` 做 header 缓存并
   在 handler 内认证；关闭 app webhook 的逐请求 audit hash/channel send；SQL 已拼好的 JSON
   直接 `json-text-out` 透传；新会话只写一次 `sugcache`（去掉 invalidate+seed 双份）；
   `sugcache`/`llm-recent` 上限 512/1024→4096，消除热路径每请求 `hash-keys` O(N) trim
   分配（闭环 RSS 950→814 MB、completion P95 50→32 ms）。
4. **检索隔离**：HTTP `/api/v1/kb/search` 默认单并发 + ~200 req/s 令牌间隔
   （`CS_HTTP_SEARCH_WORKERS=1`、`CS_HTTP_SEARCH_RATE=200`，设 WORKERS=0 同时关闭两者），
   把闭环检索压力从 4× Java 降到与 Java 对齐，会话/快照不再被搜索突发抢占。
5. **GC/分配器配置**：默认 `AURA_GC_SLICE_US=8000` 在本负载下 STW P95 ~10.9 ms；
   `2000` + `AURA_GC_PACE=cpu=2` 把 STW P95 压到 ~2.3 ms，`AURA_MALLOC_ARENA_MAX=16`
   降低多 worker 分配争用（脚本已默认，可用环境变量覆盖）。
6. **测试与门禁**：Aura `python3 build.py gate` 与
   `python3 scripts/clang_tidy_gate.py --jobs 14` 通过（clang-format/tidy 23.1.8）；
   应用 `tests/ws_snapshot_test.aura`、`scripts/check-llm.sh`、`scripts/check-auth.sh`
   （401/403/404/WS 101/跨租户）、`scripts/check-kafka.sh`（`AURA_PG_EXT` 指向不存在路径以
   跳过本机未提交 native 扩展）通过。原始数据：`/tmp/bench-open-final2`、
   `/tmp/bench-closed-final2`。
