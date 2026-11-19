# TODO: FDO SLES 16.1 (Agama) Installer UKI, ISO over NBD + dm-verity

[← SLES guide](README-SLES.md) · Test results: [TEST-SLES-UKI.md](TEST-SLES-UKI.md)

## Phase 0: Discovery

- [x] Media: SLES 16.1 Full (`SLES-16.1-Full-x86_64-GM.install.iso`, 12.7 GB, label `Install-SUSE-SLE-16.1-x86_64`); same kiwi/Agama layout as Leap 16
- [x] Size breakdown: `LiveOS/squashfs.img` 557 MiB; `/install` repo ~12.1 GB (all SUSE Linux 16.1 products) → NBD instead of pmem
- [x] Initrd already has `nbd.ko`, `jq` and `nbd-client`'s libraries (gnutls, libnl-3, libnl-genl-3); lacks `nbd-client` → take it from the ISO's `nbd-3.25` RPM
- [x] Agama 24 (16.1) profile schema: `product.registrationCode` / `registrationEmail` / `registrationUrl`, `user.sshPublicKey(s)`; product `SLES` (`products.d/sles_161.yaml`, `registration: true`)

## Phase 1: Basic install over NBD (done 2026-11-19)

- [x] `build-sles-installer-uki.sh`: xorriso extraction (local or `host:/path`, no mount, no ISO copy), size/SHA-256/label checks, nbd-client from the RPM with a library check, append-only overlay
- [x] `fdo-receive.sh`: NBD media config (`application/vnd.fdo.nbd-media+json`) validated with jq (unknown keys rejected), `nbd-client -readonly -systemd-mark` (netlink), ro check, ISO type/label check
- [x] `test-sles-installer.sh`: read-only `nbd-server` export on loopback with a transaction log, KVM, low RAM by default
- [x] `verify-installed-sles.sh`: strict-SSH checks of the installed system (known_hosts only from `server.log`)
- [x] E2E in QEMU at 4 / 2 / 1.5 / 1 GiB RAM; ~10.8 % of the ISO read over NBD
- [x] Negative: unknown key in the NBD config → refused before connecting (emergency shell, no NBD session)
- [ ] More negatives: wrong export label (serve another ISO), NBD server down mid-install (`-timeout 60` → I/O error → fdo-watch → retry: untested), non-read-only export
- [x] ~~Agama idles forever on a failed install~~ → `agama-autoinstall` ExecStopPost drop-in + install deadline → report + retry (Phase 3)

## Phase 2: Registration (licensing) as a separate payload

- [x] Separate `application/vnd.suse.registration+json` payload (`registrationCode`, optional `registrationEmail` / `registrationUrl`), merged into `.product` on the device; the profile stays generic and the builder rejects a profile that carries registration
- [x] Merge path verified with a dummy code: Agama got `Unknown Registration Code` from SCC and refused to install (nothing written to disk); the code shows as `[FILTERED]` in Agama's log
- [ ] Real SCC code (waiting for the key): registered install end to end; `SUSEConnect --status` = Registered
- [ ] RMT/SMT (`registrationUrl`) variant for disconnected sites
- [ ] Make sure the code does not land on the installed disk (Agama profile copy / logs under `/var/log/agama*`)
- [ ] **Owner-side licensing service:** the owner server picks/issues a code per device (GUID → code, from a pool or from an SCC/RMT API) and sends it only to that device in TO2, instead of a static `-payload` file. Design + go-fdo hook (per-device payload callback)
- [x] Failure policy: registration refused → report + retry (never give up; verified 2026-11-19, 3 attempts in 7 min). Open: whether an Owner would rather install unregistered and register later (a profile/licensing-service decision)
- [ ] Retry storm if SCC (or the code pool) fails for the whole fleet: every device retries every 1–2 min → Owner-side `fdo.defer` (TODO.md)

## Phase 3: dm-verity over NBD + never give up (done 2026-11-19)

- [x] `tools/make-verity.sh`: `veritysetup format --no-superblock` over the untouched ISO → hash tree (2nd read-only export) + NBD media config with all verity parameters; `veritysetup verify` self-check
- [x] 2 KiB data blocks for ISO media (isofs cannot mount a device with 4 KiB logical blocks)
- [x] `dm-verity.ko` + `reed_solomon.ko` from the ISO's kernel packages (dm-verity is in `kernel-default-extra`, `supported: no`: temporary `/run/modprobe.d` override, removed after loading)
- [x] Device: strict config check (unknown keys rejected, `REQUIRE_VERITY=1` baked in), sizes checked, `dmsetup` verity table, live root `root=live:/dev/mapper/fdo-media` (no label lookup), `nbd max_part=0`, Agama reads only the verity device
- [x] Never give up: `fdo-retry` (report → jittered delay → reboot) from every failure path: `fdo-receive.sh`, dracut `die` (`shutdown-emergency` hook), emergency units, `fdo-watch` (verity corruption / NBD errors / install deadline), `agama-autoinstall` failure
- [x] Harness: two exports with transaction logs, reports (`-payload-log-dir`), reboot loop, `TAMPER`, `MEDIA_JQ`, `HEAL`, `TEST_TIMEOUT`
- [x] Tests (TEST-SLES-UKI.md): positive at 1 GiB; squashfs / RPM / hash-tree tampering each detected, reported and **healed by fixing the server** (2 attempts); wrong root hash and missing verity loop with reports; unread corrupted block harmless
- [ ] Raise with SUSE: dm-verity is "unsupported" (kernel-default-extra) in SLES 16.1
- [ ] Root hash provenance: today the Owner computes it from its own ISO copy. Check that copy against SUSE's signed `CHECKSUMS.asc`/`.signature` in the tool, and/or have the content provider sign the root hash (go-fdo-meta-tool manifest)
- [ ] Last-resort watchdog: if verity I/O errors hit the retry machinery itself (bash/journalctl pages evicted and re-read from a corrupted block), nothing reboots. Arm a hardware/systemd watchdog (`RuntimeWatchdogSec`, i6300esb in QEMU) for the installer
- [ ] Retry counter across reboots (exponential backoff needs state: TPM NV / EFI variable), or leave pacing to the Owner via `fdo.defer`
- [ ] Stage 1 dead end when TO2 fails in fdo-uefi-rs (TODO.md)

## Phase 4: Transport hardening

- [ ] NBD TLS (`nbd-client -x -A/-F/-K`, nbd-server `certfile`/`keyfile`/`cacertfile`): credentials in the NBD media config (e.g. a per-device client cert or PSK delivered over FDO); confidentiality for the media and access control on the export
- [ ] Live installer exposure (same as Leap): the live system prints a random root password on the console and runs sshd + the Agama web UI. Consider `systemd.mask=sshd.service`, `inst.remote=0`, `live.password_hash`

## Backlog

- [ ] Bare-metal validation (backlogged 2026-11-19; VM first)
- [ ] Secure Boot: signed UKI; appended unsigned overlay and the extra `nbd-client` binary vs. lockdown
- [ ] Other products on the Full media (`SLES_SAP`, HA add-on via `product.addons`)
- [ ] Use `user.sshPublicKey` (available in 16.1) instead of writing `authorized_keys` in the post script
