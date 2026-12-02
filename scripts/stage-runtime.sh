#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
target="${1:?Usage: stage-runtime.sh /path/to/new/Runtime}"
lock="$root/scripts/runtime.lock"
version=3.12.16
[[ "$(uname -m)" == arm64 ]]
[[ ! -e "$target" ]] || { echo "Runtime destination already exists: $target" >&2; exit 1; }

if [[ -n "${RUNTIME_PYTHON_ROOT:-}" && -n "${RUNTIME_SITE_PACKAGES:-}" ]]; then
    python="$RUNTIME_PYTHON_ROOT/bin/python3.12"
elif [[ -n "${RUNTIME_PYTHON_ROOT:-}${RUNTIME_SITE_PACKAGES:-}" ]]; then
    echo "Set both RUNTIME_PYTHON_ROOT and RUNTIME_SITE_PACKAGES to reuse local wheels." >&2
    exit 1
else
    export UV_PYTHON_INSTALL_DIR="$root/.build/python"
    export UV_CACHE_DIR="${RUNTIME_UV_CACHE_DIR:-$root/.build/uv-cache}"
    uv python install --no-bin "$version"
    python="$(uv python find --managed-python "$version")"
fi
[[ "$("$python" -I -B -c 'import platform; print(platform.python_version())')" == "$version" ]]

mkdir -p "$target/bin" "$target/lib"
cp "$python" "$target/bin/python3.12"
cp -R "$(dirname "$python")/../lib/python3.12" "$target/lib/"
cp "$(dirname "$python")/../lib/libpython3.12.dylib" "$target/lib/"
stdlib="$target/lib/python3.12"
rm -rf "$stdlib"/{site-packages,ensurepip,idlelib,tkinter,turtledemo,test}
find "$stdlib" -name '_tkinter*.so' -delete
destination="$stdlib/site-packages"
if [[ -n "${RUNTIME_SITE_PACKAGES:-}" ]]; then
    "$python" -I -B "$root/scripts/copy-runtime-wheels.py" "$lock" "$RUNTIME_SITE_PACKAGES" "$destination"
else
    uv pip install --default-index https://pypi.org/simple --python "$python" --target "$destination" --only-binary=:all: --no-deps --requirement "$lock"
    rm -rf "$destination/bin"
fi
find "$target" -type d -name __pycache__ -prune -exec rm -rf {} +
"$target/bin/python3.12" -I -B -c 'import sys; from pathlib import Path; assert Path(sys.prefix).resolve() == Path(sys.executable).resolve().parents[1]'
