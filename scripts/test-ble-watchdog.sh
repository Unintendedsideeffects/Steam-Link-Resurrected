#!/bin/sh
# Checks the BLE health probe pattern used by S98 and by the host diagnostics.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
HOOK=$ROOT/steamlink/overlay/etc/init.d/startup/S98steamlink-ble-proxy.sh
HOST=$ROOT/optional/host-diagnostics/steamlink-diagnostics.sh
PATTERN='^00..02.*00..5108'
for file in "$HOOK" "$HOST"; do
    sh -n "$file"
    grep -qF "grep -q '$PATTERN'" "$file" || { echo "probe pattern differs in $file" >&2; exit 1; }
done
answers() { printf '%s' "$1" | grep -q "$PATTERN"; }
answers 00050208011000000451080310030 || { echo "healthy answer rejected" >&2; exit 1; }
! answers 0005020801100000 || { echo "hello without a plugin answer accepted" >&2; exit 1; }
! answers '' || { echo "empty answer accepted" >&2; exit 1; }
echo "BLE watchdog probe OK"
