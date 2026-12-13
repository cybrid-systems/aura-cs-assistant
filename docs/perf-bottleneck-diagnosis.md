# 并发压测瓶颈定位与归因（#76）

日期：2026-12-13。状态：定位完成；应用层优化已实施（§8）；上游问题已提 issue（§7.2）。
基线提交 `1c6c29b`，运行时 `aura nightly 56273bf`，PostgreSQL 19 + pgvector，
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
| RSS 964 MB | `#74` 的 loadgen 采样器在 WS 阶段前就停止；已修复（独立 `sample_stop`）。HTTP 阶段峰值 0.94–1.02 GB、30 线程；50 路 WS 阶段真实峰值 1.44–1.56 GB、116–125 线程 | 指标口径 + Aura 线程后端 |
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
- loadgen 采样器已修：`Sample` 改用独立的 `sample_stop`，WS 阶段仍采样；复测 loadgen 自身
  报告 RSS 1.47 GB、119 线程，与独立 250 ms 采样器一致。上游跟踪：cybrid-systems/aura#5919。

## 7. 归因清单：应用层 vs 上游

### 7.1 `aura-cs-assistant` 应用层（已在本仓修）

| 项 | 证据 | 状态 |
|---|---|---|
| BM25 每次查询重新分词/建词频（40 文档） | 满载 2.0 s；缓存探针 4 ms vs 31–62 ms | 已修：prepared-doc/df/avgdl 缓存，6 并发 1.28 s → 39–78 ms |
| 每次检索重新 `load-docs` 40 行 | 0.2–0.33 s | 已修：按库内版本键缓存文档与 prepared 结构，35–71 ms |
| pgvector 512 维参数走文本编码 | 探针 12–13 ms vs 7–9 ms；满载 vec 0.46–0.74 s | 已修：检索与入库改 `pg-vector-binary`，159–331 ms |
| `ticket:refresh!` 在会话创建同步执行 | intake 45–1 008 ms；pipeline ticket 0.87 s | 已修：启动不再同步刷新；模板 runtime 按租户缓存；异步刷新 |
| KB 管线过期 final 仍占用队列 | 队列等待 3.37 s | 已修：同一 call 只保留最新 final 的唤醒任务，3 个快速 final 合并为 1 次建议 |
| `feedback-stats` 每次检索 JOIN | 28–40 ms | 已修：按 (行数/净和/max(created_at)) 缓存，2–6 ms |
| 快照每次 7+ 查询 + 行解码 | 0.66–0.86 s | 未改，仍 ~0.95 s |
| 高频 JSON/行/特征分配导致 GC | 20%–40% 墙钟 STW | 应用分配下降，但 GC 仍是上游主项 |

### 7.2 上游问题（不改 Aura 源码，提 issue/给最小复现）

| 上游 | 证据 | 最小复现 | 建议 |
|---|---|---|---|
| **Aura 运行时**：`aura run` 的 fiber=原生线程 + per-thread arena（[#5919](https://github.com/cybrid-systems/aura/issues/5919)） | 50 fiber=51 线程；50 WS=118+ 线程；WS 峰值匿名 846 MB；停压不回落 | `bench/perf76/fiber_threads.aura`；50 WS 时读 `/proc/<pid>/status` 与 `smaps` | HTTP/WS 服务用 scheduler fiber（serve-async）或提供 `--fiber-backend=scheduler`；线程退出时归还 arena 页；限制 WS 每连接线程数 |
| **Aura GC**：增量 GC 仍有 26 ms 级 STW mark（[#5920](https://github.com/cybrid-systems/aura/issues/5920)） | 全量 38.6 s 内 STW 8.0 s；mark P50 23.6 ms、P99 56.9 ms；`AURA_GC_TRACE` 可复现 | 同一负载 + `AURA_GC_TRACE=/tmp/gc.jsonl`，grep `gc_stw phase=mark` | 核对 `AURA_GC_SLICE_US=1500` 是否生效；评估更大 heap reserve/sticky；文档给出高分配服务的调参 |
| **aura-onnx**：单 embedder 全局 session 锁（[aura-onnx#4](https://github.com/cybrid-systems/aura-onnx/issues/4)，已修 `badf7dd`） | 6 fiber 共享 1 embedder 14.2 ms/次；6 embedder 5.9 ms/次 | `bench/perf76/onnx_concurrency.aura` | `shared_mutex`：Run 共享锁、close 独占；同一 embedder 6×10 从 608–855 ms 降到 242 ms |
| **aura-pg**：512 维 vector 默认文本编码（[aura-pg#24](https://github.com/cybrid-systems/aura-pg/issues/24)，已修 `4232e0c`） | 强制文本 18 ms vs 自动/二进制 10 ms/query；文本路径 512 次 `number->string` | `bench/perf76/pg_vector_param.aura` | 登记 OID 后普通 vector 自动二进制；`pg-prepare` 可带 params OID；应用侧已同步 vendor/lock |
| **bench harness**：RSS/线程采样器在 WS 前停止 | `loadgen.py:373` 与 `:470` 共用 `stop`；WS 阶段无采样 | 对比 `#74` 964 MB/31 线程与本报告 1.44 GB/116 线程 | 已在本仓修：独立 `sample_stop`；复测 loadgen 1.47 GB/119 线程 |

### 7.3 不是主因的项

- **PG 查询/连接池**：SQL <0.2 ms，`db_conn_wait` 均值 10.5 ms（极端 80 ms），无池耗尽。
- **mock LLM**：单次 9–267 ms，管线 LLM 阶段 0.30 s。
- **ONNX 推理**：0.03 s，占检索 1%–3%。
- **网络/WS 丢帧**：0 丢帧，成功率 100%。

## 8. 已实施优化与复测（2026-12-13）

已实施（本仓）：

1. **BM25 预处理缓存**：`kb:prepare-docs` 缓存每 chunk 的 term counts/长度/df/avgdl，查询只对 query terms 打分。
2. **文档与反馈缓存**：按库内版本键（文档数/更新时间/版本和/chunk 数；反馈行数/净和/max(created_at)）失效；合并为一条 `kb-version-keys` 查询，跨实例更新也能在下一查询看到。
3. **工单刷新移出同步路径**：HTTP 会话创建不再同步 `ticket:refresh!`；模板 runtime 按租户缓存；刷新只走异步 KB worker。agent final 仍走独立 ticket 任务。
4. **pgvector 二进制参数**：检索 `vector-hits` 与入库 `write-chunks!` 改 `pg-vector-binary`。
5. **KB 管线合并**：同一 call 只保留最新 final；队列里一个唤醒任务，worker 读取最新版本；过期版本在 ticket/embed 前丢弃。
6. **loadgen 口径修复**：`Sample` 使用独立 `sample_stop`，WS 阶段继续采样。

### 8.1 检索：1 并发 / 6 并发

| 分段（服务端均值） | 1 并发：改前 → 改后 | 6 并发：改前 → 改后 |
|---|---:|---:|
| KB 检索总耗时 | 130.8 → 49.9 ms | 2 069 → 354 ms |
| 查询嵌入（ONNX） | 10.0 → 15.3 ms | 33.0 → 23.6 ms |
| 文档/缓存阶段 | 10.4 → 7.9 ms | 199.5 → 35.4 ms |
| BM25 | 55.4 → 4.9 ms | 1 280.5 → 78.2 ms |
| pgvector 查询 | 47.7 → 16.1 ms | 456.1 → 158.6 ms |
| RRF / 反馈 | 3.7 → 1.7 ms | 50.5 → 19.9 ms |
| 客户端 P50 | 135–178 → 48–53 ms | 2 190 → 322–413 ms |
| 吞吐 | ~5.6 → ~19–25 req/s | ~2.6 → ~13.5–17.7 req/s |
| `/health` P50（同 6 并发检索） | — | 66 → 36–46 ms |

满载（6 会话 + 6 检索 + 50 WS）服务端检索均值从 3 329–3 506 ms 降到 **968 ms**；其中 BM25
从 2 008 ms 降到 159–231 ms，文档阶段从 334 ms 降到 50–85 ms，向量阶段从 737 ms 降到 305–331 ms。

### 8.2 会话与端到端

- 空闲会话创建：63–72 ms → **13.7 ms**（不再同步刷工单）。
- 空闲端到端建议可见：482–515 ms → **376 ms**。
- 满载会话创建：932–1 008 ms → **236 ms**。
- 满载客户 final 的 KB 单任务从 4.0 s 降到 **~2.2 s**（ticket 1.2 + 检索 1.0；ticket 放在
  建议入队之后，因此建议可见不等待 ticket）。

### 8.3 全量闭环对比的说明

同一 `loadgen.py` 闭环基准下：

| 指标 | 改前 | 改后 |
|---|---:|---:|
| 检索 P50 | 3 292–3 913 ms | **968 ms** |
| 会话创建 P50 | 932–1 008 ms | **236 ms** |
| `/health` P50 | 98–101 ms | 127 ms |
| 转写 P50 | 282 ms | 446 ms |
| 快照 P50 | 809–855 ms | 1 035 ms |
| 端到端建议 P50 / P95 | 6 826 / 6 957 ms | 8 317 / 8 589 ms |
| 12 s 内完成检索数 | 21–24 | **78** |
| 12 s 内创建会话数 | 8 | **10** |
| RSS / 线程峰值（WS） | 1.44–1.56 GB / 116–125 | 1.47 GB / 120 |

闭环客户端会随着应用变快而发更多请求：改后 12 s 内检索完成数约 3.3×、会话 1.25×，因此
`/health`、转写和快照的绝对值不能直接当作回归；在固定 6 并发检索（同样 6 个 worker、
不随吞吐加速）下 `/health` 从 66 ms 降到 36–46 ms，检索 P50 从 2 190 ms 降到 322–413 ms。
端到端建议仍受 KB 单任务（ticket ~1.2 s + 检索 ~1.0 s）和 2 个 worker 的排队限制；
后续应做固定到达率基准，或继续降低 ticket/检索的 CPU。

### 8.4 多 final 合并验证

同一 call 连发 3 个客户 final：`kb_coalesced_total=2`、`kb_stale_dropped_total=2`，
只有 segment 2 的 `kb_recommendations` 和 `llm_suggestions` 落库，未出现旧版本建议。

### 8.5 未采用的实验与剩余瓶颈

- **独立 ticket worker 队列**：实测把 ticket 从 KB 队列拿开后，KB 单任务下降，但多 2 个
  CPU 密集 worker 让 health 127→150 ms、segment 446→546 ms；未采用。ticket 仍在异步 KB worker。
- **KB worker 2→4**：两次全量实验的 completion P50 为 4.3 s / 1.0 s、P95 8.0 s / 4.8 s，
  health 125 / 95 ms，但两次 WS 计数不一致（snapshot 1 / 0），未敢改默认值；默认仍 2，
  建议先用固定到达率 + WS 校验复测再决定。
- **RSS**：WS 峰值仍 1.47 GB / 119 线程，未随应用优化下降；由 Aura thread backend +
  per-thread arena 主导，需上游 #5919。
- **`/health` 满载**：仍 100–130 ms；固定 6 并发检索已从 66→36–46 ms，剩余来自 GC STW
  （#5920）和 50 路 WS 的线程/调度。没有靠应用层单独把满载 health 压到 20 ms 以内。
- **端到端建议**：单任务仍 2 s（ticket 1.2 + 检索 1.0），2 个 KB worker 下 10 个 final 仍排队；
  后续可评估 ticket 刷新进一步降本、或把 ticket 与 KB 拆成独立但限流的队列（需重测 CPU）。

### 8.6 上游修复已合入

- **aura-onnx#4**（`badf7dd`）：`Session.mu` 改为 `std::shared_mutex`；`embed`/`run`/`inputs`/`outputs` 共享锁，close/finalizer 独占等待。同一 embedder 的 6 fiber × 10 次嵌入从 608–855 ms 降到 242 ms；`aura test` 通过。应用已把 `vendor/aura-onnx` 与 `aura.lock` 更新到 `badf7dd`。
- **aura-pg#24**（`4232e0c`）：登记 vector OID 后普通 vector 参数默认二进制，Parse 自动带 OID；`pg-prepare` 可选 params 让 cached 语句首次 Parse 带 OID。强制文本 18 ms → 自动 10 ms/query。wire/decode/scram/client 单元、integration、features 全部通过；应用已把 `vendor/aura-pg` 与 `aura.lock` 更新到 `4232e0c`。
- `aura verify`：aura-kafka / aura-onnx / aura-pg 全部 ok。

### 8.7 最新运行时 3 轮 Java vs Aura 复测（2026-12-13）

Aura `#5919/#5920/#5921/#5922` 合入后，用 `76ee115fd` 在临时 PG（55476）和临时端口
（181xx/182xx/183xx）重跑 `scripts/bench-java-vs-aura.sh` 3 轮。**默认 GC 参数在这份
ONNX + 50 WS 负载下不可用**：第一轮 Aura RSS 约 34 GB，`POST .../segments` 返回 500；
正式数据使用 `AURA_GC_INCREMENTAL=0 AURA_GC_CONCURRENT=0`，3 轮 HTTP 100%、WS
lost=0，RSS 1.99–2.00 GB。

| 指标（3 轮中位数） | Java 基线 | Aura 76ee + GC 安全参数 |
|---|---:|---:|
| 冷启动到 `/health` | 1,481 ms | 2,726 ms |
| RSS 峰值 | 687,568 KB | 1,998,780 KB |
| 线程峰值 | 108 | 118 |
| `/health` P50 | 1.2 ms | 188.3 ms |
| 会话创建 P50 | 1.8 ms | 324.9 ms |
| 转写 P50 / P95 | 4.9 / 61.3 ms | 1,438.8 / 9,042.5 ms |
| 端到端建议 P50 / P95 | 47.6 / 78.7 ms | 8,489.4 / 8,534.9 ms |
| 快照 P50 | 1.9 ms | 912.0 ms |
| 混合检索 P50 | 35.1 ms | 1,342.9 ms |
| WS lost | 0 | 0 |
| 规则生效 / 回滚 | 2,977 / 3,288 ms | 2,470 / 1,083 ms |

相对 `56273bf` 同机同负载：检索 3,629.7 → **1,342.9 ms**（-63%）、会话 829.6 →
**324.9 ms**（-61%），应用层缓存/合并仍有效；但 `/health` 97 → 188 ms、转写 280 →
1,439 ms、端到端建议 6,826 → 8,489 ms，RSS 987 MB → 2.00 GB、线程 31 → 118。
原因是当前 async 管线/线程模型，加上为绕开默认 GC 的 34 GB 失败而关闭
incremental/concurrent 的 full STW。**不能据此声称 Aura 已全面快于 Java**。

剩余工作：把“默认 GC + ONNX + 50 WS”加入 Aura 上游回归；修复 concurrent mark 在
ONNX/offload 线程存在时的 stand-down 回收；评估 `--fiber-backend=scheduler` 和线程/RSS；
转写 P95 9 s 仍需固定到达率复测和 ticket/KB 限流拆分。脚本、逐轮数据和完整表在
`bench/README.md` 与 `bench/java-baseline/out/`。

## 9. 验证

- 最新 Aura `76ee115fd` 上完整 `aura test`：9/9 通过（含 `tests/e2e.aura` 18.1 s）；
  `scripts/check-console.sh` 输出 `console contract ok`；`AURA_GC_INCREMENTAL=0
  AURA_GC_CONCURRENT=0` 下的 3 轮 Java vs Aura 全部 100% 2xx、WS lost=0。
- 优化后重启并跑：1 并发 / 6 并发检索、6 会话+50 WS、全量 6+6+50；检索缓存命中
  （`kb_docs_cache_hit_total`、`kb_feedback_cache_hit_total`）、3 final 合并、工单 runtime
  缓存命中均按预期增长；全量 100% 2xx、WS 0 丢帧。
- `bench/perf76/` 三个最小复现可独立运行；loadgen 采样器修复后自身报告 RSS/线程峰值与
  独立 250 ms 采样一致。`aura verify` 在更新 vendor/lock 后通过。
- 已移除 `e0c8388` 针对 #5922 的 CI 临时 workaround；最新 Aura 上全量测试和 e2e 通过。
  默认 GC 参数在 ONNX 压测下仍有 34 GB 回归，已在 `bench/README.md` 记录并作为上游后续项。
- 未修改 Aura、aura-onnx、aura-pg 源码；上游问题已提
  [#5919](https://github.com/cybrid-systems/aura/issues/5919)、
  [#5920](https://github.com/cybrid-systems/aura/issues/5920)、
  [aura-onnx#4](https://github.com/cybrid-systems/aura-onnx/issues/4)、
  [aura-pg#24](https://github.com/cybrid-systems/aura-pg/issues/24)。
- 全程临时 PG（55476）/应用（18476）/运行时指标（19476），未触碰 8080/18912，未使用 `git stash`。
- 本报告的原始采样（JSONL/GC/smaps）在实验机上 `/tmp/cs76/out/`，未入库。

## 10. #77 复核（2026-12-13，Aura c32ec119c 默认 GC）

运行时升级到 `cybrid-systems/aura` `main` `c32ec119c`（含 #5923 及后续），本机 Release
构建（`jit: llvm 23.1.7`）。**未使用任何关闭/绕过 GC 的环境变量**。完整表格与逐轮数据见
`bench/README.md` 的“#77 复测”一节。

### 10.1 scheduler 后端：当前不可用

`AURA_FIBER_BACKEND=scheduler` + `aura run --preset prod` + ONNX/FFI，第一次
`POST /api/v1/kb/docs` 触发 ONNX embedding 即崩溃：

- production hard 审计：`LOCK_ORDER_CANARY inversion at scheduler.cpp:554`
  （acquiring `ParkDeadline` while `SocketWait` held）→ SIGABRT；
- `AURA_LOCK_ORDER_AUDIT=soft`：跳过 abort 后 SIGSEGV `__libc_free`
  （si_addr 在模块外，堆损坏）。

`local-hash`（不加载 ONNX）和 thread backend 不崩，说明是 scheduler fiber +
FFI/socket 等待路径的锁内恢复问题。已提上游
[aura#5950](https://github.com/cybrid-systems/aura/issues/5950)。因此 scheduler
没有可用的 50 WS 延迟/RSS 对照；生产默认继续 thread backend。

### 10.2 剩余 CPU 热点：file-mode tree-walker

`perf` 采样（6 会话 + 6 检索 + 50 WS，12 s）中叶子符号集中在
`eval_flat` / `eval_flat_body` / `eval_flat_on_call` / `apply_closure` /
`bind_sym_intern_pool`，没有 JIT 原生帧。最小探针：

- 非递归热函数 `(define (f x) (+ x 1))` 调用 20k 次：
  `ir-calls=0 tw-calls=39937`，`AURA_TIER_JIT_TRACE=1` 显示 `tw f ineligible`；
- 自递归 `(define (sum n) ...)`：`ir-calls=30093 tw-calls=2512`，tier 成功编译。

原因：`tw_tier_try_4682_` 要求 `job->self_calls > 0`，在线服务的非递归热函数
（BM25、JSON/哈希、DB 包装、规则求值）永远不满足；`--jit` 面又因
`mutate:rebind` 工作区（如 `ticket-config`）报 `no live workspace AST`，不能作为
prod 服务入口。已提上游
[aura#5951](https://github.com/cybrid-systems/aura/issues/5951)。

### 10.3 GC：默认参数可单轮跑完，但重复轮次仍会堆预算 OOM

`AURA_GC_TRACE` 约 20 s 窗口：361 次 STW，合计 **5.16 s**；其中 roots 2.70 s、
sweep 0.89 s、mark 0.88 s、safepoint 0.64 s；单次 total P50 **9.1 ms**、max
**55.8 ms**。相比 #76 的 8.0 s STW 有改善，但仍是约 1/4 墙钟。

单轮 50 WS + ONNX 在默认 GC 下可完成；但重复 open-loop 轮次/规则影子回放时，
两次复跑分别冲到 **24.5 GB / 24.0 GB** 后 `AURA_HEAP_BUDGET exceeded`。
已把该证据追加到上游
[#5925](https://github.com/cybrid-systems/aura/issues/5925)。

### 10.4 应用层新增优化

1. **suggestions-only 轮询**：新增 `GET /api/v1/sessions/:call_id/suggestions`
   （Aura 与 Java 基线同时实现），端到端建议可见的 20 ms 轮询从完整快照
   （Aura 9 条 SQL）降为 1 条 SQL。A/B 中完整快照轮询在主机尖峰下把 RSS 推到
   **31.2 GB** 并出现 30 次 503；suggestions 轮询稳定在 **2.0 GB**、0 错误。
2. **工单视图去重**：`ticket:present` 接受 `intake:live` 已取的会话状态，
   没有工单头时跳过字段查询。
3. **open-loop 压测**：`loadgen.py --open-loop-rate` 固定到达率，避免闭环客户端
   随服务变快自动加请求；`--completion-probe` 保留旧快照口径做 A/B。

未采用：原生 `list-sort`（tree-walker 比较器回调更贵，微基准慢 ~10%）、有界 top-k
（慢 ~10%）、KB worker 2→4（差异在噪声内）。

### 10.5 结论

- **闭环 3 轮中位数**：Aura `/health` 131.8 ms、会话 197.1 ms、转写 416.6/679.6 ms、
  端到端 6,657.5/9,792.3 ms、快照 811.2 ms、检索 956.0 ms、RSS 2.05 GB、线程 117；
  Java 对应 0.8 / 1.4 / 3.4/55.4 / 46.7/67.5 / 1.6 / 37.4 / 0.68 GB / 114。
- **固定到达率（R=8）**：Aura `/health` 24.4 ms、会话 28.4 ms、转写 70.2/152.6 ms、
  端到端 602.5/767.0 ms、快照 171.1 ms、检索 201.1 ms、RSS 2.04 GB、线程 117；
  Java 对应 1.1 / 2.3 / 3.1/21.2 / 21.8/23.9 / 1.7 / 16.0 / 0.57 GB / 86。
- 相对 76ee + 关 GC：检索 -29%、转写 P50 -71%、端到端 -22%、规则生效/回滚
  -51%/-49%，默认 GC 单轮可用；但请求路径仍落后 Java 12–100×（open-loop）/
  100–500×（闭环），主因是 tree-walker + GC STW + thread backend，不是 PG 或 ONNX。
