#!/usr/bin/env bash
#
# Fetch the binaries these scripts need from Google's Android SDK Platform-Tools
# for macOS and put them in ./platform-tools. Nothing is installed on the Mac:
# the zip is downloaded to a temp folder, only the files below are copied out,
# and the temp folder is deleted.
#
# The binaries are covered by the Android SDK License Agreement, which doesn't
# allow redistributing them, so the repo fetches them instead of committing them.
# Rerun any time to update to Google's latest release.

set -eu
set -o pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
DEST="$HERE/platform-tools"
URL="https://dl.google.com/android/repository/platform-tools-latest-darwin.zip"
SIGNER="Developer ID Application: Google LLC (EQHXZ8M8AV)"
BINARIES="adb fastboot mke2fs make_f2fs make_f2fs_casefold"
DATA_FILES="mke2fs.conf"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Downloading $URL"
curl -fL --proto '=https' --tlsv1.2 -o "$TMP/platform-tools.zip" "$URL"
unzip -q "$TMP/platform-tools.zip" -d "$TMP"
SRC="$TMP/platform-tools"

# Refuse anything not signed by Google.
for f in $BINARIES; do
    [ -f "$SRC/$f" ] || { echo "ERROR: download has no platform-tools/$f"; exit 1; }
    # Capture first: piping into grep -q under pipefail fails when grep exits early.
    info="$(codesign -dv --verbose=2 "$SRC/$f" 2>&1 || true)"
    case "$info" in
        *"Authority=$SIGNER"*) ;;
        *) echo "ERROR: $f is not signed by $SIGNER. Nothing copied."; exit 1 ;;
    esac
    codesign --verify "$SRC/$f" 2>/dev/null ||
        { echo "ERROR: $f failed signature verification. Nothing copied."; exit 1; }
done

mkdir -p "$DEST"
for f in $BINARIES $DATA_FILES; do
    cp -f "$SRC/$f" "$DEST/$f"
done
chmod 755 "$DEST"/adb "$DEST"/fastboot "$DEST"/mke2fs "$DEST"/make_f2fs "$DEST"/make_f2fs_casefold

echo "Copied into $DEST (signed by $SIGNER):"
echo "  $BINARIES $DATA_FILES"
echo "Platform-Tools $(awk -F= '/^Pkg.Revision/ {print $2}' "$SRC/source.properties")"
