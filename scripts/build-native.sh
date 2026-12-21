#!/usr/bin/env bash
# 构建 aura-pg 原生扩展到 native/libaura_pg_ext.so（不提交入 git）。
# 头文件定位顺序：
#   1. AURA_INCLUDE（含 aura_ext.h 的目录）
#   2. AURA_ROOT/include
#   3. AURA_BIN 上级目录中的 include/
#   4. 常见本机开发路径（/workspace/aura-v0312/include, $HOME/code/aura/include）
#   5. 若设置了 AURA_FETCH_HEADERS=1，则从 GitHub 拉取 aura_ext.h / aura_value_abi.h 到临时目录
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${OUT:-$ROOT/native/libaura_pg_ext.so}"

find_include() {
  if [ -n "${AURA_INCLUDE:-}" ] && [ -f "$AURA_INCLUDE/aura_ext.h" ]; then
    echo "$AURA_INCLUDE"; return 0
  fi
  if [ -n "${AURA_ROOT:-}" ] && [ -f "$AURA_ROOT/include/aura_ext.h" ]; then
    echo "$AURA_ROOT/include"; return 0
  fi
  local bin="${AURA_BIN:-$(command -v aura || true)}"
  if [ -n "$bin" ] && [ -e "$bin" ]; then
    local bdir; bdir="$(cd "$(dirname "$bin")" && pwd)"
    for cand in "$bdir/../include" "$bdir/../../include"; do
      if [ -f "$cand/aura_ext.h" ]; then
        cd "$cand" && pwd; return 0
      fi
    done
  fi
  for cand in /workspace/aura-v0312/include "$HOME/code/aura/include" /usr/local/include/aura; do
    if [ -f "$cand/aura_ext.h" ]; then
      echo "$cand"; return 0
    fi
  done
  return 1
}

TMP_HDR=""
cleanup() { [ -n "$TMP_HDR" ] && rm -rf "$TMP_HDR"; }
trap cleanup EXIT

INC="$(find_include || true)"
if [ -z "$INC" ] && [ "${AURA_FETCH_HEADERS:-0}" = "1" ]; then
  TMP_HDR="$(mktemp -d)"
  mkdir -p "$TMP_HDR/include" "$TMP_HDR/lib"
  BASE_URL="https://raw.githubusercontent.com/cybrid-systems/aura/main"
  curl -fsSL "$BASE_URL/include/aura_ext.h" -o "$TMP_HDR/include/aura_ext.h"
  curl -fsSL "$BASE_URL/lib/aura_value_abi.h" -o "$TMP_HDR/lib/aura_value_abi.h"
  INC="$TMP_HDR/include"
fi

if [ -z "$INC" ]; then
  echo "build-native.sh: 未找到 aura_ext.h；请设置 AURA_INCLUDE 或 AURA_ROOT（或 AURA_FETCH_HEADERS=1）" >&2
  exit 1
fi

mkdir -p "$(dirname "$OUT")"
AURA_INCLUDE="$INC" OUT="$OUT" "$ROOT/vendor/aura-pg/native/build.sh"
