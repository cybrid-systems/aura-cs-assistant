# 架构与接口

> 从 [README](../README.md) 移出的架构图、模块表、HTTP/WS 接口表、工单、演进与知识推荐细节。

## 总览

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
