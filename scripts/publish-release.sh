#!/bin/sh
#
# Publish a pre-built signed Steam Link release directory via GitHub CLI (`gh`).
# Verifies signature, payload size, and payload SHA-256 before uploading.
#
# Usage:
#   scripts/publish-release.sh --tag TAG --dir /path/to/release-out
#                              [--pubkey PATH] [--title TITLE] [--notes TEXT] [--draft]

set -eu

REPO_ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
PUBKEY="$REPO_ROOT/steamlink/overlay/mnt/config/update/release.pub"
TAG=""
REL_DIR=""
TITLE=""
NOTES=""
DRAFT=0

usage() {
    cat >&2 <<'EOF'
usage: scripts/publish-release.sh --tag TAG --dir DIR [--pubkey PATH]
                                  [--title TITLE] [--notes TEXT] [--draft]
EOF
    exit 2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --tag) [ "$#" -ge 2 ] || usage; TAG=$2; shift 2 ;;
        --dir) [ "$#" -ge 2 ] || usage; REL_DIR=$2; shift 2 ;;
        --pubkey) [ "$#" -ge 2 ] || usage; PUBKEY=$2; shift 2 ;;
        --title) [ "$#" -ge 2 ] || usage; TITLE=$2; shift 2 ;;
        --notes) [ "$#" -ge 2 ] || usage; NOTES=$2; shift 2 ;;
        --draft) DRAFT=1; shift ;;
        -h|--help) usage ;;
        *) echo "unknown option: $1" >&2; usage ;;
    esac
done

[ -n "$TAG" ] && [ -n "$REL_DIR" ] || usage
command -v gh >/dev/null 2>&1 || { echo "gh CLI is required" >&2; exit 1; }

MANIFEST="$REL_DIR/manifest.txt"
SIG="$REL_DIR/manifest.txt.sig"
[ -r "$MANIFEST" ] || { echo "missing $MANIFEST" >&2; exit 1; }
[ -r "$SIG" ] || { echo "missing $SIG" >&2; exit 1; }
[ -r "$PUBKEY" ] || { echo "missing public key $PUBKEY" >&2; exit 1; }

openssl dgst -sha256 -verify "$PUBKEY" -signature "$SIG" "$MANIFEST" >/dev/null || {
    echo "manifest signature verification failed against $PUBKEY" >&2
    exit 1
}

PAYLOAD_NAME=$(sed -n 's/^payload_name=//p' "$MANIFEST" | head -n 1)
PAYLOAD_SIZE=$(sed -n 's/^payload_size=//p' "$MANIFEST" | head -n 1)
PAYLOAD_SHA=$(sed -n 's/^payload_sha256=//p' "$MANIFEST" | head -n 1)
VERSION=$(sed -n 's/^version=//p' "$MANIFEST" | head -n 1)
RELEASE=$(sed -n 's/^release=//p' "$MANIFEST" | head -n 1)

PAYLOAD="$REL_DIR/$PAYLOAD_NAME"
[ -r "$PAYLOAD" ] || { echo "missing payload $PAYLOAD" >&2; exit 1; }

GOT_SIZE=$(stat -c %s "$PAYLOAD")
[ "$GOT_SIZE" = "$PAYLOAD_SIZE" ] || {
    echo "payload size mismatch: expected $PAYLOAD_SIZE got $GOT_SIZE" >&2
    exit 1
}
GOT_SHA=$(sha256sum "$PAYLOAD" | awk '{print $1}')
[ "$GOT_SHA" = "$PAYLOAD_SHA" ] || {
    echo "payload sha256 mismatch: expected $PAYLOAD_SHA got $GOT_SHA" >&2
    exit 1
}

[ -n "$TITLE" ] || TITLE="Steam Link Resurrected $VERSION (release $RELEASE)"
[ -n "$NOTES" ] || NOTES="Signed update release $RELEASE ($VERSION)."

# A release that breaks the updater would strand every unit on it.
"$(dirname "$0")/test-update.sh" >/dev/null || { echo "update tests failed; not publishing" >&2; exit 1; }

set -- gh release create "$TAG" "$MANIFEST" "$SIG" "$PAYLOAD"
if [ -r "$REL_DIR/SHA256SUMS" ]; then
    set -- "$@" "$REL_DIR/SHA256SUMS"
fi
set -- "$@" --title "$TITLE" --notes "$NOTES"
if [ "$DRAFT" = 1 ]; then
    set -- "$@" --draft
fi

"$@"
