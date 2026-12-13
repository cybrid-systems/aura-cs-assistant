# 传统重 Java 栈对照基线（Spring Boot + ONNX 侧车）

这是 `scripts/bench-java-vs-aura.sh` 使用的**最小代表性传统架构**，用于和 Aura 单二进制在
同机、同 PostgreSQL 合成库、同压测负载下对比。它不是为“显得慢”写的：Spring Boot 3 /
Tomcat / HikariCP / WebSocket 都按常规生产配置，规则引擎是标准 Java 模块，向量推理是独立
FastAPI 侧车，检索 SQL 与 Aura 使用同一套 `kb_chunks` / `kb_docs` 表和相同的
BM25 + pgvector + RRF 口径。

## 结构

| 组件 | 说明 |
|---|---|
| `src/main/java/.../Application.java` | Spring Boot 3.3.5（Java 21）入口 |
| `HttpApi.java` | `/api/v1/health`、`/readyz`、`/sessions`、`/segments`、`/kb/search`、`/metrics` |
| `Repo.java` | 顺序阻塞路径：落库 → 敏感词 → 组合升级规则 → 侧车向量 → BM25+pgvector+RRF → 模拟/真实 LLM → 存建议 → WS 推送 |
| `RuleModule.java` | 标准 Java 规则模块：DB 敏感词 + 白名单 JSON 谓词（and/or/not/contains-any/comparisons）组合升级规则 |
| `TextFeatures.java` | 与 `lib/kb/text.aura`、`lib/kb/rank.aura` 一致的二字组/词 BM25 与 RRF |
| `WsConfig.java` / `WsHub.java` | Tomcat WebSocket `/live?call_id=...`，快照帧 + 更新帧 |
| `sidecar/main.py` | 独立 FastAPI + onnxruntime，加载同一个 512 维 bge-small-zh-v1.5，tokenizer/CLS pooling/L2 normalize 与 `vendor/aura-onnx` 一致 |
| `loadgen.py` | 纯 stdlib 同口径负载：keep-alive `/health`、会话/转写、检索、50 路 WS、`/proc` RSS/线程采样；支持闭环与 `--open-loop-rate` 固定到达率，`--completion-probe snapshot|suggestions` 用于建议可见性轮询 A/B |

## 一键构建与运行

需要 PostgreSQL 19 + pgvector、`init-prod-db.sh` 已创建 `cs_app` 与目标库。首次运行会下载
用户级 JDK 21 / Maven 到 `~/.cache/aura-java-baseline`、创建 `.venv`，不会改系统包。

```sh
export PGHOST=127.0.0.1 PGPORT=5432 PGUSER=cs_app PGPASSWORD=bench-app-pass PGDATABASE=cs_bench
export CS_TOKENS='bench:agent:admin:bench-token'
bench/java-baseline/run.sh --build
# 临时端口 18081；侧车 19091；不会占用 8080 或 18912
```

单独启动组件：

```sh
bash bench/java-baseline/bootstrap-toolchain.sh
. bench/java-baseline/.toolchain.env
$BASELINE_PYTHON bench/java-baseline/sidecar/main.py   # 需要 CS_EMBED_MODEL_PATH / VOCAB_PATH / DIM
$MVN -q -DskipTests -f bench/java-baseline/pom.xml package
```

## 常规生产配置（如实记录）

- JDK：`bootstrap-toolchain.sh` 在无 `JAVA_HOME` 时下载 Temurin 21 GA；本轮实测机器
  已有 `JAVA_HOME=/home/parallels/code/jdk21`，实际使用 OpenJDK `21.0.13.1`
  （conda-forge build）。
- JVM：`-Xms256m -Xmx1g -XX:+UseG1GC -XX:MaxGCPauseMillis=200`（`JAVA_OPTS` 可覆盖；bench 脚本记录实际值）。
- Tomcat：`threads.max=200`、`accept-count=200`、`max-connections=8192`、20s 连接超时。
- HikariCP：`maximum-pool-size=16`、`minimum-idle=4`、5s 连接超时。
- WebSocket：Tomcat 原生，`/live` 与 `/api/v1/live`；每连接 on-open 快照，之后每次转写完成推送一次 update。
- 向量侧车：FastAPI + uvicorn，onnxruntime `intra_op_num_threads=2`（与 bench 的 Aura ONNX 配置一致）。
- 规则变更：规则打包进 jar；生产路径是改规则 → `mvn package` → 重启。bench 脚本按这个整条路径计时。

## 与 Aura 对齐的接口

| 接口 | 说明 |
|---|---|
| `GET /api/v1/health`、`/api/v1/readyz` | 冷启动就绪 |
| `POST /api/v1/sessions` | `{call_id, agent_id, started_at_ms}` |
| `POST /api/v1/sessions/{call_id}/segments` | `{segment_index, speaker, text, start_ms, end_ms, is_final}` |
| `GET /api/v1/sessions/{call_id}` | 快照：segments / alerts / escalations / recommendations / suggestions |
| `GET /api/v1/sessions/{call_id}/suggestions` | 建议可见性短轮询（只查 `llm_suggestions`，不构造完整快照） |
| `POST /api/v1/kb/search` | `{query, top_k}` → `{hits:[...]}` |
| `GET /api/v1/metrics` | `ws_snapshot_ok_total`、`push_frames_total`、`ws_active` 等 |
| `WS /live?call_id=...` | 与 Aura 相同的 `type=snapshot/update` 帧 |

## 公平性说明

- 所有堆表、向量列、`FORCE RLS` 租户口径与 Aura 相同；Java 以非超级用户 `cs_app` 运行，
  每个事务显式 `set_config('app.tenant_id', ...)`。
- 检索使用同一批 40 条合成知识、同一 512 维模型、同一 BM25 参数与 RRF 融合公式。
- 压测负载由 `loadgen.py` 同时驱动两边：相同并发数、相同请求体、相同 WS 连接数。
  固定到达率模式使用相同的 `--open-loop-rate`，避免闭环客户端随服务变快自动提高
  请求密度；两种模式都在同一脚本里可复现（见 `bench/README.md` 的 #77 一节）。
- 未加入任何人为 sleep、限流或低配参数；规则变更按 Java 常规生产流程真实重建 + 重启。
- 合成数据仅用于压测，不读取任何客户内容。

## 构建产物

`target/`、`*.jar`、`.venv/`、`.toolchain.env`、日志与 `bench/out/` 已在 `.gitignore` 中，
不入库。
