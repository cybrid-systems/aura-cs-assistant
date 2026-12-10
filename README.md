# 坐席助手

通话进行中，把客户 ASR 推来的转写文本收下来，用敏感词规则实时提醒坐席。后端是 [Aura](https://github.com/cybrid-systems/aura)，数据库是 PostgreSQL 19，经 [aura-pg](https://github.com/cybrid-systems/aura-pg) 0.1.0 访问。

这一版是项目试点：文本接入、敏感词告警、规则热更新、按租户隔离的静态令牌，以及一张坐席页。知识推荐（`lib/kb`）和词槽工单（`lib/ticket`）只留了模块位置。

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
                         +-- 规则 lib/rules（set-code + mutate :rebind）
坐席页 web/console.html <--长轮询-- lib/http（std/webhook）
```

模块：

| 路径 | 这一版 |
| --- | --- |
| `lib/intake` | 会话开始、转写片段、会话结束 |
| `lib/alert` | 多模式匹配；同一通话同一词 5 分钟内不重复告警 |
| `lib/rules` | 规则存 PostgreSQL，变更写审计，并用 rebind 换上新词表 |
| `lib/http` | 路由、静态页、长轮询 |
| `lib/kb` | 占位。后续做本地向量检索 |
| `lib/ticket` | 占位。后续做词槽工单 |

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
| `GET` | `/api/v1/rules/audit` | 本租户规则变更记录 |

`speaker` 取 `customer` 或 `agent`。`level` 取 `important`、`hint` 或 `urgent`。同一 `segment_index` 重复提交不会再次告警。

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
