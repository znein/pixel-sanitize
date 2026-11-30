# pixel-sanitize

Sanitize a Google Pixel before selling it. The script destroys the phone's encryption
keys, wiping it more than once (cryptographic erase, which NIST SP 800-88 counts as
Purge), then leaves the phone factory-fresh with a locked bootloader and no Factory
Reset Protection, ready for a buyer.

## Why cryptographic erase

Pixels encrypt all user data (file-based encryption on top of metadata encryption).
The keys are bound to the Titan M security chip. Flash storage remaps blocks, so
overwriting it is unreliable. Destroying the keys is reliable: what's left on the
flash is ciphertext nobody can decrypt. NIST SP 800-88 counts this as a Purge
technique when all user data is encrypted with keys held in hardware, as it is on
a Pixel.

## What the script does

| Step | Action | Effect |
|------|--------|--------|
| Preflight | Checks for a Google Pixel on locked, verified stock firmware with file-based encryption and at least 30% battery | Refuses unsafe states (relocking modified firmware can brick the phone) |
| Prep | Has you remove Google accounts, erase eSIMs and turn on OEM unlocking | No FRP lock for the buyer; eSIMs aren't touched by a wipe |
| Optional `--fill` | Fills free space with data, then deletes it | Defense in depth only |
| 1 | `fastboot flashing unlock` | Wipe and key erase #1 |
| 2 | `fastboot -w` | Formats userdata and metadata (runs only if the format helpers are present) |
| 3 | `fastboot flashing lock` | Wipe and key erase #2. This is the final factory reset |
| Verify | Reads the bootloader state and you confirm the Welcome screen | Recorded in the certificate |

Each run writes a log and a sanitization certificate (based on the NIST sample) to
`reports/`.

## Setup

1. Run `./get-platform-tools.sh`. It downloads Google's latest
   [SDK Platform-Tools for Mac](https://developer.android.com/tools/releases/platform-tools)
   into a temp folder and checks that each binary is signed by Google LLC. It
   then copies only `adb`, `fastboot`, `mke2fs`, `mke2fs.conf`, `make_f2fs` and
   `make_f2fs_casefold` into `platform-tools/` and deletes the temp folder.
   Nothing is installed on the Mac. Rerun it any time to update.
2. The binaries are never committed. The Android SDK License doesn't allow
   redistributing them, so `.gitignore` excludes `platform-tools/`.
3. If macOS blocks them: `xattr -d com.apple.quarantine platform-tools/adb platform-tools/fastboot`
4. On the phone: Settings > About phone > tap **Build number** 7 times, then in
   Settings > System > Developer options turn on **USB debugging** (and **OEM
   unlocking**; the script will prompt you).
5. Connect with a data USB cable and tap **Allow** on the debugging prompt.

## Back up first

```bash
./backup.sh                      # writes backups/<timestamp>-<serial>.tar
./backup.sh -o /path/to/drive    # write it somewhere bigger (ideally encrypted)
./backup.sh --no-apks            # /sdcard only
```

The tar holds:

- `sdcard/`: all of internal shared storage (photos, videos, downloads,
  documents, music, and app media such as WhatsApp's).
- `apks/<package>/`: the APKs of every app you installed, including split APKs.
- `meta/`: device info, the package list with versions, files that couldn't be
  read, and `RESTORE.txt`.

The phone's own `tar` streams straight into the Mac's, so the backup needs no
staging space. When it finishes, the script compares file counts against the
phone and writes a `.sha256` checksum.

### Check the backup later

The checksum file sits next to the tar. Run this from the folder that holds both, to
check that the tar hasn't changed or been corrupted since it was written (for example
after copying it to another drive):

```bash
shasum -a 256 -c <timestamp>-<serial>.tar.sha256
```

It prints `<timestamp>-<serial>.tar: OK` when the file matches. Copy the `.sha256`
file along with the tar so you can run this check wherever the backup ends up.

To see what's in the tar without extracting it:

```bash
tar -tvf <timestamp>-<serial>.tar | less
```

### What a backup can't include

Without root, Android doesn't let adb read apps' private data (`/data/data`).
`adb backup` is deprecated, and most apps now opt out of it. Handle these
on the phone **before** you sanitize:

- **App data, SMS/MMS, call history, settings, Wi-Fi networks**: Settings >
  System > Backup > **Back up now** (Google One).
- **Authenticator / 2FA codes**: export or transfer them (Google Authenticator >
  Transfer accounts, or your app's equivalent). If you skip this, you can lose
  access to those accounts.
- **Chat apps** (WhatsApp, Signal): run each app's own backup. The tar has
  their media but not the message databases.
- **Photos**: if you use Google Photos, make sure it has finished uploading.
  The tar also has `DCIM/` either way.

## Usage

```bash
./sanitize.sh --check            # preflight only, changes nothing
./sanitize.sh                    # full sanitization
./sanitize.sh --fill             # full, with a free-space fill first
./sanitize.sh --settings-reset   # fallback if the bootloader can't be unlocked
./sanitize.sh -s SERIAL          # choose a phone when several are connected
```

During steps 1 and 3, use the phone's volume keys to pick the option, then press Power.

## Verify afterwards

When the phone reaches the Welcome screen:

1. Set it up **offline**: skip Wi-Fi, skip the Google sign-in, and set no screen lock.
2. Turn on Developer options and USB debugging, connect, and tap **Allow**.
3. Run:

```bash
./sanitize.sh --verify
```

It runs read-only checks over adb, printing PASS, WARN or FAIL for each:

| Check | Expect |
|---|---|
| Bootloader / boot | locked, verified boot green |
| Encryption | file-based, encrypted |
| Google accounts / any accounts | 0 |
| Users / profiles | 1 (no work profile, Private Space or guest) |
| User-installed apps | 0 |
| Files in shared storage | 0 |
| Saved Wi-Fi networks | 0 |
| Factory Reset Protection | not active |

It adds the results to the certificate for that serial number. Then it has you
turn **OEM unlocking** back off (the switch survives factory resets, and if it's
left on, anyone could unlock the bootloader and skip the buyer's Factory Reset
Protection) and walks you through one last Settings factory reset, so the buyer
starts at the Welcome screen. That reset also clears the offline setup. A WARN only means something
was added during setup, such as Wi-Fi or a file. Any FAIL means don't sell the
phone yet.

## Limits

- Carrier-locked Pixels (for example Verizon) can't turn on OEM unlocking. Use
  `--settings-reset`. That runs the phone's own factory reset, which is still a
  cryptographic erase but erases the keys only once.
- The phone must be on locked stock firmware. If it isn't, restore it with the
  Android Flash Tool (<https://flash.android.com>) first.
- Afterwards, remove the phone from your account at myaccount.google.com >
  Security > Your devices.
- If your threat model calls for NIST **Destroy**, physically shred the phone.
  Nothing in software meets that level, and a destroyed phone can't be sold.
