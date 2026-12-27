# 坐席助手

通话进行中，把客户 ASR 推来的转写文本收下来，用敏感词规则实时提醒坐席。后端是 [Aura](https://github.com/cybrid-systems/aura)，数据库是 PostgreSQL 19，经 [aura-pg](https://github.com/cybrid-systems/aura-pg) 0.1.0 访问。

这一版在文本接入、敏感词告警和词槽规则工单之上，接了知识推荐、DeepSeek V4.1 Flash 实时话术/工单摘要/演进提案，以及生产就绪探针、指标和工作台。文档按租户入库，客户说完一句就用 BM25 和 pgvector 两路召回；模型不可用时明确降级到本地模板。向量化默认用本地哈希，也可以换成 HTTP 嵌入服务，或本机的 ONNX 句向量。

## 快速开始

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

启动服务时建议设置 `GLIBC_TUNABLES=glibc.pthread.stack_cache_size=0`(bench/run.sh 已默认):长跑 800 请求的 RSS 峰值从 2.66 GB 降到 2.06 GB,不牺牲 WS。

默认增量 GC 已恢复（Aura `462ff70c1` 修复了请求 arena 持有对象、脏 quiescent M:N fiber 的 sweep 快照和 RootScan continuation 根扫描三处漏标）；需要逐周期检查根扫描时可加 `AURA_GC_LIVENESS_VERIFY=1`（已完成启动、warmup、R=8 open-loop 与闭环压测 0 missed-mark 验证）。`/suggestions` 支持 `?wait_ms=` 事件驱动长轮询（上限 5000 ms，响应头 `X-Aura-Wait-Ms` 返回等待时长）。

性能/隔离默认值：HTTP `/api/v1/kb/search` 默认单并发 + 约 200 req/s 节流（`CS_HTTP_SEARCH_WORKERS=1`、`CS_HTTP_SEARCH_RATE=200`，设 `CS_HTTP_SEARCH_WORKERS=0` 可关闭）；生产建议同时设置 `AURA_MALLOC_ARENA_MAX=16`、`AURA_GC_SLICE_US=2000`、`AURA_GC_PACE=cpu=2`（`bench/run.sh` 与 `scripts/bench-java-vs-aura.sh` 已默认），3+3 实测见 `bench/README.md` 2026-12-27 节。Webhook 服务器开启 `auth-in-handler` 与关闭逐请求 audit（`"audit" #f`），参数路由走原生快速匹配；无效 WebSocket 令牌现在返回 HTTP 401。

```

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

### 知识库运营

导入接口不引入 multipart：前端读取 `.md`/`.txt`/FAQ 文本后用 JSON 提交。`POST /api/v1/kb/import` 的 `dry_run=true` 与实际入库复用同一份分块结果，所以预览块数等于入库块数。Markdown 识别 1–6 级标题并写入 `kb_chunks.section_path`；FAQ 支持 `Q:/问：` 与 `A:/答：`，每个完整问答对成一篇文章和一个分块，问题进入标题与正文以提升 BM25。超长文件由前端拆分后分批提交，单次 content 上限 200000 字、分块上限 2000。

每次保存写入 `kb_doc_versions` 快照（`chunks_json` 保留当次分块）。回滚不删除历史：它按目标版本的正文和分块重新嵌入，生成新的当前版本，因此审计链完整。`kb_docs.version` 是当前版本，`updated_by` 记录最后一次编辑令牌的 agent。版本表与文档、分块一样启用 `ENABLE + FORCE ROW LEVEL SECURITY`。

### 反馈闭环与知识缺口

话术反馈支持 `adopt` / `edit` / `dismiss`；`edit` 保存 `final_text` 与 `feedback_at_ms`，旧 `adopt`/`dismiss` 行为不变。知识推荐反馈同样支持 `edit`（写 `kb_feedback.final_text`），用于后续归纳修订候选。`GET /api/v1/feedback/summary?from=&to=` 汇总 llm、fallback、kb 三个来源的采纳/改写/忽略/未反馈数与百分比；数字直接来自 `llm_suggestions` 与 `kb_recommendations/kb_feedback`，跨租户由 RLS 隔离。

客户 final 片段检索为空或最高融合分低于 `CS_KB_MISS_SCORE_MILLI`（默认 35，即 0.035）时写入 `kb_miss_log`。`GET /api/v1/kb/gaps` 取最近 500 条，用 `lib/kb/text` 的中文二字组特征做 Jaccard 贪心聚类（阈值 `CS_KB_GAP_SIM_MILLI`，默认 280）；返回代表问句、出现次数、示例和最近时间。管理抽屉「反馈与缺口」页可一键「补知识」，把缺口问题带入 FAQ 导入编辑器。

排序在 RRF 融合分上叠加有上限的反馈先验：分块历史 `adopt-dismiss` 差值 / 反馈数 × 10%，`CS_KB_FEEDBACK_RANK=0` 可关闭，默认开启。60 篇合成文档、40 条口语查询的 `scripts/eval-kb-onnx.sh` 实测（开启 vs 关闭）：local-hash Recall@1/3/5 = 0.750/0.875/0.975、MRR@5 = 0.831；ONNX 512 维 = 0.925/0.975/0.975、MRR@5 = 0.950。两次运行完全一致，空召回均为 0。

### 主管台、SLA 与质检

`CS_TOKENS` 新增 `supervisor` 角色。主管接口统一要求 `supervisor` 或 `admin`，`agent` 返回 403；风险规则写入仍只允许 `admin`。接口包括 `GET /api/v1/supervisor/sessions`、`GET/POST /api/v1/risk/rules`、`GET /api/v1/risk/events`、`POST /api/v1/risk/events/:id/handle`、`POST /api/v1/sessions/:call_id/coach`、`POST /api/v1/tickets/:call_id/escalate`、`GET /api/v1/ticket/escalations`、`POST /api/v1/ticket/escalations/:id/status`、`GET /api/v1/qa/reports` 与 `GET /api/v1/qa/reports/:call_id`。

风险规则默认每租户三条：urgent 告警（`urgent_alert`）、客户 final 后 N 秒无坐席回应（`agent_timeout`，默认 20 秒）、长通话（`long_call`，默认 900 秒）。urgent 告警在切片写入后立即检查；超时/长通话在主管请求或主管 WS 打开时惰性扫描，不新增常驻线程。`risk_events` 对同一通话同一规则唯一，避免重复打扰；事件通过 `hub:publish!` 推到 `/api/v1/supervisor/live`，坐席页通过普通 WS 收到 `type=coach` 横幅。

主管提示写 `coach_messages` 并推送到对应通话；升级写 `ticket_escalations` 与工单审计，状态 `open → acknowledged → closed`。通话结束时在 `intake:end` 内用 savepoint 生成 `qa_reports`，四项各 25 分：及时回应、告警处理、工单完整、建议采纳，分数与明细都来自该通话的合成记录。

### 活规则：策略 S-expr、影子回放与回滚

敏感词、风险/SLA 阈值和工单词槽现在统一成一份纯数据策略集，存在 `policy_versions`（按租户启用 FORCE RLS），进程内只保留解析后的快照。策略只接受白名单形式：

```lisp
(policy-set
  (version 7)
  (sensitive ("投诉" important sensitive #t) ("315" urgent risk #t))
  (risk (agent-timeout 20 important #t) (long-call 900 hint #t))
  (slot (service "phone" regex "(1[3-9][0-9]{9})" #t))
  (guide (kb-feedback-weight-milli 100))
  (escalation-rules
    (rule high-risk-combo
      (when (and (contains "投诉")
                 (>= hits 2)
                 (contains-any ("315" "媒体曝光" "法律诉讼"))))
      (then (escalate "urgent") (tag "高危组合") (priority 90)))))
```

解析器（`lib/policy/sexpr.aura`）不调用 `eval`，只接受 `policy-set` 下的 `version/sensitive/risk/slot/guide/escalation-rules`；符号/数字/布尔/带引号字符串之外的原子、未加引号的词和任何 `eval`/`mutate` 形式都会 400。

`escalation-rules` 是组合条件活规则：谓词只允许 `and/or/not/=/!=/>=/<=/>/</contains/contains-any/in`，字段只允许 `text/segment/hits/urgent-hits/text-length/speaker`，动作只允许 `escalate/tag/priority`；单条规则最多 8 层嵌套、96 个节点、8 个动作、32 条规则。非法算子、未知字段、超深嵌套和可执行形式在保存阶段直接拒绝。实时 `rules` 阶段用进程内快照求值，命中结果带规则名、动作和逐叶 `trace`（字段值/布尔结果），同时写 `policy_escalations`（FORCE RLS）供回放和审计查看。

接口（admin/supervisor）：

- `GET /api/v1/policy`、`GET /api/v1/policy/versions`、`GET /api/v1/policy/versions/:version`、`GET /api/v1/policy/audit`。
- `POST /api/v1/policy` 提交/编辑策略，生成待审版本。
- `POST /api/v1/policy/versions/:version/replay` 影子回放：用最近 50 通合成会话在内存里分别跑旧/新快照，返回敏感词新增/消除命中、SLA/长通话触发差异、词槽字段变化、组合条件升级规则新增/消除命中与逐叶轨迹和样例；只写 `policy_audit`，不写业务表。
- `POST /api/v1/policy/versions/:version/apply` 热生效：把策略写回 `alert_rules`/`risk_rules`/`ticket_slots` 并原子替换进程内快照，返回实测 `latency_ms`。
- `POST /api/v1/policy/versions/:version/rollback` 回滚到任意历史版本：复制目标 S-expr 生成新版本再热生效，不删除历史；一次事务内写版本并恢复规则，实测 `latency_ms` 稳定在 100 ms 内。
- `POST /api/v1/policy/proposals/generate` 从 `llm_suggestions.feedback='edit'` 的改写文本和 `kb_miss_log` 缺口里提炼 2–6 字候选，生成待审版本（不自动生效）；同时生成一条 `auto-combo-*` 组合条件升级候选，影子回放确认后再生效。
- `POST /api/v1/policy/proposals/typical` 基于当前活动策略生成一条 `typical-high-risk-*` 典型高危投诉组合规则候选（待审，不生效）。
- `POST /api/v1/policy/scenarios/seed` 幂等写入 50 通纯合成高危投诉历史，供影子回放演示；不产生告警、工单或质检。

匹配路径读同一份快照：`intake:hits` 用快照敏感词，`risk:rule-map` 用快照风险规则，`ticket/slot_rule` 用快照词槽覆盖。旧接口（`/api/v1/rules`、`/api/v1/risk/rules`、工单词槽保存）仍可用，写入后会同步生成一个 `api-sync` 版本，避免两套来源漂移。

契约检查：

```sh
AURA_BIN=/path/to/aura PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=... scripts/check-policy.sh
PGUSER=cs_app PGPASSWORD=... PGDATABASE=cs_rls scripts/check-rls.sh
```

`check-policy.sh` 覆盖非法/可执行形式拒绝、自动提案、典型提案与 50 通合成历史回放、影子回放差异（含组合条件升级命中轨迹）、热生效命中（批量差异写入）、回滚后不再命中、版本历史与审计；`check-rls.sh` 覆盖 `policy_versions`/`policy_audit`/`policy_escalations` 的跨租户隔离。

### 渐进式实时辅助管线

`h-segment` 只做确定性快路径：落转写、敏感词/风险告警、工单刷新入队，然后立即返回；知识检索和 AI 话术交给固定 worker 的有界队列，不按请求 spawn fiber。三阶段通过 WS `stage` 字段渐进到达：

| 阶段 | 内容 | 实测（`scripts/check-pipeline.sh`，本机） |
|---|---|---|
| `rules` | 敏感词、urgent 风险、工单任务入队 | 服务端 `rules_ms` P50/P95 13–16 ms |
| `kb` | BM25 + pgvector 知识卡、工单草稿 | 紧随规则帧；kb 帧带完整 `recommendations` |
| `llm` | DeepSeek/mock 话术 | 异步；同会话防抖，过期结果丢弃 |

同一通话每收一条客户 final 就递增原子版本；KB/LLM worker 在写库和推送前检查版本，过期任务分别计入 `kb_stale_dropped_total` / `llm_stale_dropped_total`。队列有界（`CS_PIPELINE_KB_QUEUE`、`CS_PIPELINE_LLM_QUEUE`、`CS_PIPELINE_LIVE_QUEUE`），满时丢弃并计 `pipeline_queue_dropped_total`；worker 数 `CS_PIPELINE_KB_WORKERS=2`、`CS_PIPELINE_LLM_WORKERS=4`、`CS_PIPELINE_LIVE_WORKERS=2`。`/api/v1/sessions/:call_id` 的 `last_stage` 保留最近一次三阶段耗时。

原同步语义只保留给既有 golden 测试（`CS_PIPELINE_SYNC=1`，由 `lib/e2e_body.aura` 设置）；`aura run`/浏览器默认走异步。

性能开关（#98/#99/#100）：工单主快照默认不渲染（`CS_SNAPSHOT_TICKET=1` 或 `GET /api/v1/sessions/:call_id?include=ticket` 兼容旧客户端），后台 ticket refresh 默认关闭（`CS_TICKET_BACKGROUND=1` 打开；启用时默认用独立连接池 `CS_TICKET_POOL_SIZE=2`，`CS_TICKET_REFRESH_POOL=0` 复用主池）；KB 文档/反馈缓存以写路径即时失效为主、TTL 兜底默认 `CS_KB_CACHE_TTL_MS=30000`；final customer segment 有界等待 pipeline 建议默认关闭（`CS_SUGGEST_WAIT_MS=0`，按需开启）。压测客户端 Aura completion 默认通过 `/suggestions?wait_ms=1000` 长轮询并由 `X-Aura-Wait-Ms` 扣除服务端等待（`--completion-wait-ms`）；Java 基线仍使用 4 ms 轮询（`--completion-poll-ms`）。`CS_PIPELINE_KB_WORKERS` / `CS_PIPELINE_LLM_WORKERS` 默认 6。

契约检查：

```sh
AURA_BIN=/path/to/aura PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=... scripts/check-pipeline.sh
```

覆盖：快路径响应、WS `rules/kb/llm` 三段帧、同会话连发 3 句只有最新一句的 AI 建议落库、`kb_stale_dropped_total` 计数。标准压测（异步）3 轮：HTTP 100%，会话 P50 348/360/363 ms（改造前 755 ms），混合 P50 400–407 ms，检索 P50 2169–2192 ms，RSS 峰值 1.28–1.32 GB，线程峰值 123–127，WS 仍 `lost=0`。

### 运营看板与本地 DX

`GET /api/v1/ops/overview?from=&to=`（admin，RLS 按租户）聚合：通话量（进行/结束）、知识推荐数与命中通话占比、`kb_miss_log` 缺口数、反馈来源、告警级别分布、风险事件状态、LLM 在线/降级次数与建议延迟 P50/P95。`llm_suggestions.latency_ms` 在生成建议时落库。数字全部来自业务表，不是进程级 `/metrics`。

`LLM_PRICE_PER_CALL_CNY` 可选；设置后看板按 `llm 调用数 × 单价` 显示估算成本，未设置只显示调用次数并提示。管理抽屉「运营看板」用原生 SVG/CSS 画告警/风险/LLM 分布，不引图表库、零外部 CDN。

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

### 可选 Kafka 事件总线

Kafka 默认完全关闭:未设置 `CS_KAFKA_BROKERS` 时不加载原生客户端,现有 HTTP + PG19 路径和全部离线测试不受影响。配置后:

```sh
export CS_KAFKA_BROKERS=127.0.0.1:9092
export CS_KAFKA_TRANSCRIPT_TOPIC=cs.transcripts
export CS_KAFKA_EVENTS_TOPIC=cs.events
export CS_KAFKA_GROUP=cs-assistant
export CS_KAFKA_CLIENT_ID=cs-assistant
export AURA_KAFKA_EXT="$PWD/vendor/aura-kafka/native/libaura_kafka_ext.so"
```

- 转写 topic 的消息是 JSON:`tenant_id`、`call_id`、`segment_index`、`speaker`、`text`、`start_ms`、`end_ms`、`is_final`。consumer 按 `tenant_id` 隔离,复用 `lib/intake` 的 `(tenant_id, call_id, segment_index)` 唯一约束做幂等;stored 后触发 KB/LLM/WS 推送,重复消息只计 duplicate。
- 领域事件 topic 发布 `event_type`、`tenant_id`、`call_id`、`ts_ms`、`payload`;覆盖 `alert.hit`、`ticket.confirmed`、`evo.approved`、`evo.rolled_back`。事件不含 Token/密钥。
- Kafka 失败只记结构化告警并递增 `kafka_*` 指标,不阻断 HTTP/WS。启用时 `/api/v1/readyz` 的 `checks.kafka` 参与 200/503;`/metrics` 有 consumed/duplicates/produced/errors/ready。
- 离线门禁:`scripts/check-kafka.sh`(测试用 `CS_KAFKA_MOCK=1` 的 sink,不启 native);真实 broker 冒烟设置 `CS_KAFKA_SMOKE=1` 和 `CS_KAFKA_BROKERS`。依赖和原生库由 `vendor/aura-kafka` 提供,默认不加载。

### 可观测性与生产部署

- `GET /api/v1/healthz`:进程在监听;`GET /api/v1/health` 保留兼容。
- `GET /api/v1/readyz`:检查 PG/迁移、ONNX(启用时)、LISTEN;任一未就绪返回 503。
- Prometheus 文本:独立 `CS_METRICS_PORT`(部署默认 9090)上的 `GET /metrics`;主端口也有 `GET /api/v1/metrics` 兼容。包含 HTTP 请求/延迟、WS active/push 帧、LISTEN 重连、KB 检索耗时/空召回、LLM 成功/失败/降级、evo 采纳/回滚和规则版本。
- JSON 行日志由 `CS_LOG_JSON=1` 开启(容器镜像默认);事件字段只含 provider/model/status/reason 等,不输出 Token、API Key 或密码。

本地探针:

```sh
AURA_BIN=/path/to/aura AURA_PATH="$PWD/vendor" \
  PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=aura PGDATABASE=cs_bench \
  scripts/check-observability.sh
PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=aura scripts/check-prod-db.sh
```

生产编排在 [`deploy/`](deploy/):非 root Dockerfile、PG19+pgvector、`cs_app` 非 superuser RLS 初始化、单/双实例 Compose。详见 [deploy/README.md](deploy/README.md)。

## 架构

```
ASR 文本  --HTTP-->  接入 lib/intake
                         |-- PostgreSQL 19（aura-pg main，含 vector）
                         |-- 敏感词 lib/alert（std/text 的 Aho-Corasick）
                         |-- 规则 lib/rules（数据热更 rules:rows）
                         |-- 工单 lib/ticket（可插拔引擎，当前是词槽规则）
                         +-- 知识 lib/kb（BM25 + pgvector，RRF 融合）
坐席页 web/console.html <--WebSocket-- lib/http（std/websocket）
                         <--SSE--       GET /api/v1/sessions/:call_id/events
```

模块：

| 路径 | 这一版 |
| --- | --- |
| `lib/intake` | 会话开始、转写片段、会话结束 |
| `lib/alert` | 多模式匹配；同一通话同一词 5 分钟内不重复告警 |
| `lib/rules` | 告警规则存 PostgreSQL，变更写审计，并原子换上新数据（rules:rows） |
| `lib/ticket` | 工单引擎、词槽抽取、模板热更新、草稿和初始化生成器 |
| `lib/http` | 方法路由、路径参数、静态页、WebSocket、SSE |
| `lib/kb` | 知识文档、分块、BM25 与 pgvector 双路召回、推荐卡片和采纳反馈 |
| `lib/evo` | 采纳率、候选提案、离线回放和规则数据热更；工单配置仍 `mutate:rebind` |

只对 `is_final=true` 的片段做匹配。部分结果会入库，但不会告警。告警带 `anchor_index`，坐席页可以点回原句。

### 接口

| 方法 | 路径 | 作用 |
| --- | --- | --- |
| `POST` | `/api/v1/sessions` | `{call_id, agent_id, started_at_ms}` |
| `POST` | `/api/v1/sessions/:call_id/segments` | `{segment_index, speaker, text, start_ms, end_ms, is_final}` |
| `POST` | `/api/v1/sessions/:call_id/end` | `{ended_at_ms}` |
| `GET` | `/api/v1/sessions/:call_id` | 当前转写、告警、知识推荐与升级快照；默认不含工单（`?include=ticket` 或 `CS_SNAPSHOT_TICKET=1` 可恢复旧行为） |
| `GET` | `/api/v1/sessions/:call_id/events` | 同一份视图的 SSE。先一条 `snapshot`，之后每条 `update` |
| `GET` | `/api/v1/sessions/:call_id/suggestions` | 当前建议列表；`?wait_ms=` 事件驱动长轮询（上限 5000 ms），命中建议或超时返回，响应头 `X-Aura-Wait-Ms` 记录等待时长 |
| `GET` | `/api/v1/live` | WebSocket。查询参数 `call_id`；令牌用 `Authorization` 或 `Sec-WebSocket-Protocol: bearer.<token>` |
| `GET` | `/api/v1/healthz` | 进程存活探针 |
| `GET` | `/api/v1/readyz` | PG/迁移、ONNX、LISTEN、Kafka（启用时）就绪；未就绪 503 |
| `GET` | `/api/v1/metrics` | 主端口 Prometheus 文本 |
| `GET` | `/metrics` | 独立 `CS_METRICS_PORT`（部署默认 9090）的 Prometheus 文本 |
| `GET` | `/api/v1/me` | `{tenant,agent,role}`，工作台角色门控 |
| `GET` | `/api/v1/rules` | 本租户规则 |
| `POST` | `/api/v1/rules` | `{word, level, group, enabled}`，成功后立即生效。`PUT` 返回 405，`Allow` 列出已注册方法 |
| `GET` | `/api/v1/rules/audit` | 本租户告警规则变更记录 |
| `GET` | `/api/v1/tickets/:call_id` | 当前草稿（后台刷新关闭时按需重算，与旧快照的 `ticket` 字段一致） |
| `POST` | `/api/v1/tickets/:call_id/fields` | `{field_key, value}`，人工修改，来源记为 `user` |
| `POST` | `/api/v1/tickets/:call_id/summary` | AI 五字段摘要（LLM/本地兜底） |
| `POST` | `/api/v1/tickets/:call_id/confirm` | 通话结束后确认。必填没填会拒绝 |
| `GET` | `/api/v1/ticket/config` | 当前已装上的模板、字段、词槽 |
| `POST` | `/api/v1/ticket/slots` | 热更新一个词槽 |
| `POST` | `/api/v1/ticket/templates` | 热更新一个模板及其字段 |
| `POST` | `/api/v1/ticket/init` | 按字段表和可选样例生成初始配置，不落库 |
| `POST` | `/api/v1/ticket/init/apply` | 保存生成结果并热更新 |
| `GET` | `/api/v1/ticket/audit` | 本租户工单配置变更记录 |
| `GET` | `/api/v1/kb/docs` | 本租户知识文档（含 `version/chunks/updated_by`） |
| `POST` | `/api/v1/kb/docs` | `{doc_id?, title, category?, content, tags?}`，切块并写入向量。同一 `doc_id` 会整篇替换并追加版本 |
| `GET` | `/api/v1/kb/docs/:doc_id` | 原文、分块（含 `section_path`）与当前版本；agent 可读 |
| `POST` | `/api/v1/kb/import` | `{format:"md"\|"txt"\|"faq", filename?, title?, category?, tags?, content, dry_run?, doc_id?}`；Markdown 按标题层级、FAQ 按 Q/A 对成块。`dry_run` 只返回预览，块数与实际入库一致；admin |
| `GET` | `/api/v1/kb/docs/:doc_id/versions` | 版本历史（版本、块数、编辑者、时间） |
| `POST` | `/api/v1/kb/docs/:doc_id/rollback` | `{version}`；按该版本原文重新切块/嵌入，当前版本号继续递增；admin |
| `DELETE` | `/api/v1/kb/docs/:doc_id` | 删除文档及其分块、版本 |
| `POST` | `/api/v1/kb/search` | `{query, top_k?}`，手动试双路检索 |
| `GET` | `/api/v1/sessions/:call_id/recommendations` | 本通话已经推过的推荐 |
| `POST` | `/api/v1/recommendations/:rec_id/feedback` | `{action: "adopt" 或 "dismiss"}` |
| `POST` | `/api/v1/llm/suggestions/:id/feedback` | `{action:"adopt"\|"edit"\|"dismiss", final_text?}`；`edit` 必须带改写后的 `final_text` |
| `GET` | `/api/v1/feedback/summary` | `?from&to`（毫秒）；按 llm/fallback/kb 统计采纳、改写、忽略、未反馈与比率；admin |
| `GET` | `/api/v1/kb/gaps` | `?limit`；按中文二字组聚类 `kb_miss_log` 的高频缺口；admin |
| `GET` | `/api/v1/supervisor/sessions` | 全租户进行中通话 + 未处理风险事件；supervisor/admin |
| `GET` | `/api/v1/risk/rules` | 风险规则；supervisor/admin |
| `POST` | `/api/v1/risk/rules` | `{rule_key,kind,threshold,level,enabled}`；admin |
| `GET` | `/api/v1/risk/events` | `?status=open\|handled&limit`；supervisor/admin |
| `POST` | `/api/v1/risk/events/:id/handle` | 标记风险事件已处理；supervisor/admin |
| `POST` | `/api/v1/sessions/:call_id/coach` | `{text}`；写 `coach_messages` 并推送到坐席 WS；supervisor/admin |
| `POST` | `/api/v1/tickets/:call_id/escalate` | `{to_agent?,reason?}`；supervisor/admin |
| `GET` | `/api/v1/ticket/escalations` | `?call_id`；升级记录；supervisor/admin |
| `POST` | `/api/v1/ticket/escalations/:id/status` | `{status:"acknowledged"\|"closed"}`；supervisor/admin |
| `GET` | `/api/v1/qa/reports` | 质检报告列表；supervisor/admin |
| `GET` | `/api/v1/qa/reports/:call_id` | 单通质检明细；supervisor/admin |
| `GET` | `/api/v1/ops/overview` | `?from&to`；租户通话/知识/反馈/告警/风险/LLM/延迟聚合；admin |
| `GET` | `/api/v1/evo/metrics` | 本租户采纳率。查询参数 `template_id` 按模板键过滤 |
| `GET` | `/api/v1/evo/proposals` | 本租户演进提案 |
| `POST` | `/api/v1/evo/proposals/generate` | 从坐席修改样本生成提案并离线回放。可选 `sensitive_word` |
| `POST` | `/api/v1/evo/proposals/:id/replay` | 重跑离线回放 |
| `POST` | `/api/v1/evo/proposals/:id/approve` | 回放通过后审批，先提交数据库，再重载规则数据；工单配置仍 `mutate:rebind` |
| `POST` | `/api/v1/evo/proposals/:id/reject` | 拒绝提案 |
| `POST` | `/api/v1/evo/proposals/:id/rollback` | 恢复生效前快照并重载规则数据;工单配置 rebind |

出站调用用 `http-request` 末尾的 `'response` 读取状态码和响应头，JSON 正文不再另带状态。WebSocket 和 HTTP 共用 `CS_HTTP_PORT`。坐席页连当前页面的主机和端口，路径是 `/live`；`/api/v1/live` 同样可以升级。`GET /api/v1/health` 只回答服务是否在听。

`speaker` 取 `customer` 或 `agent`。`level` 取 `important`、`hint` 或 `urgent`。同一 `segment_index` 重复提交不会再次告警。

### 工单

引擎按名字注册。这一版只有 `slot-rule`。以后要加大模型或本地小模型，注册一个同样签名的过程即可：入参是转写、告警、模板和已有草稿，返回带 `value`、`source`、`confidence` 的字段列表。

词槽有三种抽取器：

| 抽取器 | 规则 |
| --- | --- |
| `regex` | ECMAScript 正则，按码位匹配。有捕获组时取值是第一组，并要求命中不是更长编号的一段。姓名取「我姓」后的一个字；地址取「地址在」或「住在」后、到标点为止的文本 |
| `keyword` | 用 `\|` 分开的词，取最长命中，置信度较低 |
| `dictionary` | `表面词=标准值`，同样取最长命中。枚举字段只会留下值域里的值 |

每个 final 片段都会重跑抽取，更新来源仍是 `slot` 的字段。坐席改过的字段保持 `user`，不再覆盖。通话结束再生成一版，状态变成 `ready`。摘要默认是 `{first} {alerts} {slots}`：客户第一句、告警原句、已填词槽。确认之后状态是 `confirmed`，抽取和修改都停。

模板和词槽存在各自的表里。变更和告警规则一样：事务里写库并提交，再把整份配置 rebind 上去、写审计。rebind 失败就换回旧定义，并按提交前的快照把库写回去。

`POST /api/v1/ticket/init` 根据字段名、类型、枚举和可选样例给出初始映射。对得上的标 `recommended`（电话、订单号、姓名、地址、日期、枚举词典；样例里出现的值会提高置信度）。敏感字段（证件、银行卡、密码）标成不填充。摘要类字段走模板拼接。对不上的标 `manual`，由实施人员补规则后再 `init/apply`。新租户第一次启动会装一份「服务工单」模板，供上面的样例通话使用。

### 演进

确认工单时记下每个字段的自动抽取原值、坐席最终值、来源和客户转写。`GET /api/v1/evo/metrics` 按模板和字段给出已确认工单数、填充率、自动采纳率、人工修改率和人工补填率。采纳率的分母是原来抽到非空值的字段，修改率是其中被改成 `user` 的占比，补填率的分母是原来为空的字段。

`POST /api/v1/evo/proposals/generate` 用这些样本归纳候选，不调用模型。枚举字段若被坐席改成合法值，且客户原句里稳定出现未登录的汉字表面词，就提案往词典追加 `表面词=标准值`。文本字段若坐席填入的值直接出现在客户原句里，关键词字段追加这个值，正则字段则把稳定前缀并进现有捕获式。请求体可以带 `sensitive_word` 提交敏感词提案。`evo:register-llm-proposer!` 留给以后的语言模型提案，默认不注册。

每条提案先在内存里用当前配置和候选配置重跑本租户已确认通话，不改工作区也不写抽取结果。`regressed` 为 0 且 `improved` 大于 0 才算 `gate_passed`。回放没通过不能审批。审批先提交数据库，再重载规则数据，并写 `evo_audit`；工单配置仍 `mutate:rebind`。失败就按提交前的快照把库写回去。回滚同样先改库再重载规则数据。坐席页「演进」页签可以看到这些数和按钮。

### 知识推荐

文档按 `tenant_id` 隔离。正文先按空行分成段，段内再在标点处切开，最后保证每块不超过 160 字。每块用当前向量引擎嵌入，写入不限维度的 `vector`。旧的 `kb_entries` 只有三维冒烟向量、也没有租户列，启动时如果还是这张占位表就删掉。已经建成的 `vector(128)` 列会改成不限维度，原来的 128 维数据还在。

向量引擎按名字注册，和工单引擎一样：

| 引擎 | 环境变量 | 行为 |
| --- | --- | --- |
| `local-hash` | 默认，`CS_EMBED_ENGINE` 不设或设成这个 | 中文二字组和词做特征哈希，再 L2 归一化，固定 128 维。没有外部依赖，测试和 CI 用它 |
| `http` | `CS_EMBED_URL`、`CS_EMBED_MODEL`、`CS_EMBED_KEY` | `POST` 到兼容 OpenAI `/v1/embeddings` 的地址。调用带 `'response`，好读取状态码。返回的向量如果不是 128 维，会投影到 128 维再入库 |
| `onnx` | `CS_EMBED_ENGINE=onnx`，以及 `CS_EMBED_MODEL_PATH`、`CS_EMBED_VOCAB_PATH`。可选 `CS_EMBED_POOLING`（默认 `cls`）、`CS_EMBED_MAX_LEN`（默认 `512`）、`CS_EMBED_THREADS`、`CS_EMBED_DIM` | 调 aura-onnx 的 `onnx:make-embedder` / `onnx:embed`。维度跟模型走，不投影。`CS_EMBED_DIM` 设了就必须和输出一致 |

客户一句 `is_final=true` 的转写到达后才检索。稀疏路是纯 Aura 的中文 BM25（二字组 + 词），不装 PostgreSQL 分词扩展。稠密路用 pgvector 的 `<=>` 取余弦距离最近的块。两路名次做 RRF 融合，丢掉低分噪声，返回标题、话术片段、来源、`bm25_score`、`vec_score` 和融合 `score`。同一通话里同一分块只推荐一次。结果经 WebSocket 推送，也会出现在会话快照和 SSE 里。

坐席页右侧有「知识推荐」。卡片上是标题、话术和得分，「采纳」「忽略」会立刻把状态写回去。

## 租户、角色与 RLS

- 每个请求从 `CS_TOKENS` 解析 `tenant`/`agent`/`role`,HTTP 和 WS 握手共用同一份令牌表;缺失或伪造令牌返回 401,已认证但角色不足返回 403。`readonly` 只能读,`agent` 能读写业务数据(会话、转写、反馈),`supervisor` 可读全租户会话、处理风险事件、发送提示、升级工单与查看质检,但不能改规则/知识/工单配置;`admin` 才能改规则、工单配置、知识文档和演进提案。
- 业务表启用 `FORCE ROW LEVEL SECURITY`(`call_sessions`、转写、告警、工单、知识切片/推荐、演进记录等),策略读 `current_setting('app.tenant_id', true)`;每个请求的事务用 `SET LOCAL app.tenant_id/app.admin`。启动/全局配置重载显式走 admin 上下文,普通请求拿不到 admin 位。
- 生产必须用**非 superuser** 业务角色(superuser 会绕过 RLS)。本地示例:

```sh
# 超级用户建库/扩展;业务角色只拿 DDL 需要的 schema 权限
psql -U postgres -c "CREATE ROLE cs_app LOGIN PASSWORD 'cs_app' NOSUPERUSER"
psql -U postgres -c "CREATE DATABASE cs_rls OWNER cs_app"
psql -U postgres -d cs_rls -c "CREATE EXTENSION vector"
export PGUSER=cs_app PGPASSWORD=cs_app PGDATABASE=cs_rls
bash scripts/check-rls.sh          # 跨租户读写/缺失 tenant 隔离
bash scripts/check-auth.sh         # 401/403/WS 握手(需实例在 18081)
```

## 跨实例 WS 推送

实例写入新转写/推荐后,`lib/live/push` 先本地 `hub:publish!`,再 `pg_notify('cs_live', ...)`;每个实例有一条独立 `LISTEN` 连接(断线指数退避重连),按 `tenant`/`call` 路由,`origin` 等于自己的事件忽略。`CS_INSTANCE_ID` 用于区分实例(默认端口+时间)。

```sh
bash scripts/check-multi-instance.sh   # 起 A/B 两个实例,WS 连 A,B 写入,A 收到;其他租户不收到
```

## 已知缺口

热更新、同一端口上的 WebSocket、带状态码的 `http-request`、按码位的正则、`webhook:sse`，以及标准库回调里的哈希写入，用的都是当前 main 上已经合入的能力。prod 现在接受 `mutate:rebind`、`network` 和 `ffi`（[aura#5904](https://github.com/cybrid-systems/aura/issues/5904) 已合入 `a76213c`），ONNX 模式不再需要切到 `ci`。aura-onnx 会从包目录自动查找原生库（[aura-onnx#2](https://github.com/cybrid-systems/aura-onnx/issues/2) 已合入 `59848f1`），项目的 `native/` 即可。`vector-set!` 在 prod 下不可用，本地哈希把向量一次性做成，不逐维改。
