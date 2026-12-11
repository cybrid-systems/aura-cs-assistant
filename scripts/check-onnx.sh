#!/usr/bin/env bash
# ONNX 自动查找回归：未设置 AURA_ONNX_EXT、显式覆盖、显式路径缺失。
# 需要 native/libaura_onnx_ext.so、ONNX Runtime 和 PostgreSQL 19 + pgvector。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
AURA_BIN="${AURA_BIN:-$(command -v aura || true)}"
[ -n "$AURA_BIN" ] || { echo "FAIL: set AURA_BIN"; exit 1; }
[ -f native/libaura_onnx_ext.so ] || { echo "FAIL: build native/libaura_onnx_ext.so first"; exit 1; }
. scripts/prepare-packages.sh >/dev/null
. .local-packages/env
export AURA_PATH="$ROOT/vendor" AURA_PKG_PROJECT="$ROOT"
export CS_EMBED_ENGINE=onnx
export CS_EMBED_MODEL_PATH="${CS_EMBED_MODEL_PATH:-$ROOT/vendor/aura-onnx/tests/fixtures/mini.onnx}"
export CS_EMBED_VOCAB_PATH="${CS_EMBED_VOCAB_PATH:-$ROOT/vendor/aura-onnx/tests/fixtures/vocab.txt}"
export CS_EMBED_MAX_LEN="${CS_EMBED_MAX_LEN:-16}" CS_EMBED_THREADS="${CS_EMBED_THREADS:-1}"
unset AURA_ONNX_EXT AURA_SANDBOX

run() { timeout 180 "$AURA_BIN" --preset prod --grant mutate:rebind,network,ffi tests/kb_onnx_e2e.aura; }

echo "== auto lookup (no AURA_ONNX_EXT) =="
run | grep -q 'onnx-e2e ok'

echo "== explicit AURA_ONNX_EXT =="
AURA_ONNX_EXT="$ROOT/native/libaura_onnx_ext.so" run > /tmp/cs-onnx-explicit.log 2>&1
grep -q 'onnx-e2e ok' /tmp/cs-onnx-explicit.log

echo "== missing explicit path =="
if AURA_ONNX_EXT=/nonexistent/libaura_onnx_ext.so run > /tmp/cs-onnx-missing.log 2>&1; then
  echo "FAIL: missing AURA_ONNX_EXT did not fail"
  exit 1
fi
grep -q '/nonexistent/libaura_onnx_ext.so' /tmp/cs-onnx-missing.log
echo "onnx lookup ok"
