# 坐席助手

通话进行中，把客户 ASR 推来的转写文本收下来，用敏感词规则实时提醒坐席。后端是 [Aura](https://github.com/cybrid-systems/aura)，数据库是 PostgreSQL 19，经 [aura-pg](https://github.com/cybrid-systems/aura-pg) 0.1.0 访问。

这一版在文本接入和敏感词告警之上，加了项目版的词槽规则工单：通话中按租户模板预填，通话结束生成草稿，坐席改完再确认。知识推荐（`lib/kb`）仍只留了模块位置。大模型和小模型引擎还没接，接口已经留好。

## 快速开始

需要 Linux 上包含当前 main（尚未打 tag）的 Aura nightly，以及本机可连的 PostgreSQL 19，并装好 pgvector。

```sh
curl -fsSL https://raw.githubusercontent.com/cybrid-systems/aura/main/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"

# 库和账号按需自建。下面是一套本地示例，镜像里已经带了 pgvector。
# docker run --rm -p 5432:5432 -e POSTGRES_USER=aura -e POSTGRES_PASSWORD=aura -e POSTGRES_DB=cs pgvector/pgvector:pg19

export PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=aura PGDATABASE=cs
export CS_TOKENS=demo:demo-token
export CS_HTTP_HOST=127.0.0.1 CS_HTTP_PORT=8080

aura run --preset prod --grant mutate:rebind,network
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

`CS_TOKENS` 的格式是 `租户:令牌`，多个租户用逗号隔开。请求带 `Authorization: Bearer <令牌>`。浏览器的 WebSocket 不能自带这个头，所以坐席页把令牌放在查询参数 `token` 里，别的客户端仍然可以带头。

热更新希望只靠 `(mutate :rebind ...)`。进程用 prod 预设，并授予 `mutate:rebind` 和 `network`（`net` 同样）。`set-code` 和 `mutate :set-body` 会被拒绝。当前 main 上，从文件加载的定义不进入可 rebind 的工作区，而建立工作区又要 `set-code`，所以 rebind 返回 `no-workspace`。规则和工单配置在 rebind 失败时用 `eval` 装上同一份定义，热更新仍然生效；rebind 一旦返回 `#t` 就改走 rebind。

测试会清空 `PGDATABASE` 里的业务表，不要指向有数据的库。库里需要 `CREATE EXTENSION vector`（`pgvector/pgvector:pg19` 镜像已带扩展）：

```sh
aura test --preset prod --grant mutate:rebind,network
```

## 架构

```
ASR 文本  --HTTP-->  接入 lib/intake
                         |-- PostgreSQL 19（aura-pg main，含 vector）
                         |-- 敏感词 lib/alert（std/text 的 Aho-Corasick）
                         |-- 规则 lib/rules（mutate :rebind）
                         +-- 工单 lib/ticket（可插拔引擎，当前是词槽规则）
坐席页 web/console.html <--WebSocket-- lib/http（std/websocket）
                         <--SSE--       GET /api/v1/sessions/:call_id/events
```

模块：

| 路径 | 这一版 |
| --- | --- |
| `lib/intake` | 会话开始、转写片段、会话结束 |
| `lib/alert` | 多模式匹配；同一通话同一词 5 分钟内不重复告警 |
| `lib/rules` | 告警规则存 PostgreSQL，变更写审计，并用 rebind 换上新词表 |
| `lib/ticket` | 工单引擎、词槽抽取、模板热更新、草稿和初始化生成器 |
| `lib/http` | 方法路由、路径参数、静态页、WebSocket、SSE |
| `lib/kb` | pgvector 冒烟（写入合成向量并做最近邻）。推荐器还没做 |

只对 `is_final=true` 的片段做匹配。部分结果会入库，但不会告警。告警带 `anchor_index`，坐席页可以点回原句。

### 接口

| 方法 | 路径 | 作用 |
| --- | --- | --- |
| `POST` | `/api/v1/sessions` | `{call_id, agent_id, started_at_ms}` |
| `POST` | `/api/v1/sessions/:call_id/segments` | `{segment_index, speaker, text, start_ms, end_ms, is_final}` |
| `POST` | `/api/v1/sessions/:call_id/end` | `{ended_at_ms}` |
| `GET` | `/api/v1/sessions/:call_id` | 当前转写、告警和工单快照 |
| `GET` | `/api/v1/sessions/:call_id/events` | 同一份视图的 SSE。先一条 `snapshot`，之后每条 `update` |
| `GET` | `/api/v1/live` | WebSocket。查询参数 `call_id`，令牌用 `Authorization` 或 `token` |
| `GET` | `/api/v1/rules` | 本租户规则 |
| `POST` | `/api/v1/rules` | `{word, level, group, enabled}`，成功后立即生效。`PUT` 返回 405，`Allow` 列出已注册方法 |
| `GET` | `/api/v1/rules/audit` | 本租户告警规则变更记录 |
| `GET` | `/api/v1/tickets/:call_id` | 当前草稿 |
| `POST` | `/api/v1/tickets/:call_id/fields` | `{field_key, value}`，人工修改，来源记为 `user` |
| `POST` | `/api/v1/tickets/:call_id/confirm` | 通话结束后确认。必填没填会拒绝 |
| `GET` | `/api/v1/ticket/config` | 当前已装上的模板、字段、词槽 |
| `POST` | `/api/v1/ticket/slots` | 热更新一个词槽 |
| `POST` | `/api/v1/ticket/templates` | 热更新一个模板及其字段 |
| `POST` | `/api/v1/ticket/init` | 按字段表和可选样例生成初始配置，不落库 |
| `POST` | `/api/v1/ticket/init/apply` | 保存生成结果并热更新 |
| `GET` | `/api/v1/ticket/audit` | 本租户工单配置变更记录 |

JSON 正文带 `http_status`，因为 `http-request` 只返回响应体。WebSocket 服务在另一个端口，`GET /api/v1/health` 的 `ws_port` 和页面里的 `window.CS_WS_PORT` 都是它。在 HTTP 端口上对 `/api/v1/live` 或 `/live` 发 `Upgrade: websocket` 时，`webhook:on-upgrade!` 把这条连接转到那个端口。`std/websocket` 没有接管已有 socket 的入口。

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

已经合进 main、但还没打 tag 的能力，这一版直接用了：WebSocket、方法与路径参数、SSE、带请求头的 `http-request`、prod 上的 `mutate:rebind`、aura-pg 的 vector。下面这些仍然绕开：

| 缺口 | 本仓库的做法 | Issue |
| --- | --- | --- |
| `regex-find` 按字节匹配，`.` 对不齐汉字 | 姓名、地址用 `after:` 按字符截取 | [aura#5892](https://github.com/cybrid-systems/aura/issues/5892) |
| 较大的嵌套字面量 rebind 之后，下一次 rebind 会被 `commit-not-ready` 拒绝 | 工单配置热更新用一条字符串，不把整棵表嵌进定义 | [aura#5893](https://github.com/cybrid-systems/aura/issues/5893) |
| 文件里的定义不进工作区，prod 又拒绝 `set-code`，rebind 得到 `no-workspace` | rebind 失败时用 `eval` 装上同一份定义 | [aura#5894](https://github.com/cybrid-systems/aura/issues/5894) |
| `http-request` 不返回状态码和响应头 | JSON 正文带 `http_status`；405 的 `Allow` 用 socket 看 | [aura#5895](https://github.com/cybrid-systems/aura/issues/5895) |
| `std/websocket` 不能接管 `webhook:on-upgrade!` 交出的 socket | HTTP 端口上的升级请求转发到独立的 WebSocket 端口 | [aura#5896](https://github.com/cybrid-systems/aura/issues/5896) |
| prod 下 `webhook:sse` 写响应头时的 `hash-set!` 被拒绝；WebSocket 回调里调用其他模块的 `hash-set!` 也会被拒绝 | SSE 用 `webhook:stream` 自己写帧；快照由回调里的 `http-request` 回环到本进程 | [aura#5897](https://github.com/cybrid-systems/aura/issues/5897) |

知识推荐仍然没做。`lib/kb` 只插入三条合成向量，并按 `<=>` 取最近的一条，用来确认 `vector` 列在 PostgreSQL 19 上能写能读。
