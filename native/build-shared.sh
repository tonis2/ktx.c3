#!/usr/bin/env bash
# Build the pure-C3 libktx shared library (C API from src/capi + library modules
# from src/ktx) with zero native dependencies. The result lands at
# <target>/libktx.so / libktx.dylib (or ktx.so / ktx.dylib).
#
# Consumers (e.g. the Blender glTF exporter addon) load it via ctypes/FFI —
# see src/capi/capi.c3 for the exported functions.
#
# Usage:  native/build-shared.sh [target-triple]
#
# The triple names match c3c --list-targets, so a non-host triple simply
# cross-compiles (used in CI for macos-x64: c3c ships no x86_64 mac binary).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

case "$(uname -s)" in
  Darwin) host_os=macos ;;
  Linux)  host_os=linux ;;
  *) echo "unsupported OS $(uname -s); run on macOS/Linux" >&2; exit 1 ;;
esac
case "$(uname -m)" in
  arm64|aarch64) host_arch=aarch64 ;;
  x86_64)        host_arch=x64 ;;
  *) echo "unsupported arch $(uname -m)" >&2; exit 1 ;;
esac
host="${host_os}-${host_arch}"

triple="${1:-$host}"
TARGET_ARGS=()
if [ "$triple" != "$host" ]; then
  TARGET_ARGS=(--target "$triple")
fi
OUT="$REPO_ROOT/$triple"

cd "$REPO_ROOT"
c3c dynamic-lib src/ktx/*.c3 src/capi/*.c3 \
  -O2 --reloc=PIC \
  --no-headers ${TARGET_ARGS[@]+"${TARGET_ARGS[@]}"} \
  -o "$OUT/ktx"

# c3c ignores --no-headers for the standalone dynamic-lib command and mirrors
# the output path under headers/ — drop the clutter.
rm -rf "$REPO_ROOT/headers"

ls -l "$OUT"/libktx.* 2>/dev/null || ls -l "$OUT"/ktx.*
echo "wrote $triple shared library"
