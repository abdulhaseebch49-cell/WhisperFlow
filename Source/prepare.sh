#!/bin/bash
set -eu
root="$1"
model="$2"
engine="$3"
mkdir -p "$root"
export UV_PYTHON_INSTALL_DIR="$root/python" UV_CACHE_DIR="$root/cache" UV_NO_CONFIG=1
if [ ! -x "$root/uv" ]; then
    temp="$(mktemp -d "$root/setup.XXXXXXXX")"
    trap 'rm -rf "$temp"' EXIT
    base='https://github.com/astral-sh/uv/releases/download/0.8.22'
    asset='uv-aarch64-apple-darwin.tar.gz'
    cd "$temp"
    curl -fLsS --retry 3 --connect-timeout 20 "$base/$asset" -o "$asset"
    curl -fLsS --retry 3 --connect-timeout 20 "$base/$asset.sha256" -o digest
    expected="$(awk 'NR==1 {print $1}' digest)"
    actual="$(shasum -a 256 "$asset" | awk '{print $1}')"
    [ "$actual" = "$expected" ] || { echo "Runtime checksum mismatch" >&2; exit 1; }
    tar -xzf "$asset"
    install -m 755 uv-aarch64-apple-darwin/uv "$root/uv.new"
    mv "$root/uv.new" "$root/uv"
fi
if [ ! -x "$root/env/bin/python" ]; then
    "$root/uv" python install 3.12
    "$root/uv" venv --managed-python --python 3.12 "$root/env"
fi
if ! "$root/env/bin/python" -c 'from importlib.metadata import version; assert version("faster-whisper") == "1.2.1"' 2>/dev/null; then
    "$root/uv" pip install --python "$root/env/bin/python" 'faster-whisper==1.2.1'
fi
"$root/env/bin/python" "$engine" prepare "$model" "$root"
