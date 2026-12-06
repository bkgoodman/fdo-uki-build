# SLES: What Crosses FDO, When, and Where It Ends Up

[← SLES guide](../README-SLES.md)

This page lists every piece of data that travels between the device and the Owner during a SLES install, for each one:
- which FSIM carries it;
- when it is sent, and which hook on the device triggers it;
- which file it comes from or goes to on the device;
- where it lands on the Owner side, and under what file name.

Everything travels inside an FDO TO2 session, so it is authenticated and encrypted. Three FSIMs are involved:

| FSIM | Carries |
| --- | --- |
| **BMO** (`fdo.bmo`) | the installer UKI, Owner → device, in Stage 1 |
| **Payload** (`fdo.payload`) | files Owner → device (profile, NBD media config, registration), and **logs device → Owner** (install reports) |
| **Credentials** (`fdo.credentials`) | the device's SSH host public keys and IP, device → Owner |

## Everything at a Glance

| # | Data | Direction | FSIM | When | Device side | Owner side (reference server) |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | Installer UKI | Owner → device | BMO | Stage 1 (fdo-uefi-rs) | held in memory, hash-checked, chainloaded | from `-bmo application/x-uefi-image:<file>` |
| 2 | Agama profile | Owner → device | Payload | Stage 2, `fdo-receive.sh` runs the endpoint | `/run/fdo/agama/profile.json` (`config.yaml` rule) | from `-payload application/vnd.opensuse.agama+json:<file>` |
| 3 | NBD media config | Owner → device | Payload | same session | `/run/fdo/nbd-media.json` | from `-payload application/vnd.fdo.nbd-media+json:<file>` |
| 4 | Registration code (optional) | Owner → device | Payload | same session | `/run/fdo/registration.json`, merged into the profile, then deleted | from `-payload application/vnd.suse.registration+json:<file>` |
| 5 | SSH host public keys + device IP | device → Owner | Credentials | same session | read from `/run/fdo/ssh-host-keys/*.pub` and `/run/fdo/device-ip.txt` | printed to the server's log (`server.log`), see [below](#ssh-host-keys-credentials-fsim) |
| 6 | **Install reports** (outcome + logs) | device → Owner | Payload (standalone logs) | a **separate** report-mode TO2 session, started by a hook on failure or on success | the files listed in [Hooks](#the-hooks-that-send-reports) | `<payload-log-dir>/<device GUID>/report-<phase>-<ns>.log` + `.log.json` |
| 7 | Handler diagnostics | device → Owner | Payload (nested logs) | only if a payload handler fails while applying #2–#4 | the handler's output (64 KiB cap) | `<payload-log-dir>/<device GUID>/<payload name>-<ns>.log` (no sidecar) |

The media itself (the ISO and its hash tree) doesn't cross FDO. The device reads it from the NBD server, and dm-verity checks it against the root hash in #3.

In the SLES runs, #7 never fired: every payload applied cleanly, and the endpoint logs `[📋 DIAGNOSTICS] Suppressing … bytes of output for successful payload`.

## Owner → Device: the Payload Rules

The endpoint's [`rootfs-sles/etc/fdo/config.yaml`](../rootfs-sles/etc/fdo/config.yaml) decides what happens to each file the Owner offers:

```yaml
handlers:
  payload:
    temp_dir: "/tmp/fdo_payloads"
    default_action: "reject"                   # any other MIME type is refused
    mime_types:
      application/vnd.opensuse.agama+json:
        enabled: true
        destination: "/run/fdo/agama/profile.json"
        command: "echo \"Agama profile received: $(stat -c %s {filename}) bytes\""
      application/vnd.fdo.nbd-media+json:
        enabled: true
        destination: "/run/fdo/nbd-media.json"
        command: "echo \"NBD media config received: $(stat -c %s {filename}) bytes\""
      application/vnd.suse.registration+json:
        enabled: true
        destination: "/run/fdo/registration.json"
        command: "echo \"Registration received: $(stat -c %s {filename}) bytes\""
```

- `destination` is where the payload is written.
- `command` runs afterwards; here it only logs the size. If it failed, its output would go back to the Owner as handler diagnostics (#7).

What happens next is up to [`fdo-receive.sh`](../rootfs-sles/usr/libexec/fdo/fdo-receive.sh):
- it validates `nbd-media.json` and sets up NBD + dm-verity from it;
- it merges `registration.json` into the profile and deletes it;
- it leaves `profile.json` where Agama will read it (`inst.auto=file:///run/fdo/agama/profile.json`).

## SSH Host Keys (Credentials FSIM)

The server is started with `-request-pubkey device_info:device_info`. In the same TO2 session as the payloads, it asks the device for the credential `device_info`. The endpoint ([`credentials_device.go`](https://github.com/bkgoodman/go-fdo-endpoint/blob/master/credentials_device.go)) answers with one JSON blob:

```json
{"ssh_host_ed25519_key": "ssh-ed25519 AAAA… fdo-device-host-key",
 "ssh_host_ecdsa_key":   "ecdsa-sha2-nistp256 AAAA… fdo-device-host-key",
 "ssh_host_rsa_key":     "ssh-rsa AAAA… fdo-device-host-key",
 "ip_address":           "10.0.2.15"}
```

It's built from `/run/fdo/ssh-host-keys/ssh_host_*_key.pub`, written by `generate-ssh-host-keys.sh` earlier in `fdo-receive.sh`, and `/run/fdo/device-ip.txt`. The Agama profile later copies the same keys onto the installed system.

The reference server only prints what it receives, in a `[fdo.credentials] Received public key registration:` block in its log (`server.log` in the test). `verify-installed-sles.sh` builds `known_hosts` from those lines. A management service would store them per device.

## Install Reports (Payload FSIM, Standalone Logs)

### How one report travels

1. **A hook fires on the device** (table below) and calls `fdo-retry` (failure) or `fdo-report` directly (success).
2. **`fdo-report <phase> <outcome> <message> [file…]`** ([`rootfs-installer/usr/local/bin/fdo-report`](../rootfs-installer/usr/local/bin/fdo-report), shared with Ubuntu) prepares the files:
   - copies the last 512 KiB of each named file to `/run/fdo/report/<phase>-<n>-<basename>`, where `<n>` is the file's position on its command line;
   - adds the last 512 KiB of the systemd journal as `/run/fdo/report/<phase>-journal.log`.
3. **It runs the endpoint in report mode:**
   ```bash
   fdo-endpoint -config /run/fdo/config.yaml \
       -report /run/fdo/report/<phase>-1-…  -report /run/fdo/report/<phase>-journal.log \
       -report-phase <phase> -report-outcome <0|2> -report-message "<message>"
   ```
   This opens a **new TO2 session** (credential reuse, the same TPM credential). Only `fdo.payload` (plus the standard interop module) is offered, and every payload the Owner offers is rejected before any data is sent ([`report_mode.go`](https://github.com/bkgoodman/go-fdo-endpoint/blob/master/report_mode.go)).
4. **Each file becomes one standalone log** ([fdo.payload "Standalone Diagnostics"](https://github.com/bkgoodman/fdo-sim/blob/main/fsim-repository/fdo.payload.md#standalone-diagnostics)):
   - `payload-log-begin` with metadata `standalone: true`, `source: <file name>`, `phase`, `content_type: text/plain`;
   - the data in `payload-log-data-<n>` chunks;
   - `payload-log-end` with the outcome (`status`) and the message;
   - the Owner answers `payload-log-result [0]`, and only then does the device count that file as delivered.
5. **On the Owner side**, the reference server (started with `-payload-log-dir <dir>`) writes two files per log:
   - `<dir>/<device GUID>/report-<phase>-<unix-nanoseconds>.log`: the bytes as sent;
   - `<dir>/<device GUID>/report-<phase>-<unix-nanoseconds>.log.json`: the sidecar (example below).
6. **`fdo-report` retries** if the session fails (3 tries; 2 when called from `fdo-retry`). It logs what happened to `/run/fdo/report.log` on the device and always exits 0, so a failed report never fails the install. `fdo-retry` then waits and reboots into onboarding.

### The hooks that send reports

The phase names the step that failed, and it ends up in the Owner-side file name and sidecar.

| Phase | Outcome | Hook (where it is defined) | Fires when | Files sent (`source`) |
| --- | --- | --- | --- | --- |
| `onboarding` | 2 | `fail()` in [`fdo-receive.sh`](../rootfs-sles/usr/libexec/fdo/fdo-receive.sh) → `fdo-retry` | any Stage 2 check fails: endpoint/TO2, NBD config, NBD attach, sizes, dm-verity setup, media label | `onboarding-1-retry.reason`, `onboarding-journal.log` |
| `initrd` | 2 | [`var/lib/dracut/hooks/shutdown-emergency/00-fdo-retry.sh`](../rootfs-sles/var/lib/dracut/hooks/shutdown-emergency/00-fdo-retry.sh); drop-ins [`emergency.service.d`](../rootfs-sles/usr/lib/systemd/system/emergency.service.d/fdo-retry.conf), [`dracut-emergency.service.d`](../rootfs-sles/usr/lib/systemd/system/dracut-emergency.service.d/fdo-retry.conf) | dracut gives up (`die`, e.g. live root not mountable) or enters emergency mode | `initrd-1-retry.reason`, `initrd-journal.log` |
| `media` | 2 | [`fdo-watch`](../rootfs-sles/usr/libexec/fdo/fdo-watch) (live system unit, installed by `fdo-receive.sh` into `/run/systemd/system`) | first `device-mapper: verity: … is corrupted`, NBD connection error or NBD/dm I/O error in the kernel log | `media-1-retry.reason`, `media-journal.log` |
| `deadline` | 2 | `fdo-watch` | the install hasn't finished after `INSTALL_DEADLINE` seconds | `deadline-1-retry.reason`, `deadline-journal.log` |
| `install` | 2 | [`fdo-agama-exit`](../rootfs-sles/usr/libexec/fdo/fdo-agama-exit), the `ExecStopPost` of [`agama-autoinstall.service.d/fdo.conf`](../rootfs-sles/usr/share/fdo/live-units/agama-autoinstall-fdo.conf) | `agama-autoinstall` exits non-zero (e.g. registration refused) | `install-1-retry.reason`, `install-journal.log` |
| `install` | **0** | post script `fdo-report-success` in the Agama profile ([`config/agama-profile-sles.json`](../config/agama-profile-sles.json)) | the install finished, after the other post scripts | `install-1-fdo-autoinstall-complete`, `install-journal.log` |

- `retry.reason` is written by `fdo-retry` and holds `<phase>: <message>`.
- `fdo-autoinstall-complete` is the completion marker from the installed disk (`/mnt/var/lib/fdo-autoinstall-complete`).
- Only the success hook lives in Owner-controlled content (the profile). The failure hooks are built into the UKI, so they work whatever profile the Owner sends.

### Example: one successful install

From the last test run on the test host, the reports directory for device GUID `a185d3bad519fff8cf03e5b013688365`:

```
/tmp/fdo-sles-test-latest/reports/a185d3bad519fff8cf03e5b013688365/
  report-install-1795105923592566009.log         25 B   FDO_AUTOINSTALL_COMPLETE
  report-install-1795105923592566009.log.json   271 B
  report-install-1795105923655931116.log      512 KiB   the device's journal (last 512 KiB)
  report-install-1795105923655931116.log.json   256 B
```

The sidecar of the journal report:

```json
{
  "content_type": "text/plain",
  "outcome": 0,
  "outcome_message": "install complete",
  "payload_name": "",
  "payload_version": "",
  "phase": "install",
  "received": "2026-11-19T16:32:03Z",
  "source": "install-journal.log",
  "truncated": false
}
```

A failure report looks the same, with `outcome: 2`, the failing `phase`, and the reason as `outcome_message`. For example, from the RPM-tampering test: `"phase": "media"`, `"outcome_message": "device-mapper: verity: 43:0: data block 2236122 is corrupted"`.

### Limits and caveats

- **512 KiB per file.** `fdo-report` sends the tail of each file (`FDO_REPORT_TAIL_BYTES`, default 524288), because failures are at the end. A long journal is cut to its last 512 KiB. A success report's journal therefore starts partway through the install and doesn't show the earlier onboarding lines.
- **`truncated` in the sidecar** refers only to the endpoint's own limit (`-report-max-size`, 1 MiB). A file already cut by `fdo-report` shows `false`.
- **`payload_name` / `payload_version`** are empty: `fdo-report` doesn't pass `-report-payload-name/-version` yet ([TODO.md](../TODO.md) "Owner correlation").
- **The device-side copies don't survive reboot:** `/run/fdo/report/`, `/run/fdo/report.log` and `/run/fdo/retry.reason` are all on tmpfs. The Owner's copy is the record.
- **The reference server stores reports as plain files.** A management service could put them in a database, alert on `outcome: 2`, and so on; the device side would be the same.

## Test Harness Files (Not FDO Data)

`test-sles-installer.sh` keeps the last run in `/tmp/fdo-sles-test-latest` on the test host. It deletes the previous run when the next one starts.

| File | What it is |
| --- | --- |
| `reports/<GUID>/` | install reports received by the Owner (above) |
| `server.log` | the FDO server's log: TO2 sessions, payloads sent, "device report" lines, received SSH keys |
| `qemu.log` | the device's serial console: Stage 1 (fdo-uefi-rs), Stage 2 (`fdo-receive.sh`, `FDO RETRY:` lines), the installer |
| `nbd-media.json` | the NBD media config sent to the device in this run |
| `nbd-server.conf`, `nbd-server.log` | the NBD server's config (two read-only exports) and log |
| `nbd-transactions.log`, `nbd-transactions-hash.log` | NBD request logs (offsets and lengths only; read with `nbd-trdump`) |
| `nbd-read.txt`, `attempts.txt` | summaries printed at the end of the run: bytes read over NBD; onboarding attempts and failures |
| `fdo.db`, `owner.pem`, `to0.log` | the Owner's database (voucher), Owner public key, TO0 registration log |
| `tpm2-00.permall`, `OVMF_VARS.fd` | the device's software TPM state (holds the FDO credential) and UEFI variables |
| `target.qcow2` | the installed disk (`./verify-installed-sles.sh` boots and checks it) |
| `tamper.txt`, `heal.log` | only in `TAMPER` / `HEAL=1` runs |
