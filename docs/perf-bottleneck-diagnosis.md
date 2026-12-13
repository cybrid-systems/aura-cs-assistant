# 并发压测瓶颈定位与归因（#76）

日期：2026-12-13。基线提交 `1c6c29b`，运行时 `aura nightly 56273bf`，PostgreSQL 19 + pgvector，
`bge-small-zh-v1.5`（512 维，`CS_EMBED_MAX_LEN=64`，`CS_EMBED_THREADS=2`），离线 mock LLM。
所有实验使用临时 PG（`127.0.0.1:55476`）、临时应用端口（`18476`）、运行时指标端口（`19476`）和临时
mock LLM（`19555`）；未触碰 `dev:1` soak（`18912`）和 `8080`，未使用 `git stash`。

## 0. 结论（先看这里）

| 现象 | 直接归因 | 归属 |
|---|---|---|
| 6 并发检索 P50 3.3–3.9 s | 请求线程内 CPU：BM25 1.3–2.0 s（约 60%），文档加载 0.2–0.33 s，pgvector 参数文本编码 0.46–0.74 s；ONNX 嵌入仅 0.03 s；PG 执行 <0.2 ms/语句 | 应用层为主 |
| 满载 `/health` P50 97–120 ms | `api-guard` 自身仅 1.2–1.9 ms，不查库；延迟来自 CPU 饱和 + GC STW + WebSocket 线程膨胀，不是 PG 连接池 | 应用 CPU/分配 + Aura 运行时 |
| 会话创建 0.83–1.0 s、转写 280 ms | 同步 `ticket:refresh!` 占会话创建 45–742 ms（负载高时 768–1008 ms）；检索负载再把转写从 211 ms 推高到 379 ms | 应用层 |
| 端到端建议 6.83 s | KB 队列等待 3.37 s + KB 阶段 4.01 s（ticket 0.87 + 检索 3.14）+ LLM 0.30 s + 快照轮询/序列化 0.86 s | 应用层为主 |
| RSS 964 MB | `#74` 的采样器在 WS 阶段前就停止（`bench/java-baseline/loadgen.py:373`）。HTTP 阶段峰值 0.94–1.02 GB、30 线程；50 路 WS 阶段真实峰值 1.44–1.56 GB、116–125 线程 | 指标口径 + Aura 线程后端 |
| 6 并发吞吐反而下降 | 1 并发约 5.6 req/s，6 并发约 2.6 req/s；每个检索消耗数百毫秒 CPU，6 路互相挤占并触发更多 GC | 应用层 + GC |

一句话：**瓶颈不在 ONNX、不在 PG 查询、也不在连接池；在 `aura run` 的单进程请求线程里反复做
BM25/文档加载/向量文本编码/工单刷新，加上 GC STW 20%–40% 与 WS 线程膨胀。**

## 1. 实验方法与口径

- 应用与 `#74` 完全相同的启动方式：`aura run --preset prod --grant mutate:rebind,network,ffi`，
  `CS_PIPELINE_KB_WORKERS=2`、`CS_PIPELINE_LLM_WORKERS=4`、连接池 16。
- 新增了低开销分段指标（`lib/metrics.aura` 注册，`metrics:observe!` 记录 count/sum）：
  - 请求：`http_guard_ms`
  - 检索：`kb_search_embed_ms`、`kb_search_db_ms`，以及 `kb_rank_load_ms`、`kb_rank_bm25_ms`、
    `kb_rank_vec_ms`、`kb_rank_fuse_ms`、`kb_rank_feedback_ms`
  - 管线：`pipeline_kb_wait_ms`、`pipeline_kb_search_ms`、`pipeline_ticket_ms`、
    `pipeline_llm_wait_ms`、`pipeline_llm_recent_ms`
  - DB/会话：`db_conn_wait_ms`、`db_txn_ms`、`intake_ticket_ms`、`snapshot_live_ms`
- 运行时指标经 `AURA_HTTP_PORT=19476` 的 `/metrics` 抓取（GC、alloc、fiber-block）；
  `AURA_GC_TRACE=/tmp/cs76/out/gc.jsonl` 记录逐次 STW。
- RSS 用独立的 250 ms 采样器读 `/proc/<pid>/statm`、`/proc/<pid>/smaps_rollup`；峰值时刻再抓完整
  `/proc/<pid>/smaps`。不用 `VmHWM`（该机器上 exec 后仍会继承父进程高水位，见 §5）。
- 全量负载沿用 `bench/java-baseline/loadgen.py`：6 会话 + 6 检索 + 50 路 WS，HTTP 12 s、WS 8 s。

## 2. 复现 `#74`

同一临时环境跑 2 轮全量负载（中位数/单轮）与 `#74` 对照：

| 指标 | `#74` | 本轮 | 说明 |
|---|---:|---:|---|
| `/health` P50 | 97.0 ms | 98.4 / 101.3 ms | 稳定复现 |
| 会话创建 P50 | 829.6 ms | 932 / 1008 ms | 稳定复现 |
| 转写 HTTP P50 | 280.0 ms | 281.6 / 282.6 ms | 稳定复现 |
| 快照 P50 | 660.7 ms | 809 / 855 ms | 略高（本轮 DB 中已有历史推荐） |
| 混合检索 P50 | 3 629.7 ms | 3 292 / 3 913 ms | 稳定复现 |
| 端到端建议 P50/P95 | 6 826 / 7 116 ms | P95 6 957 ms | 早期完成的会话 P50 可低至 0.8 s，队列变长后到 7 s |
| 峰值 RSS | 964 MB | HTTP 阶段 0.94–1.02 GB；WS 阶段 1.44–1.56 GB | 见 §5 的采样口径 |

分段指标本身的额外开销在噪声内（health/search 与 `#74` 差异 <8%），且成功率为 100%，无 5xx。

## 3. 维度一：检索 3.63 s 与 ONNX 并发

### 3.1 1 并发 vs 6 并发

同一进程、同一批 40 条合成知识（服务端指标均值）：

| 分段 | 1 并发（20 次） | 6 并发（37 次/14.2 s） | 倍数 |
|---|---:|---:|---:|
| KB 检索总耗时 | 130.8 ms | 2 069.0 ms | 15.8× |
| 查询嵌入（ONNX） | 10.0 ms | 33.0 ms | 3.3× |
| DB/排名阶段 | 120.8 ms | 2 036.1 ms | 16.9× |
| ├ 文档加载 | 10.4 ms | 199.5 ms | 19× |
| ├ BM25 | 55.4 ms | 1 280.5 ms | 23× |
| ├ pgvector 查询 | 47.7 ms | 456.1 ms | 9.6× |
| ├ RRF 融合 | 0.7 ms | 21.8 ms | 31× |
| └ 反馈重排 | 3.1 ms | 28.7 ms | 9× |
| 客户端 P50 | 135–178 ms | 2 190 ms | 12–16× |
| 吞吐 | ~5.6 req/s | ~2.6 req/s | **负扩展** |

全量负载下（另有 6 会话和 50 WS）分段进一步放大：

| 分段 | 全量负载均值 |
|---|---:|
| KB 检索总耗时 | 3 329.8 ms |
| 查询嵌入 | 33.9 ms |
| DB/排名阶段 | 3 295.8 ms |
| ├ 文档加载 | 333.9 ms |
| ├ BM25 | 2 007.9 ms |
| ├ pgvector 查询 | 736.7 ms |
| ├ RRF | 31.9 ms |
| └ 反馈重排 | 39.7 ms |

**PG 本身不是瓶颈。** 打开 `log_min_duration_statement=0` 后，每条 SQL 的
parse/bind/execute/COMMIT 都在 0.2 ms 以内；40 条 512 维向量顺序扫描也只有 0.13 ms。
`kb_rank_vec_ms` 的 0.46–0.74 s 基本是 Aura 进程内 CPU（512 维参数文本编码、行解码、GC），
不是服务端执行时间。

### 3.2 ONNX 并发

- `vendor/aura-onnx/native/onnx_ext.cpp:1060,1095` 在 `embed_texts` 里对
  `emb->session.mu` 加锁，整个 `OrtApi::Run` 都在锁内；同一个 embedder 在 6 路并发下串行。
- 探针 `bench/perf76/onnx_concurrency.aura`：
  - 单 embedder、1 路：10 ms/次；
  - 单 embedder、6 fiber × 10 次：855 ms / 60 次 = 14.2 ms/次（串行）；
  - 6 个独立 embedder、6 fiber × 10 次：356 ms / 60 次 = 5.9 ms/次（约 2.4× 提升）。
- 在应用里 ONNX 只占检索 1%–3%（33 ms / 3.3 s）；即使完全消除锁，也救不了 3.6 s。
  它值得作为上游改进项，但优先级低于应用层 CPU。

**结论：ONNX 调用没有阻塞整个调度器到可解释 3.6 s 的程度；主要争抢发生在
应用进程内的 BM25/文档解码/向量文本编码/GC。**

## 4. 维度二：满载 `/health` 97 ms 与转写 280 ms

### 4.1 对照实验

同一应用实例，逐场景 12 s，另加 5 ms 间隔的 `/health` 探测：

| 场景 | health P50 / P95 | 会话创建 P50 | 转写 P50 | 快照 P50 | CPU 均值/峰值 | RSS 峰值 | 线程峰值 |
|---|---:|---:|---:|---:|---:|---:|---:|
| 空闲 | 5–10 ms | 63–72 ms | 34–55 ms | 56–87 ms | <1 核 | 0.84 GB | 17 |
| 仅 50 路 WS | 13 / 89 ms | 160 ms | 72 ms（WS 推送） | — | 4.9 / 12.5 核 | 1.53 GB | 119 |
| 6 会话 + 50 WS（**关检索**） | 67 / 145 ms | 884 ms | 211 ms | 565 ms | 9.0 / 12.5 核 | 1.56 GB | 125 |
| 6 会话 + 6 检索 + 50 WS（**开检索**） | 120 / 205 ms | 1 192 ms | 379 ms | 843 ms | 8.7 / 10.9 核 | 1.57 GB | 130 |
| 全量（客户 final + 检索 + WS） | 98–101 / 156 ms | 932–1 008 ms | 282 ms | 809–855 ms | 5.1 / 8.6 核 | 1.44–1.56 GB | 116–125 |

要点：

1. **`/health` 不查库。** `api-guard` 的 `db:with-tenant` 只设置动态作用域，不取连接；
   `http_guard_ms` 全负载均值 1.2–1.9 ms，`/health` 自身没有 DB 等待。
2. **仅用 6 会话 + 50 WS、完全不跑检索，就已把 `/health` 打到 67 ms、转写 211 ms、CPU 9 核。**
   所以“检索把 /health 拖慢”只说对了一半：检索是叠加项，基础负载本身已经接近饱和。
3. 加上 6 路检索后，health 67→120 ms、转写 211→379 ms、快照 565→843 ms，约 1.8×。
4. PG 连接池不是主因：`db_conn_wait_ms` 全量均值 10.5 ms（会话+检索场景可到 80 ms），
   PG 活跃查询始终是亚毫秒；没有 `pool exhausted`，没有 5xx。
5. **GC 是主要“不可见”延迟。** 全量 38.6 s 窗口内 GC STW 总计 8.0 s（20.7% 墙钟）：
   `mark` 7.05 s、`sweep` 0.49 s；单次 `total` P50 26.3 ms、P99 61.8 ms、max 76.2 ms。
   HTTP 重负载阶段每秒 GC 暂停 200–400 ms（20%–40%）。GC 一停，health/转写/快照同时变慢，
   这与“所有接口一起变慢、而 PG 很闲”的现象吻合。
6. 50 路 WS 会把线程从 30 拉到 116–125（线程名 `aura-fiber`），见 §5；
   这既增加调度竞争，也直接推高 RSS。

### 4.2 为什么 `#74` 只看到 31 线程 / 964 MB

`bench/java-baseline/loadgen.py` 的 `Sample` 与 HTTP 负载共用 `stop` 事件：
第 373 行 HTTP 阶段结束就 `stop.set()`，采样线程随之退出；第 377 行之后才进入
50 路 WS 阶段。因此 `#74` 记录的是 **HTTP 阶段**峰值（≈0.94–1.02 GB、30 线程），
漏掉了 WS 阶段真实的 1.44–1.56 GB、116+ 线程。这是采样器口径问题，不是 Aura 在
WS 阶段才“突然内存泄漏”；但 `#74` 的 RSS/线程结论需要按本报告修正。

## 5. 维度三：端到端建议 6.83 s 逐跳拆解

### 5.1 空闲 vs 全量

一次客户 final 到建议可见（空闲探针为单会话；全量为 6 会话 + 6 检索 + 50 WS）：

| 跳 | 空闲 | 全量 |
|---|---:|---:|
| 客户 final HTTP 返回（含 intake/规则/入队） | 79–110 ms | 282 ms |
| KB 队列等待（enqueue → worker 开始） | 0–1 ms | **3 373 ms** |
| 管线 ticket 刷新 | 144–155 ms | 873 ms |
| KB 检索（嵌入 + 排名 + 写推荐） | 205–253 ms | **3 138 ms** |
| LLM 阶段（recent + 模型 + 写建议） | 12–37 ms | 297 ms |
| 快照可见（客户端轮询快照） | 56–87 ms/次 | 855 ms/次 |
| 端到端建议可见 | 482–515 ms | 早期 0.8 s；P95 6.96 s |

全量下各跳均值相加约 0.28 + 3.37 + 0.87 + 3.14 + 0.30 + 0.86 ≈ 8.8 s；
实际 P95 6.96 s，因为前几通会话在队列还短时完成（P50 可低至 0.85 s）。

### 5.2 数据库时间戳交叉验证

全量轮次里按 `llm_suggestions.created_at_ms` 与同一 call 最后一条
`kb_recommendations.created_at_ms` 对齐（毫秒）：

| call | KB 推荐写入 | 建议写入 | 差值 | `llm_suggestions.latency_ms` |
|---|---:|---:|---:|---:|
| `bench-aura76b-r1-5-2` | 1797139244738 | 1797139246159 | 1 421 ms | 78 ms |
| `bench-aura76b-r1-4-0` | 1797139154590 | 1797139155451 | 861 ms | 112 ms |
| `bench-aura76b-r1-0-1` | 1797139241030 | 1797139241252 | 222 ms | 35 ms |

LLM 调用本身（mock）只有 35–112 ms；KB 推荐写入到建议写入之间的 0.2–1.4 s 主要是
LLM worker 排队、`llm:recent` 查询与 GC/调度停顿。**LLM 不是 6.8 s 的主因。**

### 5.3 结论

端到端时间主要花在 **KB 队列等待 + KB 单任务耗时**：2 个 KB worker 串行消费，
每个任务在满载下 3.6–4.0 s，8 个客户 final 自然形成多轮排队。把单任务从 4 s 降到
1 s 以内，再合并过期版本，端到端可回到 1–2 s 量级。

## 6. 维度四：RSS 与 `smaps_rollup` 构成

### 6.1 分阶段

| 阶段 | RSS | `[heap]` | 匿名映射 | 文件/库 | 线程 |
|---|---:|---:|---:|---:|---:|
| 冷启动（ready，未加载 ONNX） | 696 MB | 457 MB | 171 MB（82 段） | aura 37 MB | 16–17 |
| 首次检索后（ONNX 已加载） | 824 MB | 475 MB | 302 MB（89 段） | +`libonnxruntime` 17.6 MB | 17 |
| 20 次预热检索后 | 889 MB | — | 831 MB（rollup） | — | 17 |
| HTTP 全量阶段峰值 | 0.94–1.02 GB | 501 MB | 419 MB（125 段） | 38 + 17.6 MB | 30 |
| 50 路 WS 峰值 | **1.414–1.56 GB** | 499 MB | **846 MB（306 段）** | 38 + 17.6 MB | 116–125 |
| 停压 30/60 s | 1.15 GB | — | 1.084 GB | — | 17 |

峰值 `smaps` 分类（1.414 GB 时）：

| 类别 | RSS | 说明 |
|---|---:|---|
| `[heap]` | 498.7 MB | Aura 主堆（含启动期 schema/种子/策略与运行期堆） |
| 匿名映射（306 段） | 845.9 MB | 线程本地 arena、线程栈、ONNX/ORT 匿名分配；单段常见 40–58 MB |
| `aura` 可执行文件 | 38.0 MB | 代码/只读 |
| `libonnxruntime.so` | 17.6 MB | 代码；模型权重在匿名内存 |
| 其他 .so | <5 MB | 加密/网络库 |

- `AnonHugePages` 在峰值约 476 MB；`Anonymous` 1 374 MB。
- **ONNX 首次加载约增加 128–167 MB**（模型约 91 MB + ORT session/arena）；
  冷启动 696 MB 主要是应用启动堆，不是 ONNX。
- 停压后 RSS 停在 1.15 GB（比冷启动高约 450 MB），60 s 内不回落；线程回落到 17，
  但匿名 heap 段没有还给 OS。这是 GC/TL arena 的保留，不是持续增长（多轮后基本平台化）。

### 6.2 线程后端与 per-thread arena

- `aura run` 使用 CLI thread fallback：每个 `fiber:spawn` 是一个原生线程，线程名
  `aura-fiber`（Aura 运行时 `fiber:spawn` 的 thread backend，非 `serve-async` 调度器）。
- 最小复现 `bench/perf76/fiber_threads.aura`：50 个睡眠 fiber → **51 线程、96 MB RSS**。
- 应用里 50 路 WS 连接（读/写 fiber）→ **118–125 线程**；每线程有线程本地 arena
  （初始 1 MB，按需倍增），WS 期间大量 JSON/帧分配把单段 arena 推到 40–58 MB。
  306 段匿名映射合计 846 MB，与线程数同向增长。
- 这解释了“线程数从 31 涨到 125、RSS 从 1.0 GB 涨到 1.5 GB、停压后不回落”。
  它是 Aura 运行时/`std/websocket` 的部署形态问题，不是应用业务数据泄漏。

## 7. 归因清单：应用层 vs 上游

### 7.1 `aura-cs-assistant` 应用层（可在本仓修）

| 项 | 证据 | 影响 |
|---|---|---|
| BM25 每次查询重新分词/建词频（40 文档） | 满载 2.0 s；缓存探针 4 ms vs 31–62 ms | 检索最大单项 |
| 每次检索重新 `load-docs` 40 行 | 0.2–0.33 s | 可缓存 |
| pgvector 512 维参数走文本编码 | 探针 13 ms vs 9 ms；满载 vec 0.46–0.74 s | 中 |
| `ticket:refresh!` 在会话创建和 final 转写同步执行 | intake 45–1 008 ms；pipeline ticket 0.87 s | 会话/转写最大单项 |
| KB 管线只有 2 个 worker，单任务 4 s | 队列等待 3.37 s | 端到端主因 |
| `feedback-stats` 每次检索 JOIN | 28–40 ms | 小 |
| 快照每次 7+ 查询 + 行解码 | 0.66–0.86 s | 中 |
| 高频 JSON/行/特征分配导致 GC | 20%–40% 墙钟 STW | 全接口 |

### 7.2 上游问题（不改 Aura 源码，提 issue/给最小复现）

| 上游 | 证据 | 最小复现 | 建议 |
|---|---|---|---|
| **Aura 运行时**：`aura run` 的 fiber=原生线程 + per-thread arena | 50 fiber=51 线程；50 WS=118+ 线程；WS 峰值匿名 846 MB；停压不回落 | `bench/perf76/fiber_threads.aura`；50 WS 时读 `/proc/<pid>/status` 与 `smaps` | HTTP/WS 服务用 scheduler fiber（serve-async）或提供 `--fiber-backend=scheduler`；线程退出时归还 arena 页；限制 WS 每连接线程数 |
| **Aura GC**：增量 GC 仍有 26 ms 级 STW mark | 全量 38.6 s 内 STW 8.0 s；mark P50 23.6 ms、P99 56.9 ms；`AURA_GC_TRACE` 可复现 | 同一负载 + `AURA_GC_TRACE=/tmp/gc.jsonl`，grep `gc_stw phase=mark` | 核对 `AURA_GC_SLICE_US=1500` 是否生效；评估更大 heap reserve/sticky；文档给出高分配服务的调参 |
| **aura-onnx**：单 embedder 全局 session 锁 | 6 fiber 共享 1 embedder 14.2 ms/次；6 embedder 5.9 ms/次 | `bench/perf76/onnx_concurrency.aura` | 文档建议每 worker 一个 embedder，或原生侧提供 session 池；ORT `Run` 本身允许并发 |
| **aura-pg**：512 维 vector 默认文本编码 | 13 ms vs 二进制 9 ms/query；文本路径 512 次 `number->string` | `bench/perf76/pg_vector_param.aura` | 文档/默认引导 `pg-vector-binary`；应用侧改用二进制 |
| **bench harness**：RSS/线程采样器在 WS 前停止 | `loadgen.py:373` 与 `:470` 共用 `stop`；WS 阶段无采样 | 对比 `#74` 964 MB/31 线程与本报告 1.44 GB/116 线程 | 采样器用独立 stop 事件；修后重跑 `#74` 口径 |

### 7.3 不是主因的项

- **PG 查询/连接池**：SQL <0.2 ms，`db_conn_wait` 均值 10.5 ms（极端 80 ms），无池耗尽。
- **mock LLM**：单次 9–267 ms，管线 LLM 阶段 0.30 s。
- **ONNX 推理**：0.03 s，占检索 1%–3%。
- **网络/WS 丢帧**：0 丢帧，成功率 100%。

## 8. 按收益排序的最小优化清单（本次未实施）

> 本 issue 只做定位；以下每一项都可以单独开 PR，不必改架构。

1. **缓存 BM25 预处理（最高收益）**
   - 在文档写入时算好每 chunk 的 term counts、长度，以及租户级 df/avgdl；
     查询时只对 query terms 做打分。
   - 实测缓存打分 4 ms vs 当前 31–62 ms（空闲）/1.3–2.0 s（满载）。
   - 预期：检索 3.3 s → 1.0–1.3 s，KB 队列等待同步下降。
2. **缓存 KB 文档行与反馈统计**
   - 避免每次检索 `load-docs` 40 行和 `feedback-stats` JOIN；按文档版本/反馈变更失效。
   - 预期再省 0.2–0.4 s/检索。
3. **工单刷新移出同步路径**
   - 会话创建时不需要刷新空工单；非 final 片段不刷新；final 的刷新已由管线负责。
   - `intake_ticket_ms` 会话创建 45 ms（空闲）/768 ms（满载），转写 final 同量级。
   - 预期：会话创建 1.0 s → 0.2–0.3 s，转写 282 ms → 50–80 ms。
4. **pgvector 参数改二进制**
   - `vector-hits` 用 `(pg-vector-binary vec)`；写入/导入同样可选二进制。
   - 实测 512 维参数 13→9 ms（空闲）；满载 vec 阶段 0.74 s 可降一截。
5. **管线合并/提前丢弃过期版本**
   - worker 取到任务后先判 `pipeline:current?`，过期直接丢；同一 call 只保留最新 final。
   - 单任务降到 ~1 s 后，2 个 worker 即可把 8 个 final 的队列等待从 3.4 s 降到 <1 s；
     再视 CPU 决定是否把 `CS_PIPELINE_KB_WORKERS` 2→4。
6. **快照/LLM recent 合并查询**
   - 快照 7+ 查询可合并；`llm:recent` 可与快照共享最近片段缓存。
   - 预期每跳省 10%–20%，不是主项。
7. **ONNX embedder 池（低优先级）**
   - 每 KB/LLM worker 一个 embedder，避免 session 锁；实测 2.4×。
   - 只在 1–4 完成后仍有嵌入瓶颈时再做。
8. **运行时/部署**
   - 推动上游修 thread backend + arena 保留；短期可选 `AURA_TL_ARENA_INITIAL_MB` 调小、
     监控线程数，不能靠应用代码消除 50 路 WS 的线程成本。
   - GC 调参只作为上游验证项，不先在生产盲调。

**预期综合效果（1–4 实施后）**：检索 ~1 s、`/health` <20 ms、会话创建 ~0.2 s、
转写 ~50–80 ms、端到端建议 ~1.5–2.5 s；RSS 峰值仍由 50 路 WS 的线程/arena 主导
（~1.4 GB），需要上游或部署形态解决。

## 9. 验证

- 应用在临时 PG/端口上多次重启并跑完全量负载；所有接口 2xx，WS 0 丢帧。
- `aura test`：`kb_test`、`match_test`、`policy_test`、`ticket_test`、`llm_test`、
  `evo_logic_test` 共 6 个通过；`tests/e2e.aura` 通过（`e2e ok`）。
- ONNX/线程/pgvector 三个最小复现放在 `bench/perf76/`，只读合成数据。
- 未修改 Aura、aura-onnx、aura-pg 源码；未触碰 8080/18912；未使用 `git stash`。
- 本报告的原始采样（JSONL/GC/smaps）在实验机上 `/tmp/cs76/out/`，未入库。
