#!/usr/bin/env bash
# Compare local-hash and a real Chinese ONNX sentence encoder on the synthetic
# KB set (60 docs, 40 colloquial queries), including Recall/MRR and latency.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
AURA_BIN="${AURA_BIN:-$(command -v aura || true)}"
[ -n "$AURA_BIN" ] || { echo "set AURA_BIN to an Aura nightly" >&2; exit 1; }
PY="${CS_ONNX_PYTHON:-python3}"
if [ -z "${CS_EMBED_MODEL_PATH:-}" ] || [ -z "${CS_EMBED_VOCAB_PATH:-}" ]; then
  eval "$(CS_ONNX_PYTHON="$PY" bash scripts/fetch-onnx-model.sh)"
fi
: "${CS_EMBED_MODEL_PATH:?}" "${CS_EMBED_VOCAB_PATH:?}"
if "$PY" -c 'import onnxruntime' >/dev/null 2>&1; then
  capi="$("$PY" - <<'PY'
import onnxruntime, os
print(os.path.join(os.path.dirname(onnxruntime.__file__), "capi"))
PY
)"
  ortlib="$(mktemp -d)"
  ln -sf "$capi"/libonnxruntime.so.* "$ortlib/libonnxruntime.so.1"
  export LD_LIBRARY_PATH="$ortlib:${LD_LIBRARY_PATH:-}"
else
  echo "onnxruntime Python is required for dimension/model checks; set CS_ONNX_PYTHON" >&2
  exit 1
fi

. scripts/prepare-packages.sh >/dev/null
. .local-packages/env
export AURA_PATH="$ROOT/vendor" AURA_PKG_PROJECT="$ROOT"
export PGDATABASE="${EVAL_PGDATABASE:-cs_eval}"
if command -v psql >/dev/null 2>&1; then
  if ! psql -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname='$PGDATABASE'" 2>/dev/null | grep -q 1; then
    createdb "$PGDATABASE"
  fi
  psql -d "$PGDATABASE" -v ON_ERROR_STOP=1 -c "CREATE EXTENSION IF NOT EXISTS vector" >/dev/null
fi
out="$(mktemp -d)"
trap 'rm -rf "$ortlib" "$out"' EXIT

# The nightly launcher pins its own rt library path; invoke libexec/aura
# through the same loader with the ORT capi directory appended so the
# native extension can resolve libonnxruntime.so.1.
aura_run() {
  local launcher runtime
  launcher="$(readlink -f "$AURA_BIN")"
  runtime="$(cd "$(dirname "$launcher")/.." && pwd)"
  if [ -x "$runtime/libexec/aura" ] && [ -x "$runtime/rt/ld.so" ]; then
    AURA_SELF="$launcher" AURA_BIN="$launcher" \
      AURA_PATH="$AURA_PATH:$runtime/lib" AURA_RUNTIME_DIR="$runtime" \
      AURA_STDLIB_DIR="$runtime/lib/std" \
      "$runtime/rt/ld.so" --library-path "$runtime/rt:$ortlib" \
      "$runtime/libexec/aura" "$@"
  else
    "$AURA_BIN" "$@"
  fi
}
run_one() {
  local engine="$1" tag="$2"; shift 2
  (
    unset AURA_SANDBOX
    export CS_EMBED_ENGINE="$engine"
    for kv in "$@"; do export "$kv"; done
    aura_run --preset prod --grant network,ffi scripts/eval_kb.aura >"$out/$tag.json"
  )
}

run_one local-hash local
run_one onnx onnx \
  CS_EMBED_MODEL_PATH="$CS_EMBED_MODEL_PATH" \
  CS_EMBED_VOCAB_PATH="$CS_EMBED_VOCAB_PATH" \
  CS_EMBED_DIM=512 CS_EMBED_MAX_LEN="${CS_EMBED_MAX_LEN:-64}" \
  CS_EMBED_THREADS="${CS_EMBED_THREADS:-2}"

python3 - "$out/local.json" "$out/onnx.json" <<'PY'
import json,sys
def one(p):
    for line in open(p).read().splitlines()[::-1]:
        line=line.strip()
        if line.startswith("{"):
            return json.loads(line)
    raise SystemExit(f"no JSON line in {p}")
rows={k:one(p) for k,p in zip(("local-hash","onnx"),sys.argv[1:])}
print("| 引擎 | 维度 | Recall@1 | Recall@3 | Recall@5 | MRR@5 | 空召回 | embed P50/P95 | search P50/P95 | ingest | 并发查询 |")
print("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
for name in ("local-hash","onnx"):
 d=rows[name]
 print(f"| {name} | {d['dim']} | {d['recall_at_1']:.3f} | {d['recall_at_3']:.3f} | {d['recall_at_5']:.3f} | {d['mrr_at_5']:.3f} | {d['empty']} | {d['embed_p50_ms']}/{d['embed_p95_ms']} ms | {d['search_p50_ms']}/{d['search_p95_ms']} ms | {d['ingest_ms']} ms | {d['concurrent_ok']}/{d['concurrent_total']} · {d['concurrent_ms']} ms |")
print("\nJSON:")
for name in ("local-hash","onnx"):
 print(name, json.dumps(rows[name],ensure_ascii=False))
PY
