#!/usr/bin/env bash
# 当前 Aura nightly 对 git 依赖要求一个 catalog/index 条目；官方 index 还没有
# aura-onnx。这里从已提交的 vendor/ 生成一份本地 catalog，供本机运行与 CI 使用。
#   . scripts/prepare-packages.sh && . .local-packages/env
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/.local-packages"
rm -rf "$OUT"
mkdir -p "$OUT/catalog" "$OUT/index"

test -d "$ROOT/vendor/aura-kafka" || { echo "missing vendor/aura-kafka" >&2; exit 1; }

python3 - "$ROOT" "$OUT" <<'PY'
import pathlib, shutil, sys
root = pathlib.Path(sys.argv[1]); out = pathlib.Path(sys.argv[2])
text = (root / "aura.lock").read_text()
blocks = text.split("[[package]]")[1:]
for block in blocks:
    fields = {}
    for line in block.splitlines():
        line = line.strip()
        if "=" not in line:
            continue
        k, v = line.split("=", 1)
        fields[k.strip()] = v.strip().strip('"')
    name = fields.get("name", "")
    ver = fields.get("version", "")
    src = fields.get("source", "")
    commit = fields.get("commit", "")
    if name not in ("aura-onnx", "aura-pg"):
        continue
    tree = root / "vendor" / name
    if not tree.is_dir():
        sys.exit(f"missing vendor/{name}; run aura vendor first")
    dest = out / "catalog" / name / ver
    shutil.copytree(tree, dest / "tree")
    (dest / "COMMIT").write_text(commit + "\n")
    (dest / "SOURCE").write_text(src + "\n")
print("catalog packages:", ", ".join(sorted(p.name for p in (out / "catalog").iterdir())))
PY

cat > "$OUT/env" <<EOF
export AURA_PKG_CATALOG="$OUT/catalog"
export AURA_PKG_INDEX="$OUT/index"
EOF
echo "wrote $OUT/env"
