#!/usr/bin/bash
#
# FDO onboarding inside the SLES 16.1 (Agama live, dracut/systemd) initramfs.
#
# Runs as fdo-receive.service: after NetworkManager-in-initrd is online and
# before dracut-initqueue.service, i.e. before dmsquash-live mounts the live
# medium (root=live:/dev/mapper/fdo-media).
#
# Unlike openSUSE Leap, the 12.7 GB Full ISO is NOT streamed into RAM: the
# Owner sends a small NBD media config over FDO, and the ISO is attached
# read-only over NBD. With dm-verity (required unless the UKI was built with
# REQUIRE_VERITY=0) every block read is checked against the root hash in that
# Owner-delivered config; the hash tree is a second NBD export. The ISO itself
# is never modified.
#
# Never give up: every failure is reported to the Owner (back channel) and the
# device reboots into onboarding again (fdo-retry). No emergency shell.
#
# Note: the installer initrd has no head/wc/touch/date/mktemp; avoid them here.

ISO_LABEL="@SLES_ISO_LABEL@"
REQUIRE_VERITY="@REQUIRE_VERITY@"
FDO_DIR=/run/fdo
PROFILE=$FDO_DIR/agama/profile.json
NBD_CONF=$FDO_DIR/nbd-media.json
REGISTRATION=$FDO_DIR/registration.json
DATA_DEV=/dev/nbd0
HASH_DEV=/dev/nbd1
MEDIA_NAME=fdo-media
MEDIA_DEV=/dev/mapper/$MEDIA_NAME
EXTRA_BIN=/usr/lib/fdo/bin
EXTRA_MODULES=/usr/lib/fdo/modules
NBD_TIMEOUT=60

diag()
{
    echo "FDO-DIAG: $*" >&2
}

fail()
{
    echo "FDO installer error: $*" >&2
    exec /usr/bin/bash "$FDO_DIR/fdo-retry" onboarding "$*"
}

diag "fdo-receive starting (require verity: $REQUIRE_VERITY)"

# Stage the back channel and retry machinery first, so even an early failure
# can be reported. /run survives switch_root; units under /run/systemd/system
# are picked up by the live system's systemd (the ISO stays unmodified).
mkdir -p "$FDO_DIR" "$FDO_DIR/agama" /tmp/fdo_payloads
cp /usr/local/bin/fdo-endpoint /usr/local/bin/fdo-report /etc/fdo/config.yaml \
    /usr/libexec/fdo/fdo-retry /usr/libexec/fdo/fdo-watch /usr/libexec/fdo/fdo-agama-exit "$FDO_DIR/"
chmod 0755 "$FDO_DIR"/fdo-endpoint "$FDO_DIR"/fdo-report "$FDO_DIR"/fdo-retry "$FDO_DIR"/fdo-watch "$FDO_DIR"/fdo-agama-exit
mkdir -p /run/systemd/system/multi-user.target.wants /run/systemd/system/agama-autoinstall.service.d
cp /usr/share/fdo/live-units/fdo-watch.service /run/systemd/system/
ln -sf ../fdo-watch.service /run/systemd/system/multi-user.target.wants/fdo-watch.service
cp /usr/share/fdo/live-units/agama-autoinstall-fdo.conf /run/systemd/system/agama-autoinstall.service.d/fdo.conf

# max_part=0: no partition devices on the unverified NBD disk, so nothing can
# find (and mount) the ISO by label there; only the verity device is used.
diag "loading nbd/isofs/dm modules"
modprobe nbd max_part=0 2>/dev/null || true
[ "$(cat /sys/module/nbd/parameters/max_part 2>/dev/null)" = 0 ] || fail "nbd max_part is not 0"
modprobe isofs 2>/dev/null || true
modprobe dm_mod 2>/dev/null || true
# dm-verity is not in the stock initrd; the build adds it (and any missing
# dependencies, in load order) from the ISO's own kernel packages. SLES 16.1
# ships dm-verity in kernel-default-extra, flagged "supported: no", and SUSE's
# kmod refuses unsupported modules by default. Allow it for these modules only,
# in this installer initrd only (it taints the installer kernel, not the
# installed system).
# (kmod reads /run/modprobe.d too; the override is removed again right after,
# so nothing else, now or in the live system, can load unsupported modules.)
if ! modprobe dm_verity 2>/dev/null; then
    mkdir -p /run/modprobe.d
    echo "allow_unsupported_modules 1" > /run/modprobe.d/99-fdo-dm-verity.conf
    while read -r m; do
        [ -d "/sys/module/${m//-/_}" ] && continue
        modprobe "$m" 2>/dev/null && continue
        insmod "$EXTRA_MODULES/$m.ko" 2>&1 || diag "insmod $m failed"
    done < "$EXTRA_MODULES/load-order"
    rm -f /run/modprobe.d/99-fdo-dm-verity.conf
fi
[ -d /sys/module/dm_verity ] || [ "$REQUIRE_VERITY" != 1 ] || fail "dm-verity module could not be loaded"
diag "dm-verity loaded: $([ -d /sys/module/dm_verity ] && echo yes || echo no); kernel taint: $(cat /proc/sys/kernel/tainted), unsupported: $(cat /proc/sys/kernel/unsupported 2>/dev/null || echo n/a)"
udevadm settle --timeout=30 2>/dev/null || true

diag "NICs:"
for iface in /sys/class/net/*; do
    name=$(basename "$iface")
    [ "$name" = lo ] && continue
    diag "  $name carrier=$(cat "$iface/carrier" 2>/dev/null || echo "?")"
done
diag "IP addresses:"
ip -4 -o addr show scope global >&2 2>/dev/null || true

diag "waiting for /dev/tpmrm0 and $DATA_DEV"
tries=0
while { [ ! -e /dev/tpmrm0 ] || [ ! -e "$DATA_DEV" ]; } && [ "$tries" -lt 30 ]; do
    sleep 1
    tries=$((tries + 1))
done
diag "wait done (tries=$tries)"
[ -e /dev/tpmrm0 ] || fail "/dev/tpmrm0 is unavailable"
[ -e "$DATA_DEV" ] || fail "$DATA_DEV is unavailable (is nbd loaded?)"

# SSH host keys are generated here so fdo-endpoint can send the public halves to
# the owner via the fdo.credentials FSIM; the Agama profile copies them to the target.
if [ -x /usr/libexec/fdo/generate-ssh-host-keys.sh ]; then
    /usr/libexec/fdo/generate-ssh-host-keys.sh || fail "SSH host key generation failed"
fi

# Device IP (convenience, non-security-relevant) conveyed via fdo.credentials.
ip -4 -o addr show scope global 2>/dev/null | awk 'NR==1 {split($4, a, "/"); print a[1]}' > "$FDO_DIR/device-ip.txt"
echo "FDO installer: device IP address: $(cat "$FDO_DIR/device-ip.txt")"

# The registration file holds a secret; keep everything FDO writes private.
umask 077

# Server address comes from the RvInfo in the TPM credential written during DI.
echo "FDO installer: starting TO2 (server address from TPM credential)"
# -rv-cache: later reports (fdo-report) go straight to the onboarding service that worked here.
/usr/local/bin/fdo-endpoint -config /etc/fdo/config.yaml -rv-cache "$FDO_DIR/rv-cache"
status=$?
[ "$status" -eq 0 ] || fail "endpoint exited with status $status"
sh "$FDO_DIR/fdo-report" status verifying "Attaching install media (NBD + dm-verity)"

[ -s "$PROFILE" ] || fail "Agama profile was not received"
[ -s "$NBD_CONF" ] || fail "NBD media config was not received"

# Keys and packages from the Owner are applied by the UKI's own Agama post script
# (fdo-uki-post, chroot: false); /run/fdo survives switch_root. It is put first in scripts.post, so it runs
# before the operator's scripts (e.g. an "install complete" report), which it leaves
# the operator's scripts untouched.
cp /usr/libexec/fdo/fdo-uki-post /usr/libexec/fdo/fdo-add-authorized-key "$FDO_DIR/"
chmod 0755 "$FDO_DIR/fdo-uki-post" "$FDO_DIR/fdo-add-authorized-key"
if compgen -G "$FDO_DIR/authorized-keys/*.env" >/dev/null || compgen -G "$FDO_DIR/packages/*" >/dev/null; then
    jq '.scripts = (.scripts // {}) | .scripts.post = ([{"name": "fdo-uki-post", "chroot": false, "content": "#!/bin/bash\nexec bash /run/fdo/fdo-uki-post\n"}] + (.scripts.post // []))' \
        "$PROFILE" > "$PROFILE.new" || fail "could not add the FDO post script to the Agama profile"
    mv "$PROFILE.new" "$PROFILE"
    echo "FDO installer: added Agama post script for Owner-provisioned keys / packages"
fi

# NBD media config (Owner-delivered over the FDO-encrypted channel). Unknown keys
# are rejected everywhere: a device that silently ignored a parameter it does not
# understand could end up installing from unverified media.
jq -e --argjson require "$([ "$REQUIRE_VERITY" = 1 ] && echo true || echo false)" '
    def hex($n): type == "string" and test("^[0-9a-f]{" + ($n | tostring) + "}$");
    def posint: type == "number" and . >= 1 and floor == .;
    type == "object"
    and (keys - ["server", "port", "export", "verity"] | length == 0)
    and (.server | type == "string" and test("^[A-Za-z0-9.:-]{1,253}$"))
    and (.export | type == "string" and test("^[A-Za-z0-9._-]{1,64}$"))
    and ((.port // 10809) | posint and . <= 65535)
    and (if has("verity") then
        (.verity | type == "object"
         and (keys | sort) == ["data_block_size", "data_blocks", "hash_alg", "hash_block_size",
                               "hash_export", "hash_size", "root_hash", "salt"]
         and (.hash_export | type == "string" and test("^[A-Za-z0-9._-]{1,64}$"))
         and .hash_alg == "sha256"
         and (.data_block_size == 4096 or .data_block_size == 2048)
         and .hash_block_size == 4096
         and (.data_blocks | posint)
         and (.hash_size | posint)
         and (.root_hash | hex(64))
         and (.salt | hex(64)))
       else ($require | not) end)
' "$NBD_CONF" >/dev/null || fail "invalid NBD media config (verity required: $REQUIRE_VERITY): $(cat "$NBD_CONF")"
nbd_server=$(jq -r '.server' "$NBD_CONF")
nbd_port=$(jq -r '.port // 10809' "$NBD_CONF")
nbd_export=$(jq -r '.export' "$NBD_CONF")
has_verity=$(jq -r 'has("verity")' "$NBD_CONF")

# Netlink mode: the kernel owns the socket once configured, so nothing has to
# survive switch_root. -systemd-mark keeps any helper process from being killed
# there anyway. -timeout turns a dead server into I/O errors (fdo-watch then
# retries) instead of a hang.
nbd_attach()
{
    echo "FDO installer: attaching NBD export '$3' from $1:$2 as $4 (read-only)"
    "$EXTRA_BIN/nbd-client" -N "$3" -readonly -systemd-mark -timeout "$NBD_TIMEOUT" "$1" "$2" "$4" \
        || fail "nbd-client failed for export '$3' at $1:$2"
    [ "$(cat "/sys/block/$(basename "$4")/ro")" = 1 ] || fail "$4 is not read-only"
}
dev_bytes() { echo $(( $(cat "/sys/block/$(basename "$1")/size") * 512 )); }

nbd_attach "$nbd_server" "$nbd_port" "$nbd_export" "$DATA_DEV"
data_bytes=$(dev_bytes "$DATA_DEV")
diag "$DATA_DEV size: $data_bytes bytes"

if [ "$has_verity" = true ]; then
    v() { jq -r ".verity.$1" "$NBD_CONF"; }
    dbs=$(v data_block_size); hbs=$(v hash_block_size); blocks=$(v data_blocks)
    [ "$data_bytes" -eq $((blocks * dbs)) ] || fail "data export is $data_bytes bytes, verity covers $((blocks * dbs))"
    nbd_attach "$nbd_server" "$nbd_port" "$(v hash_export)" "$HASH_DEV"
    [ "$(dev_bytes "$HASH_DEV")" -eq "$(v hash_size)" ] || fail "hash export is $(dev_bytes "$HASH_DEV") bytes, expected $(v hash_size)"
    # No superblock: every parameter comes from the Owner, none from the hash export.
    table="0 $((blocks * dbs / 512)) verity 1 $DATA_DEV $HASH_DEV $dbs $hbs $blocks 0 $(v hash_alg) $(v root_hash) $(v salt)"
    diag "dm-verity table: $table"
    dmsetup create "$MEDIA_NAME" --readonly --table "$table" || fail "dm-verity setup failed"
    echo "FDO installer: dm-verity active, root hash $(v root_hash)"
else
    # REQUIRE_VERITY=0 builds only: same device path, unverified.
    echo "FDO installer: WARNING: no dm-verity; media blocks are NOT verified"
    dmsetup create "$MEDIA_NAME" --readonly --table "0 $((data_bytes / 512)) linear $DATA_DEV 0" || fail "dm-linear setup failed"
fi
udevadm settle --timeout=30 2>/dev/null || true
[ -b "$MEDIA_DEV" ] || fail "$MEDIA_DEV did not appear"
diag "$MEDIA_DEV -> $(readlink -f "$MEDIA_DEV"); status: $(dmsetup status "$MEDIA_NAME" 2>&1)"

# Optional registration, kept separate from the generic profile so an Owner-side
# licensing service can issue per-device codes. Merged into .product.
if [ -s "$REGISTRATION" ]; then
    jq -e '
        type == "object"
        and (keys - ["registrationCode", "registrationEmail", "registrationUrl"] | length == 0)
        and has("registrationCode")
        and all(.[]; type == "string")
    ' "$REGISTRATION" >/dev/null || fail "invalid registration payload (keys: $(jq -c 'keys' "$REGISTRATION" 2>/dev/null))"
    jq -e '.product | type == "object"' "$PROFILE" >/dev/null || fail "Agama profile has no product object"
    jq --slurpfile r "$REGISTRATION" '.product += $r[0]' "$PROFILE" > "$PROFILE.new" || fail "registration merge failed"
    mv "$PROFILE.new" "$PROFILE"
    rm -f "$REGISTRATION"
    echo "FDO installer: registration merged into Agama profile (keys: $(jq -c '.product | keys' "$PROFILE"))"
else
    echo "FDO installer: no registration payload; installing unregistered"
fi

# Reading the ISO9660 header through the verity device is also the first
# verified read: a corrupted or mismatched medium fails here.
media_type=$(blkid -p -s TYPE -o value "$MEDIA_DEV" 2>/dev/null)
media_label=$(blkid -p -s LABEL -o value "$MEDIA_DEV" 2>/dev/null)
diag "$MEDIA_NAME TYPE=$media_type LABEL=$media_label"
[ "$media_type" = iso9660 ] || fail "media is not ISO9660 (or failed verification)"
[ "$media_label" = "$ISO_LABEL" ] || fail "media label '$media_label' != expected '$ISO_LABEL'"

: > "$FDO_DIR/installer-media.complete"
echo "FDO installer: media and Agama profile ready; handing off to the live root on $MEDIA_DEV"
exit 0
