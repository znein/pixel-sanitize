#!/usr/bin/env bash
#
# Google Pixel sanitization: cryptographic erase, then factory-fresh for sale.
#
# Pixels encrypt all user data (file-based encryption plus metadata encryption)
# with keys held by the Titan M security chip. Destroying those keys makes the
# stored ciphertext unrecoverable - the "cryptographic erase" technique that
# NIST SP 800-88 treats as a Purge-level sanitization for such devices.
#
# Full mode (default) destroys the keys more than once:
#   1. bootloader unlock  -> device wipe, Titan M key erase
#   2. fastboot -w        -> erase userdata + metadata (if format helpers present)
#   3. bootloader relock  -> device wipe, Titan M key erase (the final factory reset)
#
# Verify mode (--verify) runs afterwards: set the phone up offline, turn on USB
# debugging, and it checks over adb that nothing is left, adds the results to
# the certificate, then guides one last Settings factory reset for the buyer.
#
# Settings mode (--settings-reset) is the fallback for phones whose bootloader
# cannot be unlocked (for example carrier-locked units): it walks you through
# the phone's own Settings factory reset, which is also a cryptographic erase.
#
# Run ./get-platform-tools.sh once to fetch adb and fastboot into ./platform-tools.
# Compatible with the bash 3.2 that ships with macOS.

set -u
set -o pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# Platform-Tools binaries go in ./platform-tools; loose copies next to this script also work.
TOOLS="$HERE/platform-tools"
[ -f "$TOOLS/adb" ] || TOOLS="$HERE"
ADB="$TOOLS/adb"
FASTBOOT="$TOOLS/fastboot"
REPORT_DIR="$HERE/reports"
STAMP="$(date +%Y%m%dT%H%M%S%z)"
LOG="$REPORT_DIR/$STAMP-sanitize.log"

MODE="full"        # full | check | settings | verify
FILL=0
SERIAL=""
MIN_BATTERY=30

# Facts gathered during preflight, used for the certificate.
MANUFACTURER="" MODEL="" CODENAME="" ANDROID_VER="" PATCH="" FINGERPRINT=""
VB_STATE="" FLASH_LOCKED="" CRYPTO_STATE="" CRYPTO_TYPE="" METADATA_ENC=""
STRONGBOX="" GOOGLE_ACCOUNTS="" ADB_VER="" FASTBOOT_VER=""
STARTED="" COMPLETED="" TECHNIQUE="" FASTBOOT_W="not run"
POST_UNLOCKED="" POST_PRODUCT="" POST_BOOTLOADER="" VISUAL_OK="not confirmed"
ESIM_NOTE=""

# ---------------------------------------------------------------- helpers ----

ts() {  # ISO 8601 extended, with offset: 2026-11-30T09:30:12-08:00
    local d
    d="$(date +%Y-%m-%dT%H:%M:%S%z)"
    echo "${d%??}:${d: -2}"
}

log() {
    local line
    line="[$(ts)] $*"
    echo "$line"
    echo "$line" >>"$LOG"
}

say() { echo "$*"; echo "$*" >>"$LOG"; }

die() { log "ERROR: $*"; exit 1; }

confirm() {
    local a
    read -r -p "$1 [y/N] " a
    case "$a" in y | Y | yes | YES) return 0 ;; esac
    return 1
}

pause() {
    local _
    read -r -p "$1  -- press Enter to continue " _
}

lower() { echo "$1" | tr '[:upper:]' '[:lower:]'; }

adbs() { "$ADB" -s "$SERIAL" "$@"; }

prop() { adbs shell getprop "$1" 2>/dev/null | tr -d '\r'; }

fb_present() {
    local list
    list="$("$FASTBOOT" devices 2>/dev/null | awk '{print $1}')"
    echo "$list" | grep -qx "$SERIAL"
}

fbs() { "$FASTBOOT" -s "$SERIAL" "$@"; }

# fastboot prints getvar results on stderr as "name: value".
# Only call it while the device is present, or fastboot waits forever.
fbvar() {
    fb_present || return 1
    fbs getvar "$1" 2>&1 | tr -d '\r' | awk -v k="$1" -F': ' '$1 == k {print $2; exit}'
}

unlocked_is() { [ "$(fbvar unlocked)" = "$1" ]; }

adb_online() { [ "$("$ADB" -s "$SERIAL" get-state 2>/dev/null)" = "device" ]; }

# True only when the phone stays off adb for ~6 s, so a USB blip isn't taken
# as the phone rebooting into a factory reset.
adb_gone() {
    local i
    for i in 1 2 3; do
        adb_online && return 1
        sleep 2
    done
    return 0
}

# wait_for <seconds> <command...>: poll every 2 s until the command succeeds.
wait_for() {
    local limit=$1 waited=0
    shift
    while ! "$@"; do
        waited=$((waited + 2))
        [ "$waited" -ge "$limit" ] && return 1
        sleep 2
    done
    return 0
}

usage() {
    cat <<'EOF'
Usage: ./sanitize.sh [options]

  (no option)        Full sanitization: bootloader unlock -> format -> relock.
                     Leaves the phone factory-fresh with a locked bootloader.
  --check            Preflight only. Reports device state, changes nothing.
  --settings-reset   Fallback when the bootloader can't be unlocked: guided
                     Settings factory reset (still a cryptographic erase).
  --fill             Before erasing, fill free space with data and delete it
                     (defense in depth; adds 5-30 minutes).
  --verify           After sanitizing: set the phone up offline (no Google
                     account, no Wi-Fi), turn on USB debugging, then run this.
                     Checks the phone is empty, adds the results to the
                     certificate, then guides a final factory reset.
  -s SERIAL          Pick a device when more than one is connected.
  -h, --help         Show this help.

Needs Android SDK Platform-Tools in ./platform-tools: run ./get-platform-tools.sh.
EOF
}

# ------------------------------------------------------------- arguments ----

while [ $# -gt 0 ]; do
    case "$1" in
        --check) MODE="check" ;;
        --settings-reset) MODE="settings" ;;
        --verify) MODE="verify" ;;
        --fill) FILL=1 ;;
        -s)
            shift
            [ $# -gt 0 ] || { usage; exit 2; }
            SERIAL="$1"
            ;;
        -h | --help) usage; exit 0 ;;
        *) echo "Unknown option: $1"; usage; exit 2 ;;
    esac
    shift
done

mkdir -p "$REPORT_DIR"
chmod 700 "$REPORT_DIR" 2>/dev/null
log "Pixel sanitization started (mode: $MODE, fill: $FILL)"
log "Log file: $LOG"

# ----------------------------------------------------------------- tools ----

check_tools() {
    local t
    for t in "$ADB" "$FASTBOOT"; do
        [ -f "$t" ] || die "Missing $(basename "$t"). Run ./get-platform-tools.sh first."
        [ -x "$t" ] || chmod +x "$t" 2>/dev/null || die "$(basename "$t") is not executable: chmod +x $t"
    done
    if ! ADB_VER="$("$ADB" version 2>/dev/null | awk '/^Version/ {print $2; exit}')" || [ -z "$ADB_VER" ]; then
        say "adb would not run. If macOS blocked it, clear the download quarantine:"
        say "  xattr -d com.apple.quarantine \"$ADB\" \"$FASTBOOT\""
        die "adb failed to start"
    fi
    if ! FASTBOOT_VER="$("$FASTBOOT" --version 2>/dev/null | awk '/^fastboot version/ {print $3; exit}')" || [ -z "$FASTBOOT_VER" ]; then
        say "fastboot would not run. If macOS blocked it, clear the download quarantine:"
        say "  xattr -d com.apple.quarantine \"$ADB\" \"$FASTBOOT\""
        die "fastboot failed to start"
    fi
    log "adb $ADB_VER, fastboot $FASTBOOT_VER"
}

usb_debug_help() {
    cat <<'EOF'

How to turn on USB debugging (needed again after every factory reset):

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
}

pick_device() {
    "$ADB" start-server >/dev/null 2>&1
    local ready unauth count
    ready="$("$ADB" devices | awk 'NR > 1 && $2 == "device" {print $1}')"
    unauth="$("$ADB" devices | awk 'NR > 1 && $2 == "unauthorized" {print $1}')"
    if [ -n "$SERIAL" ]; then
        echo "$ready" | grep -qx "$SERIAL" && return 0
        echo "$unauth" | grep -qx "$SERIAL" &&
            die "Device $SERIAL is unauthorized. Unlock the phone and tap Allow on the USB debugging prompt."
        die "Device $SERIAL not found by adb."
    fi
    count="$(echo "$ready" | grep -c .)"
    if [ "$count" -eq 0 ]; then
        [ -n "$unauth" ] && die "Phone is unauthorized. Unlock it and tap Allow on the USB debugging prompt, then rerun."
        if "$FASTBOOT" devices 2>/dev/null | grep -q .; then
            die "A phone is in bootloader (fastboot) mode. Boot it into Android first so preflight checks can run."
        fi
        usb_debug_help
        die "No phone found. Follow the steps above, then rerun."
    fi
    [ "$count" -gt 1 ] && die "More than one phone connected ($(echo "$ready" | tr '\n' ' ')). Pick one with -s SERIAL."
    SERIAL="$ready"
}

# ------------------------------------------------------------- preflight ----

count_google_accounts() {
    # Only real accounts ("Account {name=..., type=com.google}"), not the
    # "AuthenticatorDescription {type=com.google}" service line every phone has.
    adbs shell dumpsys account 2>/dev/null | tr -d '\r' | grep -c 'Account {name=.*type=com\.google}' || true
}

preflight() {
    MANUFACTURER="$(prop ro.product.manufacturer)"
    MODEL="$(prop ro.product.model)"
    CODENAME="$(prop ro.product.device)"
    ANDROID_VER="$(prop ro.build.version.release)"
    PATCH="$(prop ro.build.version.security_patch)"
    FINGERPRINT="$(prop ro.build.fingerprint)"
    VB_STATE="$(prop ro.boot.verifiedbootstate)"
    FLASH_LOCKED="$(prop ro.boot.flash.locked)"
    [ -z "$FLASH_LOCKED" ] && [ "$(prop ro.boot.vbmeta.device_state)" = "locked" ] && FLASH_LOCKED=1
    CRYPTO_STATE="$(prop ro.crypto.state)"
    CRYPTO_TYPE="$(prop ro.crypto.type)"
    METADATA_ENC="$(prop ro.crypto.metadata.enabled)"
    if adbs shell pm has-feature android.hardware.strongbox_keystore 2>/dev/null | grep -q true; then
        STRONGBOX="yes"
    else
        STRONGBOX="no"
    fi
    local battery oem_allowed
    battery="$(adbs shell dumpsys battery 2>/dev/null | tr -d '\r' | awk '/ level:/ {print $2; exit}')"
    oem_allowed="$(prop sys.oem_unlock_allowed)"
    GOOGLE_ACCOUNTS="$(count_google_accounts)"

    say ""
    say "Device"
    say "  Serial:            $SERIAL"
    say "  Model:             $MANUFACTURER $MODEL ($CODENAME)"
    say "  Android:           $ANDROID_VER, security patch $PATCH"
    say "  Verified boot:     ${VB_STATE:-unknown}, bootloader locked: ${FLASH_LOCKED:-unknown}"
    say "  Encryption:        state=${CRYPTO_STATE:-unknown} type=${CRYPTO_TYPE:-unknown} metadata=${METADATA_ENC:-unknown}"
    say "  StrongBox (Titan): $STRONGBOX"
    say "  Battery:           ${battery:-unknown}%"
    case "$oem_allowed" in
        1) say "  OEM unlocking:     allowed" ;;
        0) say "  OEM unlocking:     not allowed" ;;
        *) say "  OEM unlocking:     not reported by this Android version (bootloader checks it)" ;;
    esac
    say "  Google accounts:   $GOOGLE_ACCOUNTS"
    say ""

    local problems=0
    if [ "$(lower "$MANUFACTURER")" != "google" ]; then
        log "FAIL: manufacturer is '$MANUFACTURER', not Google. This script is for Pixels only."
        problems=1
    fi
    if [ "$CRYPTO_STATE" != "encrypted" ] || [ "$CRYPTO_TYPE" != "file" ]; then
        log "FAIL: storage is not reported as file-based encrypted; cryptographic erase would not cover it."
        problems=1
    fi
    if [ "$VB_STATE" != "green" ] || [ "$FLASH_LOCKED" != "1" ]; then
        log "FAIL: phone is not on locked, verified stock firmware (verified boot '$VB_STATE')."
        log "      Relocking modified firmware can brick the phone. Restore stock with the"
        log "      Android Flash Tool (flash.android.com), then rerun."
        problems=1
    fi
    if [ -n "$battery" ] && [ "$battery" -lt "$MIN_BATTERY" ]; then
        log "FAIL: battery at $battery%. Charge to at least $MIN_BATTERY% first."
        problems=1
    fi
    if [ "$GOOGLE_ACCOUNTS" -gt 0 ]; then
        log "TODO: $GOOGLE_ACCOUNTS Google account(s) still signed in (Factory Reset Protection would lock the buyer out)."
    fi
    if [ "$MODE" = "full" ] && [ "$oem_allowed" = "0" ]; then
        log "TODO: OEM unlocking is off. Turn it on in Developer options (or use --settings-reset)."
    fi
    if [ "$MODE" = "check" ]; then
        [ $problems -eq 0 ] && log "Preflight finished. No blocking problems." || log "Preflight finished with blocking problems."
        exit $problems
    fi
    [ $problems -eq 0 ] || die "Preflight failed. Fix the items above and rerun."
}

# ---------------------------------------------------- manual phone prep ----

require_accounts_removed() {
    while [ "$GOOGLE_ACCOUNTS" -gt 0 ]; do
        say ""
        say "Remove every Google account so Factory Reset Protection is off for the buyer."
        say "Opening Settings > Passwords, passkeys & accounts on the phone..."
        adbs shell am start -a android.settings.SYNC_SETTINGS >/dev/null 2>&1
        say "Tap each Google account > Remove account. Do the same in any work profile or other user."
        pause "Remove the accounts"
        GOOGLE_ACCOUNTS="$(count_google_accounts)"
        log "Google accounts remaining: $GOOGLE_ACCOUNTS"
        if [ "$GOOGLE_ACCOUNTS" -gt 0 ] && ! confirm "Still signed in. Check again?"; then
            die "Stopped: Google accounts still on the phone."
        fi
    done
    log "No Google accounts on the phone."
}

require_esim_handled() {
    say ""
    say "eSIM profiles live in a separate chip and are NOT removed by a bootloader wipe."
    say "  Settings > Network & internet > SIMs > (each eSIM) > Erase eSIM"
    say "Also pull out any physical SIM card."
    adbs shell am start -a android.settings.WIRELESS_SETTINGS >/dev/null 2>&1
    if confirm "Are all eSIMs erased (or none present) and the SIM tray empty?"; then
        ESIM_NOTE="operator confirmed eSIMs erased / none present, physical SIM removed"
        log "eSIM / SIM: $ESIM_NOTE"
    else
        die "Stopped: erase eSIMs and remove the SIM first."
    fi
}

require_oem_unlock() {
    if [ -z "$(prop sys.oem_unlock_allowed)" ]; then
        # Newer Android (17+) no longer exposes the switch to adb. Ask the operator;
        # the bootloader's get_unlock_ability check in full_erase is the real gate.
        say ""
        say "Turn on OEM unlocking: Settings > System > Developer options > OEM unlocking."
        say "(This Android version doesn't report the switch to adb; the bootloader double-checks it.)"
        adbs shell am start -a android.settings.APPLICATION_DEVELOPMENT_SETTINGS >/dev/null 2>&1
        confirm "Is OEM unlocking switched on?" ||
            die "Stopped: OEM unlocking is off. If it's greyed out, use ./sanitize.sh --settings-reset."
        log "OEM unlocking: operator confirmed; bootloader will verify before unlocking."
        return 0
    fi
    while [ "$(prop sys.oem_unlock_allowed)" != "1" ]; do
        say ""
        say "Turn on OEM unlocking: Settings > System > Developer options > OEM unlocking."
        say "(Opening Developer options. If the switch is greyed out, the phone is carrier-locked"
        say " or hasn't been online yet - connect to Wi-Fi, wait a minute, or rerun with --settings-reset.)"
        adbs shell am start -a android.settings.APPLICATION_DEVELOPMENT_SETTINGS >/dev/null 2>&1
        pause "Turn on OEM unlocking"
        if [ "$(prop sys.oem_unlock_allowed)" != "1" ] && ! confirm "Still off. Check again?"; then
            die "Stopped: OEM unlocking is off. Use ./sanitize.sh --settings-reset instead."
        fi
    done
    log "OEM unlocking allowed."
}

confirm_serial() {
    local tail4 typed
    tail4="${SERIAL: -4}"
    say ""
    say "THIS PERMANENTLY DESTROYS ALL DATA ON $MODEL ($SERIAL). There is no undo."
    say "Not backed up yet? Stop here (Ctrl-C) and run ./backup.sh first."
    read -r -p "Type the last 4 characters of the serial ($tail4) to continue: " typed
    [ "$typed" = "$tail4" ] || die "Serial did not match. Nothing was erased."
    log "Operator confirmed erase of $SERIAL."
}

# ---------------------------------------------------------- fill (opt) ----

fill_free_space() {
    local avail_kb
    avail_kb="$(adbs shell df -k /data 2>/dev/null | tr -d '\r' | awk 'NR == 2 {print $4}')"
    log "Filling free space on /data (~$((${avail_kb:-0} / 1048576)) GiB). This can take 5-30 minutes; the phone may warn that storage is full."
    # Zeros written here are encrypted by the phone, so they land on flash as ciphertext.
    adbs shell 'dd if=/dev/zero of=/data/local/tmp/sanitize-fill.bin bs=4194304 2>/dev/null; sync' || true
    adbs shell 'rm -f /data/local/tmp/sanitize-fill.bin; sync' || true
    log "Free-space fill finished and fill file removed."
}

# ------------------------------------------------------------ full mode ----

wait_unlock_state() {  # $1 = yes|no
    if wait_for 300 unlocked_is "$1"; then
        return 0
    fi
    say "Timed out waiting for the bootloader to report unlocked=$1."
    say "If the phone left the bootloader, hold Power + Volume Down to return to it."
    if confirm "Wait another 5 minutes?" && wait_for 300 unlocked_is "$1"; then
        return 0
    fi
    return 1
}

full_erase() {
    STARTED="$(ts)"
    log "Rebooting to the bootloader..."
    adbs reboot bootloader || die "adb reboot bootloader failed."
    wait_for 120 fb_present || die "Phone did not appear in fastboot mode within 2 minutes."
    log "Phone is in fastboot mode (product: $(fbvar product))."

    unlocked_is "no" || die "Bootloader is not reporting locked; stopping to avoid a mismatched state."
    local ability
    ability="$(fbs flashing get_unlock_ability 2>&1 || true)"
    log "Bootloader: $(echo "$ability" | tr -d '\r' | grep 'get_unlock_ability' | head -1)"
    if ! echo "$ability" | grep -q 'get_unlock_ability: 1'; then
        log "Bootloader says it cannot be unlocked. Rebooting back to Android."
        fbs reboot >/dev/null 2>&1
        die "Use ./sanitize.sh --settings-reset for this phone."
    fi

    # Step 1: unlock (wipe #1)
    say ""
    say "STEP 1 of 3 - Unlock bootloader (wipes the phone and erases its keys)"
    say "  On the phone: Volume keys to highlight 'Unlock the bootloader', then press Power."
    log "Sending: fastboot flashing unlock"
    fbs flashing unlock 2>&1 | tee -a "$LOG"
    wait_unlock_state yes || die "Bootloader never reported unlocked. Phone is unchanged if it still says locked."
    log "Step 1 done: bootloader unlocked, device wiped."

    # Step 2: format userdata + metadata (needs the platform-tools format helpers)
    if [ -x "$TOOLS/make_f2fs" ] || [ -x "$TOOLS/mke2fs" ]; then
        say ""
        say "STEP 2 of 3 - Format userdata and metadata"
        log "Sending: fastboot -w"
        local wout
        if wout="$(fbs -w 2>&1)"; then
            echo "$wout" | tee -a "$LOG"
            # Pixel bootloaders report the partitions as "raw", so fastboot erases
            # without formatting and Android formats them on first boot.
            case "$wout" in
                *"not automatically formatting"*)
                    FASTBOOT_W="done (userdata + metadata erased; Android formats them on first boot)" ;;
                *) FASTBOOT_W="done (userdata + metadata erased and formatted)" ;;
            esac
        else
            echo "$wout" | tee -a "$LOG"
            FASTBOOT_W="failed (not needed: steps 1 and 3 each wipe the phone)"
        fi
        log "Step 2: fastboot -w $FASTBOOT_W"
    else
        FASTBOOT_W="skipped (mke2fs / make_f2fs not in folder; steps 1 and 3 each wipe the phone)"
        log "Step 2 $FASTBOOT_W"
    fi

    # Step 3: relock (wipe #2, final factory reset)
    say ""
    say "STEP 3 of 3 - Relock bootloader (wipes the phone again; this is the final factory reset)"
    say "  On the phone: Volume keys to highlight 'Lock the bootloader', then press Power."
    log "Sending: fastboot flashing lock"
    fbs flashing lock 2>&1 | tee -a "$LOG"
    wait_unlock_state no || die "Bootloader never reported locked. Rerun the lock with: ./fastboot flashing lock"
    log "Step 3 done: bootloader locked, device wiped."

    POST_UNLOCKED="$(fbvar unlocked)"
    POST_PRODUCT="$(fbvar product)"
    POST_BOOTLOADER="$(fbvar version-bootloader)"
    log "Post-erase fastboot state: unlocked=$POST_UNLOCKED product=$POST_PRODUCT bootloader=$POST_BOOTLOADER"

    log "Rebooting. First boot finishes the wipe and can take a few minutes."
    fbs reboot >/dev/null 2>&1
    COMPLETED="$(ts)"
    TECHNIQUE="Bootloader unlock (wipe + key erase) -> fastboot -w -> bootloader relock (wipe + key erase)"

    say ""
    say "Watch the phone: it should NOT show an orange 'bootloader is unlocked' or yellow"
    say "'different operating system' warning, and it should end on the Welcome / 'Hi there' screen."
    say "Do not sign in."
    if confirm "Did it boot to the Welcome screen with no warning?"; then
        VISUAL_OK="confirmed by operator: Welcome screen, no boot warning"
    else
        VISUAL_OK="NOT confirmed - investigate before sale"
    fi
    log "Visual check: $VISUAL_OK"
}

# -------------------------------------------------------- settings mode ----

settings_erase() {
    STARTED="$(ts)"
    say ""
    say "Factory reset from Settings (cryptographic erase done by the phone itself):"
    say "  Settings > System > Reset options > Erase all data (factory reset)"
    say "  If offered, tick 'Erase eSIMs'. Confirm with your PIN, then Erase all data."
    adbs shell am start -a android.settings.SETTINGS >/dev/null 2>&1
    log "Waiting for the phone to start its reset (adb will disconnect)..."
    if ! wait_for 900 adb_gone; then
        die "Phone stayed connected for 15 minutes; reset not started."
    fi
    log "Phone disconnected: reset started."
    COMPLETED="$(ts)"
    TECHNIQUE="Android Settings factory reset (userdata + metadata wipe, Titan M key erase)"
    FASTBOOT_W="not applicable"
    POST_UNLOCKED="not changed (stayed locked)"
    say ""
    say "Wait for the phone to finish and land on the Welcome / 'Hi there' screen. Do not sign in."
    if confirm "Did it boot to the Welcome screen?"; then
        VISUAL_OK="confirmed by operator: Welcome screen"
    else
        VISUAL_OK="NOT confirmed - investigate before sale"
    fi
    log "Visual check: $VISUAL_OK"
}

# ----------------------------------------------------------- certificate ----

write_certificate() {
    local operator cert
    read -r -p "Name of the person who performed this (for the certificate, optional): " operator
    cert="$REPORT_DIR/$STAMP-$SERIAL-certificate.txt"
    cat >"$cert" <<EOF
MEDIA SANITIZATION CERTIFICATE
(layout follows the sample certificate in NIST SP 800-88)

Generated:                 $(ts)
Person performing:         ${operator:-____________________}

DEVICE
  Manufacturer:            $MANUFACTURER
  Model:                   $MODEL ($CODENAME)
  Serial number:           $SERIAL
  Android version:         $ANDROID_VER (security patch $PATCH)
  Build fingerprint:       $FINGERPRINT
  Media type:              Internal flash (UFS), non-removable

PRE-SANITIZATION STATE
  Encryption:              ro.crypto.state=$CRYPTO_STATE, ro.crypto.type=$CRYPTO_TYPE, metadata=${METADATA_ENC:-unknown}
  Hardware key storage:    StrongBox / Titan M: $STRONGBOX
  Verified boot:           $VB_STATE, bootloader locked=$FLASH_LOCKED
  Google accounts:         0 (Factory Reset Protection cleared before erase)
  SIM / eSIM:              ${ESIM_NOTE:-see operator}

SANITIZATION
  Category:                Purge - cryptographic erase (NIST SP 800-88)
  Technique:               $TECHNIQUE
  fastboot -w:             $FASTBOOT_W
  Free-space fill first:   $([ "$FILL" -eq 1 ] && echo yes || echo no)
  Tools:                   adb $ADB_VER, fastboot $FASTBOOT_VER
  Started:                 $STARTED
  Completed:               $COMPLETED

VERIFICATION
  Bootloader after erase:  unlocked=${POST_UNLOCKED:-n/a} product=${POST_PRODUCT:-n/a} bootloader=${POST_BOOTLOADER:-n/a}
  Boot check:              $VISUAL_OK

POST-SANITIZATION DESTINATION
  Sale / reuse outside the owner's control

Signature: ______________________________   Date: ______________

Log: $(basename "$LOG")
EOF
    chmod 600 "$cert" "$LOG" 2>/dev/null
    log "Certificate written: $cert"
}

# ----------------------------------------------------------- verify mode ----

VERIFY_BODY=""
VERIFY_FAILS=0
VERIFY_WARNS=0
OEM_OFF=0          # set by final_reset when the operator confirms
FINAL_RESET_OK=0   # set by final_reset when the Welcome screen is confirmed

# vline STATUS LABEL DETAIL: one result line, shown, logged and kept for the certificate.
vline() {
    local line
    line="$(printf '  %-4s  %-24s %s' "$1" "$2" "$3")"
    say "$line"
    VERIFY_BODY="$VERIFY_BODY$line
"
    case "$1" in
        FAIL) VERIFY_FAILS=$((VERIFY_FAILS + 1)) ;;
        WARN) VERIFY_WARNS=$((VERIFY_WARNS + 1)) ;;
    esac
}

# vcheck CONDITION_RESULT(0|1) LABEL DETAIL [WARN]: PASS when 1, else FAIL (or WARN).
vcheck() {
    if [ "$1" -eq 1 ]; then
        vline PASS "$2" "$3"
    else
        vline "${4:-FAIL}" "$2" "$3"
    fi
}

verify_device() {
    say ""
    say "Verifying $SERIAL (read-only; nothing on the phone is changed)"
    say ""

    MODEL="$(prop ro.product.model)"
    vline INFO "Device" "$(prop ro.product.manufacturer) $MODEL ($(prop ro.product.device)), Android $(prop ro.build.version.release)"

    local vb locked
    vb="$(prop ro.boot.verifiedbootstate)"
    locked="$(prop ro.boot.flash.locked)"
    vcheck "$([ "$vb" = "green" ] && [ "$locked" = "1" ] && echo 1 || echo 0)" \
        "Bootloader / boot" "locked=$locked, verified boot=$vb"

    local cs ct
    cs="$(prop ro.crypto.state)"
    ct="$(prop ro.crypto.type)"
    vcheck "$([ "$cs" = "encrypted" ] && [ "$ct" = "file" ] && echo 1 || echo 0)" \
        "Encryption" "state=$cs, type=$ct"

    local google all
    google="$(count_google_accounts)"
    all="$(adbs shell dumpsys account 2>/dev/null | tr -d '\r' | grep -c 'Account {name=' || true)"
    vcheck "$([ "$google" -eq 0 ] && echo 1 || echo 0)" "Google accounts" "$google"
    vcheck "$([ "$all" -eq 0 ] && echo 1 || echo 0)" "Accounts (any app)" "$all" WARN

    local users
    users="$(adbs shell pm list users 2>/dev/null | tr -d '\r' | grep -c 'UserInfo{' || true)"
    vcheck "$([ "$users" -eq 1 ] && echo 1 || echo 0)" "Users / profiles" "$users (expect 1: no work profile, Private Space or guest)"

    local apps napps
    apps="$(adbs shell pm list packages -3 2>/dev/null | tr -d '\r' | sed 's/^package://' | sort)"
    napps="$(echo "$apps" | grep -c . || true)"
    vcheck "$([ "$napps" -eq 0 ] && echo 1 || echo 0)" "User-installed apps" "$napps" WARN
    # Here-strings, not "| while", so vline's additions survive (no subshell).
    if [ "$napps" -gt 0 ]; then
        while read -r a; do vline "" "" "  $a"; done <<<"$(echo "$apps" | sed -n '1,20p')"
    fi

    # Android creates stub files on its own during setup: .nomedia markers,
    # thumbnail database ids, and preinstalled apps' caches. Count those
    # separately so only files a person could have put there raise a WARN.
    # head and wc run on the phone so no local pipe closes early under pipefail.
    local nfiles nstubs files
    local find_user="find /storage/emulated/0/ -type f ! -name .nomedia ! -name .database_uuid ! -path '*/Android/data/*/cache/*' 2>/dev/null"
    nfiles="$(adbs shell "$find_user | wc -l" | tr -d '\r ')"
    nstubs="$(adbs shell 'find /storage/emulated/0/ -type f 2>/dev/null | wc -l' | tr -d '\r ')"
    nstubs=$((${nstubs:-0} - ${nfiles:-0}))
    vcheck "$([ "${nfiles:-1}" -eq 0 ] && echo 1 || echo 0)" "Files in shared storage" \
        "${nfiles:-unknown} (ignoring $nstubs Android stub/cache files)" WARN
    if [ "${nfiles:-0}" -gt 0 ]; then
        files="$(adbs shell "$find_user | head -20" | tr -d '\r')"
        while read -r f; do vline "" "" "  ${f#/storage/emulated/0/}"; done <<<"$files"
    fi

    local used_kb
    used_kb="$(adbs shell df -k /data 2>/dev/null | tr -d '\r' | awk 'NR == 2 {print $3}')"
    vline INFO "Storage used (/data)" "$((${used_kb:-0} / 1048576)) GiB (system and preinstalled apps only)"

    local wifi nwifi
    wifi="$(adbs shell cmd wifi list-networks 2>/dev/null | tr -d '\r')"
    if echo "$wifi" | grep -qi 'no networks'; then
        nwifi=0
    else
        nwifi="$(echo "$wifi" | awk 'NR > 1 && NF' | grep -c . || true)"
    fi
    vcheck "$([ "$nwifi" -eq 0 ] && echo 1 || echo 0)" "Saved Wi-Fi networks" "$nwifi" WARN

    local pdb frp
    pdb="$(adbs shell dumpsys persistent_data_block 2>/dev/null | tr -d '\r')"
    frp="$(echo "$pdb" | awk -F': ' '/^FRP state:/ {print $2; exit}')"
    if [ -n "$frp" ]; then
        vcheck "$([ "$frp" = "false" ] && echo 1 || echo 0)" "Factory Reset Protection" "active=$frp"
    else
        vline INFO "Factory Reset Protection" "not reported; check on the Welcome screen after the final reset"
    fi

    say ""
    local result
    if [ "$VERIFY_FAILS" -gt 0 ]; then
        result="FAIL ($VERIFY_FAILS failed, $VERIFY_WARNS warnings)"
    else
        result="PASS ($VERIFY_WARNS warnings)"
    fi
    log "Verification result: $result"
    [ "$VERIFY_WARNS" -gt 0 ] &&
        say "Warnings are expected only if you added something during setup (Wi-Fi, an app, a file)."

    local cert target
    cert="$(ls -t "$REPORT_DIR"/*-"$SERIAL"-certificate.txt 2>/dev/null | head -1 || true)"
    if [ -n "$cert" ]; then
        target="$cert"
    else
        target="$REPORT_DIR/$STAMP-$SERIAL-verification.txt"
        say "No earlier certificate for $SERIAL; writing a standalone verification report."
    fi
    {
        echo ""
        echo "POST-SANITIZATION VERIFICATION"
        echo "  Performed:               $(ts) with ./sanitize.sh --verify"
        echo "  Method:                  phone set up offline (no Google account), inspected over adb"
        printf '%s' "$VERIFY_BODY"
        echo "  Result:                  $result"
    } >>"$target"
    chmod 600 "$target" "$LOG" 2>/dev/null
    log "Verification added to: $target"

    if [ "$VERIFY_FAILS" -gt 0 ]; then
        say "Something failed. Don't sell the phone yet: rerun ./sanitize.sh, then verify again."
        return 0
    fi

    final_reset "$target"
}

# Last factory reset after verifying, so the buyer gets the phone at the Welcome screen.
final_reset() {
    local target=$1 outcome oem
    # OEM unlocking lives in the persistent data block and survives factory
    # resets. Left on, anyone could unlock the bootloader and skip the buyer's
    # Factory Reset Protection, so it goes back off before the phone is sold.
    say ""
    say "Turn OEM unlocking back OFF for the buyer (it survives factory resets):"
    say "  Settings > System > Developer options > OEM unlocking > off"
    adbs shell am start -a android.settings.APPLICATION_DEVELOPMENT_SETTINGS >/dev/null 2>&1
    if confirm "Is OEM unlocking switched off?"; then
        oem="off (operator confirmed)"
        OEM_OFF=1
    else
        oem="LEFT ON - turn off before sale"
        say "Turn it off before selling: with it on, a thief can wipe the phone past the buyer's FRP."
    fi
    echo "  OEM unlocking:           $oem ($(ts))" >>"$target"
    log "OEM unlocking: $oem"

    say ""
    if ! confirm "Run the final factory reset now (recommended; also clears the setup you just did)?"; then
        echo "  Final reset:             not done by this script ($(ts))" >>"$target"
        say "Before selling, run Settings > System > Reset options > Erase all data (factory reset)."
        return 0
    fi
    say "On the phone: Settings > System > Reset options > Erase all data (factory reset) > Erase all data."
    adbs shell am start -a android.settings.SETTINGS >/dev/null 2>&1
    log "Waiting for the phone to start its reset (adb will disconnect)..."
    if ! wait_for 900 adb_gone; then
        echo "  Final reset:             not started within 15 minutes ($(ts))" >>"$target"
        die "Phone stayed connected for 15 minutes; reset not started."
    fi
    log "Phone disconnected: final reset started."
    say "Wait for the Welcome / 'Hi there' screen. Do not set it up."
    if confirm "Did it reach the Welcome screen?"; then
        FINAL_RESET_OK=1
        outcome="done; operator confirmed Welcome screen"
    else
        outcome="started; Welcome screen NOT confirmed - check before sale"
    fi
    echo "  Final reset:             Settings factory reset at $(ts), $outcome" >>"$target"
    log "Final reset: $outcome"
}

# ------------------------------------------------------------------ main ----

check_tools
pick_device
log "Using device $SERIAL"

if [ "$MODE" = "verify" ]; then
    verify_device
    say ""
    if [ "$VERIFY_FAILS" -gt 0 ]; then
        log "NOT finished: $VERIFY_FAILS check(s) failed. Don't sell the phone yet."
        exit 1
    fi
    if [ "$OEM_OFF" -ne 1 ] || [ "$FINAL_RESET_OK" -ne 1 ]; then
        log "NOT finished yet:"
        [ "$OEM_OFF" -ne 1 ] && say "  - Turn OEM unlocking off (Settings > System > Developer options)."
        [ "$FINAL_RESET_OK" -ne 1 ] && say "  - Run Settings > System > Reset options > Erase all data and wait for the Welcome screen."
        say "  Or rerun ./sanitize.sh --verify after setting the phone up offline again."
        exit 1
    fi
    log "Done. Phone is verified, OEM unlocking is off, and it's at the Welcome screen, ready to sell."
    say "Last step from any browser: myaccount.google.com > Security > Your devices > remove this phone."
    exit 0
fi

preflight

require_accounts_removed
require_esim_handled
[ "$MODE" = "full" ] && require_oem_unlock
confirm_serial

[ "$FILL" -eq 1 ] && fill_free_space

if [ "$MODE" = "full" ]; then
    full_erase
else
    settings_erase
fi

write_certificate
say ""
log "Sanitization finished. Not ready to sell yet - verify next."
say ""
if [ "$MODE" = "full" ]; then
    say "OEM unlocking is still ON (it survives factory resets). --verify has you turn it off."
    say ""
fi
say "Next:"
say "  1. On the phone, finish setup OFFLINE: skip Wi-Fi, skip Google sign-in, no screen lock."
say "  2. Turn on USB debugging again (Settings > About phone > tap Build number 7 times,"
say "     then Settings > System > Developer options > USB debugging) and tap Allow."
say "  3. Run: ./sanitize.sh --verify"
say "     It checks the phone is empty, has you turn OEM unlocking off, and runs the"
say "     final factory reset for the buyer."
