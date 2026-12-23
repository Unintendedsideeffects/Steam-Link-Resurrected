#!/bin/sh
#
# Build a deterministic, signed Steam Link update release from the overlay allowlist.
#
# Usage:
#   scripts/make-release.sh --release NUM --version VER --key /outside/repo/key.pem \
#       --out /path/to/outdir [--overlay DIR] [--published EPOCH] [--remove /abs/path]...

set -eu

REPO_ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
OVERLAY="$REPO_ROOT/steamlink/overlay"
RELEASE=""
VERSION=""
KEY_PATH=""
OUT_DIR=""
PUBLISHED=""
REMOVES=""

usage() {
    cat >&2 <<'EOF'
usage: scripts/make-release.sh --release NUM --version VER --key PATH --out DIR
                               [--overlay DIR] [--published EPOCH] [--remove /abs/path]...
EOF
    exit 2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --release) [ "$#" -ge 2 ] || usage; RELEASE=$2; shift 2 ;;
        --version) [ "$#" -ge 2 ] || usage; VERSION=$2; shift 2 ;;
        --key) [ "$#" -ge 2 ] || usage; KEY_PATH=$2; shift 2 ;;
        --out) [ "$#" -ge 2 ] || usage; OUT_DIR=$2; shift 2 ;;
        --overlay) [ "$#" -ge 2 ] || usage; OVERLAY=$2; shift 2 ;;
        --published) [ "$#" -ge 2 ] || usage; PUBLISHED=$2; shift 2 ;;
        --remove) [ "$#" -ge 2 ] || usage; REMOVES="${REMOVES}${REMOVES:+
}$2"; shift 2 ;;
        -h|--help) usage ;;
        *) echo "unknown option: $1" >&2; usage ;;
    esac
done

[ -n "$RELEASE" ] && [ -n "$VERSION" ] && [ -n "$KEY_PATH" ] && [ -n "$OUT_DIR" ] || usage

case "$RELEASE" in
    ''|0*|*[!0-9]*) echo "invalid --release (must be positive integer): $RELEASE" >&2; exit 2 ;;
esac
case "$VERSION" in
    ''|*[!A-Za-z0-9._+-]*) echo "invalid --version: $VERSION" >&2; exit 2 ;;
esac
if [ -z "$PUBLISHED" ]; then
    PUBLISHED=$(date +%s)
fi
case "$PUBLISHED" in
    ''|*[!0-9]*) echo "invalid --published epoch: $PUBLISHED" >&2; exit 2 ;;
esac

[ -d "$OVERLAY" ] || { echo "overlay directory not found: $OVERLAY" >&2; exit 1; }
[ -f "$KEY_PATH" ] && [ -r "$KEY_PATH" ] || { echo "signing key not readable: $KEY_PATH" >&2; exit 1; }

# Refuse signing key inside the git work tree (even via symlinks or relative paths).
WORK_TREE=$(git -C "$REPO_ROOT" rev-parse --show-toplevel 2>/dev/null || realpath "$REPO_ROOT")
WORK_TREE=$(realpath "$WORK_TREE")
KEY_REAL=$(realpath "$KEY_PATH")
KEY_DIR_REAL=$(realpath "$(dirname "$KEY_PATH")")
KEY_ABS="$KEY_DIR_REAL/$(basename "$KEY_PATH")"

for kcheck in "$KEY_REAL" "$KEY_ABS"; do
    case "$kcheck" in
        "$WORK_TREE"|"$WORK_TREE"/*)
            echo "refusing signing key inside repository work tree: $KEY_PATH" >&2
            exit 1
            ;;
    esac
done

openssl pkey -in "$KEY_PATH" -noout >/dev/null 2>&1 || {
    echo "invalid private key: $KEY_PATH" >&2
    exit 1
}

validate_allowed_path() {
    _p=$1
    _is_rm=${2-0}
    case "$_p" in
        /*) ;;
        *) return 1 ;;
    esac
    case "$_p" in
        */|*//*|*[!A-Za-z0-9/._+-]*) return 1 ;;
    esac
    case "$_p/" in
        */./*|*/../*) return 1 ;;
    esac
    case "$_p" in
        *.conf|*/authorized_keys|*/.tmp.update.*) return 1 ;;
    esac

    case "$_p" in
        /etc/init.d/startup/?*)
            _rest=${_p#/etc/init.d/startup/}
            case "$_rest" in */*|.*) return 1 ;; esac
            [ "$_is_rm" = 1 ] && [ "$_rest" = "S02steamlink-update.sh" ] && return 1
            return 0
            ;;
        /mnt/config/bin/?*)
            _rest=${_p#/mnt/config/bin/}
            case "/$_rest" in */.*) return 1 ;; esac
            return 0
            ;;
        /mnt/config/ble-proxy/esphome-linux)
            return 0
            ;;
        /mnt/config/usbip/bin/?*|/mnt/config/usbip/lib/?*|/mnt/config/usbip/modules/?*|/mnt/config/usbip/share/?*)
            _rest=${_p#/mnt/config/usbip/}
            case "/$_rest" in */.*) return 1 ;; esac
            return 0
            ;;
        /mnt/config/setup/www/?*)
            _rest=${_p#/mnt/config/setup/www/}
            case "/$_rest" in */.*) return 1 ;; esac
            return 0
            ;;
        /mnt/config/setup/apply-wifi.sh|/mnt/config/setup/stop-web.sh)
            return 0
            ;;
        /mnt/config/update/?*)
            _rest=${_p#/mnt/config/update/}
            case "$_rest" in
                */*|.*|update.conf|bad-releases|current.*|available.*|last_*|journal|stage|prev|prev.*|*.log)
                    return 1
                    ;;
            esac
            if [ "$_is_rm" = 1 ]; then
                case "$_rest" in
                    steamlink-update|ca-certificates.crt|release.pub) return 1 ;;
                esac
            fi
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

WORK=$(mktemp -d /var/tmp/steamlink-make-release.XXXXXX)
trap 'rm -rf "$WORK"' 0 1 2 15

STAGE="$WORK/stage"
RAW_LIST="$WORK/raw.list"
FILE_LIST="$WORK/files.list"
REM_LIST="$WORK/removes.list"
mkdir -p "$STAGE"
: >"$RAW_LIST"
: >"$REM_LIST"

# Collect only explicitly allowlisted paths from OVERLAY.
collect_tree() {
    _rel=$1
    _maxdepth=${2-}
    _src="$OVERLAY/$_rel"
    [ -e "$_src" ] || return 0
    if [ -d "$_src" ]; then
        if [ -n "$_maxdepth" ]; then
            find "$_src" -maxdepth "$_maxdepth" \( -type f -o -type l \) -print
        else
            find "$_src" \( -type f -o -type l \) -print
        fi | while IFS= read -r _f; do
            _r=${_f#"$OVERLAY"/}
            printf '/%s\n' "$_r"
        done >>"$RAW_LIST"
    elif [ -f "$_src" ] || [ -L "$_src" ]; then
        printf '/%s\n' "$_rel" >>"$RAW_LIST"
    fi
}

collect_tree "etc/init.d/startup" 1
collect_tree "mnt/config/bin"
collect_tree "mnt/config/ble-proxy/esphome-linux"
collect_tree "mnt/config/usbip/bin"
collect_tree "mnt/config/usbip/lib"
collect_tree "mnt/config/usbip/modules"
collect_tree "mnt/config/usbip/share"
collect_tree "mnt/config/setup/www"
collect_tree "mnt/config/setup/apply-wifi.sh"
collect_tree "mnt/config/setup/stop-web.sh"
collect_tree "mnt/config/update" 1

# Filter strictly through the allowlist, sort deterministically, and deduplicate.
LC_ALL=C sort -u "$RAW_LIST" | while IFS= read -r _p; do
    [ -n "$_p" ] || continue
    if validate_allowed_path "$_p" 0; then
        printf '%s\n' "$_p"
    fi
done >"$FILE_LIST"

if [ -n "$REMOVES" ]; then
    printf '%s\n' "$REMOVES" | LC_ALL=C sort -u | while IFS= read -r _rp; do
        [ -n "$_rp" ] || continue
        if ! validate_allowed_path "$_rp" 1; then
            echo "refusing --remove path outside allowlist: $_rp" >&2
            exit 1
        fi
        if grep -qxF "$_rp" "$FILE_LIST" 2>/dev/null; then
            echo "path appears in both overlay files and --remove: $_rp" >&2
            exit 1
        fi
        printf '%s\n' "$_rp" >>"$REM_LIST"
    done
fi

if [ ! -s "$FILE_LIST" ] && [ ! -s "$REM_LIST" ]; then
    echo "no allowlisted files or removals to package from $OVERLAY" >&2
    exit 1
fi

# Stage regular files (dereferencing symlinks for FAT32 & updater no-symlink rules)
# with normalized deterministic permissions (0755 or 0644).
TAR_LIST="$WORK/tar.list"
MANIFEST_ENTRIES="$WORK/manifest.entries"
: >"$TAR_LIST"
: >"$MANIFEST_ENTRIES"

while IFS= read -r _abs; do
    [ -n "$_abs" ] || continue
    _rel=${_abs#/}
    _src="$OVERLAY/$_rel"
    _dst="$STAGE/$_rel"
    mkdir -p "$(dirname "$_dst")"
    cp -L "$_src" "$_dst"
    if [ -x "$_src" ]; then
        _mode=0755
    else
        _mode=0644
    fi
    chmod "$_mode" "$_dst"
    _sha=$(sha256sum "$_dst" | awk '{print $1}')
    printf '%s\n' "$_rel" >>"$TAR_LIST"
    printf 'file %s %s %s\n' "$_sha" "$_mode" "$_abs" >>"$MANIFEST_ENTRIES"
done <"$FILE_LIST"

while IFS= read -r _rabs; do
    [ -n "$_rabs" ] || continue
    printf 'remove %s\n' "$_rabs" >>"$MANIFEST_ENTRIES"
done <"$REM_LIST"

mkdir -p "$OUT_DIR"
PAYLOAD_NAME="steamlink-release-${RELEASE}.tar.gz"
PAYLOAD_PATH="$OUT_DIR/$PAYLOAD_NAME"

tar --format=ustar --sort=name --mtime="@$PUBLISHED" --owner=0 --group=0 --numeric-owner \
    -cf - -C "$STAGE" -T "$TAR_LIST" | gzip -n -9 >"$PAYLOAD_PATH"

PAYLOAD_SIZE=$(stat -c %s "$PAYLOAD_PATH")
PAYLOAD_SHA=$(sha256sum "$PAYLOAD_PATH" | awk '{print $1}')

MANIFEST_PATH="$OUT_DIR/manifest.txt"
{
    printf 'format=1\n'
    printf 'release=%s\n' "$RELEASE"
    printf 'version=%s\n' "$VERSION"
    printf 'published=%s\n' "$PUBLISHED"
    printf 'payload_name=%s\n' "$PAYLOAD_NAME"
    printf 'payload_size=%s\n' "$PAYLOAD_SIZE"
    printf 'payload_sha256=%s\n' "$PAYLOAD_SHA"
    cat "$MANIFEST_ENTRIES"
} >"$MANIFEST_PATH"

SIG_PATH="$OUT_DIR/manifest.txt.sig"
openssl dgst -sha256 -sign "$KEY_PATH" -out "$SIG_PATH" "$MANIFEST_PATH"

# Self-verify signature with derived public key.
DERIVED_PUB="$WORK/derived.pub"
openssl pkey -in "$KEY_PATH" -pubout -out "$DERIVED_PUB" 2>/dev/null
openssl dgst -sha256 -verify "$DERIVED_PUB" -signature "$SIG_PATH" "$MANIFEST_PATH" >/dev/null

if [ -r "$OVERLAY/mnt/config/update/release.pub" ]; then
    if ! openssl dgst -sha256 -verify "$OVERLAY/mnt/config/update/release.pub" \
        -signature "$SIG_PATH" "$MANIFEST_PATH" >/dev/null 2>&1; then
        echo "warning: signing key does not match $OVERLAY/mnt/config/update/release.pub" >&2
    fi
fi

(
    cd "$OUT_DIR"
    sha256sum manifest.txt manifest.txt.sig "$PAYLOAD_NAME" >SHA256SUMS
)

echo "Built release $RELEASE ($VERSION) in $OUT_DIR"
