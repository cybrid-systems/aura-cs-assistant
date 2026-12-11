# 合成压测

纯合成数据，不读取客户内容，不需要任何密钥。覆盖四类负载：

1. 多并发会话读写：开始通话、连续写转写、读快照。
2. 长连接 WS 推送：50-200 路 `/live?call_id=...`，逐帧计数断连/丢失。
3. BM25 + pgvector + RRF：先灌入合成知识文档，再并发 `/api/v1/kb/search`。
4. 流量下的 `lib/evo`/规则 `mutate:rebind` 与回滚：通过 HTTP 触发审批/回滚或规则 upsert，同时保持会话流量。

## 一键运行

需要 Aura nightly（含 `a76213c`）、PostgreSQL 19 + pgvector、以及一个可写数据库（默认 `cs_bench`;`CS_TOKENS` 默认 `bench:agent:admin:bench-token`）：

```sh
export PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=aura
export AURA_BIN=/path/to/aura
bench/run.sh --smoke      # 约 15 秒
bench/run.sh              # 标准模式
```

标准模式会把最近一次真实数据写进本文件的“最近一次标准压测”，并输出：

- `bench/out/summary.json`：结构化摘要（总请求、成功率、QPS、P50/P95/P99、RSS、PG 连接峰值、WS 丢帧）。
- `bench/out/report.md`：可读 Markdown。
- `bench/out/server.log`、`bench/out/last.txt`：服务端/客户端原始输出，便于复核。

服务端以 `--preset prod --grant mutate:rebind,network,ffi` 启动，端口默认 18080（`CS_BENCH_HTTP_PORT` 可改），不会占用 8080。压测会 `CS_RESET=1` 清空目标库的合成数据；不要指向生产库。

## 最近一次标准压测

<!-- bench:latest:start -->
## Aura #5907 修复后标准压测

固定 Aura `92d5ba245`(concurrent rebind densify fix),服务端仍为 `aura run --preset prod --grant mutate:rebind,network,ffi`;客户端 `bench/run.aura` 标准模式。应用数据基于 aura-cs-assistant `ad4d13f`(#9 压测代码)。

| 指标 | 修复前 | 修复后 |
|---|---:|---:|
| rebind 下混合流量成功率 | 16/77 = 20.8% | **235/235 = 100%** |
| 混合 P50 / P95 / P99 | ~15003 / 15005 / 15009 ms | 917 / 5414 / 6995 ms |
| 服务 RSS 起始/峰值 | 252 MB / 10.2 GB | 185 MB / **4.09 GB** |
| 压测后 `/api/v1/health` | 超时/卡死 | **200** |

### 本次原始摘要

模式:`standard`,时长 75.1s,总请求 803,成功率 99.9%,总 QPS 10.7。

| 负载 | 请求 | 成功 | 失败 | 成功率 | QPS | P50 | P95 | P99 | 平均 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 多并发会话读写 | 495 | 495 | 0 | 100.0% | 24.8 | 633.0 | 1125.0 | 1448.0 | 669.0 |
| rebind 下混合流量 | 235 | 235 | 0 | 100.0% | 15.7 | 917.0 | 5414.0 | 6995.0 | 1565.0 |
| BM25+pgvector+RRF | 72 | 72 | 0 | 100.0% | 7.2 | 1559.0 | 2590.0 | 2738.0 | 1751.0 |
| evo/规则 rebind/rollback | 1 | 0 | 1 | 0.0% | 0.1 | 0.0 | 0.0 | 0.0 | 0.0 |

| 指标 | 值 |
|---|---|
| 服务 RSS 起始/结束/峰值 | 185608 / 4091252 / 4091252 KB |
| PG 活跃连接峰值 | 3(连接峰值 17) |
| WS 连接 | 50 |
| WS 帧 收到/期望/丢失 | 3896 / 3900 / 4 |
| WS 空闲超时 / 打开失败 | 50 / 0 |
| rebind 成功来源 | evo 0 / rules 0 |

> 仍有一个独立后续:50 路 WS 下**单次** rules/evo rebind 操作本身仍报 0/1(WS/max-inflight 槽位争用,不是本次 Aura 活锁);混合流量已 100%。全部数据由纯合成请求产生。
<!-- bench:latest:end -->
