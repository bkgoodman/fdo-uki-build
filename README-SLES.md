# SUSE Linux Enterprise Server 16.1 (Agama) Installer (FDO UKI, ISO over NBD)

[← Overview](README.md) · Test results: [TEST-SLES-UKI.md](TEST-SLES-UKI.md) · Work tracker: [TODO-SLES-UKI.md](TODO-SLES-UKI.md) · Sibling: [openSUSE Leap](README-OPENSUSE.md)

The SLES path is the [openSUSE Leap 16](README-OPENSUSE.md) path, with one change to the architecture: **the installer ISO is not delivered through FDO.** The 12.7 GB SLES 16.1 Full ISO would need ~13 GiB of RAM as `/dev/pmem0`, which rules out small devices. Instead, the Owner sends a ~70-byte **NBD media config** over the FDO channel, and the device attaches the ISO **read-only over NBD** as `/dev/nbd0`. Only the blocks the live system and the installer actually read cross the network: about 1.3 GiB, or 11 % of the ISO, for a default server install. The verified install ran with **1 GiB of RAM**.

Registration (licensing) is a **separate payload**, merged into the generic Agama profile on the device, so the Owner can keep one profile and issue codes per device. That leaves room for a licensing service in the Owner/management server.

## Building and Testing

```bash
# Build host. The ISO can stay on the test host: only ~120 MB is extracted from it there.
GO_ROOT=/path/to/go1.25 SLES_ISO=<host>:/path/SLES-16.1-Full-x86_64-GM.install.iso \
  DEPLOY=1 DEPLOY_HOST=<host> ./build-sles-installer-uki.sh      # -> firmware/sles-16.1-fdo.efi

# Test host (needs nbd-server, swtpm, QEMU/KVM, OVMF)
SLES_ISO=/path/SLES-16.1-Full-x86_64-GM.install.iso QEMU_MEM=1024 ./test-sles-installer.sh
./verify-installed-sles.sh            # boots the installed disk, strict-SSH checks
```

Optional: `SLES_REGISTRATION=reg.json ./test-sles-installer.sh` sends a registration payload (format: `config/registration-example.json`).

The builder needs `xorriso` and `sha256sum` wherever the ISO is (`SLES_ISO=/local/path` or `host:/path`), plus the usual tools (`cpio`, `xz`, `objcopy`, `readelf`, `python3`). It does not mount the ISO and needs no sudo. `SKIP_ISO_SHA256=1` skips the 12.7 GB hash on rebuilds.

## Theory of Operation

Stage 1 (UEFI: TO1 → TO2 → BMO of the 127 MiB UKI → chainload) and the SSH host-key round trip are the same as for every other target. What differs is Stage 2:

1. **Boot:** dracut + systemd + NetworkManager from the SLES initrd, untouched except for the appended overlay. No `memmap=`, so all of the device's RAM is available.
2. **Onboarding** (`fdo-receive.service`, after network-online, before `dracut-initqueue`):
   - `modprobe nbd max_part=8`
   - generate the SSH host keys
   - TO1 → TO2, receiving three payloads:

     | MIME type | Destination | Contents |
     | --- | --- | --- |
     | `application/vnd.opensuse.agama+json` | `/run/fdo/agama/profile.json` | generic Agama profile (product `SLES`, no registration) |
     | `application/vnd.fdo.nbd-media+json` | `/run/fdo/nbd-media.json` | `{"server": "…", "port": 10809, "export": "sles-16.1"}` |
     | `application/vnd.suse.registration+json` (optional) | `/run/fdo/registration.json` | `{"registrationCode": "…", "registrationEmail": "…", "registrationUrl": "…"}` |

   - validate the NBD config with `jq`. **Unknown keys are rejected:** a later version will carry TLS or dm-verity parameters, and a device that silently ignored them would install from unverified media.
   - `nbd-client -N <export> -readonly -systemd-mark <server> <port> /dev/nbd0` (netlink mode: the kernel owns the connection, so nothing has to survive switch_root), then check `/sys/block/nbd0/ro` = 1
   - if a registration payload came, check its keys and merge it into the profile's `.product` (`jq '.product += $reg'`, umask 077), then delete it
   - check that `/dev/nbd0` is ISO9660 with the pinned label, and wait for `/dev/disk/by-label/<label>` (→ `nbd0p2` on this hybrid ISO)
3. **Live root:** dmsquash-live mounts `LiveOS/squashfs.img` from the NBD-backed medium (`root=live:LABEL=…`, as on Leap). Without `rd.live.ram`, nothing is copied into RAM.
4. **Install:** `agama-autoinstall` reads `inst.auto=file:///run/fdo/agama/profile.json` (picked up as on Leap, no hand-off). It installs from `hd:/install?device=/dev/nbd0p2` and registers with SCC/RMT if the profile now has a code. Then it runs the same post scripts as Leap (host keys, `fdo` user, hardening, `restorecon`, kernel-arg cleanup) and powers off.

### Owner/server side

- **NBD server:** any NBD server that can export the ISO read-only. The harness uses `nbd-server`, with `readonly = true` and a `transactionlog`, which is how the bytes-read figures in TEST-SLES-UKI.md were measured.
- **FDO server:** `-bmo application/x-uefi-image:<uki>`, plus a `-payload` for each of the three payloads above. Today the registration payload is a static file. A licensing service would choose the code per device GUID at TO2 time (see TODO Phase 2).

### Leap (pmem) → SLES (NBD)

| Concern | openSUSE Leap 16.0 | SLES 16.1 |
| --- | --- | --- |
| ISO | 4.2 GiB offline | 12.7 GB Full (every SUSE Linux 16.1 product) |
| Media transport | streamed through FDO Payload into `/dev/pmem0` | **NBD**, read-only; the FDO payload is only the address |
| RAM | 16 GiB (4.2 GiB reserved by `memmap=`) | **1 GiB verified** |
| Bytes moved | the whole 4.2 GiB, before the install starts | ~1.3 GiB, on demand |
| Added to the initrd | `nd_pmem`, `nd_btt` (from `kernel-default` RPM) | `nbd-client` (from the `nbd` RPM; its libraries are already in the initrd) |
| Kernel args | `memmap=…!4G nokaslr …` | neither |
| Registration | n/a | separate payload, merged into `.product` |
| Media integrity | FDO channel (the bytes come from the Owner) | **gap until dm-verity** (TODO Phase 3): NBD is unauthenticated; label and type are checked, contents are not |

## Security Notes

- **Media integrity (open):** the NBD export is plain, unauthenticated TCP. The Owner authenticates the *address*, not the *blocks*. Phase 3 puts a dm-verity root hash in the NBD media config, so every block read is checked against a hash the Owner delivered over FDO. Phase 4 adds NBD TLS for confidentiality and access control.
- **Registration code** is a secret. It travels only inside the encrypted FDO channel, is written under umask 077 in `/run` (tmpfs), and the separate file is deleted after the merge. Agama logs it as `[FILTERED]`. Still to check: that no copy lands on the installed disk.
- **Failure behaviour:** an invalid code makes Agama refuse to install (nothing is written), but it then idles rather than powering off.
- **Live installer exposure** is the same as on Leap: random root password on the console, sshd and the Agama web UI while installing.

## Files

- `build-sles-installer-uki.sh`: builder (xorriso extraction, local or remote ISO; nbd-client from the ISO's RPM; append-only overlay)
- `test-sles-installer.sh`: end-to-end QEMU test (read-only `nbd-server` + transaction log, DI, FDO server, TO0, KVM, low RAM)
- `verify-installed-sles.sh`: boots the installed disk; strict-SSH checks with a known_hosts built only from `server.log`
- `config/sles-installer.env`: pinned ISO name, size, SHA-256, label, MIME types, UKI name
- `config/agama-profile-sles.json`: generic Agama profile (no registration)
- `config/nbd-media-test.json`: NBD media config for the QEMU harness
- `config/registration-example.json`: registration payload format
- `rootfs-sles/`: overlay (`etc/fdo/config.yaml`, `fdo-receive.service`, `fdo-receive.sh`)
- `tools/validate-agama-profile.py`: validates profiles against the Agama schemas from the live root
