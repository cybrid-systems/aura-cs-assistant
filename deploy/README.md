# 生产部署

默认:单实例 `app` + PostgreSQL 19/pgvector;`docker compose --profile dual up` 再起 `app2`,两个实例通过 PG LISTEN/NOTIFY 推送 WS 更新。

```sh
cp deploy/.env.example deploy/.env
# 修改密码和 CS_TOKENS;不要把 .env 提交
docker compose -f deploy/docker-compose.yml --env-file deploy/.env up -d --build
curl -fsS http://127.0.0.1:8080/api/v1/healthz
curl -fsS http://127.0.0.1:8080/api/v1/readyz
curl -fsS http://127.0.0.1:9090/metrics | head
```

- 镜像非 root(uid 10001),默认 `GLIBC_TUNABLES=glibc.pthread.stack_cache_size=0`、`--preset prod --grant mutate:rebind,network,ffi`。
- `scripts/init-prod-db.sh` 幂等:创建 `cs_app` 非 superuser、数据库、pgvector 和 schema 权限;应用首次启动以 `cs_app` 建表并启用 `FORCE ROW LEVEL SECURITY`,事务内 `SET LOCAL` 租户。
- JSON 行日志由 `CS_LOG_JSON=1` 开启(镜像默认);不输出 Key。`metrics` 在独立 `CS_METRICS_PORT`(默认容器 9090)上提供;主端口同时有 `/api/v1/metrics` 兼容。`readyz` 检查 PG/迁移、ONNX(若启用)和 LISTEN;未就绪返回 503。`metrics` 是 Prometheus 文本,`healthz` 只表示进程在监听。`/api/v1/health` 保留兼容。
- ONNX 是可选的;镜像默认 local-hash。启用时把模型放到缓存/卷并设置 `CS_EMBED_ENGINE=onnx`、`CS_EMBED_MODEL_PATH`、`CS_EMBED_VOCAB_PATH`,同时把 ONNX Runtime 库放到扩展的 RPATH 或运行时库路径。不要把模型权重打进 git。
- LLM 通过环境变量注入 `LLM_API_KEY`(或 `DEEPSEEK_API_KEY`);日志与 `/metrics` 不输出 Key。
- 对外暴露 8080 的是容器;不要在宿主机测试时占用 8080,本仓库的本地测试用临时端口。
