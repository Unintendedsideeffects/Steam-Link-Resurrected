#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
    echo "usage: $0 OUTPUT_DIRECTORY" >&2
    exit 2
fi

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
OUT=$1

[ -x "$ROOT/optional/device-status/steamlink-device-status" ] || {
    echo "missing native device-status binary; run scripts/build-optional-device-status.sh" >&2
    exit 1
}

mkdir -p "$OUT/overlay/mnt/config/bin" \
    "$OUT/overlay/mnt/config/usb-proxy" \
    "$OUT/overlay/etc/init.d/startup"
cp -L "$ROOT/optional/device-status/steamlink-device-status" \
    "$OUT/overlay/mnt/config/bin/steamlink-device-status"
cp -L "$ROOT/optional/device-status/startup/S96steamlink-device-status.sh" \
    "$OUT/overlay/etc/init.d/startup/S96steamlink-device-status.sh"
cp -L "$ROOT/optional/device-status/usb-proxy.conf.example" \
    "$OUT/overlay/mnt/config/usb-proxy/usb-proxy.conf.example"
chmod 755 "$OUT/overlay/mnt/config/bin/steamlink-device-status" \
    "$OUT/overlay/etc/init.d/startup/S96steamlink-device-status.sh"

(
    cd "$OUT"
    find overlay -type f -print | sort | while IFS= read -r file; do sha256sum "$file"; done
) >"$OUT/PAYLOAD-SHA256SUMS"
if [ -n "${STEAMLINK_ADDON_SIGNING_KEY-}" ]; then
    [ -f "$STEAMLINK_ADDON_SIGNING_KEY" ] || { echo "missing signing key" >&2; exit 1; }
    openssl dgst -sha256 -sign "$STEAMLINK_ADDON_SIGNING_KEY" \
        -out "$OUT/PAYLOAD-SHA256SUMS.sig" "$OUT/PAYLOAD-SHA256SUMS"
else
    echo "warning: exporting unsigned add-on; set STEAMLINK_ADDON_SIGNING_KEY for a detached signature" >&2
fi

echo "Exported device-status add-on to $OUT"
