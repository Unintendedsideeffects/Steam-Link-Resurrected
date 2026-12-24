#!/bin/sh
# Simulated outages for S95wifi-watchdog.sh, on a sped-up clock. Needs busybox.
set -eu
SRC=${1:-$(dirname "$0")/../steamlink/overlay/etc/init.d/startup/S95wifi-watchdog.sh}
T=$(mktemp -d); trap 'for p in "$T"/*/run/*.pid; do kill "$(cat "$p")" 2>/dev/null || :; done; rm -r "${T:?}"' EXIT
mk() { # name uptime
    d=$T/$1; mkdir -p "$d/bin" "$d/run" "$d/log" "$d/eth0"; echo "$2.00 0" > "$d/uptime"; echo 0 > "$d/eth0/carrier"; : > "$d/setup.conf"
    printf '#!/bin/sh\n[ -e %s/net ] && echo "0.0.0.0 192.0.2.1 0.0.0.0 UG 0 0 0 $(cat %s/net)"\nexit 0\n' "$d" "$d" > "$d/bin/route"
    printf '#!/bin/sh\n[ -e %s/net ] && echo "  inet addr:192.0.2.9  Bcast:x"\nexit 0\n' "$d" > "$d/bin/ifconfig"
    printf '#!/bin/sh\n[ -e %s/net ]\n' "$d" > "$d/bin/ping"
    printf '#!/bin/sh\necho "connman $*" >> %s/calls\n[ $# = 1 ] && [ -e %s/net ] && echo "*AO home wifi_x_managed_psk"\nexit 0\n' "$d" "$d" > "$d/bin/connmanctl"
    for c in killall rmmod iwconfig wifi_reset start_wifi.sh wpa_supplicant.sh reboot.sh; do printf '#!/bin/sh\necho "%s" >> %s/calls\nexit 0\n' "$c" "$d" > "$d/bin/$c"; done
    chmod +x "$d"/bin/*
    sed -e "s#/mnt/config/setup/setup.conf#$d/setup.conf#; s#/mnt/config/log#$d/log#g; s#/var/run#$d/run#g; s#/proc/uptime#$d/uptime#g; s#/sys/class/net/eth0#$d/eth0#g; s#/etc/init.d/#$d/bin/#g; s#/bin/wifi_reset#$d/bin/wifi_reset#g; s#^.*mmc0/rescan.*##" \
        -e 's/^INTERVAL=.*/INTERVAL=0.05/; s/^SETTLE_TIMEOUT=.*/SETTLE_TIMEOUT=10/; s/^SETTLE_STEP=.*/SETTLE_STEP=5/; s/sleep \$SETTLE_STEP/sleep 0.1/; s/sleep [0-9][0-9]*$/sleep 0.01/' "$SRC" > "$d/w.sh"
}
go() { PATH="$T/$1/bin:$PATH" busybox ash "$T/$1/w.sh"; }
n=0; bad=0; ok() { n=$((n+1)); if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; bad=$((bad+1)); fi; }
mk late 30; mk wired 30; mk long 30; mk old 9000; mk fine 30; mk drop 9000
echo eth0 > "$T/wired/net"; echo mlan0 > "$T/fine/net"; echo mlan0 > "$T/drop/net"
for s in late wired long old fine drop; do go $s; done
sleep 1; echo mlan0 > "$T/late/net"; rm "$T/drop/net"; sleep 9
ok "router returns after the settle window: recovers" 'grep -q RECOVERED "$T/late/log/wifi-watchdog.log"'
ok "wired box stands down"                             'grep -q "inert: uplink is wired" "$T/wired/log/wifi-watchdog.log" && ! kill -0 "$(cat "$T/wired/run/wifi-watchdog.pid")" 2>/dev/null'
ok "long outage: recovery steps repeat"                '[ "$(grep -c "L3:" "$T/long/log/wifi-watchdog.log")" -ge 2 ]'
ok "no reboot during the first hour"                   '! grep -q reboot.sh "$T/long/calls"'
ok "reboots after an hour up"                          'grep -q reboot.sh "$T/old/calls"'
ok "healthy box: nothing done"                         '! grep -qE "killall|rmmod|reboot|connect" "$T/fine/calls"'
ok "later drop climbs to a reboot"                     'grep -q "L3:" "$T/drop/log/wifi-watchdog.log" && grep -q reboot.sh "$T/drop/calls"'
echo "$((n-bad))/$n passed"; [ $bad = 0 ]
