#!/usr/bin/env bash
#
# Back up a Pixel (any Android phone, really) into one tar file before sanitizing:
#
#   sdcard/        everything in internal shared storage (/sdcard): photos,
#                  downloads, documents, music, WhatsApp media, etc.
#   apks/<pkg>/    the APK files of every app you installed (base + splits)
#   meta/          device info, package list with versions, tar errors, RESTORE.txt
#
# No root needed. Without root, Android does not let adb read apps' private
# data (/data/data), so app logins, chats and settings are NOT in this tar -
# see README.md "What a backup can't include".
#
# The sdcard part streams straight from the phone's own tar into the Mac's tar,
# so it needs no staging space on the phone or the Mac.
# Compatible with the bash 3.2 that ships with macOS.

set -u
set -o pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# Platform-Tools binaries go in ./platform-tools; a loose ./adb next to this script also works.
TOOLS="$HERE/platform-tools"
[ -f "$TOOLS/adb" ] || TOOLS="$HERE"
ADB="$TOOLS/adb"
OUT_DIR="$HERE/backups"
SERIAL=""
WITH_APKS=1
STAMP="$(date +%Y%m%dT%H%M%S%z)"
PHONE_ERR="/data/local/tmp/backup-tar.err"

ts() {  # ISO 8601 extended, with offset
    local d
    d="$(date +%Y-%m-%dT%H:%M:%S%z)"
    echo "${d%??}:${d: -2}"
}
log() { echo "[$(ts)] $*"; [ -n "${LOG:-}" ] && echo "[$(ts)] $*" >>"$LOG"; }
die() { log "ERROR: $*"; exit 1; }
adbs() { "$ADB" -s "$SERIAL" "$@"; }
prop() { adbs shell getprop "$1" 2>/dev/null | tr -d '\r'; }

usage() {
    cat <<'EOF'
Usage: ./backup.sh [options]

  -o DIR       Where to write the backup (default: ./backups). Use an
               encrypted drive: the tar holds all your personal files unencrypted.
  --no-apks    Skip the installed-app APKs, back up /sdcard only.
  -s SERIAL    Pick a device when more than one is connected.
  -h, --help   Show this help.

Writes <timestamp>-<serial>.tar plus a .sha256 checksum next to it.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        -o) shift; [ $# -gt 0 ] || { usage; exit 2; }; OUT_DIR="$1" ;;
        --no-apks) WITH_APKS=0 ;;
        -s) shift; [ $# -gt 0 ] || { usage; exit 2; }; SERIAL="$1" ;;
        -h | --help) usage; exit 0 ;;
        *) echo "Unknown option: $1"; usage; exit 2 ;;
    esac
    shift
done

# ------------------------------------------------------- tools + device ----

[ -f "$ADB" ] || die "Missing adb. Run ./get-platform-tools.sh first."
[ -x "$ADB" ] || chmod +x "$ADB" || die "adb is not executable: chmod +x $ADB"
"$ADB" version >/dev/null 2>&1 ||
    die "adb would not run. If macOS blocked it: xattr -d com.apple.quarantine \"$ADB\""
"$ADB" start-server >/dev/null 2>&1

ready="$("$ADB" devices | awk 'NR > 1 && $2 == "device" {print $1}')"
if [ -z "$SERIAL" ]; then
    count="$(echo "$ready" | grep -c .)"
    if [ "$count" -eq 0 ]; then
        cat <<'EOF'

How to turn on USB debugging:

  1. Open Settings > About phone.
  2. Scroll to the bottom and tap "Build number" 7 times. Enter your PIN if
     asked. You'll see "You are now a developer!"
  3. Go back to Settings > System > Developer options.
  4. Turn on "USB debugging" and tap OK.
  5. Plug the phone into this Mac with a USB cable that carries data
     (charge-only cables won't work).
  6. On the phone, "Allow USB debugging?" appears. Tick "Always allow from
     this computer", then tap Allow.

No prompt? Unplug and replug the cable, unlock the phone, or in Developer
options tap "Revoke USB debugging authorizations" and plug in again.

EOF
        die "No authorized phone found. Follow the steps above, then rerun."
    fi
    [ "$count" -gt 1 ] && die "More than one phone connected. Pick one with -s SERIAL."
    SERIAL="$ready"
else
    echo "$ready" | grep -qx "$SERIAL" || die "Device $SERIAL not found or not authorized."
fi

mkdir -p "$OUT_DIR" || die "Can't create $OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
NAME="$STAMP-$SERIAL"
TAR="$OUT_DIR/$NAME.tar"
WORK="$OUT_DIR/.$NAME-staging"
LOG="$OUT_DIR/$NAME.log"
mkdir -p "$WORK/meta" || die "Can't create staging folder"
chmod 700 "$OUT_DIR" "$WORK" 2>/dev/null
trap 'rm -rf "$WORK"' EXIT

log "Backing up $(prop ro.product.model) ($SERIAL) to $TAR"

# ------------------------------------------------------- space check ----

# Used space in /sdcard (KiB) vs free space where the tar goes.
phone_kb="$(adbs shell du -sk /storage/emulated/0/ 2>/dev/null | tr -d '\r' | awk 'END {print $1}')"
free_kb="$(df -k "$OUT_DIR" | awk 'NR == 2 {print $4}')"
log "Phone storage to copy: ~$((${phone_kb:-0} / 1048576)) GiB; free at destination: $((free_kb / 1048576)) GiB"
if [ -n "$phone_kb" ] && [ "$free_kb" -lt $((phone_kb + phone_kb / 10 + 4194304)) ]; then
    die "Not enough free space at $OUT_DIR. Use -o to pick a bigger drive."
fi

# ------------------------------------------------------- device info ----

{
    echo "backup_started: $(ts)"
    echo "serial: $SERIAL"
    echo "manufacturer: $(prop ro.product.manufacturer)"
    echo "model: $(prop ro.product.model)"
    echo "codename: $(prop ro.product.device)"
    echo "android: $(prop ro.build.version.release)"
    echo "security_patch: $(prop ro.build.version.security_patch)"
    echo "fingerprint: $(prop ro.build.fingerprint)"
} >"$WORK/meta/device.txt"

# ------------------------------------------------------- /sdcard ----

log "Streaming /sdcard into the tar (this is the long part; no progress bar)..."
# Phone-side tar writes the archive to stdout; its warnings go to a file on the
# phone so they can't corrupt the binary stream. The Mac's tar renames ./ to sdcard/.
adbs exec-out "tar -cf - -C /storage/emulated/0 . 2>$PHONE_ERR" |
    tar -cf "$TAR" -s ',^\./,sdcard/,' -s ',^\.$,sdcard,' @- ||
    die "Streaming /sdcard failed. Check the cable and that the phone stayed unlocked."
adbs exec-out "cat $PHONE_ERR; rm -f $PHONE_ERR" >"$WORK/meta/sdcard-tar-errors.txt" 2>/dev/null
err_lines="$(grep -c . "$WORK/meta/sdcard-tar-errors.txt" || true)"
log "/sdcard done ($(du -h "$TAR" | awk '{print $1}')). Phone-side tar warnings: $err_lines (see meta/sdcard-tar-errors.txt)"

# ------------------------------------------------------- APKs ----

if [ "$WITH_APKS" -eq 1 ]; then
    adbs shell pm list packages -3 --show-versioncode 2>/dev/null | tr -d '\r' |
        sed 's/^package://' | sort >"$WORK/meta/packages.txt"
    total="$(grep -c . "$WORK/meta/packages.txt" || true)"
    log "Pulling APKs for $total installed apps..."
    n=0
    failed=0
    while read -r pkg _; do
        [ -n "$pkg" ] || continue
        n=$((n + 1))
        mkdir -p "$WORK/apks/$pkg"
        ok=1
        # pm path lists base.apk plus any split APKs (languages, screen density, features).
        for apk in $(adbs shell pm path "$pkg" </dev/null 2>/dev/null | tr -d '\r' | sed 's/^package://'); do
            adbs pull "$apk" "$WORK/apks/$pkg/" </dev/null >/dev/null 2>&1 || ok=0
        done
        if [ "$ok" -eq 0 ] || [ -z "$(ls -A "$WORK/apks/$pkg")" ]; then
            failed=$((failed + 1))
            echo "$pkg" >>"$WORK/meta/apk-failures.txt"
        fi
        printf '\r  %d / %d  %-60.60s' "$n" "$total" "$pkg"
    done <"$WORK/meta/packages.txt"
    echo
    log "APKs pulled: $((n - failed)) ok, $failed failed"
fi

# ------------------------------------------------------- finish ----

cat >"$WORK/meta/RESTORE.txt" <<'EOF'
Restore onto a phone with USB debugging on (run from the pixel-sanitize folder):

  mkdir restore && tar -xf <backup>.tar -C restore

Files:
  ./adb push restore/sdcard/. /sdcard/

One app (base + split APKs together):
  ./adb install-multiple restore/apks/<package>/*.apk

All apps:
  for d in restore/apks/*/; do ./adb install-multiple "$d"*.apk; done

Apps reinstalled this way start empty (no logins or app data). Apps that
check their install source may ask you to reinstall from the Play Store.
EOF
echo "backup_finished: $(ts)" >>"$WORK/meta/device.txt"

tar -rf "$TAR" -C "$WORK" meta || die "Could not add meta/ to the tar"
if [ "$WITH_APKS" -eq 1 ] && [ -d "$WORK/apks" ]; then
    tar -rf "$TAR" -C "$WORK" apks || die "Could not add apks/ to the tar"
fi

# ------------------------------------------------------- verify ----

log "Verifying..."
phone_files="$(adbs shell 'find /storage/emulated/0/ -type f 2>/dev/null | wc -l' | tr -d '\r ')"
tar_files="$(tar -tvf "$TAR" | awk '$1 ~ /^-/ {print}' | grep -c ' sdcard/' || true)"
log "Files on phone: $phone_files, sdcard files in tar: $tar_files"
if [ -n "$phone_files" ] && [ "$tar_files" -lt "$phone_files" ]; then
    log "WARNING: $((phone_files - tar_files)) file(s) missing from the tar - see meta/sdcard-tar-errors.txt inside it."
fi

(cd "$OUT_DIR" && shasum -a 256 "$NAME.tar" >"$NAME.tar.sha256")
chmod 600 "$TAR" "$TAR.sha256" "$LOG" 2>/dev/null
log "Backup complete: $TAR ($(du -h "$TAR" | awk '{print $1}'))"
log "Checksum: $TAR.sha256   (check later with: shasum -a 256 -c $NAME.tar.sha256)"
