# 坐席助手

通话进行中，把客户 ASR 推来的转写文本收下来，用敏感词规则实时提醒坐席。后端是 [Aura](https://github.com/cybrid-systems/aura)，数据库是 PostgreSQL 19，经 [aura-pg](https://github.com/cybrid-systems/aura-pg) 0.1.0 访问。

这一版在文本接入和敏感词告警之上，加了项目版的词槽规则工单：通话中按租户模板预填，通话结束生成草稿，坐席改完再确认。知识推荐（`lib/kb`）仍只留了模块位置。大模型和小模型引擎还没接，接口已经留好。

## 快速开始

需要 Linux 上的 Aura nightly，以及本机可连的 PostgreSQL 19。

```sh
curl -fsSL https://raw.githubusercontent.com/cybrid-systems/aura/main/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"

# 库和账号按需自建。下面是一套本地示例。
# docker run --rm -p 5432:5432 -e POSTGRES_USER=aura -e POSTGRES_PASSWORD=aura -e POSTGRES_DB=cs postgres:19

export PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=aura PGDATABASE=cs
export CS_TOKENS=demo:demo-token
export CS_HTTP_HOST=127.0.0.1 CS_HTTP_PORT=8080

aura run --grant network
```

另一个终端回放一通合成通话：

```sh
export PATH="$HOME/.local/bin:$PATH"
aura --preset dev --grant network sim/replay.aura
```

浏览器打开 <http://127.0.0.1:8080/>，令牌填 `demo-token`，通话编号填 `call-demo-001`，点「开始监听」。页面上会看到转写和告警。默认词包括：投诉、315、媒体曝光、法律诉讼、退款。

再回放一通带工单字段的合成通话：

```sh
CS_FIXTURE=sim/sample-ticket.json CS_TOKEN=demo-token aura --preset dev --grant network sim/replay.aura
```

坐席页通话编号改成 `call-ticket-001`，右侧「工单」页会看到预填。默认模板会抽出姓名、手机号、订单号、型号、地址、问题类型，并把诉求摘要拼出来。低置信字段带红框。改完点「保存修改」，通话结束后点「确认工单」。确认之后不能再改。

`CS_TOKENS` 的格式是 `租户:令牌`，多个租户用逗号隔开。请求带 `Authorization: Bearer <令牌>`。热更新依赖 `mutate :rebind`，所以进程用 dev 预设，并额外授予 network。prod 预设目前加不了这项能力，见 [aura#5885](https://github.com/cybrid-systems/aura/issues/5885)。

测试会清空 `PGDATABASE` 里的业务表，不要指向有数据的库：

```sh
aura test --preset dev --grant network
```

## 架构

```
ASR 文本  --HTTP-->  接入 lib/intake
                         |-- PostgreSQL 19（aura-pg 连接池）
                         |-- 敏感词 lib/alert（std/text 的 Aho-Corasick）
                         |-- 规则 lib/rules（set-code + mutate :rebind）
                         +-- 工单 lib/ticket（可插拔引擎，当前是词槽规则）
坐席页 web/console.html <--长轮询-- lib/http（std/webhook）
```

模块：

| 路径 | 这一版 |
| --- | --- |
| `lib/intake` | 会话开始、转写片段、会话结束 |
| `lib/alert` | 多模式匹配；同一通话同一词 5 分钟内不重复告警 |
| `lib/rules` | 告警规则存 PostgreSQL，变更写审计，并用 rebind 换上新词表 |
| `lib/ticket` | 工单引擎、词槽抽取、模板热更新、草稿和初始化生成器 |
| `lib/http` | 路由、静态页、长轮询 |
| `lib/kb` | 占位。后续做本地向量检索 |

只对 `is_final=true` 的片段做匹配。部分结果会入库，但不会告警。告警带 `anchor_index`，坐席页可以点回原句。

### 接口

| 方法 | 路径 | 作用 |
| --- | --- | --- |
| `POST` | `/api/v1/sessions/start` | `{call_id, agent_id, started_at_ms}` |
| `POST` | `/api/v1/sessions/segments` | `{call_id, segment_index, speaker, text, start_ms, end_ms, is_final}` |
| `POST` | `/api/v1/sessions/end` | `{call_id, ended_at_ms}` |
| `GET` | `/api/v1/live` | `call_id`、`after_segment`、`after_alert`、`wait_ms`（最长 20 秒） |
| `GET` | `/api/v1/rules` | 本租户规则 |
| `POST` | `/api/v1/rules/upsert` | `{word, level, group, enabled}`，成功后立即生效 |
| `GET` | `/api/v1/rules/audit` | 本租户告警规则变更记录 |
| `GET` | `/api/v1/ticket` | `call_id`，当前草稿 |
| `POST` | `/api/v1/ticket/field` | `{call_id, field_key, value}`，人工修改，来源记为 `user` |
| `POST` | `/api/v1/ticket/confirm` | `{call_id}`，通话结束后确认。必填没填会拒绝 |
| `GET` | `/api/v1/ticket/config` | 当前已装上的模板、字段、词槽 |
| `POST` | `/api/v1/ticket/slots/upsert` | 热更新一个词槽 |
| `POST` | `/api/v1/ticket/templates/upsert` | 热更新一个模板及其字段 |
| `POST` | `/api/v1/ticket/init` | 按字段表和可选样例生成初始配置，不落库 |
| `POST` | `/api/v1/ticket/init/apply` | 保存生成结果并热更新 |
| `GET` | `/api/v1/ticket/audit` | 本租户工单配置变更记录 |

`speaker` 取 `customer` 或 `agent`。`level` 取 `important`、`hint` 或 `urgent`。同一 `segment_index` 重复提交不会再次告警。

### 工单

引擎按名字注册。这一版只有 `slot-rule`。以后要加大模型或本地小模型，注册一个同样签名的过程即可：入参是转写、告警、模板和已有草稿，返回带 `value`、`source`、`confidence` 的字段列表。

词槽有三种抽取器：

| 抽取器 | 规则 |
| --- | --- |
| `regex` | ECMAScript 正则。有捕获组时取值是第一组，并要求命中不是更长编号的一段。`after:我姓:1` 或 `after:地址在,住在:32` 按字符截取前缀后面的文本 |
| `keyword` | 用 `\|` 分开的词，取最长命中，置信度较低 |
| `dictionary` | `表面词=标准值`，同样取最长命中。枚举字段只会留下值域里的值 |

每个 final 片段都会重跑抽取，更新来源仍是 `slot` 的字段。坐席改过的字段保持 `user`，不再覆盖。通话结束再生成一版，状态变成 `ready`。摘要默认是 `{first} {alerts} {slots}`：客户第一句、告警原句、已填词槽。确认之后状态是 `confirmed`，抽取和修改都停。

模板和词槽存在各自的表里。变更和告警规则一样：事务里写库、把整份配置 rebind 上去、写审计；rebind 失败就换回旧定义并回滚。配置渲染成一条字符串，避免大段嵌套字面量把后续 rebind 卡住。

`POST /api/v1/ticket/init` 根据字段名、类型、枚举和可选样例给出初始映射。对得上的标 `recommended`（电话、订单号、姓名、地址、日期、枚举词典；样例里出现的值会提高置信度）。敏感字段（证件、银行卡、密码）标成不填充。摘要类字段走模板拼接。对不上的标 `manual`，由实施人员补规则后再 `init/apply`。新租户第一次启动会装一份「服务工单」模板，供上面的样例通话使用。

## 已知缺口

Aura 和 aura-pg 里下面这些能力还没有，本仓库用最小办法绕开，并记了 issue：

| 缺口 | 本仓库的做法 | Issue |
| --- | --- | --- |
| 没有 WebSocket 服务端 | 坐席页用 HTTP 长轮询 | [aura#5882](https://github.com/cybrid-systems/aura/issues/5882) |
| `std/webhook` 不能流式响应，也不能按路径参数或同一路径多方法分发 | 参数放查询字符串；规则更新用单独路径 | [aura#5883](https://github.com/cybrid-systems/aura/issues/5883) |
| `http-get` / `http-post` 不能带请求头 | 模拟器和测试用 `std/socket` 自己拼 HTTP | [aura#5884](https://github.com/cybrid-systems/aura/issues/5884) |
| prod 预设不能只打开 `mutate:rebind` | 服务跑在 dev 预设上 | [aura#5885](https://github.com/cybrid-systems/aura/issues/5885) |
| aura-pg 的 CI 没有 PostgreSQL 19；索引里的 0.1.0 还没有 main 上的迁移 | 本仓库 CI 用 `postgres:19`，建表语句写在 `lib/db.aura` | [aura-pg#21](https://github.com/cybrid-systems/aura-pg/issues/21) |
| 没有 vector / pgvector 类型 | 这一版不做知识推荐 | [aura-pg#22](https://github.com/cybrid-systems/aura-pg/issues/22) |
| `regex-find` 按字节匹配，`.` 对不齐汉字 | 姓名、地址用 `after:` 按字符截取 | 尚未建单 |
| 较大的嵌套字面量 rebind 之后，下一次 rebind 会被 `commit-not-ready` 拒绝 | 工单配置热更新用一条字符串，不把整棵表嵌进定义 | 尚未建单 |
