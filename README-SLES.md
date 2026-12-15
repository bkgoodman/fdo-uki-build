# SUSE Linux Enterprise Server 16.1 (Agama) Installer (FDO UKI)

[← Overview](README.md) · Test results: [TEST-SLES-UKI.md](TEST-SLES-UKI.md) · Work tracker: [TODO-SLES-UKI.md](TODO-SLES-UKI.md) · Sibling: [openSUSE Leap](README-OPENSUSE.md)

![FDO UKI SLES Architecture](doc/fdo-uki-sles-architecture.svg)

A zero-touch, unattended install of SUSE Linux Enterprise Server 16.1 from the 12.7 GB Full ISO, where **every block the installer reads is proven to come from the device's Owner**, on a device with as little as 1 GiB of RAM.

## Every Block, Proven Back to the Owner

The ISO is not downloaded into the device. FDO sets up a read-only network block device (NBD) for it, and the device reads only the blocks the installer actually needs, when it needs them: about 1.3 GiB of the 12.7 GB. Each of those blocks is checked by **dm-verity**, a standard Linux kernel feature (the same one Android and ChromeOS use to protect their system partitions). dm-verity checks every block against a precomputed tree of hashes (a Merkle tree) at the moment it is read, and refuses the read if the block doesn't match.

The whole tree hangs off a single 32-byte **root hash**, and that hash comes from the Owner over FDO. So the chain of trust for any block the installer touches is:

1. **Block → leaf hash.** The kernel hashes the 2 KiB block it just read (SHA-256) and compares it with its entry in the hash tree.
2. **Hash tree → root hash.** Every tree block is itself checked against its parent, all the way up to the root hash. A wrong tree block fails just like a wrong data block.
3. **Root hash → the Owner's specification.** The root hash isn't taken from the NBD server. It is part of the per-device NBD media config the Owner specified for this device.
4. **Owner's specification → secured channel.** That config is delivered as an FDO payload inside the TO2 session, which is encrypted and integrity-protected.
5. **Secured channel → proven Owner.** The TO2 session keys are agreed with, and signed by, the Owner's key, so only the Owner can have sent the config.
6. **Owner → this device's real Owner.** TO2 proves that key is the device's legitimate Owner. The ownership voucher is checked against the secret the device's TPM has held since manufacturing (HMAC), and its signature chain runs from the manufacturer to the Owner.

The rest of the install comes over the same proven channel:
- the installer kernel and initrd (the UKI, delivered by BMO and hash-checked);
- the Agama profile;
- the registration code.

Nothing the installer runs or reads depends on trusting the NBD server, the network, or anything in between. The tests corrupt the ISO, the hash tree and the root hash in turn; every case is caught at the bad block, and a device whose Owner fixes the server reinstalls with no help ([TEST-SLES-UKI.md](TEST-SLES-UKI.md#phase-3-dm-verity--never-give-up-2026-11-19)).

**Why not just verify the ISO's checksum?** Two reasons.
- **It costs the whole ISO.** A checksum means reading and hashing all 12.7 GB before the install can start. dm-verity checks only what is actually read: about 1.3 GiB of data and 86 MiB of the 191 MiB tree.
- **Over a network block device it proves nothing.** NBD fetches each block again whenever the installer needs it. A malicious server, or anyone on the path, can serve the right bytes while the checksum is computed and different bytes when the installer reads the same block later. dm-verity closes that gap because it checks every read, including re-reads. In the 1 GiB runs, 1.77 GB was transferred for 1.31 GB of distinct blocks, and every transfer was verified.

## It Is Ridiculously Simple

There is no custom FDO code on the device. The installer's own boot image, untouched, gets three additions:

1. **[go-fdo-endpoint](https://github.com/bkgoodman/go-fdo-endpoint)**, the off-the-shelf, open-source FDO device agent, unmodified.
2. **Its config file, [`rootfs-sles/etc/fdo/config.yaml`](rootfs-sles/etc/fdo/config.yaml)** (48 lines). This tells the endpoint what to do with what the Owner sends. The whole SLES-specific part is the payload handler list: each MIME type is written to a file, and anything else is rejected:

   ```yaml
   handlers:
     payload:
       default_action: "reject"
       mime_types:
         application/vnd.opensuse.agama+json:       # the Agama install profile
           enabled: true
           destination: "/run/fdo/agama/profile.json"
         application/vnd.fdo.nbd-media+json:        # NBD address + dm-verity root hash
           enabled: true
           destination: "/run/fdo/nbd-media.json"
         application/vnd.suse.registration+json:    # optional: the SLES registration code
           enabled: true
           destination: "/run/fdo/registration.json"
   ```

   (The real file also has a `command:` per type that just logs the received size.)

3. **A boot hook, [`fdo-receive.sh`](rootfs-sles/usr/libexec/fdo/fdo-receive.sh)**, a shell script with three jobs:
   - run the endpoint;
   - attach the two NBD exports and stack dm-verity on them with `dmsetup`;
   - merge the registration code into the profile.

   Then the stock SUSE boot and installer carry on as usual.

The Owner side is just as small:
- one command computes the hash tree and the media config (`tools/make-verity.sh`, ~70 s, the ISO untouched);
- a stock `nbd-server` exports the ISO and the tree read-only;
- the FDO server gets one `-payload <mime>:<file>` flag per payload (the whole command is in [The Owner service in one command](#the-owner-service-in-one-command)).

## FDO-Controlled Licensing

The SLES registration code is a separate FDO payload, merged into the generic Agama profile on the device. The Owner keeps one profile for every device and issues codes per device, which is where a licensing service in the Owner or management server would plug in. An invalid code is caught: the install doesn't proceed, the device reports it, and it retries. Registering with a real code is still to be tested.

## Memory and Install Time

QEMU/KVM on the test host, 4 vCPUs. "Install done" is the guest uptime at Agama's final `reboot: Power down`: Stage 2 (onboarding, media setup) plus Stage 3 (install). Stage 1 (TO2 + BMO of the 127 MiB UKI) runs before that and is the same in every run; wall clock for a whole run, DI to power-off, is about 2 min in every case.

| Guest RAM | Install done, NBD without verity | Install done, NBD + dm-verity | ISO blocks over NBD (verity run): transferred / distinct | Hash tree over NBD: transferred / distinct |
| --- | --- | --- | --- | --- |
| 4 GiB | 90 s, 99 s (two runs) | 90 s | 1,364 / 1,306 MiB | 102 / 86 MiB |
| 2 GiB | 98 s | 94 s | 1,444 / 1,309 MiB | 144 / 86 MiB |
| 1.5 GiB | 97 s | 96 s | 1,626 / 1,311 MiB | 190 / 86 MiB |
| **1 GiB** | 107 s | 105 s | 1,770 / 1,311 MiB | 287 / 86 MiB |

dm-verity adds no measurable install time: the differences are within run-to-run noise (the two 4 GiB runs without verity differ by 9 s). The installer always needs the same ~1.3 GiB of distinct ISO blocks (10.8 %) and 86 MiB of the 191 MiB hash tree. Less RAM shows up only as re-reads: blocks evicted from the page cache are fetched (and verified) again, which raises the "transferred" figures. Every run installed on the first attempt.

**Is that a complete install?** Yes. Each run ends with Agama's power-off after a finished install. `verify-installed-sles.sh` then boots the installed disk and logs in over strict SSH (host keys only from the Owner's records). What gets installed is SLES's default server install, with no GUI or extra patterns:
- patterns `base`, `enhanced_base`, `minimal_base`, `selinux`;
- 632 packages, 2.2 GB on disk, including the kernel, systemd, NetworkManager, firewalld, the SELinux policy (enforcing), zypper and snapper on btrfs;
- openssh-server and sudo from the profile.

That's the same scope as the openSUSE Leap profile. Agama's package log shows 626 RPM installs in 34 s.

**Why 2 minutes when the other targets took 28 to 90?** The difference is the test setup and the media delivery, not a smaller install:
- **KVM:** the SLES harness runs QEMU with hardware virtualization and 4 vCPUs. The Ubuntu, Fedora, openSUSE and ROS 2 harnesses ran in software emulation (TCG) with 1 vCPU, which is many times slower (TEST-FEDORA-UKI.md: "TCG is slow").
- **No ISO streaming first:** on those targets FDO copied the whole ISO into RAM before the install could start (Ubuntu ~8 min, openSUSE 8.4 min, Fedora 13.5 min). SLES reads 1.3 GiB on demand.
- **Local NBD server:** in the harness the NBD server is on the same host (loopback). Over a real network the ~1.4 GiB read would add about 12 s at 1 Gbit/s.

openSUSE Leap 16.0 on pmem also needed 16 GiB of guest RAM (4.2 GiB reserved for the ISO by `memmap=`).

## Building and Testing

```bash
# Owner side, wherever the ISO is: hash tree + NBD media config (ISO untouched, ~70 s)
tools/make-verity.sh /path/SLES-16.1-Full-x86_64-GM.install.iso ./verity [server] [port] [export]

# Build host. The ISO can stay on the test host: only ~400 MB is extracted from it there.
GO_ROOT=/path/to/go1.25 SLES_ISO=<host>:/path/SLES-16.1-Full-x86_64-GM.install.iso \
  DEPLOY=1 DEPLOY_HOST=<host> ./build-sles-installer-uki.sh      # -> firmware/sles-16.1-fdo.efi

# Test host (needs nbd-server, swtpm, QEMU/KVM, OVMF, veritysetup)
SLES_ISO=/path/SLES-16.1-Full-x86_64-GM.install.iso QEMU_MEM=1024 ./test-sles-installer.sh
./verify-installed-sles.sh            # boots the installed disk, strict-SSH checks
```

Build variables (`config/sles-installer.env`), baked into the UKI:

| Variable | Default | Meaning |
| --- | --- | --- |
| `REQUIRE_VERITY` | `1` | Refuse an NBD config without `verity`. An Owner config cannot downgrade this. |
| `RETRY_DELAY` / `RETRY_JITTER` | `60` / `60` s | Wait before the retry reboot: delay + random(0..jitter). Overridable at boot with `fdo.retry_delay=` / `fdo.retry_jitter=`. |
| `INSTALL_DEADLINE` | `3600` s | An install still running at this point counts as failed (stuck or idle installer). Overridable with `fdo.install_deadline=`. |

The test harness also does fault injection (`TAMPER=data:<offset>|hash:<offset>`, `MEDIA_JQ=<jq filter>`) and a self-heal check (`HEAL=1`); see the script header and TEST-SLES-UKI.md. Optional: `SLES_REGISTRATION=reg.json` sends a registration payload (format: `config/registration-example.json`).

The builder needs `xorriso` wherever the ISO is (`SLES_ISO=/local/path` or `host:/path`), plus the usual tools (`cpio`, `xz`, `zstd`, `objcopy`, `readelf`, `modinfo`, `python3`). It doesn't mount the ISO and needs no sudo. `SKIP_ISO_SHA256=1` skips its optional hash of the whole ISO; dm-verity is what protects the media at run time.

## Theory of Operation

Stage 1 (UEFI: TO1 → TO2 → BMO of the 127 MiB UKI → chainload) and the SSH host-key round trip are the same as for every other target. What differs is Stage 2.

### The Owner service in one command

In the test, the whole Owner side is one FDO server process. It's go-fdo's reference server (`examples/cmd`), and its command line lists the files it offers each device, one per MIME type (from `test-sles-installer.sh`):

```bash
server server -http 0.0.0.0:8080 -db fdo.db -reuse-cred \
  -bmo     application/x-uefi-image:sles-16.1-fdo.efi \
  -payload application/vnd.opensuse.agama+json:agama-profile-sles.json \
  -payload application/vnd.fdo.nbd-media+json:nbd-media.json \
  -payload application/vnd.suse.registration+json:registration.json \
  -request-pubkey device_info:device_info \
  -payload-log-dir reports/
```

> **Note: the test server is a demo.** It is go-fdo's reference FDO server, and it serves out static files named on its command line. An FDO service built into a real management server might:
>
> - do the same, from files it manages;
> - generate those files itself, per device or per site;
> - build each payload on demand when the device asks for it, for example by reading the device's settings from a database and returning them as the JSON payload.
>
> How a management service does this is up to that implementation. The device only sees MIME types and their contents, so it works the same either way.

On the device, the endpoint's [`config.yaml`](rootfs-sles/etc/fdo/config.yaml) rules (shown [above](#it-is-ridiculously-simple)) say where each one goes:

| Server flag | MIME type | What it carries | Device rule (`config.yaml`) | Then |
| --- | --- | --- | --- | --- |
| `-bmo` | `application/x-uefi-image` | the installer UKI | (Stage 1, fdo-uefi-rs) | hash-checked and chainloaded |
| `-payload` | `application/vnd.opensuse.agama+json` | the Agama profile | → `/run/fdo/agama/profile.json` | Agama reads it (`inst.auto=file://…`) |
| `-payload` | `application/vnd.fdo.nbd-media+json` | NBD address + dm-verity root hash | → `/run/fdo/nbd-media.json` | `fdo-receive.sh` attaches NBD and dm-verity |
| `-payload` | `application/vnd.suse.registration+json` | registration code (optional) | → `/run/fdo/registration.json` | merged into the profile's `.product` |
| `-request-pubkey` | (Credentials FSIM) | asks for the SSH host keys | (built in) | the Owner records them for verified first SSH |
| `-payload-log-dir` | (Payload FSIM logs) | accepts install reports | (`fdo-report`) | outcome + logs stored per device GUID |
| (anything else) | | | `default_action: "reject"` | ignored |

That table is the whole interface. The server offers a few files under MIME types, and the device's YAML says what to do with each. Setting up the NBD media and conveying the configuration is nothing more than that. Everything else is FDO doing its job: proving the device and the Owner to each other and protecting the channel. The NBD server and the hash tree it serves are prepared beforehand ([below](#how-the-verified-media-is-set-up)).

### Who decides what

The payloads are split along who knows what, so each part can come from a different place:

| Payload | Decided by | What it expresses | Varies by |
| --- | --- | --- | --- |
| Agama profile | **the user** (device operator) | what the *device* should be: disks, users, packages, hardening, post scripts | device role; one generic profile can serve a whole fleet |
| NBD media config | **the management service** | where and how to get the installer media: NBD server, port, export names, and the root hash of the ISO version it serves | location: a device in the cloud, on-prem, or at a remote site may get a different NBD server, or one the management service hosts itself |
| Registration | **the management service** | the license: a registration code (and SCC/RMT URL) for this device | device: per-device codes from a pool, or obtained from SUSE per device |

So the user only describes the device they want. They never deal with NBD servers, ports, hash trees, root hashes or license keys. The management service owns the infrastructure and the entitlements, and can choose them per device and per location, at the moment that device onboards.

In the test all three are static files (see the note above). A management service decides per device how to produce them; for licensing, see TODO-SLES-UKI.md Phase 2, "Owner-side licensing service".

### How the verified media is set up

There are three pieces: one Owner-side tool, the NBD server, and the FDO payload that ties them to the device.

1. **Compute the hash tree (Owner, once per ISO).** `tools/make-verity.sh <iso> <out-dir> [server] [port] [export]` runs `veritysetup format --no-superblock` over the ISO, which it only reads (~70 s). It writes two new files and never changes the ISO:
   - `<out-dir>/sles-16.1.verity`: the Merkle hash tree, 191 MiB for 2 KiB blocks. The data isn't secret, and it doesn't need protecting: the root hash authenticates every block of it.
   - `<out-dir>/nbd-media.json`: everything the device needs to find and check the media:

     ```json
     {"server": "10.0.2.2", "port": 10809, "export": "sles-16.1",
      "verity": {"hash_export": "sles-16.1-verity", "hash_alg": "sha256",
                 "data_block_size": 2048, "hash_block_size": 4096, "data_blocks": 6212096,
                 "hash_size": 200359936, "root_hash": "<64 hex>", "salt": "<64 hex>"}}
     ```

2. **Serve both files read-only from one NBD server**, as two named exports on the same address. In the harness (`nbd-server` config):

   ```ini
   [sles-16.1]
       exportname = /srv/SLES-16.1-Full-x86_64-GM.install.iso
       readonly = true
   [sles-16.1-verity]
       exportname = /srv/verity/sles-16.1.verity
       readonly = true
   ```

3. **Send `nbd-media.json` over FDO.** The FDO server delivers it with the Payload FSIM as `application/vnd.fdo.nbd-media+json`. It arrives inside the authenticated, encrypted TO2 session, so the device trusts the root hash because the Owner sent it.

4. **On the device** (`fdo-receive.sh`, Stage 2 initrd), after TO2:
   - check the config strictly: unknown keys rejected, `verity` required (`REQUIRE_VERITY=1` is built into the UKI), types and lengths checked;
   - `nbd-client -N sles-16.1 … /dev/nbd0` and `nbd-client -N sles-16.1-verity … /dev/nbd1`, both read-only; check `nbd0` = `data_blocks × 2048` bytes and `nbd1` = `hash_size`;
   - `dmsetup create fdo-media --readonly --table "0 <sectors> verity 1 /dev/nbd0 /dev/nbd1 2048 4096 6212096 0 sha256 <root_hash> <salt>"`;
   - the live root and Agama's package repo then use only `/dev/mapper/fdo-media` (`root=live:/dev/mapper/fdo-media`). A block that doesn't match the hash tree, or a tree block that doesn't match the root hash, is an I/O error when it is read.

Design points:

- **No superblock.** Every verity parameter comes from the Owner's config; nothing on the untrusted hash export is interpreted except tree blocks.
- **2 KiB data blocks.** The verity device's logical block size is its data block size, and isofs can't mount a device with blocks larger than its 2 KiB sectors.
- **New ISO, new tree.** A new ISO means re-running the tool and sending the new `nbd-media.json`. The salt is random per run, so the root hash changes even for the same ISO.

### Device side (`fdo-receive.service`, after network-online, before `dracut-initqueue`)

1. **Stage the back channel first:** copy the endpoint, its config, `fdo-report` and the retry scripts to `/run/fdo`. Put the live-system units into `/run/systemd/system`, so the live system's systemd picks them up after switch_root while the ISO stays unmodified.
2. **Load modules:**
   - `nbd max_part=0`: no partition devices on the unverified disk.
   - `dm-mod`, `dm-bufio`, `reed_solomon` and `dm-verity`, in dependency order. `dm-verity.ko` is taken from the ISO's own SUSE-signed `kernel-default-extra` package (see SLES gotchas).
3. Generate the SSH host keys, then run **TO1 → TO2** to receive the payloads.
4. **Check the NBD config** with `jq`:
   - unknown keys are rejected at every level
   - `verity` is required (`REQUIRE_VERITY=1`)
   - algorithm, block sizes, hex lengths and integer types are checked
5. **Attach and verify the media** as in [How the verified media is set up](#how-the-verified-media-is-set-up), step 4:
   - `nbd-client -readonly -systemd-mark -timeout 60` attaches `/dev/nbd0` (ISO) and `/dev/nbd1` (hash tree); `dmsetup` builds `/dev/mapper/fdo-media` on top.
   - Netlink mode means the kernel owns the NBD sockets across switch_root.
   - The NBD timeout turns a dead server into I/O errors instead of a hang.
6. If a registration payload came, merge it into `.product` (umask 077) and delete the separate file.
7. Check ISO9660 type and label **through the verity device**. This is also the first verified read.
8. **Live root:** `root=live:/dev/mapper/fdo-media`, both on the UKI command line and in the overlay's `etc/cmdline.d/10-liveroot.conf`. It is never a label lookup, because the raw NBD disk carries the same label. dm holds `nbd0`/`nbd1` exclusively, so they can't be mounted directly. Agama's repo comes out as `hd:/install?device=/dev/disk/by-id/dm-name-fdo-media`.
9. **Install:** `agama-autoinstall` reads `inst.auto=file:///run/fdo/agama/profile.json` and installs from the verified medium. The profile's last post script runs `fdo-report install 0 "install complete"`, and Agama powers off.

### Failure handling: report and retry

What each report contains, which hook sends it, and where the Owner stores it is in [doc/SLES-DATA-FLOW.md](doc/SLES-DATA-FLOW.md).

The device never gives up: every failure path ends in `fdo-retry <phase> <message>`, which does three things:

1. sends a report-mode TO2 session (credential reuse) carrying outcome 2, the reason and the journal;
2. waits `delay + random(jitter)`;
3. reboots. The next boot is Stage 1 again: TO1/TO2, BMO, Stage 2.

| Where | Trigger | Hook |
| --- | --- | --- |
| initrd | any check in `fdo-receive.sh` (config, NBD, sizes, verity setup, media check, endpoint failure) | `fail()` → `fdo-retry onboarding …` |
| initrd | dracut `die` (e.g. live root not mountable or squashfs unreadable); dracut would otherwise **halt** | `var/lib/dracut/hooks/shutdown-emergency/00-fdo-retry.sh` |
| initrd | emergency mode | drop-ins replacing `emergency.service` / `dracut-emergency.service` (no shell; `rd.shell=0`) |
| live system | first `device-mapper: verity: … is corrupted`, NBD dead-connection or I/O-error line in the kernel log | `fdo-watch.service` (from `/run/systemd/system`) |
| live system | `INSTALL_DEADLINE` passed (stuck/idle installer) | `fdo-watch.service` |
| live system | `agama-autoinstall` exits non-zero (e.g. registration refused) | `ExecStopPost` drop-in → `fdo-agama-exit` |

dm-verity runs in its default mode, where a corrupted block is an I/O error, rather than `restart_on_corruption`. That way the failure is reported before the reboot instead of the kernel restarting silently. At most one retry happens per boot (lock in `/run/fdo`).

### Leap (pmem) → SLES (NBD + verity)

| Concern | openSUSE Leap 16.0 | SLES 16.1 |
| --- | --- | --- |
| ISO | 4.2 GiB offline | 12.7 GB Full (every SUSE Linux 16.1 product) |
| Media delivery | FDO Payload streams the ISO into RAM (`/dev/pmem0`) | FDO sets up a **dm-verity-secured NBD endpoint**: the payload carries the address and root hash; blocks are read on demand |
| Media integrity | rooted in the Owner: the bytes come over the FDO channel | rooted in the Owner: every block is checked against the root hash that came over the FDO channel |
| RAM | 16 GiB (4.2 GiB reserved by `memmap=`) | **1 GiB verified** |
| Bytes moved | the whole 4.2 GiB, before the install starts | ~1.3 GiB of data + ~86 MiB of hash tree, on demand |
| Added to the initrd | `nd_pmem`, `nd_btt` | `nbd-client`, `dm-verity` + `reed_solomon`, report/retry scripts |
| Failure handling | emergency shell / Agama idles | report to the Owner + reboot into onboarding |
| Registration | n/a | separate payload, merged into `.product` |

### SLES gotchas

- **`dm-verity.ko` is "unsupported" in SLES 16.1.** It ships in `kernel-default-extra` (not the stock initrd, not `kernel-default`) with `supported: no`, and SUSE's kmod refuses unsupported modules (`allow_unsupported_modules 0`). `fdo-receive.sh` allows it for these modules only, through a temporary `/run/modprobe.d` override that it removes right after loading. That taints the installer kernel (`/proc/sys/kernel/unsupported` = 2), not the installed system. Worth raising with SUSE, since dm-verity is the standard way to verify read-only media.
- **ISO + verity needs 2 KiB data blocks** (see [How the verified media is set up](#how-the-verified-media-is-set-up)).
- **dracut `die` halts** by default (`systemctl --force halt`, with `rd.shell=0`). The `shutdown-emergency` hook is the only place to intercept it.
- **Installer kernel args leak** into the installed GRUB config, as on Leap. The profile strips `rd.shell=`, `systemd.unit=`, `memmap=` and `nokaslr` from both `GRUB_CMDLINE_LINUX` and `_DEFAULT`.

## Security Notes

- **Media:** integrity comes from dm-verity, with the root hash rooted in the Owner (delivered over the authenticated and encrypted FDO channel). The hash export and NBD server are untrusted. A block that is never read is never checked, which is fine because it can't affect the install (tested). Still open: confidentiality and access control on the exports (NBD TLS, TODO Phase 4), and the provenance of the Owner's ISO copy (SUSE's signed `CHECKSUMS.asc`). Verity proves the device got what the Owner hashed, not that the Owner's copy is genuine SUSE.
- **Registration code** is a secret. It travels only inside the encrypted FDO channel, is written under umask 077 in `/run` (tmpfs), and the separate file is deleted after the merge. Agama logs it as `[FILTERED]`. Still to check: that no copy lands on the installed disk.
- **Retry storms:** a fleet-wide failure (a bad image, or SCC refusing codes) makes every device retry, by default every 1 to 2 min. Owner-controlled backoff through `fdo.defer` is the planned fix ([TODO.md](TODO.md#principle-never-give-up-retry-dont-die)).
- **Live installer exposure** is the same as on Leap: a random root password on the console, sshd and the Agama web UI while installing.

## Files

- `doc/fdo-uki-sles-architecture.svg`: architecture diagram (above)
- `doc/SLES-DATA-FLOW.md`: every piece of data that crosses FDO, the hooks that send it, and where it lands (files and names)
- `build-sles-installer-uki.sh`: builder (xorriso extraction from a local or remote ISO; `nbd-client`, `dm-verity` + dependencies from the ISO's RPMs; append-only overlay)
- `tools/make-verity.sh`: Owner side, hash tree + NBD media config (ISO untouched)
- `test-sles-installer.sh`: end-to-end QEMU test (two read-only NBD exports + transaction logs, DI, FDO server with report collection, TO0, KVM, reboot loop, fault injection, self-heal)
- `verify-installed-sles.sh`: boots the installed disk; strict-SSH checks with a known_hosts built only from `server.log`
- `config/sles-installer.env`: pinned ISO name, size, label, MIME types, `REQUIRE_VERITY`, retry timing
- `config/agama-profile-sles.json`: generic Agama profile (no registration; success report)
- `config/registration-example.json`: registration payload format
- `rootfs-sles/`: overlay
  - `fdo-receive.sh`, `fdo-retry`, `fdo-watch`, `fdo-agama-exit`
  - `fdo-receive.service`, the emergency drop-ins, the dracut `shutdown-emergency` hook
  - the live-system units (`usr/share/fdo/live-units/`)
  - the `10-liveroot.conf` override
- `rootfs-installer/usr/local/bin/fdo-report`: back-channel helper shared with Ubuntu
- `tools/validate-agama-profile.py`: validates profiles against the Agama schemas from the live root

## Keys and packages from the Owner

Same as openSUSE: `authorized_key` credentials are recorded in `/run/fdo/authorized-keys`,
`application/x-rpm` payloads stored in `/run/fdo/packages`; `fdo-receive.sh` appends the Agama post
script `fdo-uki-post` (`chroot: false`, via `jq`), which applies the keys in `/mnt`
(`fdo-add-authorized-key`) and installs the packages with `zypper --allow-unsigned-rpm`. The media
itself comes over NBD from the Owner (fdo-sim `fdo-delivery-nbd.md`); the Agama profile needs no key.
As on openSUSE, a failed `fdo-uki-post` reports itself to the Owner (`fdo-report install 2`), because
Agama does not fail the install for a failed post script.
