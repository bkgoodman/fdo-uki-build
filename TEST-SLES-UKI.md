# Testing the SLES 16.1 Installer UKI with FDO (ISO over NBD)

[← SLES guide](README-SLES.md) · Work tracker: [TODO-SLES-UKI.md](TODO-SLES-UKI.md)

## Pinned Media

SUSE Linux Enterprise Server 16.1 **Full** installer, x86_64 (from the SUSE Customer Center; not freely downloadable).

- File: `SLES-16.1-Full-x86_64-GM.install.iso`
- Size: 12,722,372,608 bytes
- SHA-256: `98be39a6…b66cd3f8` (recorded from the downloaded copy; not yet compared with SUSE's published checksum)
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

## Build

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
| `nbd-media-test.json` | 69 B | `cce78d6d…e3ba167c` |

Command line: `root=live:LABEL=Install-SUSE-SLE-16.1-x86_64 rd.live.image inst.auto=file:///run/fdo/agama/profile.json inst.finish=poweroff inst.self_update=0 systemd.unit=multi-user.target ip=dhcp rd.neednet=1 console=tty0 console=ttyS0` (no `memmap=`, no `nokaslr`).

## End-to-End Runs (pe2, QEMU **KVM**, `-cpu host`, 4 vCPUs)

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
