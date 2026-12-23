#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$ROOT"
[ -x launch.sh ] || { echo "missing executable launch.sh" >&2; exit 1; }
[ -x scripts/test-create-key-ui.sh ] || { echo "missing executable scripts/test-create-key-ui.sh" >&2; exit 1; }
[ -x scripts/make-release.sh ] || { echo "missing executable scripts/make-release.sh" >&2; exit 1; }
[ -x scripts/publish-release.sh ] || { echo "missing executable scripts/publish-release.sh" >&2; exit 1; }
[ -x scripts/test-update.sh ] || { echo "missing executable scripts/test-update.sh" >&2; exit 1; }

required='steamlink/config/system/enable_ssh.txt
steamlink/config/system/suspend_timeout_idle.txt
steamlink/config/system/suspend_timeout_interactive.txt
steamlink/overlay/etc/init.d/startup/S01steamlink-ntp-sync.sh
steamlink/overlay/etc/init.d/startup/S02hostname
steamlink/overlay/etc/init.d/startup/S02steamlink-update.sh
steamlink/overlay/etc/init.d/startup/S04steamlink-setup.sh
steamlink/overlay/etc/init.d/startup/S97hidraw-nodes.sh
steamlink/overlay/etc/init.d/startup/S97usbip.sh
steamlink/overlay/etc/init.d/startup/S98steamlink-ble-proxy.sh
steamlink/overlay/etc/init.d/startup/S99vhusbd.sh
steamlink/overlay/etc/init.d/startup/S99steamlink-diagnostics.sh
steamlink/overlay/mnt/config/usbip/bin/usbipd
steamlink/overlay/mnt/config/ble-proxy/esphome-linux
steamlink/overlay/mnt/config/ble-proxy/ble-proxy.conf.example
steamlink/overlay/mnt/config/steamlink-ota.conf.example
steamlink/overlay/mnt/config/setup/www/index.html
steamlink/overlay/mnt/config/setup/www/cgi-bin/setup.cgi
steamlink/overlay/mnt/config/setup/apply-wifi.sh
steamlink/overlay/mnt/config/setup/stop-web.sh
steamlink/overlay/mnt/config/update/steamlink-update
steamlink/overlay/mnt/config/update/ca-certificates.crt
steamlink/overlay/mnt/config/update/update.conf.example'

printf '%s\n' "$required" | while IFS= read -r file; do
    [ -e "$file" ] || { echo "missing: $file" >&2; exit 1; }
done
[ -x steamlink/overlay/mnt/config/setup/apply-wifi.sh ] || { echo "setup Wi-Fi helper is not executable" >&2; exit 1; }
[ -x steamlink/overlay/mnt/config/update/steamlink-update ] || { echo "steamlink-update is not executable" >&2; exit 1; }
[ -x steamlink/overlay/etc/init.d/startup/S02steamlink-update.sh ] || { echo "S02steamlink-update.sh is not executable" >&2; exit 1; }

if find steamlink -type f | grep -Eiq 'python|duckypad'; then
    echo "out-of-scope Python or DuckyPad file found" >&2
    exit 1
fi

for file in steamlink/overlay/etc/init.d/startup/*.sh steamlink/overlay/mnt/config/update/steamlink-update scripts/*.sh steamlink/overlay/mnt/config/setup/*.sh steamlink/overlay/mnt/config/setup/www/cgi-bin/setup.cgi; do
    sh -n "$file"
done

echo "layout OK"
