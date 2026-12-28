# 坐席助手

通话中的实时坐席助手：客户一开口，规则告警、知识推荐、AI 话术按 `rules → kb → llm` 渐进推到坐席页；敏感词、SLA 和升级规则是纯数据 S-expr，影子回放后零重启热生效、随时回滚。基于 [Aura](https://github.com/cybrid-systems/aura) 与 PostgreSQL 19 + pgvector。

## 快速开始

需要 Linux 上的 `aura`（[一行安装](https://github.com/cybrid-systems/aura#install)）和可连的 PostgreSQL 19 + pgvector：

```sh
# 没有 PostgreSQL 时先起一个：
# docker run --rm -p 5432:5432 -e POSTGRES_USER=aura -e POSTGRES_PASSWORD=aura -e POSTGRES_DB=cs pgvector/pgvector:pg19

git clone https://github.com/cybrid-systems/aura-cs-assistant.git && cd aura-cs-assistant
export PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=aura
scripts/dev-up.sh
```

`dev-up.sh` 自动找 18080 段空闲端口（不占 8080），建库、启动服务并灌入合成知识与通话，最后打印工作台地址和演示令牌（`dev-token`）。打开地址，填令牌即可看到转写、告警和建议；`scripts/dev-up.sh --stop` 停止。

再跑一通完整演示剧本：`sim/demo.sh`。

## 活规则

规则是数据，不是代码。提交一份 S-expr 策略，先用历史会话影子回放看影响，再热生效，不满意就回滚，全程不重启：

```lisp
(policy-set
  (version 7)
  (sensitive ("投诉" important sensitive #t) ("315" urgent risk #t))
  (risk (agent-timeout 20 important #t) (long-call 900 hint #t))
  (escalation-rules
    (rule high-risk-combo
      (when (and (contains "投诉")
                 (>= hits 2)
                 (contains-any ("315" "媒体曝光" "法律诉讼"))))
      (then (escalate "urgent") (tag "高危组合") (priority 90)))))
```

```sh
B=http://127.0.0.1:18080; H='Authorization: Bearer dev-token'   # 端口以 dev-up 打印为准
CUR=$(curl -sS -H "$H" $B/api/v1/policy | jq -r .active.version)            # 当前生效版本
curl -sS -H "$H" -X POST $B/api/v1/policy/scenarios/seed -d '{}'            # 灌入 50 通合成历史
V=$(curl -sS -H "$H" -X POST $B/api/v1/policy/proposals/typical -d '{}' | jq -r .version)  # 生成待审候选
curl -sS -H "$H" -X POST $B/api/v1/policy/versions/$V/replay -d '{}'       # 影子回放，不写业务表
curl -sS -H "$H" -X POST $B/api/v1/policy/versions/$V/apply -d '{}'        # 热生效，返回 latency_ms
curl -sS -H "$H" -X POST $B/api/v1/policy/versions/$CUR/rollback -d '{}'   # 回滚到原版本
```

解析器不调用 `eval`，只接受白名单形式；非法算子和可执行形式在保存时直接拒绝。细节见[功能说明](docs/features.md#活规则策略-s-expr影子回放与回滚)。

## 实测

同机 Java 基线（Spring Boot + ONNX 侧车）对照，闭环 3 轮中位数（[bench/README.md](bench/README.md)，2026-12-27）：

| 指标 | Java | Aura |
|---|---:|---:|
| 端到端建议可见 P50 / P95 | 31.5 / 45.0 ms | **14.9 / 31.9 ms** |
| 规则变更生效 / 回滚 | 2,419 / 2,607 ms | **489 / 102 ms** |
| 冷启动 | 1,085 ms | **643 ms** |
| 线程峰值 | 111 | **37** |
| WS 丢失帧 | 0 | 0 |

## 文档

- [使用手册](docs/guide.md)：手工启动、测试、ONNX 向量、LLM、坐席工作台、演示与浏览器回归
- [功能说明](docs/features.md)：知识库、反馈闭环、主管台与质检、活规则、渐进管线、运营看板、Kafka
- [架构与接口](docs/api.md)：架构、HTTP/WS 接口表、工单、演进、知识推荐
- [运维与部署](docs/operations.md)：探针与指标、租户/角色/RLS、跨实例 WS 推送
- [生产部署](deploy/README.md) · [压测](bench/README.md) · [Java 基线](bench/java-baseline/README.md)
- [传统方案 vs Aura 一页对照](docs/aura-value-onepager.md) · [瓶颈定位](docs/perf-bottleneck-diagnosis.md) · [录屏指南](docs/demo-video-guide.md)
