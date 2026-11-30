# pixel-sanitize

branching: master only

Bash scripts (macOS bash 3.2 compatible) to back up and cryptographically erase a Google Pixel.

## Workflow the scripts enforce

1. `backup.sh`: one tar with `sdcard/`, `apks/<pkg>/` and `meta/`.
2. `sanitize.sh`: bootloader unlock, then `fastboot -w`, then relock. It ends with
   "not ready to sell yet" and the steps for `--verify`.
3. `sanitize.sh --verify`: run on a phone set up offline. It does read-only checks, then
   has the user turn OEM unlocking off and run a final Settings factory reset. Only a
   fully passing run says "Done" and gives the myaccount.google.com step.

## Never commit

- Platform-Tools binaries: the Android SDK License forbids redistribution.
  `get-platform-tools.sh` fetches just the needed binaries into `platform-tools/` and
  must never install anything system-wide.
- Anything the scripts produce: `backups/` (personal files, APKs) and `reports/`
  (logs and certificates with device serials). `.gitignore` covers them.

## Gotchas learned on a real Pixel 9a (Android 17)

- `sys.oem_unlock_allowed` no longer exists. Ask the operator; the bootloader's
  `fastboot flashing get_unlock_ability` is the real gate.
- `dumpsys account` always contains `AuthenticatorDescription {type=com.google}`.
  Count only `Account {name=..., type=com.google}` lines.
- The Pixel bootloader reports userdata and metadata as `raw`, so `fastboot -w`
  erases without formatting and Android formats them on first boot. Say "erased",
  not "formatted".
- OEM unlocking lives in the persistent data block and survives factory resets.
  It must be turned off before sale.
- A brief adb drop is not a reboot. `adb_gone` requires about 6 seconds offline.
- After setup, Android creates `.nomedia`, `.database_uuid` and preinstalled-app
  cache files in shared storage. Ignore those in the empty-storage check.

## Bash rules

- Compatible with bash 3.2: no associative arrays, `mapfile` or `${var,,}`.
- `set -o pipefail` is on. Never pipe a command into `grep -q` or `head`: capture
  the output first, or run `head` on the phone. An early-exiting reader makes the
  pipeline fail, which broke the signature check and could break the bootloader checks.
- Never `cmd | while read` when the loop updates variables (subshell). Use a here-string.
- Don't edit a script while it's running: bash reads it as it goes.
- Certificates are records. Correct them by appending a dated `CORRECTION` note,
  never by silently rewriting them.
