#!/usr/bin/env bash
# Download a user-local JDK 21 + Maven and a Python venv for the sidecar.
# Nothing is installed system-wide; all downloads live under ~/.cache and
# bench/java-baseline/.venv, both gitignored.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CACHE="${CS_BASELINE_TOOLCHAIN:-$HOME/.cache/aura-java-baseline}"
mkdir -p "$CACHE"

need_download() { [ ! -e "$1" ]; }

find_dir() { find "$CACHE" -maxdepth 1 -type d -name "$1" | sort | tail -1; }

# --- JDK 21 ---------------------------------------------------------------
if [ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/java" ]; then
  JDK_HOME="$JAVA_HOME"
else
  JDK_HOME="$(find_dir 'jdk-21*')"
  if [ -z "$JDK_HOME" ]; then
    if [ ! -s "$CACHE/jdk.tar.gz" ]; then
      echo "bootstrap: downloading Temurin JDK 21 (aarch64) -> $CACHE/jdk.tar.gz" >&2
      curl -fL -C - --retry 10 --retry-delay 3 --max-time 3600 \
        -o "$CACHE/jdk.tar.gz" \
        'https://api.adoptium.net/v3/binary/latest/21/ga/linux/aarch64/jdk/hotspot/normal/eclipse'
    fi
    tar xzf "$CACHE/jdk.tar.gz" -C "$CACHE"
    JDK_HOME="$(find_dir 'jdk-21*')"
  fi
fi
[ -x "$JDK_HOME/bin/java" ] || { echo "bootstrap: no usable JDK" >&2; exit 1; }

# --- Maven ----------------------------------------------------------------
if command -v mvn >/dev/null 2>&1; then
  MVN_BIN="$(command -v mvn)"
  MAVEN_HOME="$(cd "$(dirname "$MVN_BIN")/.." && pwd)"
else
  MAVEN_HOME="$(find_dir 'apache-maven-*')"
  if [ -z "$MAVEN_HOME" ]; then
    if [ ! -s "$CACHE/maven.tar.gz" ]; then
      echo "bootstrap: downloading Maven 3.9.16 -> $CACHE/maven.tar.gz" >&2
      curl -fL -C - --retry 10 --retry-delay 3 --max-time 1800 \
        -o "$CACHE/maven.tar.gz" \
        'https://dlcdn.apache.org/maven/maven-3/3.9.16/binaries/apache-maven-3.9.16-bin.tar.gz'
    fi
    tar xzf "$CACHE/maven.tar.gz" -C "$CACHE"
    MAVEN_HOME="$(find_dir 'apache-maven-*')"
  fi
  MVN_BIN="$MAVEN_HOME/bin/mvn"
fi
[ -x "$MVN_BIN" ] || { echo "bootstrap: no usable Maven" >&2; exit 1; }

# --- Python venv for FastAPI/ONNX sidecar --------------------------------
VENV="$ROOT/.venv"
UV_BIN="$(command -v uv || true)"
if [ -z "$UV_BIN" ] && [ -x "$HOME/.local/bin/uv" ]; then UV_BIN="$HOME/.local/bin/uv"; fi
if [ ! -x "$VENV/bin/python" ]; then
  if [ -n "$UV_BIN" ]; then
    "$UV_BIN" venv "$VENV" --python 3.13
    "$UV_BIN" pip install --python "$VENV/bin/python" -r "$ROOT/requirements.txt"
  else
    python3 -m venv "$VENV"
    "$VENV/bin/python" -m pip install -r "$ROOT/requirements.txt"
  fi
fi
"$VENV/bin/python" -c 'import fastapi, uvicorn, onnxruntime, numpy' >/dev/null

cat > "$ROOT/.toolchain.env" <<EOF
export JAVA_HOME="$JDK_HOME"
export MAVEN_HOME="$MAVEN_HOME"
export MVN="$MVN_BIN"
export PATH="$JDK_HOME/bin:$MAVEN_HOME/bin:\$PATH"
export BASELINE_PYTHON="$VENV/bin/python"
EOF
echo "bootstrap: JAVA_HOME=$JDK_HOME"
echo "bootstrap: MVN=$MVN_BIN"
echo "bootstrap: PYTHON=$VENV/bin/python"
