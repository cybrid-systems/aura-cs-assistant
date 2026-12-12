#!/usr/bin/env bash
# Fetch a lightweight Chinese sentence-embedding ONNX model outside the repo.
# Default: Xenova/bge-small-zh-v1.5 ONNX export (512-d, BERT WordPiece).
# The .onnx weight is never committed. Cache/mirror are overridable.
set -euo pipefail
REPO="${CS_ONNX_REPO:-Xenova/bge-small-zh-v1.5}"
MODEL_SHA="${CS_ONNX_MODEL_SHA:-69a0b846f4f116b5e6aabf9546ea6754d02264f3211a13a1bd69b31b8040749a}"
VOCAB_SHA="${CS_ONNX_VOCAB_SHA:-45bbac6b341c319adc98a532532882e91a9cefc0329aa57bac9ae761c27b291c}"
EXPECT_DIM="${CS_ONNX_DIM:-512}"
BASE="${CS_ONNX_MIRROR_BASE:-https://huggingface.co/${REPO}/resolve/main}"
CACHE="${CS_ONNX_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/cs-onnx/bge-small-zh-v1.5}"
MODEL_URL="${CS_ONNX_MODEL_URL:-$BASE/onnx/model.onnx}"
VOCAB_URL="${CS_ONNX_VOCAB_URL:-$BASE/vocab.txt}"
mkdir -p "$CACHE"
model="$CACHE/model.onnx"
vocab="$CACHE/vocab.txt"

sha_ok() { [ -f "$1" ] && [ "$(sha256sum "$1" | awk '{print $1}')" = "$2" ]; }

if ! sha_ok "$model" "$MODEL_SHA"; then
  echo "fetch-onnx: downloading model -> $model" >&2
  tmp="$model.part"
  curl -fL --retry 3 --connect-timeout 20 --max-time 900 -o "$tmp" "$MODEL_URL"
  echo "$MODEL_SHA  $tmp" | sha256sum -c - >/dev/null
  mv "$tmp" "$model"
fi
if ! sha_ok "$vocab" "$VOCAB_SHA"; then
  echo "fetch-onnx: downloading vocab -> $vocab" >&2
  tmp="$vocab.part"
  curl -fL --retry 3 --connect-timeout 20 --max-time 120 -o "$tmp" "$VOCAB_URL"
  echo "$VOCAB_SHA  $tmp" | sha256sum -c - >/dev/null
  mv "$tmp" "$vocab"
fi

# Dimension check uses onnxruntime when available. Set CS_ONNX_PYTHON to the
# interpreter that has onnxruntime (for example /tmp/ortenv/bin/python).
PY="${CS_ONNX_PYTHON:-python3}"
if "$PY" -c 'import onnxruntime' >/dev/null 2>&1; then
  dim="$("$PY" - "$model" <<'PY'
import sys, onnxruntime as ort
s = ort.InferenceSession(sys.argv[1], providers=["CPUExecutionProvider"])
print(s.get_outputs()[0].shape[-1])
PY
)"
  if [ "$dim" != "$EXPECT_DIM" ]; then
    echo "fetch-onnx: model dim $dim != expected $EXPECT_DIM" >&2
    exit 1
  fi
else
  echo "fetch-onnx: onnxruntime unavailable for dimension check; set CS_ONNX_PYTHON" >&2
  exit 1
fi

cat <<OUT
CS_EMBED_MODEL_PATH=$model
CS_EMBED_VOCAB_PATH=$vocab
CS_EMBED_DIM=$EXPECT_DIM
CS_ONNX_MODEL_SHA=$MODEL_SHA
CS_ONNX_VOCAB_SHA=$VOCAB_SHA
OUT
