# Signed Self-Updates & Rollback

Each Steam Link can check a GitHub release roughly once a day, verify its RSA-SHA256 signature and per-file SHA-256 checksums, apply the update transactionally to both flash and an attached boot USB stick, verify device health, and automatically roll back on failure or power loss.

---

## Components

| Path | Role |
|---|---|
| [`steamlink/overlay/mnt/config/update/steamlink-update`](../steamlink/overlay/mnt/config/update/steamlink-update) | BusyBox `ash` updater (`check`, `apply`, `status`, `rollback`, `daemon`, `boot`) |
| [`steamlink/overlay/etc/init.d/startup/S02steamlink-update.sh`](../steamlink/overlay/etc/init.d/startup/S02steamlink-update.sh) | Boot recovery hook + background daemon launcher |
| [`steamlink/overlay/mnt/config/update/ca-certificates.crt`](../steamlink/overlay/mnt/config/update/ca-certificates.crt) | Current Mozilla CA bundle passed to `curl --cacert` (never replaces the stock system bundle; `-k` is never used) |
| `steamlink/overlay/mnt/config/update/release.pub` | Operator-supplied RSA public key used to verify `manifest.txt.sig` (not committed until supplied) |
| [`steamlink/overlay/mnt/config/update/update.conf.example`](../steamlink/overlay/mnt/config/update/update.conf.example) | Example device-local configuration |
| [`scripts/make-release.sh`](../scripts/make-release.sh) | Deterministic host-side release builder & signer |
| [`scripts/publish-release.sh`](../scripts/publish-release.sh) | Verified uploader wrapping `gh release create` |
| [`scripts/test-update.sh`](../scripts/test-update.sh) | BusyBox `ash` sandbox test suite (including crash-at-every-step recovery) |

---

## Configuration (`/mnt/config/update/update.conf`)

Copy `update.conf.example` to `/mnt/config/update/update.conf` on a unit to override defaults. This file is parsed by key (never sourced) and is never overwritten by updates:

```text
ENABLED=1
BASE_URL=https://github.com/Unintendedsideeffects/Steam-Link-Resurrected/releases/latest/download
DELAY_HOURS=0
```

- `ENABLED`: `1` (default) enables automatic checks and applies; `0` disables `check`, `apply`, and daemon polling while keeping `status`, `rollback`, and `boot` recovery operational.
- `BASE_URL`: Must be an `https://` URL. Defaults to the repository's latest GitHub release download URL.
- `DELAY_HOURS`: Minimum age (in hours since the manifest's `published` epoch) before a release is applied. Leave `0` on a canary unit and set e.g. `24` or `48` on the rest of the fleet so a canary proves the release first.

---

## Commands

Run `/mnt/config/update/steamlink-update <command>`:

- `status`: Prints a single machine-readable line of `key=value` pairs:
  `version=<ver> available=<ver|none> state=<state> last_check=<epoch> last_result=<result>`
- `check`: Verifies the clock is synchronized (past 1970), downloads `manifest.txt` and `manifest.txt.sig`, verifies the signature before parsing, checks monotonicity, `bad-releases`, and `DELAY_HOURS`, and updates status.
- `apply`: Performs a full verified update transaction (checks free space before downloading payload, verifies payload size & SHA-256, inspects tar entries before extracting, verifies every extracted file's SHA-256 and target symlink safety, backs up live files, installs atomically, refreshes the USB stick if it holds `steamlink/overlay`, restarts affected services or reboots, and runs the health gate).
- `rollback`: Manually restores the previous release from `/mnt/config/update/prev` (or an active `pending_health` journal) onto both flash and USB stick, records the rolled-back release in `/mnt/config/update/bad-releases` so the daemon does not immediately re-install it, and reboots.
- `boot`: Fast synchronous boot-time recovery invoked by `S02steamlink-update.sh`.
- `daemon`: Single-instance background loop (`flock` protected) that verifies any `pending_health` release after reboot, waits for NTP clock sync before any TLS, checks roughly once per 24 hours, and re-executes itself after a self-update.

---

## Manifest & Allowlist

`manifest.txt` is plain ASCII text signed with `openssl dgst -sha256 -sign`:

```text
format=1
release=42
version=2026.12.23-1
published=1798032000
payload_name=steamlink-release-42.tar.gz
payload_size=1714333
payload_sha256=<64 lowercase hex chars>
file <sha256> <0644|0755> /abs/path
remove /abs/path
```

Security invariants enforced independently by the updater:

1. **Signature before parsing**: `openssl dgst -sha256 -verify release.pub -signature manifest.txt.sig manifest.txt` must exit `0` and output `Verified OK` before `manifest.txt` is read.
2. **Monotonic release number**: Equal release numbers are treated as `up_to_date`; strictly lower release numbers are refused (`downgrade_refused`). Only explicit `rollback` can revert.
3. **Strict allowlist**: Only paths under:
   - `/etc/init.d/startup/<name>` (direct children, no leading `.`, cannot remove `S02steamlink-update.sh`)
   - `/mnt/config/bin/*`
   - `/mnt/config/ble-proxy/esphome-linux`
   - `/mnt/config/usbip/{bin,lib,modules,share}/*`
   - `/mnt/config/setup/{www/*,apply-wifi.sh,stop-web.sh}`
   - `/mnt/config/update/<name>` (direct children, excluding `update.conf`, `bad-releases`, `current.*`, `available.*`, `last_*`, `journal`, `stage`, `prev*`, `*.log`; cannot remove `steamlink-update`, `ca-certificates.crt`, or `release.pub`)
   are accepted. Any `..`, `.`, `//`, duplicate path, symlink in the tar archive, symlink on disk, `*.conf`, `authorized_keys`, or `/mnt/config/system/*` path is rejected.
4. **Device-local files are never touched**: `setup.conf`, `steamlink-ota.conf`, `steamlink-usbip.conf`, `usb-proxy.conf`, `ble-proxy.conf`, `update.conf`, SSH keys, ConnMan Wi-Fi profiles, `/mnt/config/system/*.txt`, and any file not listed in the manifest remain untouched.

---

## Transaction Journal, Crash Recovery & USB Stick Refresh

Every file write uses a dot-prefixed temp file (`.tmp.update.*`) on the same filesystem, `sync`, SHA-256 verification, `chmod` (on flash only; skipped on FAT32), `mv`, and `sync`. Temp files never start with `S` so `/etc/init.d/startup.sh`'s `S*` glob can never execute a partial file.

Journal states in `/mnt/config/update/journal/state`:

1. `preparing`: Downloading, verifying, and extracting the payload in `/mnt/config/update/stage/`. Nothing live has changed. Crash -> `boot` deletes `stage/` and `journal/` (fully old).
2. `backing_up`: Copying all affected live files into `journal/backup/` with SHA-256 and octal modes, recording newly added files in `journal/added.list`, and snapshotting pre-update service health (`PRE_BLE`, `PRE_USBIP`). Nothing live has changed. Crash -> `boot` cleans up (fully old).
3. `applying_live`: Atomically replacing live files and applying manifest removals. Crash -> `boot` transitions to `rolling_back` and restores `journal/backup/` to both flash and USB stick (fully old).
4. `syncing_stick`: Scans `/dev/block/sda1`, `/dev/block/sdb1`, `/dev/block/sdb`, `/dev/block/sda` (and `/dev/sd*` fallbacks). If a vfat partition contains `steamlink/overlay/`, updates and removes the same paths there so stock `S01config` does not silently revert the update on the next boot. Absent, unmountable, or non-overlay sticks are left untouched. Crash -> `boot` rolls back both flash and USB stick (fully old).
5. `pending_health`: Both live flash and USB stick (when present) are fully new and synced.
   - If a startup hook other than `S98steamlink-ble-proxy.sh` changed (or USB/IP kernel modules changed while active), the updater syncs and reboots via `/etc/init.d/reboot.sh` (falling back to `reboot`).
   - Otherwise, only affected services are restarted: updating S98 or `esphome-linux` kills all old S98 supervisor and maintenance loops by actual PID (plus pidfiles), `kill -9`s `esphome-linux`, and launches the updated `S98steamlink-ble-proxy.sh`.
   - `boot` increments `journal/boot_attempts` on each boot in `pending_health`. After 3 boots without passing the health gate, the next boot rolls back everything (flash and stick), records the release in `bad-releases`, and reboots.
6. `committing_health`: Health gate passed; promotes `journal/backup/` to `/mnt/config/update/prev/` for manual `rollback` and cleans up `journal/` and `stage/`. Crash -> `boot` finishes the commit (fully new).
7. `rolling_back`: Idempotently restores every file from `journal/backup/` to both flash and stick, deletes `journal/added.list`, restores `current.release` and `current.version`, and marks `bad-releases` when rolling back due to health or boot-limit failure. Crash -> `boot` resumes the restore (fully old).

---

## Health Gate

After live service restart or post-update reboot, the health gate polls for up to 5 minutes (using a monotonic elapsed counter so NTP clock jumps do not cause false timeouts):

1. Default gateway responds to `ping`.
2. `sshd` is listening on TCP port `22`.
3. BLE proxy answers the same ESPHome Native API hello + Bluetooth slot probe used by `S98steamlink-ble-proxy.sh`, if it was answering before the update.
4. `usbipd` is listening on TCP port `3240`, if it was listening before the update.
5. `/mnt/config/update/steamlink-update status` succeeds (verifies self-updates).

If the gate expires with any check failing, the updater restores all backed-up files on flash and stick, records the release number in `/mnt/config/update/bad-releases` so it is not retried automatically, and reboots via `/etc/init.d/reboot.sh`. To re-enable a previously blocked release, remove its number from `/mnt/config/update/bad-releases`.

---

## Startup Hook Ordering (`S02steamlink-update.sh`)

`S02steamlink-update.sh` sorts right after stock `S01config` (plus `S01steamlink-ntp-sync.sh` and `S02hostname`) and before every payload service hook (`S03` through `S99`):

- Running **after** `S01config` ensures any USB stick overlay copy has already happened before `boot` recovery runs, so recovery always has the final word on both flash and stick.
- Running **before** `S03..S99` ensures a power-loss or boot-limit rollback restores all service hooks and binaries before those services start.
- `boot` runs synchronously and exits quickly; `daemon` is immediately backgrounded so `/etc/init.d/startup.sh` is never blocked.

---

## Host Release Workflow

Keep the RSA-3072 signing private key strictly outside the git repository (e.g. `~/.config/steamlink-release/release.key` with mode `0600`), and place its matching public key at `steamlink/overlay/mnt/config/update/release.pub`:

```sh
# One-time key generation (outside the repo):
mkdir -p ~/.config/steamlink-release && chmod 700 ~/.config/steamlink-release
openssl genrsa 3072 > ~/.config/steamlink-release/release.key
chmod 600 ~/.config/steamlink-release/release.key
openssl pkey -in ~/.config/steamlink-release/release.key -pubout \
    > steamlink/overlay/mnt/config/update/release.pub

# Build a deterministic signed release:
scripts/make-release.sh \
    --release 1 \
    --version 2026.12.23-1 \
    --key ~/.config/steamlink-release/release.key \
    --out /var/tmp/steamlink-rel-1

# Publish to GitHub Releases (verifies signature & hashes before uploading):
scripts/publish-release.sh \
    --tag v2026.12.23-1 \
    --dir /var/tmp/steamlink-rel-1
```

---

## Known Weak Points & Limitations

- **S01/S02 early-hook changes**: Because `S02steamlink-update.sh` runs after `S01steamlink-ntp-sync.sh` and `S02hostname`, if an update breaks one of those two early hooks and later rolls back during `boot`, the restored early hook takes effect on the reboot triggered by rollback (or next boot for power-loss recovery).
- **USB stick removed during an update and re-inserted later**: If the boot USB stick is unplugged when an update runs and re-inserted on a later boot, stock `S01config` will copy the older files from the stick onto flash before `S02steamlink-update.sh` runs. Keep the boot stick either permanently inserted during updates or removed after provisioning.
- **No kernel/rootfs rollback**: The updater only manages overlay files under the allowlist; stock read-only yaffs2 firmware and U-Boot are untouched.
- **USB stick FAT32 crash window**: FAT32 has no journal; while writes use temp-file + `sync` + `mv` + `sync`, a power cut during a FAT metadata update can leave filesystem dirtiness that `S01config` or Linux `vfat` must tolerate.
- **Release key rotation**: Replacing `release.pub` requires shipping the new public key in a release signed by the **old** key, waiting until all fleet units have applied it, and only then signing subsequent releases with the new key.
- **Boot counter relies on reaching `S02steamlink-update.sh`**: If a broken release prevented the kernel from reaching `/etc/init.d/startup.sh` at all (not possible via the allowlist unless a bad kernel module loaded at boot panicked before `S02`), the software boot counter would not increment; however, kernel modules are only loaded at `S97usbip.sh`, well after `S02`.

## Who watches a new updater
Before anything changes, every shell script in a release must parse and its updater must answer `status`. The updater that installs a release also keeps a copy of itself in the journal, and `S02steamlink-update.sh` runs that copy until the release is healthy. A release whose updater is dead after a reboot is therefore still undone by the old one. `publish-release.sh` runs the full update test suite and refuses to publish if it fails.
