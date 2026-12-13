# #76 诊断探针

这些是定位探针，不是回归测试；都只读合成数据。默认使用本机 `aura`（需包含 `a76213c`，例如 `~/.local/bin-56273bf/aura`）。

## ONNX 并发（aura-onnx 单会话锁）

```sh
export CS_EMBED_MODEL_PATH=/path/to/bge-small-zh-v1.5/model.onnx
export CS_EMBED_VOCAB_PATH=/path/to/bge-small-zh-v1.5/vocab.txt
aura run bench/perf76/onnx_concurrency.aura --preset dev --grant network,ffi
```

同一 embedder 上 6 fiber × 10 次嵌入会串行（受 `vendor/aura-onnx/native/onnx_ext.cpp`
的 `emb->session.mu` 保护）；6 个独立 embedder 才能并行。

## fiber 线程后端（`aura run` 的 CLI thread fallback）

```sh
aura run bench/perf76/fiber_threads.aura --preset dev &
pid=$(pgrep -f 'ld.so.*fiber_threads' | head -1)
grep Threads /proc/$pid/status
```

50 个 `fiber:spawn` 会出现 50 个名为 `aura-fiber` 的原生线程；每个线程带一个
线程本地 arena。应用里 50 路 WebSocket 连接触发 100+ 线程，是 RSS 峰值的主因之一。

## pgvector 参数编码（aura-pg）

需要已灌入 bench 租户 512 维 `kb_chunks` 的库：

```sh
export PGHOST=127.0.0.1 PGPORT=5432 PGUSER=aura PGPASSWORD=aura PGDATABASE=cs
aura run bench/perf76/pg_vector_param.aura --preset dev --grant network
```

同一查询的 512 维向量参数：文本编码走 `pg-vector->text`（512 次
`number->string`）；`pg-vector-binary` 走 pgvector 二进制格式。报告里的实测约
13 ms vs 9 ms/query（空闲进程）。

## 已提上游 issue

- Aura thread backend / per-thread arena：[cybrid-systems/aura#5919](https://github.com/cybrid-systems/aura/issues/5919)
- Aura GC STW mark：[cybrid-systems/aura#5920](https://github.com/cybrid-systems/aura/issues/5920)
- aura-onnx 单 embedder session 锁：[aura-onnx#4](https://github.com/cybrid-systems/aura-onnx/issues/4)
- aura-pg 512 维 vector 文本编码：[aura-pg#24](https://github.com/cybrid-systems/aura-pg/issues/24)

应用层优化与前后复测见 `docs/perf-bottleneck-diagnosis.md` §8。
