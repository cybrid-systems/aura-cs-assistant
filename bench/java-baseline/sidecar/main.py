#!/usr/bin/env python3
"""Minimal FastAPI/ONNX embedding sidecar for the traditional Java baseline.

This is intentionally the same 512-d bge-small-zh-v1.5 model and the same
tokenizer/pooling/normalization as Aura's aura-onnx native path.  The sidecar
runs as a separate process so the comparison can count JVM + sidecar RSS.
"""
from __future__ import annotations

import os
import struct
from contextlib import asynccontextmanager

import numpy as np
import onnxruntime as ort
from fastapi import FastAPI, HTTPException
from pydantic import BaseModel

MAX_LEN = int(os.environ.get("CS_EMBED_MAX_LEN", "64"))
THREADS = int(os.environ.get("CS_EMBED_THREADS", "2"))
MODEL = os.environ["CS_EMBED_MODEL_PATH"]
VOCAB = os.environ["CS_EMBED_VOCAB_PATH"]
EXPECT_DIM = int(os.environ.get("CS_EMBED_DIM", "512"))

_session: ort.InferenceSession | None = None
_vocab: dict[str, int] = {}
_pad = _unk = _cls = _sep = 0


def _load_vocab(path: str) -> dict[str, int]:
    out: dict[str, int] = {}
    with open(path, "r", encoding="utf-8") as fh:
        for i, line in enumerate(fh.read().splitlines()):
            out[line] = i
    return out


def _is_space(cp: int) -> bool:
    return cp in (0x20, 0x09, 0x0A, 0x0D, 0x0C, 0x0B, 0x00A0, 0x1680, 0x2028,
                  0x2029, 0x202F, 0x205F, 0x3000) or 0x2000 <= cp <= 0x200A


def _is_control(cp: int) -> bool:
    if _is_space(cp):
        return False
    if cp in (0, 0xFFFD):
        return True
    if cp < 32 or cp == 0x7F:
        return True
    return 0x80 <= cp <= 0x9F


def _is_cjk(cp: int) -> bool:
    return (0x4E00 <= cp <= 0x9FFF or 0x3400 <= cp <= 0x4DBF or
            0xF900 <= cp <= 0xFAFF or 0x20000 <= cp <= 0x2A6DF or
            0x2A700 <= cp <= 0x2B73F or 0x2B740 <= cp <= 0x2B81F or
            0x2B820 <= cp <= 0x2CEAF or 0x2F800 <= cp <= 0x2FA1F)


def _is_punct(cp: int) -> bool:
    if 33 <= cp <= 47 or 58 <= cp <= 64 or 91 <= cp <= 96 or 123 <= cp <= 126:
        return True
    if 0xA1 <= cp <= 0xBF:
        return True
    if 0x2010 <= cp <= 0x2027 or 0x2030 <= cp <= 0x205E:
        return True
    if 0x3001 <= cp <= 0x303F:
        return True
    return (0xFF01 <= cp <= 0xFF0F or 0xFF1A <= cp <= 0xFF20 or
            0xFF3B <= cp <= 0xFF40 or 0xFF5B <= cp <= 0xFF65)


def _basic_tokenize(text: str) -> list[str]:
    tokens: list[str] = []
    cur: list[str] = []

    def flush() -> None:
        if cur:
            tokens.append("".join(cur))
            cur.clear()

    for ch in text:
        cp = ord(ch)
        if _is_control(cp):
            continue
        if _is_space(cp):
            flush()
            continue
        if _is_cjk(cp) or _is_punct(cp):
            flush()
            tokens.append(ch)
            continue
        if "A" <= ch <= "Z":
            ch = ch.lower()
        cur.append(ch)
    flush()
    return tokens


def _wordpiece(token: str) -> list[int]:
    if len(token) > 200:
        return [_unk]
    ids: list[int] = []
    start = 0
    n = len(token)
    while start < n:
        end = n
        found = False
        while end > start:
            piece = token[start:end]
            if start > 0:
                piece = "##" + piece
            if piece in _vocab:
                ids.append(_vocab[piece])
                found = True
                break
            end -= 1
        if not found:
            return [_unk]
        start = end
    return ids


def _encode(text: str) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    pieces: list[int] = []
    for tok in _basic_tokenize(text):
        pieces.extend(_wordpiece(tok))
    pieces = pieces[: max(0, MAX_LEN - 2)]
    ids = [_cls] + pieces + [_sep]
    mask = [1] * len(ids)
    while len(ids) < MAX_LEN:
        ids.append(_pad)
        mask.append(0)
    types = [0] * MAX_LEN
    return (np.asarray([ids], dtype=np.int64),
            np.asarray([mask], dtype=np.int64),
            np.asarray([types], dtype=np.int64))


def _embed(text: str) -> list[float]:
    if _session is None:
        raise HTTPException(status_code=503, detail="model not ready")
    ids, mask, types = _encode(text)
    feeds = {}
    names = {i.name for i in _session.get_inputs()}
    if "input_ids" in names:
        feeds["input_ids"] = ids
    if "attention_mask" in names:
        feeds["attention_mask"] = mask
    if "token_type_ids" in names:
        feeds["token_type_ids"] = types
    outs = _session.run(None, feeds)
    # bge exports last_hidden_state; use [CLS] and L2-normalize exactly like
    # aura-onnx's default pooling="cls", normalize=true.
    hidden = None
    for out, meta in zip(outs, _session.get_outputs()):
        if meta.name == "last_hidden_state":
            hidden = out
            break
    if hidden is None:
        for out in outs:
            if getattr(out, "ndim", 0) == 3:
                hidden = out
                break
    if hidden is None:
        hidden = outs[0]
    vec = np.asarray(hidden[0, 0, :], dtype=np.float64)
    norm = float(np.sqrt(np.dot(vec, vec)))
    if norm > 0:
        vec = vec / norm
    if vec.shape[0] != EXPECT_DIM:
        raise HTTPException(status_code=500,
                            detail=f"dim {vec.shape[0]} != {EXPECT_DIM}")
    return [round(float(x), 7) for x in vec]


class EmbedRequest(BaseModel):
    text: str


@asynccontextmanager
async def lifespan(_: FastAPI):
    global _session, _vocab, _pad, _unk, _cls, _sep
    _vocab = _load_vocab(VOCAB)
    _pad = _vocab["[PAD]"]
    _unk = _vocab["[UNK]"]
    _cls = _vocab["[CLS]"]
    _sep = _vocab["[SEP]"]
    opts = ort.SessionOptions()
    opts.intra_op_num_threads = THREADS
    opts.inter_op_num_threads = 1
    opts.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
    _session = ort.InferenceSession(MODEL, sess_options=opts,
                                    providers=["CPUExecutionProvider"])
    yield


app = FastAPI(title="cs-onnx-sidecar", lifespan=lifespan)


@app.get("/health")
def health() -> dict:
    return {"ok": True, "dim": EXPECT_DIM, "model": os.path.basename(MODEL)}


@app.post("/embed")
def embed(req: EmbedRequest) -> dict:
    if not req.text:
        return {"embedding": [0.0] * EXPECT_DIM}
    return {"embedding": _embed(req.text)}


@app.get("/metrics")
def metrics() -> str:
    return f"embed_ready 1\nembed_dim {EXPECT_DIM}\n"


if __name__ == "__main__":
    import uvicorn
    port = int(os.environ.get("CS_SIDECAR_PORT", "19090"))
    uvicorn.run(app, host="127.0.0.1", port=port, log_level="warning")
