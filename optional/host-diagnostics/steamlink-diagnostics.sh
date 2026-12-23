#!/bin/sh
# External health recorder for one Steam Link. Runs on another machine, so it
# still has evidence when the Steam Link itself is down.
#
# Healthy: one light check a minute and a full snapshot every 30 minutes.
# Unhealthy: a check every 10 s, plus a snapshot at every state change.
set -u

: "${TARGET:?set TARGET to the Steam Link address}"
LOG_DIR=${LOG_DIR:-/var/log/steamlink-diagnostics}
LOG=$LOG_DIR/diagnostics.log
KNOWN_HOSTS=${KNOWN_HOSTS:-/var/lib/steamlink-diagnostics/known_hosts}
KEY=${KEY:?set KEY to the SSH private key}
ROTATE_BYTES=${ROTATE_BYTES:-10485760}
SAMPLE_INTERVAL=${SAMPLE_INTERVAL:-60}
FAULT_INTERVAL=${FAULT_INTERVAL:-10}
SNAPSHOT_INTERVAL=${SNAPSHOT_INTERVAL:-1800}
RUN_DIR=${RUN_DIR:-/run/steamlink-diagnostics}

mkdir -p "$LOG_DIR"
mkdir -p "$RUN_DIR"

rotate_log() {
    size=$(stat -c %s "$LOG" 2>/dev/null || echo 0)
    case "$size" in
        ''|*[!0-9]*) size=0 ;;
    esac
    if [ "$size" -ge "$ROTATE_BYTES" ]; then
        mv -f "$LOG" "$LOG.1"
        : >"$LOG"
    fi
}

port_open() {
    timeout 1 nc -z -w 1 "$TARGET" "$1" >/dev/null 2>&1
}

# An open port is not proof: a jammed proxy still accepts connections. Ask for
# the hello and, through the Bluetooth plugin, the free connection slots.
ble_answers() {
    (printf '\000\000\001\000\000\120'; sleep 2) |
        timeout 6 nc -w 3 "$TARGET" 6053 2>/dev/null | od -An -v -tx1 | tr -d ' \n' |
        grep -q '^00..02.*00..5108'
}

remote_snapshot() {
    timeout 20 ssh -i "$KEY" \
        -o BatchMode=yes \
        -o ConnectTimeout=4 \
        -o ConnectionAttempts=1 \
        -o UserKnownHostsFile="$KNOWN_HOSTS" \
        -o StrictHostKeyChecking=yes \
        root@"$TARGET" '
        echo "remote_wall=$(date)"
        echo "remote_epoch=$(date +%s 2>/dev/null || true)"
        echo "remote_hostname=$(hostname)"
        echo "remote_boot_id=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)"
        echo "remote_uptime=$(cat /proc/uptime)"
        echo "remote_cmdline=$(cat /proc/cmdline 2>/dev/null || true)"
        echo "remote_loadavg=$(cat /proc/loadavg 2>/dev/null || true)"
        echo "remote_watchdog="
        for NODE in /sys/class/watchdog/watchdog0/identity \
            /sys/class/watchdog/watchdog0/state \
            /sys/class/watchdog/watchdog0/status \
            /sys/class/watchdog/watchdog0/timeout \
            /sys/class/watchdog/watchdog0/pretimeout \
            /sys/class/watchdog/watchdog0/nowayout; do
            if [ -r "$NODE" ]; then
                echo "$(basename "$NODE")=$(cat "$NODE" 2>/dev/null || true)"
            fi
        done
        ls -l /dev/watchdog* 2>/dev/null || true
        echo "remote_memory="
        sed -n -e "/^MemTotal:/p" -e "/^MemFree:/p" -e "/^Buffers:/p" \
            -e "/^Cached:/p" -e "/^SwapFree:/p" /proc/meminfo
        echo "remote_mtd="
        cat /proc/mtd 2>/dev/null || true
        echo "remote_partitions="
        cat /proc/partitions 2>/dev/null || true
        echo "remote_storage_devices="
        for NODE in /sys/block/sda/device/vendor /sys/block/sda/device/model \
            /sys/block/sda/device/serial /sys/block/sda/size /sys/block/sda/ro; do
            if [ -r "$NODE" ]; then
                echo "$(basename "$NODE")=$(cat "$NODE" 2>/dev/null || true)"
            fi
        done
        echo "remote_mounts="
        mount 2>/dev/null || true
        echo "remote_network_devices="
        cat /proc/net/dev
        echo "remote_routes="
        route -n 2>/dev/null || true
        echo "remote_listeners="
        netstat -lnt 2>/dev/null || true
        echo "remote_processes="
        ps w 2>/dev/null || true
        echo "remote_usb="
        timeout -t 3 /mnt/config/usbip/bin/usbip-wrapper list -l 2>&1 || true
        echo "remote_kernel_tail="
        dmesg 2>/dev/null | tail -n 160 || true
        echo "remote_kernel_markers="
        dmesg 2>/dev/null | grep -Ei "panic|oops|bug:|watchdog|fatal|failed|error|reset|overflow|wlan|mlan|usbip|vhusbd|esphome" | tail -n 120 || true
        if [ -r /proc/last_kmsg ]; then
            echo "remote_last_kmsg_tail="
            tail -n 200 /proc/last_kmsg 2>/dev/null || true
        fi
        echo "remote_ble_proxy_tail="
        grep -v "sent BLE batch" /mnt/config/log/steamlink-ble-proxy.log 2>/dev/null | tail -n 40 || true
        echo "remote_diag_tail="
        tail -n 120 /mnt/config/log/steamlink-diagnostics.log 2>/dev/null || true
    '
}

last_state=unknown
last_snapshot_epoch=0

while true; do
    rotate_log
    now=$(date +%s)
    rm -f "$RUN_DIR"/ok.*
    (ping -c 1 -W 2 "$TARGET" >/dev/null 2>&1 && : >"$RUN_DIR/ok.ping") &
    (port_open 22 && : >"$RUN_DIR/ok.ssh") &
    (port_open 3240 && : >"$RUN_DIR/ok.usbip") &
    (ble_answers && : >"$RUN_DIR/ok.ble") &
    wait
    up=0; detail=
    for check in ping ssh usbip ble; do
        if [ -e "$RUN_DIR/ok.$check" ]; then up=$((up + 1)); detail="$detail $check=1"; else detail="$detail $check=0"; fi
    done
    case $up in 4) state=online ;; 0) state=offline ;; *) state=partial ;; esac

    {
        [ "$state" = "$last_state" ] || echo "STATE_TRANSITION from=$last_state to=$state"
        echo "$(date '+%F %T') state=$state$detail"
        if [ -e "$RUN_DIR/ok.ssh" ] && { [ "$state" != "$last_state" ] ||
            [ $((now - last_snapshot_epoch)) -ge "$SNAPSHOT_INTERVAL" ]; }; then
            echo "REMOTE_SNAPSHOT_BEGIN"
            if remote_snapshot; then echo "REMOTE_SNAPSHOT_END ok"; else echo "REMOTE_SNAPSHOT_END ssh_failed"; fi
            last_snapshot_epoch=$now
        fi
    } >>"$LOG" 2>&1
    last_state=$state
    if [ "$state" = online ]; then sleep "$SAMPLE_INTERVAL"; else sleep "$FAULT_INTERVAL"; fi
done
