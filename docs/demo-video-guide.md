# 第四阶段对比 Demo 录屏指南

目标是 1920×1080、零外部 CDN、全部数字来自真实后端的「传统顺序阻塞 vs Aura 渐进并发」对比视频。视频只写本地 `tmp/demo-video/`，已加入 `.gitignore`，**不要提交 `.webm` / `.mp4` 或大 gif**。

## 一键自动录屏

前置：Linux、Chromium（Playwright 安装）、PostgreSQL 16+ + pgvector、当前仓库的 `aura`。

```sh
export PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=aura
AURA_BIN=/path/to/aura scripts/record-demo-video.sh
```

脚本会：

1. 在临时端口（默认 `18197`，可用 `DEMO_VIDEO_PORT` 改）和独立库 `cs_demo_video` 启动干净服务；绝不占用 `8080`，也不碰 `dev:1` soak。
2. 用 `sim/seed-demo.sh` 灌入纯合成知识/通话。
3. 启动 Playwright，以 1920×1080 录屏，走完 3 幕：
   - **第一幕**：同屏「传统顺序阻塞 vs Aura 多 Fiber 渐进并发」，真实连发 5 句，展示首屏加速、`stale_dropped`、RSS/线程/WS lost。
   - **第二幕**：活规则演化剧场「提案 → 50 通影子回放 → 零重启热生效 → 实时命中 → 秒级回滚」。
   - **第三幕**：「Aura 对比」实证面板，实时指标与架构收益定格。
4. 输出 `tmp/demo-video/aura-stage4-demo.webm`，服务在退出时自动停止。

常用环境变量：

| 变量 | 默认 | 说明 |
|---|---|---|
| `DEMO_VIDEO_PORT` | `18197` | 临时 HTTP 端口 |
| `DEMO_VIDEO_DB` | `cs_demo_video` | 独立合成数据库 |
| `DEMO_VIDEO_DIR` | `tmp/demo-video` | 视频与服务日志目录 |
| `AURA_BIN` | `command -v aura` | 需要含 `a76213c` 的 Aura |

## 手动录屏

1. 用 `scripts/dev-up.sh` 或手工命令在临时端口启动服务（不要用 8080）。
2. 灌合成数据：`CS_BASE=http://127.0.0.1:18197 CS_TOKEN=dev-token sim/seed-demo.sh`。
3. 浏览器窗口设为 1920×1080，系统录屏或 OBS 录制浏览器窗口。
4. 依次操作：
   - 顶栏「对比演示」→「开始对比」，等左右两栏完成，停留 2–3 秒。
   - 顶栏「演化剧场」→「一键跑完 5 步」，等第 5 步变绿，停留 2–3 秒。
   - 「设置」→「Aura 对比」，等指标卡和策略版本加载，停留 2–3 秒。
5. 停止录制；视频保存到仓库外或 `tmp/demo-video/`。

## 验收口径

- 左右两栏、剧场 5 步和实证面板的数字都来自 `/api/v1/compare/stream`、`/api/v1/policy/*`、`/api/v1/pipeline/stats` 与进程 `/proc`，没有硬编码耗时。
- 1920×1080 下同屏完整呈现，无频繁滚动、无遮挡溢出。
- 录制脚本结束时会检查浏览器 console/pageerror；有错误直接失败，不生成“好看但坏掉”的视频。
- 视频文件不进入 git；仓库只保留脚本、说明和 1080p 截图（`.browser-e2e/` 已忽略）。
