#!/bin/bash
#
# Build a SUSE Linux Enterprise Server 16.1 (Agama) installer UKI with FDO onboarding.
#
# Like the openSUSE Leap build, but the 12.7 GB Full ISO is never put into RAM:
# the device receives a small NBD media config over FDO and attaches the ISO
# read-only over NBD, behind dm-verity (root hash in that config; hash tree from
# tools/make-verity.sh as a second export). So there is no memmap= / pmem; the
# overlay adds nbd-client (from the ISO's nbd RPM) and dm-verity.ko (from its
# kernel-default RPM), plus the report/retry machinery (never give up).
#
# The ISO only has to be readable by xorriso, locally or on another host
# (SLES_ISO=host:/path): just the kernel, initrd, grub.cfg, LiveOS/.info and the
# nbd RPM are extracted.

set -euo pipefail

REPO_DIR=$(cd "$(dirname "$0")" && pwd)
source "$REPO_DIR/config/sles-installer.env"

BUILD_DIR="$REPO_DIR/build-sles"
UKI_OUTPUT="$REPO_DIR/firmware/$INSTALLER_UKI_NAME"
PROFILE="$REPO_DIR/$SLES_PROFILE"
ENDPOINT_REPO="${ENDPOINT_REPO:-$REPO_DIR/../go-fdo-endpoint}"
ENDPOINT_BIN="${ENDPOINT_BIN:-}"
EFI_STUB="${EFI_STUB:-/usr/lib/systemd/boot/efi/linuxx64.efi.stub}"

EXTRACT_DIR="$BUILD_DIR/iso"
INSPECT_DIR="$BUILD_DIR/inspect"
OVERLAY_DIR="$BUILD_DIR/overlay"
RPM_DIR="$BUILD_DIR/nbd-rpm"
KMOD_DIR="$BUILD_DIR/kernel-modules"
ORIGINAL_INITRD="$EXTRACT_DIR/initrd"
OVERLAY_CPIO="$BUILD_DIR/overlay.cpio.gz"
MODIFIED_INITRD="$BUILD_DIR/initrd.fdo"
KERNEL="$EXTRACT_DIR/linux"
CMDLINE_FILE="$BUILD_DIR/cmdline"
MEDIA_DEV_PATH=/dev/mapper/fdo-media
OSREL_FILE="$BUILD_DIR/os-release"

# Must be in the initrd already (loadable or built in).
REQUIRED_MODULES="nbd isofs squashfs overlay loop tpm_tis tpm_crb virtio_net"
# Must be in the initrd already: nbd-client's shared libraries, and jq (fdo-receive.sh).
REQUIRED_FILES="usr/bin/jq usr/sbin/blkid usr/sbin/dmsetup usr/bin/journalctl usr/bin/timeout usr/lib/systemd/system/emergency.service usr/lib/systemd/system/dracut-emergency.service"
# Added from the ISO's kernel-default package if the initrd lacks them (plus
# their missing dependencies).
EXTRA_MODULES="dm-verity"

# Write an RPM's (still compressed) cpio payload to stdout. Avoids needing rpm2cpio.
rpm_payload_raw()
{
    python3 - "$1" <<'PY'
import struct, sys
data = open(sys.argv[1], "rb").read()
if data[:4] != b"\xed\xab\xee\xdb":
    sys.exit("not an RPM: " + sys.argv[1])
off = 96
for i in range(2):  # signature header (8-byte padded), then main header
    if data[off:off + 3] != b"\x8e\xad\xe8":
        sys.exit("bad RPM header magic")
    nindex, hsize = struct.unpack(">II", data[off + 8:off + 16])
    off += 16 + nindex * 16 + hsize
    if i == 0:
        off = (off + 7) & ~7
sys.stdout.buffer.write(data[off:])
PY
}

decompressor_for()
{
    case "$(od -An -tx1 -N6 "$1" | tr -d ' \n')" in
        fd377a585a00) echo "xz -dc" ;;
        28b52ffd*) echo "zstd -dc" ;;
        1f8b*) echo "gzip -dc" ;;
        425a68*) echo "bzip2 -dc" ;;
        *) return 1 ;;
    esac
}

# Run a command on the host that has the ISO (local if SLES_ISO has no host: prefix).
case "$SLES_ISO" in
    "") echo "ERROR: set SLES_ISO=/path/to/$SLES_ISO_NAME or host:/path/to/$SLES_ISO_NAME" >&2; exit 1 ;;
    /*|./*) ISO_HOST=""; ISO_PATH=$SLES_ISO ;;
    *:*) ISO_HOST=${SLES_ISO%%:*}; ISO_PATH=${SLES_ISO#*:} ;;
    *) ISO_HOST=""; ISO_PATH=$SLES_ISO ;;
esac
on_iso_host()
{
    if [ -n "$ISO_HOST" ]; then
        ssh "$ISO_HOST" "$(printf '%q ' "$@")"
    else
        "$@"
    fi
}

echo "=== FDO SLES Installer UKI Build ==="

if [ -z "$ENDPOINT_BIN" ] && [ -z "${GO_ROOT:-}" ]; then
    GO_BIN=$(command -v go 2>/dev/null || true)
    if [ -n "$GO_BIN" ]; then
        GO_ROOT=$("$GO_BIN" env GOROOT)
    else
        echo "ERROR: Go not found. Set GO_ROOT, add go to PATH, or set ENDPOINT_BIN." >&2
        exit 1
    fi
fi
for tool in cpio gzip xz bzip2 zstd python3 objcopy objdump readelf; do
    command -v "$tool" >/dev/null || { echo "ERROR: missing required tool: $tool" >&2; exit 1; }
done
on_iso_host sh -c 'command -v xorriso >/dev/null && command -v sha256sum >/dev/null' || \
    { echo "ERROR: xorriso and sha256sum are required on ${ISO_HOST:-the build host}" >&2; exit 1; }
[ -f "$EFI_STUB" ] || { echo "ERROR: EFI stub not found: $EFI_STUB" >&2; exit 1; }
python3 -m json.tool "$PROFILE" >/dev/null || { echo "ERROR: not valid JSON: $PROFILE" >&2; exit 1; }
python3 - "$PROFILE" <<'PY' || { echo "ERROR: profile must name product SLES and carry no registration (that is a separate payload)" >&2; exit 1; }
import json, sys
p = json.load(open(sys.argv[1]))["product"]
sys.exit(0 if p.get("id") == "SLES" and not any(k.startswith("registration") for k in p) else 1)
PY

mkdir -p "$REPO_DIR/firmware"
rm -rf "$BUILD_DIR"
mkdir -p "$EXTRACT_DIR" "$INSPECT_DIR" "$OVERLAY_DIR" "$RPM_DIR" "$KMOD_DIR"
case "$REQUIRE_VERITY" in 0|1) ;; *) echo "ERROR: REQUIRE_VERITY must be 0 or 1" >&2; exit 1 ;; esac
for n in RETRY_DELAY RETRY_JITTER INSTALL_DEADLINE; do
    [[ "${!n}" =~ ^[0-9]+$ ]] || { echo "ERROR: $n must be a number of seconds" >&2; exit 1; }
done

echo "=== Step 1: Verify ISO (${ISO_HOST:+$ISO_HOST:}$ISO_PATH) ==="
actual_size=$(on_iso_host stat -c %s "$ISO_PATH")
[ "$actual_size" -eq "$SLES_ISO_SIZE" ] || { echo "ISO size mismatch: expected $SLES_ISO_SIZE, got $actual_size" >&2; exit 1; }
if [ "${SKIP_ISO_SHA256:-0}" = 1 ]; then
    echo "  SHA-256 check skipped (SKIP_ISO_SHA256=1)"
else
    echo "  SHA-256 (12.7 GB, takes a while)..."
    actual_sha=$(on_iso_host sha256sum "$ISO_PATH" | awk '{print $1}')
    [ "$actual_sha" = "$SLES_ISO_SHA256" ] || { echo "ISO SHA-256 mismatch: $actual_sha" >&2; exit 1; }
    echo "  SHA-256 OK"
fi
iso_label=$(on_iso_host xorriso -indev "$ISO_PATH" -pvd_info 2>/dev/null | sed -n 's/^Volume Id *: *//p')
[ "$iso_label" = "$SLES_ISO_LABEL" ] || { echo "ISO label mismatch: expected $SLES_ISO_LABEL, got '$iso_label'" >&2; exit 1; }
echo "  size $actual_size, label $iso_label"

echo "=== Step 2: Extract kernel, initramfs, nbd and kernel-default RPMs ==="
iso_ls()
{
    on_iso_host xorriso -indev "$ISO_PATH" -ls "$@" 2>/dev/null | tr -d "'"
}
for d in /LiveOS/squashfs.img /install/repodata /install/media.1 /boot/x86_64/loader/linux /boot/x86_64/loader/initrd; do
    [ -n "$(iso_ls "$d")" ] || { echo "ERROR: ISO lacks $d (not an offline Agama installer?)" >&2; exit 1; }
done
NBD_RPM=$(iso_ls '/install/x86_64/nbd-[0-9]*.x86_64.rpm' | grep '\.rpm$' | sed -n 1p)
[ -n "$NBD_RPM" ] || { echo "ERROR: no nbd RPM in /install/x86_64" >&2; exit 1; }
# dm-verity is in kernel-default-extra (SUSE's "unsupported" modules), its
# dependencies may be in kernel-default.
KERNEL_RPM=$(iso_ls '/install/x86_64/kernel-default-[0-9]*.x86_64.rpm' | grep '\.rpm$' | sed -n 1p)
[ -n "$KERNEL_RPM" ] || { echo "ERROR: no kernel-default RPM in /install/x86_64" >&2; exit 1; }
KERNEL_EXTRA_RPM=/install/x86_64/kernel-default-extra-${KERNEL_RPM#/install/x86_64/kernel-default-}
[ -n "$(iso_ls "$KERNEL_EXTRA_RPM")" ] || { echo "ERROR: $KERNEL_EXTRA_RPM not on the ISO" >&2; exit 1; }
members=(/boot/x86_64/loader/linux /boot/x86_64/loader/initrd /boot/grub2/grub.cfg /LiveOS/.info "$NBD_RPM" "$KERNEL_RPM" "$KERNEL_EXTRA_RPM")
# Local name of an extracted member (no leading dot, so a plain * glob copies it).
member_name() { local b; b=$(basename "$1"); echo "${b#.}"; }
if [ -n "$ISO_HOST" ]; then
    remote_tmp=$(ssh "$ISO_HOST" mktemp -d)
    trap 'ssh "$ISO_HOST" rm -rf "$remote_tmp"' EXIT
    args=()
    for m in "${members[@]}"; do args+=(-extract "$m" "$remote_tmp/$(member_name "$m")"); done
    on_iso_host xorriso -osirrox on -indev "$ISO_PATH" "${args[@]}" >/dev/null 2>&1
    scp -q "$ISO_HOST:$remote_tmp/*" "$EXTRACT_DIR/"
else
    args=()
    for m in "${members[@]}"; do args+=(-extract "$m" "$EXTRACT_DIR/$(member_name "$m")"); done
    xorriso -osirrox on -indev "$ISO_PATH" "${args[@]}" >/dev/null 2>&1
fi
chmod u+w "$EXTRACT_DIR"/*
for m in "${members[@]}"; do
    [ -s "$EXTRACT_DIR/$(member_name "$m")" ] || { echo "ERROR: extraction failed: $m" >&2; exit 1; }
done
echo "  nbd package: $(basename "$NBD_RPM"); kernel packages: $(basename "$KERNEL_RPM"), $(basename "$KERNEL_EXTRA_RPM")"

echo "=== Step 3: Inspect initramfs (read-only) ==="
inspect_patterns=(
    'usr/lib/os-release'
    'usr/lib/initrd-release'
    'etc/cmdline.d/10-liveroot.conf'
    'usr/lib/modules/*/modules.dep'
    'usr/lib/modules/*/modules.builtin'
    'usr/lib/systemd/system/nm-wait-online-initrd.service'
    'usr/lib/systemd/system/dracut-initqueue.service'
    'var/lib/dracut/hooks/cmdline/99-agama-cmdline-conf.sh'
)
dec=$(decompressor_for "$ORIGINAL_INITRD") || { echo "ERROR: unknown initramfs compression" >&2; exit 1; }
# shellcheck disable=SC2086
$dec "$ORIGINAL_INITRD" | cpio -t --quiet > "$BUILD_DIR/initrd.list"
# shellcheck disable=SC2086
(cd "$INSPECT_DIR" && $dec "$ORIGINAL_INITRD" | cpio -idm --quiet "${inspect_patterns[@]}")

for f in usr/lib/os-release usr/lib/initrd-release etc/cmdline.d/10-liveroot.conf \
         usr/lib/systemd/system/nm-wait-online-initrd.service usr/lib/systemd/system/dracut-initqueue.service \
         var/lib/dracut/hooks/cmdline/99-agama-cmdline-conf.sh; do
    [ -e "$INSPECT_DIR/$f" ] || { echo "ERROR: initramfs is missing expected file: $f" >&2; exit 1; }
done
grep -qx 'Before=dracut-initqueue.service' "$INSPECT_DIR/usr/lib/systemd/system/nm-wait-online-initrd.service" || \
    { echo "ERROR: nm-wait-online-initrd.service is no longer ordered before dracut-initqueue" >&2; exit 1; }
grep -qx "root=live:LABEL=$SLES_ISO_LABEL" "$INSPECT_DIR/etc/cmdline.d/10-liveroot.conf" || \
    { echo "ERROR: initrd live root is not LABEL=$SLES_ISO_LABEL" >&2; exit 1; }
grep -q 'agama\* | live\* | inst\*' "$INSPECT_DIR/var/lib/dracut/hooks/cmdline/99-agama-cmdline-conf.sh" || \
    { echo "ERROR: Agama dracut hook no longer forwards inst.* options" >&2; exit 1; }

kernel_versions=$(ls "$INSPECT_DIR/usr/lib/modules")
[ "$(echo "$kernel_versions" | grep -c .)" -eq 1 ] || { echo "ERROR: expected one kernel in initramfs: $kernel_versions" >&2; exit 1; }
KVER=$kernel_versions
if ! file -b "$KERNEL" | grep -q "version $KVER "; then
    echo "ERROR: kernel image does not match initramfs kernel $KVER" >&2
    exit 1
fi
moddir="$INSPECT_DIR/usr/lib/modules/$KVER"
for m in $REQUIRED_MODULES; do
    pat="/${m//_/[_-]}\\.ko"
    grep -qE "$pat" "$moddir/modules.dep" || grep -qE "$pat" "$moddir/modules.builtin" || \
        { echo "ERROR: initramfs lacks required kernel module: $m" >&2; exit 1; }
    echo "  module $m: present"
done
for f in $REQUIRED_FILES; do
    grep -qx "$f" "$BUILD_DIR/initrd.list" || { echo "ERROR: initramfs lacks $f" >&2; exit 1; }
done
cp "$INSPECT_DIR/usr/lib/os-release" "$OSREL_FILE"
echo "  Kernel: $KVER"
echo "  OS: $(sed -n 's/^PRETTY_NAME=//p' "$OSREL_FILE")"

echo "=== Step 4: Stage FDO overlay ==="
cp -a "$REPO_DIR/rootfs-sles/." "$OVERLAY_DIR/"
install -D -m 0755 "$REPO_DIR/rootfs-installer/scripts/generate-ssh-host-keys.sh" \
    "$OVERLAY_DIR/usr/libexec/fdo/generate-ssh-host-keys.sh"
install -m 0755 "$REPO_DIR/rootfs-installer/usr/local/bin/fdo-add-authorized-key" "$OVERLAY_DIR/usr/libexec/fdo/fdo-add-authorized-key"

# nbd-client from the ISO's own (SUSE-built) nbd package; its libraries must
# already be in the initrd, since we add nothing else.
payload="$BUILD_DIR/nbd.payload"
rpm_payload_raw "$EXTRACT_DIR/$(basename "$NBD_RPM")" > "$payload"
pdec=$(decompressor_for "$payload") || { echo "ERROR: unknown RPM payload compression" >&2; exit 1; }
# shellcheck disable=SC2086
(cd "$RPM_DIR" && $pdec "$payload" | cpio -idm --quiet ./usr/sbin/nbd-client)
rm -f "$payload"
[ -f "$RPM_DIR/usr/sbin/nbd-client" ] || { echo "ERROR: nbd-client not in $(basename "$NBD_RPM")" >&2; exit 1; }
for lib in $(readelf -d "$RPM_DIR/usr/sbin/nbd-client" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p'); do
    grep -qE "^usr/lib64/$lib\$" "$BUILD_DIR/initrd.list" || { echo "ERROR: initramfs lacks $lib (needed by nbd-client)" >&2; exit 1; }
    echo "  nbd-client needs $lib: present"
done
install -D -m 0755 "$RPM_DIR/usr/sbin/nbd-client" "$OVERLAY_DIR/usr/lib/fdo/bin/nbd-client"

# dm-verity (and whatever it depends on that the initrd lacks) from the ISO's
# own, SUSE-signed kernel-default package for exactly this kernel.
case "$(basename "$KERNEL_RPM")" in
    kernel-default-"${KVER%-default}".*) ;;
    *) echo "ERROR: $(basename "$KERNEL_RPM") does not match initrd kernel $KVER" >&2; exit 1 ;;
esac
for rpm in "$KERNEL_RPM" "$KERNEL_EXTRA_RPM"; do
    payload="$BUILD_DIR/kernel.payload"
    rpm_payload_raw "$EXTRACT_DIR/$(basename "$rpm")" > "$payload"
    pdec=$(decompressor_for "$payload") || { echo "ERROR: unknown kernel RPM payload compression" >&2; exit 1; }
    # shellcheck disable=SC2086
    (cd "$KMOD_DIR" && $pdec "$payload" | cpio -idm --quiet "./usr/lib/modules/$KVER/kernel/*.ko*")
    rm -f "$payload" "$EXTRACT_DIR/$(basename "$rpm")"
done
in_initrd()
{
    local pat="/${1//[_-]/[_-]}\\.ko"
    grep -qE "$pat" "$moddir/modules.dep" || grep -qE "$pat" "$moddir/modules.builtin"
}
mkdir -p "$OVERLAY_DIR/usr/lib/fdo/modules"
load_order=()
add_module()
{
    local m=$1 src dep dst
    for dst in "${load_order[@]}"; do [ "$dst" = "$m" ] && return; done
    # Dependencies already in the initrd are loaded by modprobe, but still in order.
    in_initrd "$m" && { echo "  module $m: in initrd"; load_order+=("$m"); return; }
    src=$(find "$KMOD_DIR" -name "$m.ko*" -o -name "${m//-/_}.ko*" -o -name "${m//_/-}.ko*" | sed -n 1p)
    [ -n "$src" ] || { echo "ERROR: module $m not in the kernel-default(-extra) packages" >&2; exit 1; }
    dst="$OVERLAY_DIR/usr/lib/fdo/modules/$m.ko"
    case "$src" in
        *.zst) zstd -dqc "$src" > "$dst" ;;
        *.xz) xz -dc "$src" > "$dst" ;;
        *.ko) cp "$src" "$dst" ;;
    esac
    chmod 0644 "$dst"
    [ "$(modinfo -F vermagic "$dst" | awk '{print $1}')" = "$KVER" ] || { echo "ERROR: $m vermagic mismatch" >&2; exit 1; }
    for dep in $(modinfo -F depends "$dst" | tr ',' ' '); do
        add_module "$dep"
    done
    load_order+=("$m")
    echo "  added usr/lib/fdo/modules/$m.ko (vermagic $KVER, depends: $(modinfo -F depends "$dst"), supported: $(modinfo -F supported "$dst"), signer: $(modinfo -F signer "$dst"))"
}
for m in $EXTRA_MODULES; do add_module "$m"; done
printf '%s\n' "${load_order[@]}" > "$OVERLAY_DIR/usr/lib/fdo/modules/load-order"
rm -rf "$KMOD_DIR"

# Back channel (report mode) helper shared with the Ubuntu path.
install -D -m 0755 "$REPO_DIR/rootfs-installer/usr/local/bin/fdo-report" "$OVERLAY_DIR/usr/local/bin/fdo-report"

mkdir -p "$OVERLAY_DIR/usr/local/bin"
if [ -n "$ENDPOINT_BIN" ]; then
    install -m 0755 "$ENDPOINT_BIN" "$OVERLAY_DIR/usr/local/bin/fdo-endpoint"
else
    (
        cd "$ENDPOINT_REPO"
        CGO_ENABLED=0 GOROOT="$GO_ROOT" GOPATH="${GOPATH:-/tmp/gopath}" "$GO_ROOT/bin/go" build -tags=tpm \
            -o "$OVERLAY_DIR/usr/local/bin/fdo-endpoint" .
    )
fi
sed -i -e "s|@SLES_ISO_LABEL@|$SLES_ISO_LABEL|g" -e "s|@REQUIRE_VERITY@|$REQUIRE_VERITY|g" \
    -e "s|@RETRY_DELAY@|$RETRY_DELAY|g" -e "s|@RETRY_JITTER@|$RETRY_JITTER|g" -e "s|@INSTALL_DEADLINE@|$INSTALL_DEADLINE|g" \
    "$OVERLAY_DIR"/usr/libexec/fdo/*
mkdir -p "$OVERLAY_DIR/usr/lib/systemd/system/initrd.target.wants"
ln -sf ../fdo-receive.service "$OVERLAY_DIR/usr/lib/systemd/system/initrd.target.wants/fdo-receive.service"
chmod 0755 "$OVERLAY_DIR"/usr/libexec/fdo/* "$OVERLAY_DIR/usr/local/bin/fdo-endpoint"
find "$OVERLAY_DIR/usr/lib/systemd" "$OVERLAY_DIR/usr/share/fdo" "$OVERLAY_DIR/etc" -type f -exec chmod 0644 {} +
chmod 0755 "$OVERLAY_DIR"/var/lib/dracut/hooks/*/*.sh
# usr/lib/dracut/hooks is a symlink to var/lib/dracut/hooks in this initrd;
# the overlay must only use the real path (an entry would replace the symlink).
[ ! -e "$OVERLAY_DIR/usr/lib/dracut" ] || { echo "ERROR: overlay must not contain usr/lib/dracut" >&2; exit 1; }
grep -qx 'var/lib/dracut/hooks' "$BUILD_DIR/initrd.list" || { echo "ERROR: initrd has no var/lib/dracut/hooks" >&2; exit 1; }
find "$OVERLAY_DIR" -type d -exec chmod 0755 {} +

# The initramfs is usrmerged: bin, sbin, lib, lib64 are symlinks into /usr.
# An appended cpio entry for any of them would replace the symlink.
for p in bin sbin lib lib64; do
    if [ -e "$OVERLAY_DIR/$p" ] || [ -L "$OVERLAY_DIR/$p" ]; then
        echo "ERROR: overlay must not contain top-level /$p (usrmerge symlink)" >&2
        exit 1
    fi
done
if grep -rlE '@[A-Z_]+@' "$OVERLAY_DIR/usr/libexec/fdo"; then
    echo "ERROR: placeholder not substituted (files above)" >&2
    exit 1
fi

echo "=== Step 5: Append overlay to initramfs ==="
(
    cd "$OVERLAY_DIR"
    find . -mindepth 1 -print0 | LC_ALL=C sort -z | cpio --null -o -H newc -R 0:0 --quiet
) | gzip -9 > "$OVERLAY_CPIO"
cp "$ORIGINAL_INITRD" "$MODIFIED_INITRD"
# Concatenated initramfs members must start on a 4-byte boundary.
orig_size=$(stat -c %s "$MODIFIED_INITRD")
pad=$(( (4 - orig_size % 4) % 4 ))
if [ "$pad" -ne 0 ]; then
    truncate -s $((orig_size + pad)) "$MODIFIED_INITRD"
fi
cat "$OVERLAY_CPIO" >> "$MODIFIED_INITRD"
overlay_offset=$((orig_size + pad))

# Self-check: original bytes preserved, overlay readable at its offset.
cmp -n "$orig_size" "$ORIGINAL_INITRD" "$MODIFIED_INITRD"
tail -c +$((overlay_offset + 1)) "$MODIFIED_INITRD" | gzip -dc | cpio -t --quiet > "$BUILD_DIR/overlay.list"
if grep -qE '^(bin|sbin|lib|lib64)$' "$BUILD_DIR/overlay.list"; then
    echo "ERROR: appended archive contains a usrmerge symlink path" >&2
    exit 1
fi
echo "  Appended overlay at offset $overlay_offset:"
sed 's/^/    /' "$BUILD_DIR/overlay.list"

echo "=== Step 6: Kernel command line ==="
# No memmap=/pmem: the ISO is attached over NBD. rd.live.ram must stay unset,
# or dmsquash-live would copy the live image into RAM. The live root is the
# verity device, never a label lookup (the raw NBD disk carries the same label);
# the overlay's etc/cmdline.d/10-liveroot.conf says the same.
printf '%s' "root=live:$MEDIA_DEV_PATH rd.live.image rd.shell=0 inst.auto=file:///run/fdo/agama/profile.json inst.finish=poweroff inst.self_update=0 systemd.unit=multi-user.target ip=dhcp rd.neednet=1 console=tty0 console=ttyS0" > "$CMDLINE_FILE"

echo "=== Step 7: Build UKI ==="
linux_vma=$((0x2000000))
linux_size=$(stat -c %s "$KERNEL")
initrd_vma=$((((linux_vma + linux_size + 0xfffff) / 0x100000) * 0x100000))
printf -v linux_vma_hex '0x%x' "$linux_vma"
printf -v initrd_vma_hex '0x%x' "$initrd_vma"

cp "$EFI_STUB" "$UKI_OUTPUT"
objcopy \
    --add-section .osrel="$OSREL_FILE" --change-section-vma .osrel=0x20000 --set-section-flags .osrel=contents,alloc,load,readonly,data \
    --add-section .cmdline="$CMDLINE_FILE" --change-section-vma .cmdline=0x30000 --set-section-flags .cmdline=contents,alloc,load,readonly,data \
    --add-section .linux="$KERNEL" --change-section-vma .linux="$linux_vma_hex" --set-section-flags .linux=contents,alloc,load,readonly,code \
    --add-section .initrd="$MODIFIED_INITRD" --change-section-vma .initrd="$initrd_vma_hex" --set-section-flags .initrd=contents,alloc,load,readonly,data \
    "$UKI_OUTPUT"

objdump -h "$UKI_OUTPUT" | grep -E 'osrel|cmdline|linux|initrd'
sha256sum "$KERNEL" "$ORIGINAL_INITRD" "$MODIFIED_INITRD" "$UKI_OUTPUT" "$PROFILE" | tee "$BUILD_DIR/SHA256SUMS"
echo "Command line: $(cat "$CMDLINE_FILE")"
ls -lh "$KERNEL" "$ORIGINAL_INITRD" "$MODIFIED_INITRD" "$UKI_OUTPUT"

if [ "${DEPLOY:-0}" = "1" ] && [ -n "${DEPLOY_HOST:-}" ]; then
    # The ISO is not copied: it stays where it is and is exported over NBD. The
    # NBD media config and hash tree are Owner artifacts (tools/make-verity.sh).
    echo "=== Deploying to $DEPLOY_HOST ==="
    ssh "$DEPLOY_HOST" "mkdir -p '$DEPLOY_FIRMWARE_DIR'"
    scp "$UKI_OUTPUT" "$DEPLOY_HOST:$DEPLOY_FIRMWARE_DIR/$INSTALLER_UKI_NAME"
    scp "$PROFILE" "$DEPLOY_HOST:$DEPLOY_FIRMWARE_DIR/$(basename "$PROFILE")"
    scp "$REPO_DIR/tools/make-verity.sh" "$DEPLOY_HOST:$DEPLOY_FIRMWARE_DIR/make-verity.sh"
fi
