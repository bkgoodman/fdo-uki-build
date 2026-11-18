# TODO: FDO SLES 16.1 (Agama) Installer UKI, ISO over NBD

[← SLES guide](README-SLES.md) · Test results: [TEST-SLES-UKI.md](TEST-SLES-UKI.md)

## Phase 0: Discovery

- [x] Media: SLES 16.1 Full (`SLES-16.1-Full-x86_64-GM.install.iso`, 12.7 GB, label `Install-SUSE-SLE-16.1-x86_64`); same kiwi/Agama layout as Leap 16
- [x] Size breakdown: `LiveOS/squashfs.img` 557 MiB; `/install` repo ~12.1 GB (all SUSE Linux 16.1 products) → NBD instead of pmem
- [x] Initrd already has `nbd.ko`, `jq` and `nbd-client`'s libraries (gnutls, libnl-3, libnl-genl-3); lacks `nbd-client` → take it from the ISO's `nbd-3.25` RPM
- [x] Agama 24 (16.1) profile schema: `product.registrationCode` / `registrationEmail` / `registrationUrl`, `user.sshPublicKey(s)`; product `SLES` (`products.d/sles_161.yaml`, `registration: true`)
- [ ] Get SUSE's published checksum for the GM ISO and compare with the recorded SHA-256 (`config/sles-installer.env`)

## Phase 1: Basic install over NBD (done 2026-11-19)

- [x] `build-sles-installer-uki.sh`: xorriso extraction (local or `host:/path`, no mount, no ISO copy), size/SHA-256/label checks, nbd-client from the RPM with a library check, append-only overlay
- [x] `fdo-receive.sh`: NBD media config (`application/vnd.fdo.nbd-media+json`) validated with jq (unknown keys rejected), `nbd-client -readonly -systemd-mark` (netlink), ro check, ISO type/label check
- [x] `test-sles-installer.sh`: read-only `nbd-server` export on loopback with a transaction log, KVM, low RAM by default
- [x] `verify-installed-sles.sh`: strict-SSH checks of the installed system (known_hosts only from `server.log`)
- [x] E2E in QEMU at 4 / 2 / 1.5 / 1 GiB RAM; ~10.8 % of the ISO read over NBD
- [x] Negative: unknown key in the NBD config → refused before connecting (emergency shell, no NBD session)
- [ ] More negatives: wrong export label (serve another ISO), NBD server down, non-read-only export (`/sys/block/nbd0/ro` check)
- [ ] NBD resilience: network blip / server restart mid-install (no `-persist` in netlink mode; default no timeout → I/O blocks rather than fails)
- [ ] `inst.finish=poweroff` vs. a failed install: Agama idles forever (see Phase 2 finding); have the harness time out and report

## Phase 2: Registration (licensing) as a separate payload

- [x] Separate `application/vnd.suse.registration+json` payload (`registrationCode`, optional `registrationEmail` / `registrationUrl`), merged into `.product` on the device; the profile stays generic and the builder rejects a profile that carries registration
- [x] Merge path verified with a dummy code: Agama got `Unknown Registration Code` from SCC and refused to install (nothing written to disk); the code shows as `[FILTERED]` in Agama's log
- [ ] Real SCC code (waiting for the key): registered install end to end; `SUSEConnect --status` = Registered
- [ ] RMT/SMT (`registrationUrl`) variant for disconnected sites
- [ ] Make sure the code does not land on the installed disk (Agama profile copy / logs under `/var/log/agama*`)
- [ ] **Owner-side licensing service:** the owner server picks/issues a code per device (GUID → code, from a pool or from an SCC/RMT API) and sends it only to that device in TO2, instead of a static `-payload` file. Design + go-fdo hook (per-device payload callback)
- [ ] Failure policy: on registration failure Agama idles; decide fail-closed (current) vs. install unregistered and register later

## Phase 3: dm-verity over NBD (deferred)

Goal: every block the device reads from the NBD export is rooted in a hash the Owner sends over the FDO channel, so the NBD server and network need not be trusted.

- [ ] Build side: `veritysetup format` over the ISO → hash tree (separate file or appended at a 4 KiB-aligned offset) + root hash; serve the hash tree as a second export or from the same export with `hash_offset`
- [ ] NBD media config v2: `verity: {root_hash, hash_export | hash_offset, data_blocks, hash_alg, salt}`; the device refuses media without it once required (unknown-key rejection already in place)
- [ ] Initrd: needs `veritysetup` (or dmsetup with a verity table) and `dm-verity.ko` — check the stock initrd, else take them from the ISO like `nbd-client`
- [ ] Point dmsquash-live at the verity device (`/dev/mapper/…`) instead of `/dev/nbd0` (label lookup / partition `p2` handling on a dm device)
- [ ] Owner signs or otherwise binds the root hash (it already arrives over the authenticated FDO channel; consider also a meta-tool signed manifest)
- [ ] Negative: flip one byte in the served ISO → I/O error at that block, install fails

## Phase 4: Transport hardening

- [ ] NBD TLS (`nbd-client -x -A/-F/-K`, nbd-server `certfile`/`keyfile`/`cacertfile`): credentials in the NBD media config (e.g. a per-device client cert or PSK delivered over FDO); confidentiality for the media and access control on the export
- [ ] Live installer exposure (same as Leap): the live system prints a random root password on the console and runs sshd + the Agama web UI. Consider `systemd.mask=sshd.service`, `inst.remote=0`, `live.password_hash`

## Backlog

- [ ] Bare-metal validation (backlogged 2026-11-19; VM first)
- [ ] Secure Boot: signed UKI; appended unsigned overlay and the extra `nbd-client` binary vs. lockdown
- [ ] Other products on the Full media (`SLES_SAP`, HA add-on via `product.addons`)
- [ ] Use `user.sshPublicKey` (available in 16.1) instead of writing `authorized_keys` in the post script
