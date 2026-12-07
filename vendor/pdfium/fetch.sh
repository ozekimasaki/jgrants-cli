#!/bin/sh
# Re-fetch the pinned PDFium static archive and verify it layer by layer.
#
# Every step is fatal on mismatch: a changed archive, a changed original
# libpdfium.a, or a stripped archive that differs from the committed one stops
# the script before anything is installed.
#
#   ./fetch.sh            download, verify, compare with lib/libpdfium.a
#   ./fetch.sh --install  ... and replace lib/libpdfium.a on success
set -eu

URL='https://github.com/libviprs/libviprs-dep/releases/download/pdfium-8085/pdfium-mac-arm64.tgz'
ARCHIVE_SHA256='d79776b7419e826b072bd867e381aeeb7559ed997d0fcea247924e03a679cf0f'
ARCHIVE_BYTES=72741609
ORIGINAL_LIB_SHA256='5c08ecaf1e0009465a5d9e229400cde38941e6de8b4b12e14aeef978f074cc46'
ORIGINAL_LIB_BYTES=284909840
STRIPPED_LIB_SHA256='0802cb5442056b251d6677e94592e0be571b34850c70d4a777ee68c6e084af86'
STRIPPED_LIB_BYTES=16785640

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
target="$here/lib/libpdfium.a"
install=0

case "${1:-}" in
    '') ;;
    --install) install=1 ;;
    *)
        echo "usage: $0 [--install]" >&2
        exit 2
        ;;
esac

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

check() {
    # check <file> <sha256> <bytes> <label>
    actual_sha=$(sha256 "$1")
    actual_bytes=$(wc -c < "$1" | tr -d ' ')
    if [ "$actual_sha" != "$2" ] || [ "$actual_bytes" -ne "$3" ]; then
        echo "FAIL: $4 does not match the pinned artifact" >&2
        echo "  expected sha256 $2 ($3 bytes)" >&2
        echo "  actual   sha256 $actual_sha ($actual_bytes bytes)" >&2
        exit 1
    fi
    echo "OK: $4 sha256 $actual_sha ($actual_bytes bytes)"
}

tmp=$(mktemp -d "${TMPDIR:-/tmp}/pdfium-fetch.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM

echo "downloading $URL"
curl -fsSL --retry 3 --connect-timeout 20 -o "$tmp/pdfium-mac-arm64.tgz" "$URL"
check "$tmp/pdfium-mac-arm64.tgz" "$ARCHIVE_SHA256" "$ARCHIVE_BYTES" 'archive'

tar -xzf "$tmp/pdfium-mac-arm64.tgz" -C "$tmp"
src="$tmp/pdfium-mac-arm64/lib/libpdfium.a"
check "$src" "$ORIGINAL_LIB_SHA256" "$ORIGINAL_LIB_BYTES" 'original libpdfium.a'

cp "$src" "$tmp/libpdfium.a"
# ZERO_AR_DATE makes the __.SYMDEF member timestamp 1970-01-01, which is what
# makes the stripped archive byte-for-byte reproducible across runs.
ZERO_AR_DATE=1 strip -S "$tmp/libpdfium.a"
check "$tmp/libpdfium.a" "$STRIPPED_LIB_SHA256" "$STRIPPED_LIB_BYTES" 'stripped libpdfium.a'

if [ -f "$target" ]; then
    if cmp -s "$tmp/libpdfium.a" "$target"; then
        echo "OK: matches committed $target"
    elif [ "$install" -eq 1 ]; then
        cp "$tmp/libpdfium.a" "$target"
        echo "installed $target"
    else
        echo "FAIL: stripped archive differs from $target (use --install to replace)" >&2
        exit 1
    fi
elif [ "$install" -eq 1 ]; then
    cp "$tmp/libpdfium.a" "$target"
    echo "installed $target"
else
    echo "note: $target is absent; run with --install to place the verified archive"
fi

# PDFium branch 8085 does not declare or export FPDF_GetVersion; record the
# probe result instead of pretending a return value exists. Version identity
# is pinned by the three hashes above and args.static.gn.
header=no
symbol=no
if grep -q 'FPDF_GetVersion' "$tmp/pdfium-mac-arm64/include/fpdfview.h"; then
    header=yes
fi
if nm -g "$tmp/libpdfium.a" 2>/dev/null | grep -q 'FPDF_GetVersion'; then
    symbol=yes
fi
echo "FPDF_GetVersion: header=$header symbol=$symbol (no return value to record)"
if [ "$header" = no ] && [ "$symbol" = no ]; then
    echo "  version identity is pinned by the archive and library hashes"
fi
