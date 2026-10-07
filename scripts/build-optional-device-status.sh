#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
CC=${CC:-arm-linux-gnueabihf-gcc}
OUT=${1:-"$ROOT/optional/device-status/steamlink-device-status"}
command -v "$CC" >/dev/null 2>&1 || { echo "missing compiler: $CC" >&2; exit 1; }
mkdir -p "$(dirname "$OUT")"
"$CC" -std=c99 -Os -static -s -Wall -Wextra "$ROOT/optional/device-status/src/steamlink-device-status.c" -o "$OUT"
file "$OUT" | grep -E 'ARM|statically linked' >/dev/null
sha256sum "$OUT"
