#!/usr/bin/env bash
# 本地环境一键诊断；只报告密钥有无，不打印值。
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
: "${PGHOST:=127.0.0.1}"
: "${PGPORT:=5432}"
: "${PGUSER:=postgres}"
: "${PGDATABASE:=cs_dev}"
: "${CS_HTTP_PORT:=18080}"
FAIL=0
ok()   { printf '[ ok ] %s\n' "$*"; }
warn() { printf '[warn] %s\n' "$*"; }
bad()  { printf '[fail] %s\n' "$*"; FAIL=$((FAIL+1)); }

AURA_BIN="${AURA_BIN:-$(command -v aura || true)}"
if [ -n "$AURA_BIN" ] && "$AURA_BIN" --version >/dev/null 2>&1; then
  ok "aura: $("$AURA_BIN" --version 2>/dev/null | head -1)"
else
  bad "aura 不可用：设置 AURA_BIN 或安装包含 a76213c 的 aura"
fi
for cmd in psql curl python3; do
  command -v "$cmd" >/dev/null 2>&1 && ok "$cmd 可用" || bad "缺少 $cmd"
done

if PGPASSWORD="${PGPASSWORD:-}" psql -d postgres -tAc 'SELECT 1' >/dev/null 2>&1; then
  ok "PostgreSQL 连接 $PGUSER@$PGHOST:$PGPORT"
  if PGPASSWORD="${PGPASSWORD:-}" psql -d "$PGDATABASE" -tAc "SELECT 1 FROM pg_extension WHERE extname='vector'" 2>/dev/null | grep -q 1; then
    ok "数据库 $PGDATABASE 已装 pgvector"
  else
    bad "数据库 $PGDATABASE 缺 pgvector：CREATE EXTENSION vector"
  fi
  sup="$(PGPASSWORD="${PGPASSWORD:-}" psql -d "$PGDATABASE" -tAc 'SELECT rolsuper FROM pg_roles WHERE rolname = current_user' 2>/dev/null | tr -d ' ')"
  if [ "$sup" = "t" ]; then
    warn "当前 PG 角色是 superuser；生产 RLS 应使用 cs_app 非 superuser"
  else
    ok "当前 PG 角色非 superuser（RLS 生效）"
  fi
else
  bad "连不上 PostgreSQL ($PGUSER@$PGHOST:$PGPORT)；检查 PGHOST/PGPORT/PGUSER/PGPASSWORD"
fi

if [ "${CS_EMBED_ENGINE:-local-hash}" = "onnx" ]; then
  [ -n "${CS_EMBED_MODEL_PATH:-}" ] && [ -f "${CS_EMBED_MODEL_PATH:-}" ] && ok "ONNX 模型存在" || bad "CS_EMBED_MODEL_PATH 未指向文件"
  [ -n "${CS_EMBED_VOCAB_PATH:-}" ] && [ -f "${CS_EMBED_VOCAB_PATH:-}" ] && ok "ONNX vocab 存在" || bad "CS_EMBED_VOCAB_PATH 未指向文件"
  ext="${AURA_ONNX_EXT:-$ROOT/native/libaura_onnx_ext.so}"
  [ -f "$ext" ] && ok "ONNX 扩展存在：$ext" || bad "缺 ONNX 扩展：$ext"
else
  ok "向量引擎 ${CS_EMBED_ENGINE:-local-hash}（不需要 ONNX）"
fi

if [ -n "${LLM_API_KEY:-}" ] || [ -n "${DEEPSEEK_API_KEY:-}" ]; then
  ok "LLM Key 已配置（不打印值）"
else
  warn "未配置 LLM_API_KEY/DEEPSEEK_API_KEY；话术会走本地兜底"
fi

if python3 - "$CS_HTTP_PORT" <<'PY'
import socket,sys
p=int(sys.argv[1]); s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    s.bind(("127.0.0.1", p))
except OSError:
    sys.exit(1)
finally:
    s.close()
PY
then ok "端口 $CS_HTTP_PORT 空闲"; else warn "端口 $CS_HTTP_PORT 已占用（可能已有 dev-up 在跑）"; fi

if curl -fsS "http://127.0.0.1:$CS_HTTP_PORT/api/v1/readyz" >/tmp/cs-doctor-readyz.$$ 2>/dev/null; then
  ok "readyz：$(cat /tmp/cs-doctor-readyz.$$)"
else
  warn "http://127.0.0.1:$CS_HTTP_PORT/api/v1/readyz 不可达（服务未启动？）"
fi
rm -f /tmp/cs-doctor-readyz.$$

if [ "$FAIL" -gt 0 ]; then
  echo "doctor: $FAIL 项需要修复"
  exit 1
fi
echo "doctor: 没有阻断项"
