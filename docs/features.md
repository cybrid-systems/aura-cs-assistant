# 功能说明

> 从 [README](../README.md) 移出的功能细节：知识库运营、反馈闭环、主管台、活规则、渐进管线、运营看板与 Kafka。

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
