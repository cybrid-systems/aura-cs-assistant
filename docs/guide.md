# 使用手册

> 从 [README](../README.md) 移出的详细说明：启动、测试、ONNX、LLM、工作台、录屏、浏览器回归与演示剧本。

## 启动

一条命令拉起演示（自动找 18080 段空闲端口，不占用 8080）：

```sh
export PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=aura
AURA_BIN=/path/to/aura scripts/dev-up.sh
scripts/doctor.sh
```

`dev-up.sh` 会检查 `aura`/`psql`/`curl`/`python3`、生成 `.local-packages`、创建数据库并装 pgvector、启动服务、灌入合成知识与两通合成通话，最后打印地址、演示令牌和停止命令。日志在 `.dev/server.log`，`scripts/dev-up.sh --stop` 停止。`doctor.sh` 检查 aura 版本、PG/pgvector/RLS 角色、ONNX、LLM Key 有无（不打印值）、端口与 readyz；失败时给出修复提示。

手工启动（自定义配置/ONNX/mock LLM 时）：

需要 Linux 上从当前 Aura main 编出来的 `aura`（包含 `a76213c`：prod 预设接受 ffi），以及本机可连的 PostgreSQL 19，并装好 pgvector。

```sh
# nightly 要包含 a76213c。还没滚到这一版时，从 main 编译出 aura 再放进 PATH。
curl -fsSL https://raw.githubusercontent.com/cybrid-systems/aura/main/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"

# 库和账号按需自建。下面是一套本地示例，镜像里已经带了 pgvector。
# docker run --rm -p 5432:5432 -e POSTGRES_USER=aura -e POSTGRES_PASSWORD=aura -e POSTGRES_DB=cs pgvector/pgvector:pg19

export PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=aura PGDATABASE=cs
export CS_TOKENS=demo:agent:admin:demo-token
export CS_HTTP_HOST=127.0.0.1 CS_HTTP_PORT=8080

# 当前 Aura nightly 对 git 依赖要求 catalog/index 条目；官方 index 还没有
# aura-onnx。没有条目时从已提交的 vendor/ 生成本地 catalog：
. scripts/prepare-packages.sh && . .local-packages/env

aura run --preset prod --grant mutate:rebind,network,ffi
```

启动服务时建议设置 `GLIBC_TUNABLES=glibc.pthread.stack_cache_size=0`(bench/run.sh 已默认):长跑 800 请求的 RSS 峰值从 2.66 GB 降到 2.06 GB,不牺牲 WS。

默认增量 GC 已恢复（Aura `462ff70c1` 修复了请求 arena 持有对象、脏 quiescent M:N fiber 的 sweep 快照和 RootScan continuation 根扫描三处漏标）；需要逐周期检查根扫描时可加 `AURA_GC_LIVENESS_VERIFY=1`（已完成启动、warmup、R=8 open-loop 与闭环压测 0 missed-mark 验证）。`/suggestions` 支持 `?wait_ms=` 事件驱动长轮询（上限 5000 ms，响应头 `X-Aura-Wait-Ms` 返回等待时长）。

性能/隔离默认值：HTTP `/api/v1/kb/search` 默认单并发 + 约 200 req/s 节流（`CS_HTTP_SEARCH_WORKERS=1`、`CS_HTTP_SEARCH_RATE=200`，设 `CS_HTTP_SEARCH_WORKERS=0` 可关闭）；生产建议同时设置 `AURA_MALLOC_ARENA_MAX=16`、`AURA_GC_SLICE_US=2000`、`AURA_GC_PACE=cpu=2`（`bench/run.sh` 与 `scripts/bench-java-vs-aura.sh` 已默认），3+3 实测见 `bench/README.md` 2026-12-27 节。Webhook 服务器开启 `auth-in-handler` 与关闭逐请求 audit（`"audit" #f`），参数路由走原生快速匹配；无效 WebSocket 令牌现在返回 HTTP 401。

另一个终端回放一通合成通话：

```sh
export PATH="$HOME/.local/bin:$PATH"
aura --preset prod --grant network sim/replay.aura
```

浏览器打开 <http://127.0.0.1:8080/>，令牌填 `demo-token`，通话编号填 `call-demo-001`，点「开始监听」。页面上会看到转写和告警。默认词包括：投诉、315、媒体曝光、法律诉讼、退款。

再回放一通带工单字段的合成通话：

```sh
CS_FIXTURE=sim/sample-ticket.json CS_TOKEN=demo-token aura --preset prod --grant network sim/replay.aura
```

坐席页通话编号改成 `call-ticket-001`，右侧「工单」页会看到预填。默认模板会抽出姓名、手机号、订单号、型号、地址、问题类型，并把诉求摘要拼出来。低置信字段带红框。改完点「保存修改」，通话结束后点「确认工单」。确认之后不能再改。

`CS_TOKENS` 的格式是 `租户:坐席:角色:令牌`(角色 `admin`/`agent`/`readonly`/`supervisor`;旧的 `租户:令牌` 仍按 agent 解析),多个租户用逗号隔开。请求带 `Authorization: Bearer <令牌>`。浏览器的 WebSocket 不能自带这个头，坐席页改用 `Sec-WebSocket-Protocol: bearer.<令牌>`；令牌不进入 URL、浏览器历史或 console 日志。

热更新分两条:敏感词 `sensitive-words` 返回 `rules:rows` 的全局数据,规则变更直接原子换数据(set!),不再 rebind 代码;工单 `ticket-config` 和演进审批仍走 `(mutate :rebind ...)`。进程用 prod 预设,授予 `mutate:rebind`、`network`(`net` 同样)和 `ffi`(ONNX 需要)。`set-code`、`eval` 和 `mutate :set-body` 不参与热更新。工单/演进 rebind 失败就换回旧定义,并把库写回提交前的快照。

测试会清空 `PGDATABASE` 里的业务表，不要指向有数据的库。库里需要 `CREATE EXTENSION vector`（`pgvector/pgvector:pg19` 镜像已带扩展）：

```sh
. scripts/prepare-packages.sh && . .local-packages/env
aura test --preset prod --grant mutate:rebind,network,ffi
```

### 本地 ONNX 向量

默认引擎是 `local-hash`，不装 ONNX Runtime 也能跑、也能测。要换成 [aura-onnx](https://github.com/cybrid-systems/aura-onnx)（锁在 `59848f1`）时，本机需要 g++-14、ONNX Runtime 1.32 的 C 库，以及 `aura_ext.h`。扩展编完放到项目的 `native/`，不要留在 `vendor/aura-onnx` 里，否则锁文件的 tree-hash 对不上。模型文件自己准备，不要提交进 git。

未设置 `AURA_ONNX_EXT` 时，aura-onnx 会按「包目录 / `.native` 制品 / `AURA_PATH` / `~/.aura/pkg` → 工作目录 `native/`」的顺序自动查找 `libaura_onnx_ext.so`。本仓库的 `native/` 是其中一条包目录候选，所以扩展正常放在这里即可；`scripts/check-onnx.sh` 覆盖自动查找、显式覆盖和缺失路径。

```sh
export ORT_PREFIX=/usr/local
export AURA_INCLUDE=/path/to/aura/include
( cd vendor/aura-onnx && native/build.sh )
mkdir -p native
cp vendor/aura-onnx/native/libaura_onnx_ext.so native/
rm vendor/aura-onnx/native/libaura_onnx_ext.so
```

`BAAI/bge-small-zh-v1.5` 的 ONNX 版本用 CLS 池化,向量是 512 维。权重不提交进仓库,由脚本下载到缓存:

```sh
export AURA_BIN=/path/to/aura-nightly
export CS_ONNX_PYTHON=/path/to/onnxruntime-python
eval "$(scripts/fetch-onnx-model.sh)"   # 输出 CS_EMBED_MODEL_PATH / CS_EMBED_VOCAB_PATH / CS_EMBED_DIM
export CS_EMBED_ENGINE=onnx
export CS_EMBED_POOLING=cls
export CS_EMBED_MAX_LEN=512
export CS_EMBED_THREADS=4
```

`fetch-onnx-model.sh` 默认从 `Xenova/bge-small-zh-v1.5` 下载 ONNX 导出,校验 model/vocab 的 sha256 和输出维度 512;可用 `CS_ONNX_MIRROR_BASE`/`CS_ONNX_CACHE` 指镜像和缓存。ONNX Runtime 的 `libonnxruntime.so.1` 必须在扩展的 RPATH 或 Aura 运行时的库路径里;本仓库脚本用 `CS_ONNX_PYTHON` 找到 capi 目录并把它加到加载路径。

批量入库走 `onnx:embed-batch`:一次文档保存只开一次会话,逐块 `embed` 会慢很多。`scripts/eval-kb-onnx.sh` 用 60 条合成中文切片和 40 条口语/同义查询对比 local-hash 与真实 ONNX:

| 引擎 | 维度 | Recall@1 | Recall@3 | Recall@5 | MRR@5 | 空召回 | embed P50/P95 | search P50/P95 | ingest | 并发查询 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| local-hash | 128 | 0.750 | 0.875 | 0.975 | 0.831 | 0 | 1/1 ms | 41/43 ms | 609 ms | 40/40 · 2931 ms |
| onnx(bge-small-zh-v1.5) | 512 | **0.925** | **0.975** | 0.975 | **0.950** | 0 | 9/10 ms | 74/76 ms | 2254 ms | 40/40 · 5054 ms |

数据由 `scripts/eval-kb-onnx.sh` 在本地 PG 19 + pgvector 上实跑;并发查询和 128/384/512 维 `vector_dims` 过滤也在测试与评测里覆盖。

`kb_chunks.embedding` 是不限维度的 `vector`。`local-hash` 写 128 维，上面的 bge 写 512 维，aura-onnx 自带的 `tests/fixtures/mini.onnx` 写 4 维。检索只用 `vector_dims` 和查询相同的行做 `<=>`，所以换引擎不会把别的维度卷进同一次近邻。换过引擎之后把文档重新保存一遍，旧维度的分块不会再被召回。进程在 `app:stop` 里调用 `onnx:close-embedder`；重复关闭是安全的。没有走 `app:stop` 的退出，由 aura-onnx 的终结器把还活着的会话关掉。

### LLM 实时辅助、工单摘要与演进提案

默认走 DeepSeek V4.1 Flash 的 OpenAI 兼容接口:

```sh
export LLM_PROVIDER=deepseek
export LLM_BASE_URL=https://api.deepseek.com/v1
export LLM_MODEL=deepseek-flash
export LLM_API_KEY=...            # 也可以只设 DEEPSEEK_API_KEY
export LLM_TIMEOUT_MS=12000
```

`lib/llm` 只用 Aura 原生 `http-request`(带 `'response`);自动剥离 Markdown 代码围栏及前后缀,对 429/5xx/超时轻量重试一次,并把结果细分为 `ok`/`timeout`/`http_4xx`/`http_5xx`/`parse_error`/`no_key`。无 Key 或最终失败返回本地模板兜底并标记 `source=fallback`,不阻断主会话。密钥只在请求头里使用,不打印、不写日志。

- 实时话术:客户 final 片段后,`lib/llm/suggest` 结合最近转写和 `lib/kb` Top-K 异步生成建议,写入 `llm_suggestions`,随 `/api/v1/sessions/:call_id` 的 `suggestions` 字段和 WS 推送到达坐席页;模型调用失败时用知识切片/通用模板兜底。
- 工单摘要:`POST /api/v1/tickets/:call_id/summary` 返回 `category/issue/actions_done/follow_up/urgency` JSON;字段校验失败或无 Key 时用本地摘要。
- 演进提案:`llm:evo-register!` 接现有 `evo:register-llm-proposer!`;模型给敏感词候选,仍走 `evo:valid-proposal?`、离线回放 `regressed==0`、审批、热更/回滚。

离线 mock 覆盖成功、401、429、500、超时、无 Key 和密钥零泄露:

```sh
AURA_BIN=/path/to/aura AURA_PATH="$PWD/vendor" scripts/check-llm.sh
```

默认离线矩阵不联网:`AURA_BIN=/path/to/aura scripts/check-llm.sh`。真实联调用 `scripts/check-llm.sh --live`:从 `DEEPSEEK_API_KEY` 或 `~/code/keys/deepseek` 静默读取 Key,先打一条真实探针;如果本地 app 已在 `LIVE_PORT`(默认 18140)运行,再跑完整三链路。Key 不进入参数、日志或输出。

2026-12-12 真实联调(合成中文数据)的 `/models` 返回 `deepseek-flash` 与 `deepseek-v4-pro`,本项目默认用 **`deepseek-flash`**(V4.1 Flash):

| 链路 | 结果 | 实测 |
|---|---|---:|
| 实时话术(转写 + ONNX Top-K + WS) | `source=llm`,写入 `llm_suggestions` 并推送到坐席页 | 2.33 s |
| 工单结构化摘要 | 五字段解析通过,`source=llm` | 2.83 s |
| 自演进 | `/generate` 生成候选;回放 improved=1/regressed=0/gate_passed=true;审批 200;回滚 200 | 约 4 s + 回放 |

真实 Key 只通过环境变量注入;离线 mock 覆盖成功、401、429、500、超时、无 Key 和 Key 零泄露。

### 坐席工作台

`web/console.html` 是零外部 CDN 的静态页。令牌只放在输入框和请求头里;WebSocket 通过子协议 `bearer.<token>` 认证,不写进 URL、浏览器历史或 console 日志。顶栏显示 WS 连接状态(断线指数退避重连)和 `/api/v1/readyz` 就绪状态。

- 会话列表:`GET /api/v1/sessions?state=active|closed&mine=1&limit=` 按租户列出通话,`mine=1` 只显示本坐席;点一下即可进入,不必手输 `call_id`。列表每 4 秒刷新。
- 三栏工作区:左会话、中实时转写(客户/坐席分色,告警句内联标红)、右「当前最该说的一句」+工单草稿。窄屏(≤960px)退化为单列。
- 键盘流:`Enter` 采纳、`E` 改写后采纳、`X` 忽略、`Alt+↑/↓` 切换通话、`?` 查看帮助;会话列表内 `↑/↓` 移动、`Enter` 进入。
- 依据:建议卡片的 `refs` 记录生成时的 Top-K 分块;点「依据」按需读取 `GET /api/v1/kb/docs/:doc_id`,展示文档标题、分类与命中分块原文。旧建议没有 `refs` 时不显示依据,不报错。
- 分阶段胶囊:建议区上方显示「规则 N ms → 知识 N ms → AI N ms」,数字来自 WS 帧/`last_stage` 的服务端实测,不写死。
- 设置抽屉:令牌、手动通话号、readyz 明细、敏感词热更、混合检索、Admin 录入与自演进都在这里,默认隐藏;admin 控件按 `GET /api/v1/me` 的角色启用。
- 「Aura 对比」抽屉(admin/supervisor):从 `/api/v1/pipeline/stats`、`/api/v1/policy` 和进程 `/proc` 读取规则/知识/AI 分阶段延迟、队列与过期丢弃、RSS/线程、策略版本、热生效/回滚耗时和最近影子回放;`scripts/compare-aura.sh` 可在终端一键输出同一组实测表。
- 「对比演示」全屏视图(admin/supervisor):左栏跑传统顺序阻塞(每句等 rules + KB + LLM 全完成),右栏跑 Aura 渐进并发(rules 先亮,KB/LLM 由有界 worker 补齐);同一段 5 句合成投诉连发会真实触发 `stale_dropped`。`GET /api/v1/compare/stream` 用 SSE 从单 fiber 推送真实快照,`POST /api/v1/compare/runs` 返回最终快照;两栏耗时、首屏加速比、RSS/线程和 WS lost 全部来自后端实测。1920×1080 下单屏完整呈现,不滚动。
- 「演化剧场」全屏视图(admin/supervisor):等宽 S-expr 语法高亮 + 行级 Diff;一键跑完「提炼提案 → 50 通影子回放 → 零重启热生效 → 实时命中 → 秒级回滚」。提案来自 `POST /api/v1/policy/proposals/typical`,历史样本来自 `POST /api/v1/policy/scenarios/seed`(50 通纯合成高危投诉);回放/生效/回滚全部走既有 policy API,实时命中通过真实转写接口写入并读取 `escalations` 轨迹。每个耗时徽章都是后端返回的 `latency_ms`,1920×1080 无滚动。
- 工单:一键调用 `POST /api/v1/tickets/:call_id/summary`,展示五字段,可一键回填 `issue/summary` 草稿字段。
- 角色来自 `GET /api/v1/me`(`tenant/agent/role`),后端仍二次校验 KB/evo/rules 的 admin 权限。

自动化契约检查:

```sh
AURA_BIN=/path/to/aura PGHOST=127.0.0.1 PGPORT=5432 PGUSER=postgres PGPASSWORD=... scripts/check-console.sh
```

当前 aura main 的 `aura test` 默认启用 Moving compaction;`aura run` 已在上游 #5907 默认关闭。2026-12-12 在包含 #5915(`0bce2bf`、`56273bf`)的 nightly 上复验:轻载时无变量可连续 3 轮通过,但重复的 WS-heavy e2e(多连接打开/关闭 + 推送)仍会因 Moving compaction 偶发丢帧/快照,导致 `ws-snap`/`kb-ws` 偶发失败;全量测试继续用 `AURA_ARENA_MOVING_COMPACT=0`。`aura run` 默认关闭,不受影响。主管 WS 快照与 `risk:scan!` 发布帧的顺序竞争已单独修复。本地全量测试命令:

```sh
AURA_ARENA_MOVING_COMPACT=0 aura test --preset prod --grant mutate:rebind,network,ffi
```

`check-console.sh` 校验静态页/无外部资源/Token 不进 URL、JS 语法、healthz/readyz、`/me` 角色、会话列表与 `mine=1`、建议 `refs`、KB 原文、KB 检索与 admin 录入、工单摘要、LLM 建议的 adopt/edit/dismiss 反馈、evo admin 权限、同屏对比双路径真实快照,以及带 `Sec-WebSocket-Protocol: bearer.<token>` 的 101 握手与子协议回显。

### 对比 Demo 录屏

```sh
export PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=aura
AURA_BIN=/path/to/aura scripts/record-demo-video.sh
```

脚本在临时端口（默认 `18197`）和独立库 `cs_demo_video` 启动干净服务，自动走完三幕并输出 `tmp/demo-video/aura-stage4-demo.webm`；视频目录与 `.webm`/`.mp4` 已加入 `.gitignore`，不进仓库。手动录屏与三幕脚本见 `docs/demo-video-guide.md`。


### 浏览器回归

`scripts/browser-e2e/run.sh` 用 Playwright/Chromium 跑真实坐席生命周期。工具链只是开发/测试依赖（`scripts/browser-e2e/package.json`），不进入运行时，也不影响页面零外部 CDN。

```sh
AURA_BIN=/path/to/aura PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=... \
  CS_E2E_PORT=18096 scripts/browser-e2e/run.sh
```

一条命令会：需要时用 `scripts/dev-up.sh` 在临时端口拉起服务并灌合成数据 → 打开页面 → 会话列表 → 实时转写/告警 → 展开知识溯源 → `Enter` 采纳 → `E` 改写采纳 → `X` 忽略 → 主管风险/提示/升级/质检 → 补必填/结束/确认工单 → 质检报告 → 知识导入/编辑/回滚 → 运营看板。每步打印耗时；同时检查浏览器 console 与后端接口状态。失败时在 `.browser-e2e/<时间>/` 保存 `failure-*.png` 与 `trace-admin.zip`，不提交。

### 演示剧本

```sh
AURA_BIN=/path/to/aura PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=... sim/demo.sh
```

`sim/demo.sh` 启动（或复用）服务，按时序回放一通 `call-demo-live` 合成通话，依次打印接入、转写/告警、知识召回/建议采纳、工单补全与确认、质检复盘、主管风险与租户指标。默认 18088 端口；`CS_BASE`/`CS_TOKEN` 可指向已有服务，`CS_DEMO_PORT`/`CS_DEMO_DB` 可改端口和库。演示结束服务保留，`scripts/dev-up.sh --stop` 停止。
