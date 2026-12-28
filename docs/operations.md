# 运维与部署

> 从 [README](../README.md) 移出的可观测性、租户/RLS、跨实例推送与运行时说明。生产编排见 [deploy/README.md](../deploy/README.md)。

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

生产编排在 [`deploy/`](../deploy/):非 root Dockerfile、PG19+pgvector、`cs_app` 非 superuser RLS 初始化、单/双实例 Compose。详见 [deploy/README.md](../deploy/README.md)。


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
