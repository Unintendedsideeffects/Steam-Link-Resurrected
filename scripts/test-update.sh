#!/bin/sh
#
# Comprehensive test suite for signed Steam Link self-update with rollback.
# Executes the updater under BusyBox ash inside an isolated sandbox under /var/tmp.

set -eu

REPO_ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
UPDATER_SRC="$REPO_ROOT/steamlink/overlay/mnt/config/update/steamlink-update"
S02_SRC="$REPO_ROOT/steamlink/overlay/etc/init.d/startup/S02steamlink-update.sh"
CA_SRC="$REPO_ROOT/steamlink/overlay/mnt/config/update/ca-certificates.crt"
MAKE_RELEASE="$REPO_ROOT/scripts/make-release.sh"

command -v busybox >/dev/null 2>&1 || { echo "busybox is required" >&2; exit 1; }
command -v openssl >/dev/null 2>&1 || { echo "openssl is required" >&2; exit 1; }
command -v flock >/dev/null 2>&1 || { echo "flock is required" >&2; exit 1; }

START_TS=$(date +%s)
WORK=$(mktemp -d /var/tmp/steamlink-update-test.XXXXXX)
PIDS_TO_CLEAN=""

cleanup() {
    for _p in $PIDS_TO_CLEAN; do
        kill -9 "$_p" 2>/dev/null || true
    done
    rm -rf "$WORK"
}
trap cleanup 0 1 2 15

PASS_COUNT=0
fail() {
    echo "FAIL: $*" >&2
    exit 1
}
pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    _now_t=$(date +%s)
    echo "PASS [$PASS_COUNT] (+$((_now_t - START_TS))s): $*"
}

# Generate throwaway RSA-3072 keys strictly outside the repo work tree.
KEYS="$WORK/keys"
mkdir -p "$KEYS"
openssl genrsa 3072 >"$KEYS/good.key" 2>/dev/null
openssl pkey -in "$KEYS/good.key" -pubout >"$KEYS/good.pub" 2>/dev/null
openssl genrsa 3072 >"$KEYS/bad.key" 2>/dev/null
openssl pkey -in "$KEYS/bad.key" -pubout >"$KEYS/bad.pub" 2>/dev/null

# Shared mock binaries directory.
MOCKBIN="$WORK/mockbin"
MOCKSTATE="$WORK/mockstate"
SERVER="$WORK/server"
mkdir -p "$MOCKBIN" "$MOCKSTATE" "$SERVER"

cat >"$MOCKBIN/curl" <<'EOF'
#!/bin/sh
# Assert --cacert is passed and -k/--insecure is never passed.
saw_cacert=0
out=""
url=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -k|--insecure)
            echo "FORBIDDEN -k/--insecure passed to curl" >&2
            exit 99
            ;;
        --cacert)
            [ "$#" -ge 2 ] || exit 98
            [ -s "$2" ] || { echo "empty cacert: $2" >&2; exit 98; }
            saw_cacert=1
            shift 2
            ;;
        -o)
            [ "$#" -ge 2 ] || exit 98
            out=$2
            shift 2
            ;;
        --connect-timeout|--max-time)
            shift 2
            ;;
        -*)
            shift
            ;;
        *)
            url=$1
            shift
            ;;
    esac
done
[ "$saw_cacert" = 1 ] || { echo "curl called without --cacert" >&2; exit 97; }
printf '%s\n' "$url" >>"$MOCK_STATE_DIR/curl.log"
base=$(basename "$url")
src="$MOCK_SERVER_DIR/$base"
[ -r "$src" ] || exit 22
cp "$src" "$out"
EOF

cat >"$MOCKBIN/df" <<'EOF'
#!/bin/sh
avail=$(cat "$MOCK_STATE_DIR/df_avail_kb" 2>/dev/null || echo 400000)
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/mock 500000 100000 %s 20%% /mnt/config\n' "$avail"
EOF

cat >"$MOCKBIN/mount" <<'EOF'
#!/bin/sh
# Expect: mount -t vfat DEV MNT
dev=""
mnt=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -t) shift 2 ;;
        -*) shift ;;
        *)
            if [ -z "$dev" ]; then dev=$1
            else mnt=$1
            fi
            shift
            ;;
    esac
done
[ -d "$dev" ] || exit 1
[ ! -e "$dev/.unmountable" ] || exit 1
rm -f "$mnt" 2>/dev/null || rmdir "$mnt" 2>/dev/null || true
ln -s "$dev" "$mnt"
EOF

cat >"$MOCKBIN/umount" <<'EOF'
#!/bin/sh
mnt=$1
if [ -L "$mnt" ]; then
    rm -f "$mnt"
fi
exit 0
EOF

cat >"$MOCKBIN/route" <<'EOF'
#!/bin/sh
if [ "$(cat "$MOCK_STATE_DIR/gw_ok" 2>/dev/null || echo 1)" = 1 ]; then
    printf 'Kernel IP routing table\n'
    printf 'Destination Gateway Genmask Flags Metric Ref Use Iface\n'
    printf '0.0.0.0 192.0.2.1 0.0.0.0 UG 0 0 0 eth0\n'
fi
EOF

cat >"$MOCKBIN/ping" <<'EOF'
#!/bin/sh
[ "$(cat "$MOCK_STATE_DIR/gw_ok" 2>/dev/null || echo 1)" = 1 ]
EOF

cat >"$MOCKBIN/netstat" <<'EOF'
#!/bin/sh
printf 'Active Internet connections (only servers)\n'
if [ "$(cat "$MOCK_STATE_DIR/sshd_ok" 2>/dev/null || echo 1)" = 1 ]; then
    printf 'tcp 0 0 0.0.0.0:22 0.0.0.0:* LISTEN\n'
fi
if [ "$(cat "$MOCK_STATE_DIR/usbip_ok" 2>/dev/null || echo 1)" = 1 ]; then
    printf 'tcp 0 0 0.0.0.0:3240 0.0.0.0:* LISTEN\n'
fi
EOF

cat >"$MOCKBIN/nc" <<'EOF'
#!/bin/sh
# Drain stdin briefly so sender does not SIGPIPE before check.
cat >/dev/null 2>&1 || true
if [ "$(cat "$MOCK_STATE_DIR/ble_ok" 2>/dev/null || echo 1)" = 1 ]; then
    # Matches ^00..02.*00..5108 in hexdump.
    printf '\000\005\002\010\001\020\000\000\004\121\010\003\020\003'
    exit 0
fi
exit 1
EOF

cat >"$MOCKBIN/date" <<'EOF'
#!/bin/sh
if [ "${1-}" = "+%s" ] && [ -s "$MOCK_STATE_DIR/date_epoch" ]; then
    cat "$MOCK_STATE_DIR/date_epoch"
    exit 0
fi
exec /bin/date "$@"
EOF

cat >"$MOCKBIN/ps" <<'EOF'
#!/bin/sh
exec busybox ps w
EOF

cat >"$MOCKBIN/reboot" <<'EOF'
#!/bin/sh
printf 'reboot\n' >>"$MOCK_STATE_DIR/reboot.log"
EOF

cat >"$MOCKBIN/sync" <<'EOF'
#!/bin/sh
# Avoid flushing unrelated host filesystems hundreds of times during sandbox tests,
# while still recording sync invocations so tests can assert sync was called.
printf '1\n' >>"$MOCK_STATE_DIR/sync.log"
EOF

chmod 755 "$MOCKBIN"/*

# Helper: build a synthetic overlay directory for release N.
make_overlay_tree() {
    _dir=$1
    _tag=$2
    _include_old_file=${3-0}
    _include_new_file=${4-0}
    _custom_updater=${5-}

    rm -rf "$_dir"
    mkdir -p \
        "$_dir/etc/init.d/startup" \
        "$_dir/mnt/config/bin" \
        "$_dir/mnt/config/ble-proxy" \
        "$_dir/mnt/config/usbip/bin" \
        "$_dir/mnt/config/usbip/lib" \
        "$_dir/mnt/config/setup/www/cgi-bin" \
        "$_dir/mnt/config/update"

    cp "$S02_SRC" "$_dir/etc/init.d/startup/S02steamlink-update.sh"
    chmod 755 "$_dir/etc/init.d/startup/S02steamlink-update.sh"

    printf '#!/bin/sh\necho "s98-%s"\n' "$_tag" >"$_dir/etc/init.d/startup/S98steamlink-ble-proxy.sh"
    chmod 755 "$_dir/etc/init.d/startup/S98steamlink-ble-proxy.sh"

    printf '#!/bin/sh\necho "steam-ui-%s"\n' "$_tag" >"$_dir/mnt/config/bin/steam-ui"
    chmod 755 "$_dir/mnt/config/bin/steam-ui"

    printf 'ELF-BLE-%s\n' "$_tag" >"$_dir/mnt/config/ble-proxy/esphome-linux"
    chmod 755 "$_dir/mnt/config/ble-proxy/esphome-linux"

    printf 'USBIPD-%s\n' "$_tag" >"$_dir/mnt/config/usbip/bin/usbipd"
    chmod 755 "$_dir/mnt/config/usbip/bin/usbipd"

    printf '<html>%s</html>\n' "$_tag" >"$_dir/mnt/config/setup/www/index.html"
    chmod 644 "$_dir/mnt/config/setup/www/index.html"

    printf '#!/bin/sh\necho wifi-%s\n' "$_tag" >"$_dir/mnt/config/setup/apply-wifi.sh"
    chmod 755 "$_dir/mnt/config/setup/apply-wifi.sh"

    if [ -n "$_custom_updater" ]; then
        cp "$_custom_updater" "$_dir/mnt/config/update/steamlink-update"
    else
        cp "$UPDATER_SRC" "$_dir/mnt/config/update/steamlink-update"
    fi
    chmod 755 "$_dir/mnt/config/update/steamlink-update"

    printf '%s\n' '-----BEGIN CERTIFICATE-----' 'TEST-CA-BUNDLE' '-----END CERTIFICATE-----' >"$_dir/mnt/config/update/ca-certificates.crt"
    chmod 644 "$_dir/mnt/config/update/ca-certificates.crt"

    cp "$KEYS/good.pub" "$_dir/mnt/config/update/release.pub"
    chmod 644 "$_dir/mnt/config/update/release.pub"

    if [ "$_include_old_file" = 1 ]; then
        printf '#!/bin/sh\necho obsolete\n' >"$_dir/mnt/config/bin/old-tool"
        chmod 755 "$_dir/mnt/config/bin/old-tool"
    fi
    if [ "$_include_new_file" = 1 ]; then
        printf '#!/bin/sh\necho added-%s\n' "$_tag" >"$_dir/mnt/config/bin/new-tool"
        chmod 755 "$_dir/mnt/config/bin/new-tool"
    fi
}

# Build base release 1 (v1) and release 2 (v2, no non-S98 hook change) and release 3 (v3, hook change).
OV1="$WORK/ov1"
OV2="$WORK/ov2"
REL1="$WORK/rel1"
REL2="$WORK/rel2"
NOW=$(date +%s)
PUB_OLD=$((NOW - 7200))

make_overlay_tree "$OV1" "v1" 1 0
# Plant a stray device-local .conf in OV1 to prove make-release.sh excludes it.
printf 'SECRET=never-ship\n' >"$OV1/mnt/config/setup/setup.conf"
printf 'ENABLED=0\n' >"$OV1/mnt/config/update/update.conf"

make_overlay_tree "$OV2" "v2" 0 1

# --- TEST 1: make-release.sh refuses key inside repo work tree ---
REPO_KEY="$REPO_ROOT/.tmp-test-key-should-fail.pem"
cp "$KEYS/good.key" "$REPO_KEY"
if "$MAKE_RELEASE" --release 1 --version 1.0.0 --key "$REPO_KEY" --out "$WORK/badout" --overlay "$OV1" --published "$PUB_OLD" >/dev/null 2>&1; then
    rm -f "$REPO_KEY"
    fail "make-release.sh accepted signing key inside git work tree"
fi
rm -f "$REPO_KEY"
pass "make-release.sh refuses signing key inside repo work tree"

# --- TEST 2: make-release.sh determinism & device-config exclusion ---
"$MAKE_RELEASE" --release 1 --version 1.0.0 --key "$KEYS/good.key" --out "$REL1" --overlay "$OV1" --published "$PUB_OLD" >/dev/null
"$MAKE_RELEASE" --release 1 --version 1.0.0 --key "$KEYS/good.key" --out "$WORK/rel1-dup" --overlay "$OV1" --published "$PUB_OLD" >/dev/null
cmp "$REL1/manifest.txt" "$WORK/rel1-dup/manifest.txt" || fail "manifest not deterministic"
cmp "$REL1/manifest.txt.sig" "$WORK/rel1-dup/manifest.txt.sig" || fail "signature not deterministic"
cmp "$REL1/steamlink-release-1.tar.gz" "$WORK/rel1-dup/steamlink-release-1.tar.gz" || fail "tarball not deterministic"
if grep -q 'setup\.conf\|update\.conf' "$REL1/manifest.txt"; then
    fail "device-local .conf leaked into manifest"
fi
pass "make-release.sh builds deterministically and excludes device-local configs"

"$MAKE_RELEASE" --release 2 --version 2.0.0 --key "$KEYS/good.key" --out "$REL2" --overlay "$OV2" --published "$PUB_OLD" --remove /mnt/config/bin/old-tool >/dev/null

# Helper: initialize a fresh sandbox root at v1 (with optional USB stick).
SANDBOX="$WORK/root"
STICK_WITH="$WORK/stick-with-overlay"
STICK_WITHOUT="$WORK/stick-no-overlay"

reset_mock_state() {
    rm -rf "$MOCKSTATE"
    mkdir -p "$MOCKSTATE"
    printf '400000\n' >"$MOCKSTATE/df_avail_kb"
    printf '1\n' >"$MOCKSTATE/gw_ok"
    printf '1\n' >"$MOCKSTATE/sshd_ok"
    printf '1\n' >"$MOCKSTATE/ble_ok"
    printf '1\n' >"$MOCKSTATE/usbip_ok"
    : >"$MOCKSTATE/curl.log"
    : >"$MOCKSTATE/reboot.log"
    : >"$MOCKSTATE/sync.log"
}

seed_device_configs() {
    _r=$1
    mkdir -p \
        "$_r/mnt/config/setup" \
        "$_r/mnt/config/ble-proxy" \
        "$_r/mnt/config/usb-proxy" \
        "$_r/mnt/config/ssh" \
        "$_r/mnt/config/system" \
        "$_r/mnt/config/update"
    printf 'SETUP_SSID=TestAP\nWIFI_SECRET=keep-me\n' >"$_r/mnt/config/setup/setup.conf"
    printf 'STEAMLINK_OTA_PASSWORD=keep-ota\n' >"$_r/mnt/config/steamlink-ota.conf"
    printf 'STEAMLINK_HOSTNAME=TestBox\n' >"$_r/mnt/config/steamlink-usbip.conf"
    printf 'MQTT_HOST=192.0.2.10\n' >"$_r/mnt/config/usb-proxy/usb-proxy.conf"
    printf 'LOG_LEVEL=Debug\n' >"$_r/mnt/config/ble-proxy/ble-proxy.conf"
    printf 'ssh-ed25519 AAAAkeep test@unit\n' >"$_r/mnt/config/ssh/authorized_keys"
    printf '1\n' >"$_r/mnt/config/system/enable_ssh.txt"
    printf 'ENABLED=1\nBASE_URL=https://example.invalid/releases\nDELAY_HOURS=0\n' >"$_r/mnt/config/update/update.conf"
}

assert_device_configs_untouched() {
    _r=$1
    grep -qx 'WIFI_SECRET=keep-me' "$_r/mnt/config/setup/setup.conf" || fail "setup.conf modified"
    grep -qx 'STEAMLINK_OTA_PASSWORD=keep-ota' "$_r/mnt/config/steamlink-ota.conf" || fail "steamlink-ota.conf modified"
    grep -qx 'STEAMLINK_HOSTNAME=TestBox' "$_r/mnt/config/steamlink-usbip.conf" || fail "steamlink-usbip.conf modified"
    grep -qx 'MQTT_HOST=192.0.2.10' "$_r/mnt/config/usb-proxy/usb-proxy.conf" || fail "usb-proxy.conf modified"
    grep -qx 'LOG_LEVEL=Debug' "$_r/mnt/config/ble-proxy/ble-proxy.conf" || fail "ble-proxy.conf modified"
    grep -qx 'ssh-ed25519 AAAAkeep test@unit' "$_r/mnt/config/ssh/authorized_keys" || fail "authorized_keys modified"
    grep -qx '1' "$_r/mnt/config/system/enable_ssh.txt" || fail "enable_ssh.txt modified"
    grep -q '^BASE_URL=https://example.invalid/releases$' "$_r/mnt/config/update/update.conf" || fail "update.conf modified"
}

init_sandbox() {
    _with_stick=${1-1}
    rm -rf "$SANDBOX" "$STICK_WITH" "$STICK_WITHOUT"
    mkdir -p "$SANDBOX/etc/init.d" "$SANDBOX/var/run" "$SANDBOX/tmp" "$SANDBOX/mnt/config/log"
    cp -R "$OV1/etc" "$SANDBOX/"
    cp -R "$OV1/mnt" "$SANDBOX/"
    rm -f "$SANDBOX/mnt/config/setup/setup.conf" "$SANDBOX/mnt/config/update/update.conf"
    seed_device_configs "$SANDBOX"
    printf '1\n' >"$SANDBOX/mnt/config/update/current.release"
    printf '1.0.0\n' >"$SANDBOX/mnt/config/update/current.version"

    cat >"$SANDBOX/etc/init.d/reboot.sh" <<'EOF'
#!/bin/sh
printf 'reboot.sh\n' >>"$MOCK_STATE_DIR/reboot.log"
EOF
    chmod 755 "$SANDBOX/etc/init.d/reboot.sh"

    if [ "$_with_stick" = 1 ]; then
        mkdir -p "$STICK_WITH/steamlink/overlay"
        cp -R "$OV1/etc" "$STICK_WITH/steamlink/overlay/"
        cp -R "$OV1/mnt" "$STICK_WITH/steamlink/overlay/"
        rm -f "$STICK_WITH/steamlink/overlay/mnt/config/setup/setup.conf" "$STICK_WITH/steamlink/overlay/mnt/config/update/update.conf"
        printf 'SETUP_SSID=TestAP\nWIFI_SECRET=keep-me\nSTICK_LOCAL=keep\n' >"$STICK_WITH/steamlink/overlay/mnt/config/setup/setup.conf"
    fi

    mkdir -p "$STICK_WITHOUT"
    printf 'plain-usb-data\n' >"$STICK_WITHOUT/notes.txt"

    reset_mock_state
}

serve_release() {
    rm -rf "$SERVER"
    mkdir -p "$SERVER"
    cp "$1"/* "$SERVER/"
}

run_updater() {
    _stick_devs=${TEST_STICK_DEVS-$STICK_WITH}
    _crash_at=${TEST_CRASH_AT-}
    _htimeout=${TEST_HEALTH_TIMEOUT-0}
    _hinterval=${TEST_HEALTH_INTERVAL-1}
    _rwait=${TEST_RESTART_WAIT-0}
    if [ "${TEST_VIA_HOOK-0}" = 1 ]; then
        set -- "$SANDBOX/hook"
        sed "s#/mnt/config/update/#$SANDBOX&#" "$SANDBOX/etc/init.d/startup/S02steamlink-update.sh" >"$1"
    else
        set -- "$SANDBOX/mnt/config/update/steamlink-update" "$@"
    fi
    env \
        PATH="$MOCKBIN:$PATH" \
        MOCK_STATE_DIR="$MOCKSTATE" \
        MOCK_SERVER_DIR="$SERVER" \
        STEAMLINK_UPDATE_ROOT="$SANDBOX" \
        STEAMLINK_UPDATE_SHELL="busybox ash" \
        STEAMLINK_UPDATE_STICK_DEVS="$_stick_devs" \
        STEAMLINK_UPDATE_HEALTH_TIMEOUT="$_htimeout" \
        STEAMLINK_UPDATE_HEALTH_INTERVAL="$_hinterval" \
        STEAMLINK_UPDATE_BLE_HOLD=0 \
        STEAMLINK_UPDATE_RESTART_WAIT="$_rwait" \
        STEAMLINK_UPDATE_CRASH_AT="$_crash_at" \
        busybox ash "$@"
}

assert_tree_matches_v1() {
    _base=$1
    grep -q 'steam-ui-v1' "$_base/mnt/config/bin/steam-ui" || fail "$_base steam-ui != v1"
    grep -q 'ELF-BLE-v1' "$_base/mnt/config/ble-proxy/esphome-linux" || fail "$_base esphome-linux != v1"
    grep -q 'USBIPD-v1' "$_base/mnt/config/usbip/bin/usbipd" || fail "$_base usbipd != v1"
    grep -q '<html>v1</html>' "$_base/mnt/config/setup/www/index.html" || fail "$_base index.html != v1"
    [ -f "$_base/mnt/config/bin/old-tool" ] || fail "$_base old-tool missing in v1"
    [ ! -e "$_base/mnt/config/bin/new-tool" ] || fail "$_base new-tool present in v1"
}

assert_tree_matches_v2() {
    _base=$1
    grep -q 'steam-ui-v2' "$_base/mnt/config/bin/steam-ui" || fail "$_base steam-ui != v2"
    grep -q 'ELF-BLE-v2' "$_base/mnt/config/ble-proxy/esphome-linux" || fail "$_base esphome-linux != v2"
    grep -q 'USBIPD-v2' "$_base/mnt/config/usbip/bin/usbipd" || fail "$_base usbipd != v2"
    grep -q '<html>v2</html>' "$_base/mnt/config/setup/www/index.html" || fail "$_base index.html != v2"
    [ ! -e "$_base/mnt/config/bin/old-tool" ] || fail "$_base old-tool still present in v2"
    [ -f "$_base/mnt/config/bin/new-tool" ] || fail "$_base new-tool missing in v2"
}

assert_no_stray_startup_files() {
    _sdir="$SANDBOX/etc/init.d/startup"
    _leftover=$(find "$_sdir" -name '.tmp.update.*' -o -name '*.bak' -o -name '*.tmp' 2>/dev/null || true)
    [ -z "$_leftover" ] || fail "stray files in startup dir: $_leftover"
}

# --- TEST 3: Good update + stick with overlay + device config untouched + status ---
init_sandbox 1
serve_release "$REL2"
st_before=$(run_updater status)
case "$st_before" in
    'version=1.0.0 available=none state=idle last_check=0 last_result=none') ;;
    *) fail "unexpected initial status: $st_before" ;;
esac
run_updater check >/dev/null || fail "check failed"
st_chk=$(run_updater status)
case "$st_chk" in
    *'version=1.0.0 available=2.0.0 state=idle '*'last_result=update_available') ;;
    *) fail "unexpected check status: $st_chk" ;;
esac
run_updater apply || fail "good update apply failed"
assert_tree_matches_v2 "$SANDBOX"
assert_tree_matches_v2 "$STICK_WITH/steamlink/overlay"
grep -qx 'STICK_LOCAL=keep' "$STICK_WITH/steamlink/overlay/mnt/config/setup/setup.conf" || fail "stick local config modified"
assert_device_configs_untouched "$SANDBOX"
assert_no_stray_startup_files
[ "$(stat -c %a "$SANDBOX/mnt/config/bin/new-tool")" = "755" ] || fail "new-tool mode wrong"
[ "$(stat -c %a "$SANDBOX/mnt/config/setup/www/index.html")" = "644" ] || fail "index.html mode wrong"
st_after=$(run_updater status)
case "$st_after" in
    *'version=2.0.0 available=none state=idle '*'last_result=healthy') ;;
    *) fail "unexpected post-apply status: $st_after" ;;
esac
[ ! -s "$MOCKSTATE/reboot.log" ] || fail "reboot triggered when only S98 and payload changed"
[ -s "$MOCKSTATE/sync.log" ] || fail "sync was never invoked during apply"
pass "good update (live + stick + modes + status + device configs untouched)"

# --- TEST 4: No update (already on release 2) ---
: >"$MOCKSTATE/curl.log"
run_updater check >/dev/null || fail "no-update check failed"
run_updater apply || fail "no-update apply failed"
st_noop=$(run_updater status)
case "$st_noop" in
    *'version=2.0.0 available=none state=idle '*'last_result=up_to_date') ;;
    *) fail "unexpected up_to_date status: $st_noop" ;;
esac
if grep -q 'tar\.gz' "$MOCKSTATE/curl.log"; then
    fail "payload downloaded when already up to date"
fi
pass "no update when already on current release"

# --- TEST 5: Downgrade refused, explicit rollback succeeds ---
serve_release "$REL1"
if run_updater apply >/dev/null 2>&1; then
    fail "downgrade was accepted by apply"
fi
assert_tree_matches_v2 "$SANDBOX"
st_dg=$(run_updater status)
case "$st_dg" in
    *'last_result=downgrade_refused') ;;
    *) fail "expected downgrade_refused, got: $st_dg" ;;
esac
run_updater rollback || fail "explicit rollback failed"
assert_tree_matches_v1 "$SANDBOX"
assert_tree_matches_v1 "$STICK_WITH/steamlink/overlay"
assert_device_configs_untouched "$SANDBOX"
grep -qx '2' "$SANDBOX/mnt/config/update/bad-releases" || fail "rolled back release not recorded"
grep -qx 'reboot.sh' "$MOCKSTATE/reboot.log" || fail "explicit rollback did not invoke reboot.sh"
pass "downgrade refused and explicit rollback restores live + stick"

# --- TEST 6: Bad signature (tampered manifest and wrong key) ---
init_sandbox 1
serve_release "$REL2"
printf '# tampered\n' >>"$SERVER/manifest.txt"
if run_updater apply >/dev/null 2>&1; then
    fail "tampered manifest accepted"
fi
assert_tree_matches_v1 "$SANDBOX"
case "$(run_updater status)" in
    *'last_result=bad_signature') ;;
    *) fail "expected bad_signature" ;;
esac
"$MAKE_RELEASE" --release 2 --version 2.0.0 --key "$KEYS/bad.key" --out "$WORK/rel-wrongkey" --overlay "$OV2" --published "$PUB_OLD" >/dev/null 2>&1
serve_release "$WORK/rel-wrongkey"
if run_updater apply >/dev/null 2>&1; then
    fail "wrong-key signed manifest accepted"
fi
assert_tree_matches_v1 "$SANDBOX"
pass "bad signature rejected (tampered manifest and wrong key)"

# --- TEST 7: Tampered payload ---
init_sandbox 1
serve_release "$REL2"
# Corrupt payload keeping same size.
_psz=$(stat -c %s "$SERVER/steamlink-release-2.tar.gz")
dd if=/dev/zero of="$SERVER/steamlink-release-2.tar.gz" bs=1 count=16 conv=notrunc 2>/dev/null
if run_updater apply >/dev/null 2>&1; then
    fail "tampered payload accepted"
fi
assert_tree_matches_v1 "$SANDBOX"
case "$(run_updater status)" in
    *'last_result=payload_sha_mismatch') ;;
    *) fail "expected payload_sha_mismatch, got $(run_updater status)" ;;
esac
pass "tampered payload rejected before extraction"

# --- TEST 8: Bad per-file hash inside valid signed payload ---
init_sandbox 1
BADHASH_DIR="$WORK/rel-badfilehash"
mkdir -p "$BADHASH_DIR"
cp "$REL2/steamlink-release-2.tar.gz" "$BADHASH_DIR/"
# Flip one hex digit in steam-ui's sha256 and re-sign with good key.
sed 's/^\(file \)[0-9a-f]/\10/; s/^\(file 0\)\(.*steam-ui\)$/file f\2/' "$REL2/manifest.txt" >"$BADHASH_DIR/manifest.txt"
# Guarantee the line definitely changed even if first char was already f.
awk '{
    if ($1 == "file" && $4 == "/mnt/config/bin/steam-ui") {
        c = substr($2, 1, 1);
        nc = (c == "0" ? "1" : "0");
        $2 = nc substr($2, 2);
    }
    print
}' "$REL2/manifest.txt" >"$BADHASH_DIR/manifest.txt"
openssl dgst -sha256 -sign "$KEYS/good.key" -out "$BADHASH_DIR/manifest.txt.sig" "$BADHASH_DIR/manifest.txt"
serve_release "$BADHASH_DIR"
if run_updater apply >/dev/null 2>&1; then
    fail "bad per-file hash accepted"
fi
assert_tree_matches_v1 "$SANDBOX"
case "$(run_updater status)" in
    *'last_result=file_hash_mismatch') ;;
    *) fail "expected file_hash_mismatch, got $(run_updater status)" ;;
esac
pass "bad per-file hash rejected before touching live files"

# --- TEST 9: Path escape (.., outside allowlist, duplicate, symlink in tar, symlink on disk) ---
sign_custom_manifest() {
    _dir=$1
    openssl dgst -sha256 -sign "$KEYS/good.key" -out "$_dir/manifest.txt.sig" "$_dir/manifest.txt"
}

init_sandbox 1
for _badpath in \
    "/mnt/config/bin/../../etc/passwd" \
    "/etc/passwd" \
    "/mnt/config/setup/setup.conf" \
    "/mnt/config/update/update.conf" \
    "/mnt/config/ssh/authorized_keys" \
    "/mnt/config/system/enable_ssh.txt"; do
    _d="$WORK/esc"
    rm -rf "$_d"; mkdir -p "$_d"
    cp "$REL2/steamlink-release-2.tar.gz" "$_d/"
    cp "$REL2/manifest.txt" "$_d/"
    printf 'file %s 0644 %s\n' "0000000000000000000000000000000000000000000000000000000000000000" "$_badpath" >>"$_d/manifest.txt"
    sign_custom_manifest "$_d"
    serve_release "$_d"
    if run_updater apply >/dev/null 2>&1; then
        fail "path escape accepted: $_badpath"
    fi
done

# Duplicate path in manifest.
_d="$WORK/dup"
rm -rf "$_d"; mkdir -p "$_d"
cp "$REL2/steamlink-release-2.tar.gz" "$_d/"
cp "$REL2/manifest.txt" "$_d/"
grep '/mnt/config/bin/steam-ui$' "$REL2/manifest.txt" >>"$_d/manifest.txt"
sign_custom_manifest "$_d"
serve_release "$_d"
if run_updater apply >/dev/null 2>&1; then
    fail "duplicate path in manifest accepted"
fi

# Symlink inside tar archive.
_d="$WORK/symtar"
rm -rf "$_d"; mkdir -p "$_d/tree/mnt/config/bin"
ln -s /etc/passwd "$_d/tree/mnt/config/bin/evil"
tar -czf "$_d/evil.tar.gz" -C "$_d/tree" mnt/config/bin/evil
rm -rf "$_d/tree"
_esize=$(stat -c %s "$_d/evil.tar.gz")
_esha=$(sha256sum "$_d/evil.tar.gz" | awk '{print $1}')
cat >"$_d/manifest.txt" <<EOF
format=1
release=2
version=2.0.0
published=$PUB_OLD
payload_name=evil.tar.gz
payload_size=$_esize
payload_sha256=$_esha
file 0000000000000000000000000000000000000000000000000000000000000000 0755 /mnt/config/bin/evil
EOF
sign_custom_manifest "$_d"
serve_release "$_d"
if run_updater apply >/dev/null 2>&1; then
    fail "symlink inside tar archive accepted"
fi

# Symlink trap on target filesystem.
init_sandbox 1
serve_release "$REL2"
ln -s "$SANDBOX/mnt/config/setup/setup.conf" "$SANDBOX/mnt/config/bin/new-tool"
if run_updater apply >/dev/null 2>&1; then
    fail "target symlink trap accepted"
fi
assert_device_configs_untouched "$SANDBOX"
pass "path escapes, duplicates, tar symlinks, and target symlinks rejected"

# --- TEST 10: Low space ---
init_sandbox 1
serve_release "$REL2"
printf '1000\n' >"$MOCKSTATE/df_avail_kb"
if run_updater apply >/dev/null 2>&1; then
    fail "apply proceeded with low disk space"
fi
if grep -q 'tar\.gz' "$MOCKSTATE/curl.log"; then
    fail "payload downloaded despite low disk space"
fi
case "$(run_updater status)" in
    *'last_result=low_space') ;;
    *) fail "expected low_space, got $(run_updater status)" ;;
esac
pass "low space rejected before downloading payload"

# --- TEST 11: Unsynced 1970 clock & DELAY_HOURS canary delay ---
init_sandbox 1
serve_release "$REL2"
printf '100\n' >"$MOCKSTATE/date_epoch"
if run_updater check >/dev/null 2>&1; then
    fail "TLS attempted with 1970 clock"
fi
[ ! -s "$MOCKSTATE/curl.log" ] || fail "curl invoked with 1970 clock"
rm -f "$MOCKSTATE/date_epoch"

printf 'ENABLED=1\nBASE_URL=https://example.invalid/releases\nDELAY_HOURS=24\n' >"$SANDBOX/mnt/config/update/update.conf"
run_updater apply || fail "delayed apply returned non-zero"
assert_tree_matches_v1 "$SANDBOX"
case "$(run_updater status)" in
    *'available=2.0.0'*'last_result=delayed') ;;
    *) fail "expected delayed status, got $(run_updater status)" ;;
esac
pass "1970 clock blocks TLS and DELAY_HOURS defers fresh releases"

# --- TEST 12: Stick without overlay & absent stick ---
init_sandbox 1
serve_release "$REL2"
TEST_STICK_DEVS="$STICK_WITHOUT" run_updater apply || fail "apply with non-overlay stick failed"
assert_tree_matches_v2 "$SANDBOX"
[ ! -e "$STICK_WITHOUT/steamlink" ] || fail "stick without overlay was modified"
grep -qx 'plain-usb-data' "$STICK_WITHOUT/notes.txt" || fail "stick without overlay data changed"

init_sandbox 0
serve_release "$REL2"
TEST_STICK_DEVS="$WORK/nonexistent-dev" run_updater apply || fail "apply without stick failed"
assert_tree_matches_v2 "$SANDBOX"
pass "stick without overlay left untouched and absent stick handled"

# --- TEST 13: Failed health gate (gw, sshd, ble, usbip) -> rollback + bad-release memory ---
for _probe in gw sshd ble usbip; do
    init_sandbox 1
    serve_release "$REL2"
    # Pre-update all services healthy; fail probe right after apply by toggling inside S98 or before health check.
    # For gw/sshd, fail immediately (not probed pre-update).
    # For ble/usbip, pre-update MUST be healthy, then fail during post-update health gate!
    if [ "$_probe" = "gw" ] || [ "$_probe" = "sshd" ]; then
        printf '0\n' >"$MOCKSTATE/${_probe}_ok"
    else
        # S98 hook runs during apply (after pre-update probe, before health gate); make v2 S98 simulate broken service!
        _ov_bad="$WORK/ov-bad-$_probe"
        make_overlay_tree "$_ov_bad" "v2" 0 1
        cat >"$_ov_bad/etc/init.d/startup/S98steamlink-ble-proxy.sh" <<EOF
#!/bin/sh
printf '0\n' >"$MOCKSTATE/${_probe}_ok"
EOF
        chmod 755 "$_ov_bad/etc/init.d/startup/S98steamlink-ble-proxy.sh"
        _rel_bad="$WORK/rel-bad-$_probe"
        "$MAKE_RELEASE" --release 2 --version 2.0.0 --key "$KEYS/good.key" --out "$_rel_bad" --overlay "$_ov_bad" --published "$PUB_OLD" --remove /mnt/config/bin/old-tool >/dev/null
        serve_release "$_rel_bad"
    fi

    if TEST_HEALTH_TIMEOUT=0 TEST_HEALTH_INTERVAL=1 run_updater apply >/dev/null 2>&1; then
        fail "apply succeeded despite failing $_probe health probe"
    fi
    assert_tree_matches_v1 "$SANDBOX"
    assert_tree_matches_v1 "$STICK_WITH/steamlink/overlay"
    assert_device_configs_untouched "$SANDBOX"
    grep -qx '2' "$SANDBOX/mnt/config/update/bad-releases" || fail "bad release 2 not recorded on $_probe fail"
    grep -qx 'reboot.sh' "$MOCKSTATE/reboot.log" || fail "reboot.sh not called on $_probe rollback"
done

# Verify bad release 2 is NOT retried after health failure.
printf '1\n' >"$MOCKSTATE/usbip_ok"
run_updater apply || fail "skipping bad release returned error"
assert_tree_matches_v1 "$SANDBOX"
case "$(run_updater status)" in
    *'version=1.0.0 available=none state=idle '*'last_result=bad_release_skipped') ;;
    *) fail "expected bad_release_skipped, got $(run_updater status)" ;;
esac
pass "failed health gate (gw/sshd/ble/usbip) rolls back flash+stick, reboots, and remembers bad release"

# --- TEST 14: Non-S98 hook change triggers reboot + 3-boot counter rollback ---
OV3="$WORK/ov3"
REL3="$WORK/rel3"
make_overlay_tree "$OV3" "v2" 0 1
printf '#!/bin/sh\necho "usbip-hook-v2"\n' >"$OV3/etc/init.d/startup/S97usbip.sh"
chmod 755 "$OV3/etc/init.d/startup/S97usbip.sh"
"$MAKE_RELEASE" --release 2 --version 2.0.0 --key "$KEYS/good.key" --out "$REL3" --overlay "$OV3" --published "$PUB_OLD" --remove /mnt/config/bin/old-tool >/dev/null

init_sandbox 1
serve_release "$REL3"
run_updater apply || fail "non-S98 hook apply failed"
grep -qx 'reboot.sh' "$MOCKSTATE/reboot.log" || fail "non-S98 hook change did not trigger reboot.sh"
case "$(run_updater status)" in
    *'version=2.0.0 '*'state=pending_health'*) ;;
    *) fail "expected pending_health after rebooting apply, got $(run_updater status)" ;;
esac
: >"$MOCKSTATE/reboot.log"
# Boots 1, 2, 3 without health gate passing.
for _b in 1 2 3; do
    run_updater boot || fail "boot $_b failed"
    [ "$(cat "$SANDBOX/mnt/config/update/journal/boot_attempts")" = "$_b" ] || fail "boot_attempts != $_b"
    [ "$(run_updater status | sed -n 's/.*state=\([^ ]*\).*/\1/p')" = "pending_health" ] || fail "left pending_health early at boot $_b"
done
# Next boot exceeds 3 attempts -> automatic rollback!
run_updater boot || fail "boot rollback failed"
assert_tree_matches_v1 "$SANDBOX"
assert_tree_matches_v1 "$STICK_WITH/steamlink/overlay"
assert_device_configs_untouched "$SANDBOX"
grep -qx '2' "$SANDBOX/mnt/config/update/bad-releases" || fail "boot-limit rollback did not mark bad release"
grep -qx 'reboot.sh' "$MOCKSTATE/reboot.log" || fail "boot-limit rollback did not trigger reboot"
pass "non-S98 hook change reboots and 3-boot counter rolls back unverified release"

# --- Reboot into a new updater that answers `status` but does nothing at boot ---
DUD="$WORK/steamlink-update.dud"
printf '#!/bin/sh\n[ "$1" = status ] && echo version=2.0.0\nexit 0\n' >"$DUD"
chmod 755 "$DUD"
make_overlay_tree "$WORK/ov-dud" "v2" 0 1 "$DUD"
cp "$OV3/etc/init.d/startup/S97usbip.sh" "$WORK/ov-dud/etc/init.d/startup/"
"$MAKE_RELEASE" --release 2 --version 2.0.0 --key "$KEYS/good.key" --out "$WORK/rel-dud" --overlay "$WORK/ov-dud" --published "$PUB_OLD" >/dev/null
init_sandbox 1
serve_release "$WORK/rel-dud"
run_updater apply || fail "dud updater release did not install"
cmp -s "$DUD" "$SANDBOX/mnt/config/update/steamlink-update" || fail "dud updater not live"
echo 0 >"$MOCKSTATE/gw_ok"
TEST_VIA_HOOK=1 run_updater
_n=0
until grep -qx 2 "$SANDBOX/mnt/config/update/bad-releases" 2>/dev/null; do
    _n=$((_n + 1)); [ "$_n" -lt 20 ] || fail "old updater did not undo a dud updater"
    sleep 0.5
done
_n=0
while [ -d "$SANDBOX/mnt/config/update/journal" ]; do
    _n=$((_n + 1)); [ "$_n" -lt 20 ] || fail "journal left behind"; sleep 0.5
done
rm -f "$MOCKSTATE/gw_ok"
assert_tree_matches_v1 "$SANDBOX"
assert_tree_matches_v1 "$STICK_WITH/steamlink/overlay"
_dp=$(cat "$SANDBOX/var/run/steamlink-update-daemon.pid" 2>/dev/null || true); [ -z "$_dp" ] || kill -9 "$_dp" 2>/dev/null || true
pass "old updater undoes a release whose new updater is dead after reboot"

# --- A hook that does not parse is refused before anything changes ---
make_overlay_tree "$WORK/ov-syn" "v2" 0 1
printf '#!/bin/sh\nif true; then\n' >"$WORK/ov-syn/etc/init.d/startup/S97usbip.sh"
"$MAKE_RELEASE" --release 2 --version 2.0.0 --key "$KEYS/good.key" --out "$WORK/rel-syn" --overlay "$WORK/ov-syn" --published "$PUB_OLD" >/dev/null || true
if [ -f "$WORK/rel-syn/manifest.txt" ]; then
    init_sandbox 1
    serve_release "$WORK/rel-syn"
    ! run_updater apply || fail "unparsable hook was installed"
    run_updater status | grep -q 'last_result=broken_release_refused' || fail "wrong result for unparsable hook"
    assert_tree_matches_v1 "$SANDBOX"
fi
pass "a script that does not parse is refused before install"

# --- TEST 15: S98 restart kills old supervisor + maintenance loop by actual PID (unreliable pidfile) + kill -9 esphome-linux ---
init_sandbox 1
# Spawn fake old S98 supervisor & maintenance loops with BOGUS pidfiles, plus fake esphome-linux process.
S98_LIVE="$SANDBOX/etc/init.d/startup/S98steamlink-ble-proxy.sh"
cat >"$S98_LIVE" <<'EOF'
#!/bin/sh
# Keep sleeping as a fake old S98 loop.
sleep 120
EOF
chmod 755 "$S98_LIVE"

busybox ash "$S98_LIVE" supervisor &
OLD_SUP_PID=$!
busybox ash "$S98_LIVE" maintenance &
OLD_MAINT_PID=$!
# Write deliberately WRONG pids into pidfiles to prove we kill by actual PID, not pidfiles!
printf '999999\n' >"$SANDBOX/var/run/steamlink-ble-proxy.pid"
printf '999998\n' >"$SANDBOX/var/run/steamlink-ble-proxy-maintenance.pid"

# Fake esphome-linux binary that ignores SIGTERM (proving SIGKILL is used!).
FAKE_BLE_BIN="$WORK/esphome-linux"
cat >"$FAKE_BLE_BIN" <<'EOF'
#!/bin/sh
trap '' 15
sleep 120 >/dev/null 2>&1
EOF
chmod 755 "$FAKE_BLE_BIN"
"$FAKE_BLE_BIN" &
OLD_BLE_PID=$!
PIDS_TO_CLEAN="$PIDS_TO_CLEAN $OLD_SUP_PID $OLD_MAINT_PID $OLD_BLE_PID"

OV_S98="$WORK/ov-s98"
REL_S98="$WORK/rel-s98"
make_overlay_tree "$OV_S98" "v2" 0 1
cat >"$OV_S98/etc/init.d/startup/S98steamlink-ble-proxy.sh" <<EOF
#!/bin/sh
printf 'new-s98-started\n' >"$MOCKSTATE/s98_started"
EOF
chmod 755 "$OV_S98/etc/init.d/startup/S98steamlink-ble-proxy.sh"
"$MAKE_RELEASE" --release 2 --version 2.0.0 --key "$KEYS/good.key" --out "$REL_S98" --overlay "$OV_S98" --published "$PUB_OLD" --remove /mnt/config/bin/old-tool >/dev/null
serve_release "$REL_S98"

TEST_RESTART_WAIT=1 run_updater apply || fail "S98 update apply failed"
[ ! -s "$MOCKSTATE/reboot.log" ] || fail "S98-only update should not reboot"
! kill -0 "$OLD_SUP_PID" 2>/dev/null || fail "old S98 supervisor still alive"
! kill -0 "$OLD_MAINT_PID" 2>/dev/null || fail "old S98 maintenance loop still alive"
! kill -0 "$OLD_BLE_PID" 2>/dev/null || fail "old esphome-linux (ignoring SIGTERM) still alive"
grep -qx 'new-s98-started' "$MOCKSTATE/s98_started" || fail "new S98 hook was not started"
pass "S98 restart kills old loops by actual PID, SIGKILLs esphome-linux, starts new S98 without reboot"

# --- TEST 16: Self-update (good self-update + broken self-update rolls back) ---
SELF_NEW="$WORK/steamlink-update.v2"
cp "$UPDATER_SRC" "$SELF_NEW"
printf '\n# SELF_UPDATE_MARKER_V2\n' >>"$SELF_NEW"
chmod 755 "$SELF_NEW"

OV_SELF="$WORK/ov-self"
REL_SELF="$WORK/rel-self"
make_overlay_tree "$OV_SELF" "v2" 0 1 "$SELF_NEW"
"$MAKE_RELEASE" --release 2 --version 2.0.0 --key "$KEYS/good.key" --out "$REL_SELF" --overlay "$OV_SELF" --published "$PUB_OLD" --remove /mnt/config/bin/old-tool >/dev/null

init_sandbox 1
serve_release "$REL_SELF"
run_updater apply || fail "self-update failed"
grep -q 'SELF_UPDATE_MARKER_V2' "$SANDBOX/mnt/config/update/steamlink-update" || fail "updater binary was not replaced"
grep -q 'SELF_UPDATE_MARKER_V2' "$STICK_WITH/steamlink/overlay/mnt/config/update/steamlink-update" || fail "stick updater binary not replaced"
run_updater status | grep -q 'version=2.0.0 ' || fail "new updater failed status check"

# Broken self-update (exits non-zero) must fail health gate and roll itself back!
SELF_BROKEN="$WORK/steamlink-update.broken"
printf '#!/bin/sh\nexit 1\n' >"$SELF_BROKEN"
chmod 755 "$SELF_BROKEN"
OV_SELF_BAD="$WORK/ov-self-bad"
REL_SELF_BAD="$WORK/rel-self-bad"
make_overlay_tree "$OV_SELF_BAD" "v2" 0 1 "$SELF_BROKEN"
"$MAKE_RELEASE" --release 2 --version 2.0.0 --key "$KEYS/good.key" --out "$REL_SELF_BAD" --overlay "$OV_SELF_BAD" --published "$PUB_OLD" --remove /mnt/config/bin/old-tool >/dev/null

init_sandbox 1
serve_release "$REL_SELF_BAD"
if run_updater apply >/dev/null 2>&1; then
    fail "broken self-update succeeded"
fi
assert_tree_matches_v1 "$SANDBOX"
assert_tree_matches_v1 "$STICK_WITH/steamlink/overlay"
run_updater status | grep -q 'version=1.0.0 ' || fail "working updater not restored after broken self-update"
pass "self-update succeeds when valid and rolls back when broken"

# --- TEST 17: kill -9 at EVERY journal step followed by S01config + boot ---
simulate_s01config() {
    # Mimic stock S01config copying USB stick overlay onto live flash at boot before S02 runs.
    if [ -d "$STICK_WITH/steamlink/overlay" ]; then
        cp -R "$STICK_WITH/steamlink/overlay/." "$SANDBOX/"
    fi
}

assert_fully_old_or_fully_new() {
    _step=$1
    _cur_rel=$(cat "$SANDBOX/mnt/config/update/current.release")
    if [ "$_cur_rel" = "1" ]; then
        assert_tree_matches_v1 "$SANDBOX"
        assert_tree_matches_v1 "$STICK_WITH/steamlink/overlay"
        [ "$(cat "$SANDBOX/mnt/config/update/current.version")" = "1.0.0" ] || fail "$_step: version mismatch for v1"
    elif [ "$_cur_rel" = "2" ]; then
        assert_tree_matches_v2 "$SANDBOX"
        assert_tree_matches_v2 "$STICK_WITH/steamlink/overlay"
        [ "$(cat "$SANDBOX/mnt/config/update/current.version")" = "2.0.0" ] || fail "$_step: version mismatch for v2"
    else
        fail "$_step: unexpected current.release=$_cur_rel"
    fi
    assert_device_configs_untouched "$SANDBOX"
    assert_no_stray_startup_files
}

for _step in \
    preparing \
    backing_up \
    applying_live_mid \
    applying_live \
    syncing_stick_mid \
    syncing_stick \
    pending_health \
    committing_health; do

    init_sandbox 1
    serve_release "$REL2"
    set +e
    TEST_CRASH_AT="$_step" run_updater apply >/dev/null 2>&1
    _rc=$?
    set -e
    [ "$_rc" -eq 137 ] || fail "expected SIGKILL (137) at $_step, got rc=$_rc"

    # Simulate power-cycle boot: S01config runs first, then S02 runs boot!
    simulate_s01config
    run_updater boot || fail "boot recovery failed after crash at $_step"

    if [ "$_step" = "pending_health" ]; then
        # Still pending_health (attempt 1/3), files must already be 100% v2; completing health gate commits cleanly.
        assert_fully_old_or_fully_new "$_step-before-gate"
        run_updater _health_gate || fail "health gate after pending_health crash failed"
        assert_tree_matches_v2 "$SANDBOX"
        assert_tree_matches_v2 "$STICK_WITH/steamlink/overlay"
        [ "$(run_updater status | sed -n 's/.*state=\([^ ]*\).*/\1/p')" = "idle" ] || fail "state not idle after health gate"
    else
        [ "$(run_updater status | sed -n 's/.*state=\([^ ]*\).*/\1/p')" = "idle" ] || fail "state not idle after boot recovery from $_step"
        assert_fully_old_or_fully_new "$_step"
    fi
done

# Also test kill -9 MID-WAY through rolling_back (during health failure rollback), followed by S01config + boot!
init_sandbox 1
serve_release "$REL2"
printf '0\n' >"$MOCKSTATE/gw_ok"
set +e
TEST_CRASH_AT="rolling_back_mid" run_updater apply >/dev/null 2>&1
_rc=$?
set -e
[ "$_rc" -eq 137 ] || fail "expected SIGKILL (137) at rolling_back_mid, got rc=$_rc"
simulate_s01config
run_updater boot || fail "boot recovery failed after rolling_back_mid"
[ "$(run_updater status | sed -n 's/.*state=\([^ ]*\).*/\1/p')" = "idle" ] || fail "state not idle after rolling_back_mid recovery"
assert_tree_matches_v1 "$SANDBOX"
assert_tree_matches_v1 "$STICK_WITH/steamlink/overlay"
grep -qx '2' "$SANDBOX/mnt/config/update/bad-releases" || fail "bad-releases lost across rolling_back_mid crash"
assert_device_configs_untouched "$SANDBOX"
assert_no_stray_startup_files
pass "kill -9 at EVERY journal step (including mid-apply, mid-stick, mid-rollback) recovers cleanly to fully-old or fully-new"

# --- TEST 18: flock single-instance guard + real repo overlay packaging ---
init_sandbox 1
serve_release "$REL2"
# Hold the action lock from another process and confirm concurrent apply is refused.
(
    exec 9>"$SANDBOX/var/run/steamlink-update.lock"
    flock -n 9 || exit 1
    sleep 3
) &
LOCK_HOLDER=$!
PIDS_TO_CLEAN="$PIDS_TO_CLEAN $LOCK_HOLDER"
sleep 1
if run_updater apply >/dev/null 2>&1; then
    fail "concurrent apply succeeded while flock was held"
fi
kill -9 "$LOCK_HOLDER" 2>/dev/null || true
wait "$LOCK_HOLDER" 2>/dev/null || true

# Build a release from the actual repository steamlink/overlay (flattening usbip/lib symlinks).
REAL_REL="$WORK/real-rel"
"$MAKE_RELEASE" --release 10 --version 2026.12.23-test --key "$KEYS/good.key" --out "$REAL_REL" --published "$PUB_OLD" >/dev/null
# Confirm no symlinks exist in the built release archive.
if busybox tar -tvzf "$REAL_REL/steamlink-release-10.tar.gz" | grep -q '^l'; then
    fail "symlink found in real repo release tarball"
fi
grep -q ' /etc/init.d/startup/S02steamlink-update.sh$' "$REAL_REL/manifest.txt" || fail "S02 hook missing from real release"
grep -q ' /mnt/config/update/steamlink-update$' "$REAL_REL/manifest.txt" || fail "steamlink-update missing from real release"
grep -q ' /mnt/config/update/ca-certificates.crt$' "$REAL_REL/manifest.txt" || fail "ca-certificates.crt missing from real release"
if grep -qE ' (.*\.conf$|/mnt/config/ssh/|/mnt/config/system/)' "$REAL_REL/manifest.txt"; then
    fail "forbidden device-specific path found in real release manifest"
fi
pass "flock single-instance guard works and real repo overlay packages cleanly without symlinks or configs"

END_TS=$(date +%s)
ELAPSED=$((END_TS - START_TS))
echo "ALL $PASS_COUNT UPDATE TESTS PASSED in ${ELAPSED}s"
[ "$ELAPSED" -lt 60 ] || fail "test suite exceeded 60s (${ELAPSED}s)"
