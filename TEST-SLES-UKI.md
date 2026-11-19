# Testing the SLES 16.1 Installer UKI with FDO (ISO over NBD + dm-verity)

[← SLES guide](README-SLES.md) · Work tracker: [TODO-SLES-UKI.md](TODO-SLES-UKI.md)

## Pinned Media

SUSE Linux Enterprise Server 16.1 **Full** installer, x86_64 (from the SUSE Customer Center; not freely downloadable).

- File: `SLES-16.1-Full-x86_64-GM.install.iso`
- Size: 12,722,372,608 bytes
- SHA-256: `98be39a6…b66cd3f8` (recorded from the downloaded copy; informational: at run time the media is protected by dm-verity, see below)
- Volume label: `Install-SUSE-SLE-16.1-x86_64`, hybrid GPT (the ISO9660 partition is `p2`)
- Live image: `SUSE_SLE_16.1` 24.0.0 Build2.10; Agama `24+95.c7bc9ea9e`; kernel `6.12.0-160100.7-default`

## Phase 0 Findings (static inspection, 2026-11-19)

| Question | Finding | Consequence |
| --- | --- | --- |
| Layout | Same as Leap 16: `boot/x86_64/loader/{linux,initrd}`, `LiveOS/squashfs.img` (→ `LiveOS/rootfs.img`, 6.3 GB ext4), `/install` | The Leap builder carries over |
| Where the 12.7 GB is | squashfs 557 MiB; `/install` ~12.1 GB (every SUSE Linux 16.1 product) | An install reads a small fraction → NBD rather than pmem |
| Live root | `etc/cmdline.d/10-liveroot.conf`: `root=live:LABEL=Install-SUSE-SLE-16.1-x86_64` | Checked by the build |
| NBD in the initrd | `nbd.ko` present; `jq`, `blkid`, `libgnutls`, `libnl-3`, `libnl-genl-3` present; **no `nbd-client`** | Build takes `nbd-client` from `install/x86_64/nbd-3.25-160100.2.1.x86_64.rpm` and checks its `NEEDED` libraries |
| Agama profile | `product.{id, mode, registrationCode, registrationEmail, registrationUrl, addons}`, `user.sshPublicKey(s)` | Registration can be merged into `.product`; profile validated against the 16.1 schemas (`tools/validate-agama-profile.py`, with negative controls) |
| Product | `products.d/sles_161.yaml`: `id: SLES`, `registration: true`, SELinux pattern selected | Profile names `SLES`; SELinux enforcing |

## Phase 1 Build (no verity)

```bash
GO_ROOT=$HOME/go GOPATH=$HOME/gomods \
  SLES_ISO=pe2:suse/SLES-16.1-Full-x86_64-GM.install.iso \
  DEPLOY=1 DEPLOY_HOST=pe2 ./build-sles-installer-uki.sh        # build host
```

The ISO stays on the test host; only the kernel, initrd, `grub.cfg`, `LiveOS/.info` and the nbd RPM (~120 MB) are extracted there with xorriso and copied back. Full SHA-256 check passed on the first build (`SKIP_ISO_SHA256=1` for rebuilds).

| Artifact | Size | SHA-256 |
| --- | --- | --- |
| `linux` | 15 MiB | `fccc79e4…40b6eb22` |
| `initrd` (original) | 105 MiB | `5547278b…79296fe9` |
| `initrd.fdo` (+ overlay) | 112 MiB | `34ff6602…6ff781c3` |
| `sles-16.1-fdo.efi` | 127 MiB | `d5a351a5…ba062406` (the deployed build used for every run) |
| `agama-profile-sles.json` | 3.6 KiB | `30a85e90…0ec785ca` |

Command line: `root=live:LABEL=Install-SUSE-SLE-16.1-x86_64 rd.live.image inst.auto=file:///run/fdo/agama/profile.json inst.finish=poweroff inst.self_update=0 systemd.unit=multi-user.target ip=dhcp rd.neednet=1 console=tty0 console=ttyS0` (no `memmap=`, no `nokaslr`).

## Phase 1 End-to-End Runs: NBD without verity (pe2, QEMU **KVM**, `-cpu host`, 4 vCPUs)

These runs used the first UKI (no dm-verity; NBD config `{server, port, export}` only).

```bash
cd ~/suse
FDO_SERVER=$HOME/bkgvm/server-installer FDO_QUICK_DI=$HOME/quick-di-tpm \
  FDO_EFI_DISK=$HOME/bkgvm/efi-disk-release.img QEMU_MEM=1024 ./test-sles-installer.sh
FDO_ONBOARDING_KEY=$HOME/suse/fdo-onboarding-key ./verify-installed-sles.sh
```

| Run | RAM | Install done (`reboot: Power down`, guest uptime) | NBD reads (transaction log) | Result |
| --- | --- | --- | --- | --- |
| 1 | 4 GiB | 90 s | (not measured: `nbd-server -d` exits after one client) | installed; checked by hand over strict SSH |
| 2 | 4 GiB | 99 s | 5,302 requests, 1,371 MiB, 1,309 MiB distinct = **10.8 %** | installed |
| 3 | 2 GiB | 98 s | 6,922 requests, 1,452 MiB, 1,316 MiB distinct = 10.9 % | installed |
| 4 | 1.5 GiB | 97 s | 7,549 requests, 1,480 MiB, 1,310 MiB distinct = 10.8 % | installed |
| 5 | **1 GiB** | 107 s | 7,588 requests, 1,767 MiB, 1,312 MiB distinct = 10.8 % | **`verify-installed-sles.sh`: ALL PASS** |

Each run is ~2 min wall clock including Stage 1 (TO1, TO2, BMO of the 127 MiB UKI). Compare with openSUSE Leap on pmem: 4.2 GiB streamed into RAM before the install could start, 16 GiB of guest RAM, ~28 min under TCG. Most of the wall-clock difference is KVM vs TCG; the difference in RAM and bytes transferred is from NBD. At 1 GiB, page-cache pressure shows up as re-reads (1,767 MiB transferred for the same 1,312 MiB of distinct blocks).

Stage 2 trace (run 2):

```
fdo-receive.sh: FDO installer: attaching ISO via NBD: 10.0.2.2:10809 export 'sles-16.1' (read-only)
fdo-receive.sh: Connected /dev/nbd0
fdo-receive.sh: FDO-DIAG: /dev/nbd0 size: 12722372608 bytes, ro=1
fdo-receive.sh: FDO installer: no registration payload; installing unregistered
fdo-receive.sh: FDO-DIAG: nbd0 TYPE=iso9660 LABEL=Install-SUSE-SLE-16.1-x86_64
fdo-receive.sh: FDO-DIAG: by-label link: /dev/nbd0p2
```

The NBD connection survives switch_root (netlink mode: the kernel owns the socket). NetworkManager in the live system leaves the interface alone. Agama uses the repo `hd:/install?device=/dev/nbd0p2`.

Installed system (run 5, `verify-installed-sles.sh`; known_hosts built only from the keys in `server.log`):

- [x] strict SSH, no TOFU; the 3 host keys identical to the FDO-registered keys
- [x] SUSE Linux Enterprise Server 16.1, hostname `fdo-installed`, completion marker
- [x] `fdo` has NOPASSWD sudo; password auth rejected
- [x] SELinux enforcing (`ssh_host_*_key` labelled `sshd_key_t`, 0 AVC denials, checked on run 1)
- [x] clean kernel command line (`… console=tty0 console=ttyS0 resume=… mitigations=auto quiet security=selinux`): no `inst.*`, `systemd.unit=`
- [x] no NBD device in use; target `sda` only (ESP + btrfs with snapshots + swap)
- [x] `SUSEConnect --status`: `Not Registered` (expected, no registration payload)

## Negative Tests

| Test | Expected | Result |
| --- | --- | --- |
| NBD config with an unknown key (`verity_root_hash`) | device refuses it rather than ignoring it | `FDO installer error: invalid NBD media config: {…}` → emergency shell; **no NBD connection made** (no transaction log) |
| Registration payload with an invalid code | install must not proceed | merged (`keys: ["id","registrationCode","registrationEmail"]`), Agama's SCC call returned `Unknown Registration Code`, `agama-autoinstall`: "not possible to install … pending issues"; **nothing written to the target** (qcow2 stayed at 196 KiB); Agama then idles (no poweroff). The code is logged as `[FILTERED]` |

Unit-level checks on the test host (jq 1.8.1, same filters as `fdo-receive.sh`): NBD config accepted with/without `port`; rejected for a shell metacharacter in `server`, unknown key, fractional or string `port`, missing `server`, non-object. Registration rejected without `registrationCode`. Merged profile valid against the 16.1 schema; `product.bogus` and a bad storage key rejected.

## Phase 3: dm-verity + Never Give Up (2026-11-19)

### Owner side

```bash
cd ~/suse && ./make-verity.sh ~/suse/SLES-16.1-Full-x86_64-GM.install.iso ~/suse/verity
```

| Item | Value |
| --- | --- |
| Data | the untouched ISO (mtime checked before/after): 6,212,096 × 2048-byte blocks |
| Hash tree | `sles-16.1.verity`, 200,359,936 bytes (191 MiB), sha256, 4 KiB hash blocks, no superblock |
| Root hash | `d4762bbd…dcd3f3f4f` (random salt per run of the tool) |
| Time | ~70 s including `veritysetup verify` (full re-read) |

A first attempt with 4 KiB data blocks (96 MiB tree) verified fine, but the live root then failed to mount: the verity device's logical block size is the data block size, and isofs can't use blocks larger than 2 KiB. That run became the first test of the dracut `die` hook (below).

### Build

`RETRY_DELAY=10 RETRY_JITTER=10 INSTALL_DEADLINE=1200` (test timing). The UKI used for every run below is `sles-16.1-fdo.efi` `5e315481…220a76d9` (127 MiB). Rebuilds of the same sources are not byte-identical.

- `dm-verity.ko` comes from `kernel-default-extra-6.12.0-160100.7.2` (`supported: no`), and `reed_solomon.ko` from `kernel-default`. Both are signed by the SUSE Linux Enterprise Secure Boot CA, and their vermagic matches.
- Load order: `dm-mod dm-bufio reed_solomon dm-verity`. The first two are already in the initrd.
- Two build bugs found on the way:
  - SUSE kmod refused the unsupported module, and the device reported and retried in a loop until it was fixed.
  - `Unknown symbol` when dependencies that are already in the initrd were left out of the load order.

### Runs (1 GiB RAM, KVM)

```bash
cd ~/suse
E="FDO_SERVER=$HOME/bkgvm/server-installer FDO_QUICK_DI=$HOME/quick-di-tpm FDO_EFI_DISK=$HOME/bkgvm/efi-disk-release.img QEMU_MEM=1024"
env $E ./test-sles-installer.sh                                   # positive
env $E TAMPER=data:158806016 HEAL=1 ./test-sles-installer.sh      # (a)
env $E TAMPER=data:4579577856 HEAL=1 ./test-sles-installer.sh     # (b)
env $E TAMPER=hash:0 HEAL=1 ./test-sles-installer.sh              # (c)
env $E MEDIA_JQ='.verity.root_hash = ("0" * 64)' TEST_TIMEOUT=170 ./test-sles-installer.sh   # (d)
env $E MEDIA_JQ='del(.verity)' TEST_TIMEOUT=170 ./test-sles-installer.sh                    # (e)
env $E TAMPER=data:4127590400 ./test-sles-installer.sh            # (f)
env $E SLES_REGISTRATION=$HOME/suse/registration-dummy.json TEST_TIMEOUT=420 ./test-sles-installer.sh  # (g)
FDO_ONBOARDING_KEY=$HOME/suse/fdo-onboarding-key ./verify-installed-sles.sh
```

Offsets were found with `xorriso -indev <iso> -find <file> -exec report_lba` (LBA × 2048). Tampering flips 16 bytes in a copy of the ISO or of the hash tree. `HEAL=1` restores them as soon as the Owner has received the first failure report, which stands in for "the Owner fixes the server". The device must then converge with no help.

| Test | What is corrupted | Detected by | Failure report received by the Owner | Attempts | Result |
| --- | --- | --- | --- | --- | --- |
| positive | nothing | | `install` outcome 0 "install complete" | 1 | **installed, `verify-installed-sles.sh` ALL PASS** (2 min) |
| (a) | squashfs superblock (`/LiveOS/squashfs.img`, LBA 77542) | `verity: data block 77542 is corrupted` → live root not mountable → dracut `die` | `initrd` outcome 2 "dracut: Failed to find a root filesystem in …/squashfs.img" | 2 (healed after 55 s) | **converged, installed** (3 min) |
| (b) | middle of `kernel-default` RPM (read by the installer) | `verity: data block 2236122 is corrupted` in the live system | `media` outcome 2 "device-mapper: verity: 43:0: data block 2236122 is corrupted" | 2 (healed after 80 s) | **converged, installed** (4 min) |
| (c) | hash tree, offset 0 | `verity: metadata block 0 is corrupted` at the first verified read | `onboarding` outcome 2 "media is not ISO9660 (or failed verification)" | 2 (healed after 55 s) | **converged, installed** (3 min) |
| (d) | root hash in the NBD config (all zeros) | `metadata block 0 is corrupted` | `onboarding` outcome 2, every attempt | looping (2 in 170 s) | never installs; keeps reporting and retrying |
| (e) | NBD config without `verity` | config check (`REQUIRE_VERITY=1`) | `onboarding` outcome 2 "invalid NBD media config (verity required: 1)" | looping | **no NBD connection made** (no transaction log) |
| (f) | a block in an RPM that is never installed (`java-25-openjdk-jmods`) | nothing: that block is never read (0 NBD reads covered it) | `install` outcome 0 | 1 | installed. dm-verity checks blocks when they are read; unread blocks can't affect the install |
| (g) | registration code (dummy) | SCC: `Unknown Registration Code`; `agama-autoinstall` exits 1 | `install` outcome 2 "agama-autoinstall ended: result=exit-code code=exited status=1" | looping (3 in 7 min) | no install, no idle installer. Before this change Agama sat idle forever |
| 4 KiB blocks | (config error) isofs vs 4 KiB logical blocks | dracut `die` "Failed to mount block device of live image" | `initrd` outcome 2, every attempt | looping (4 in 5 min) | **never halted**: before the hook, dracut ran `systemctl --force halt` |

Each failure report arrives as several standalone `fdo.payload` logs in `reports/<guid>/` (`<phase>-1-retry.reason`, `<phase>-journal.log`, plus a `.json` sidecar with phase/outcome/message). The success report comes from the profile's last post script.

### Memory sweep with dm-verity (2026-11-19, same UKI)

`QEMU_MEM=4096|2048|1536|1024 ./test-sles-installer.sh`, one run each; compare with the Phase 1 runs (no verity) above.

| Guest RAM | Install done, NBD without verity | Install done, NBD + dm-verity | ISO blocks over NBD (verity run): transferred / distinct | Hash tree over NBD: transferred / distinct |
| --- | --- | --- | --- | --- |
| 4 GiB | 90 s, 99 s (two runs) | 90 s | 1,364 / 1,306 MiB | 102 / 86 MiB |
| 2 GiB | 98 s | 94 s | 1,444 / 1,309 MiB | 144 / 86 MiB |
| 1.5 GiB | 97 s | 96 s | 1,626 / 1,311 MiB | 190 / 86 MiB |
| **1 GiB** | 107 s | 105 s | 1,770 / 1,311 MiB | 287 / 86 MiB |

dm-verity adds no measurable install time: the differences are within run-to-run noise (the two 4 GiB runs without verity differ by 9 s). The installer always needs the same ~1.3 GiB of distinct ISO blocks (10.8 %) and 86 MiB of the 191 MiB hash tree. Less RAM shows up only as re-reads: blocks evicted from the page cache are fetched (and verified) again, which raises the "transferred" figures. Every run installed on the first attempt.

NBD reads for the positive run, from the transaction logs:

- data: 11,375 requests, 1,744 MiB transferred, 1,313 MiB distinct (10.8 % of the ISO)
- hash tree: 1,403 requests, 282 MiB transferred, 86 MiB distinct (45.1 % of the tree)

Re-reads (transferred > distinct) are page-cache pressure at 1 GiB.

Checked during the runs:

- The live system reads only the verity device. Agama's repo was `hd:/install?device=/dev/disk/by-id/dm-name-fdo-media`.
- `dmsetup status`: `verity V`.
- The installer kernel is tainted by the unsupported module (`unsupported: 2`); the installed system isn't (it doesn't load dm-verity).
- `rd.shell=0` leaked into the installed GRUB config in the first verity run. The profile now strips it; the final run's installed command line is clean.
