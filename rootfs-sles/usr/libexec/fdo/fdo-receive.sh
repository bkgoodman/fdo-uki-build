#!/usr/bin/bash
#
# FDO onboarding inside the SLES 16.1 (Agama live, dracut/systemd) initramfs.
#
# Runs as fdo-receive.service: after NetworkManager-in-initrd is online and
# before dracut-initqueue.service, i.e. before dmsquash-live looks for the live
# medium (root=live:LABEL=...).
#
# Unlike openSUSE Leap, the 12.7 GB Full ISO is NOT streamed into RAM: the
# Owner sends a small NBD media config over FDO, and the ISO is attached
# read-only as /dev/nbd0. Only the blocks the live system and the installer
# read cross the network.
#
# Note: the installer initrd has no head/wc/touch; avoid them here.

ISO_LABEL="@SLES_ISO_LABEL@"
PROFILE=/run/fdo/agama/profile.json
NBD_CONF=/run/fdo/nbd-media.json
REGISTRATION=/run/fdo/registration.json
NBD_DEV=/dev/nbd0
EXTRA_BIN=/usr/lib/fdo/bin

diag()
{
    echo "FDO-DIAG: $*" >&2
}

fail()
{
    echo "FDO installer error: $*" >&2
    exit 1
}

diag "fdo-receive starting"

# max_part: the ISO is hybrid GPT; dmsquash-live may find the label on a partition.
diag "loading nbd/isofs modules"
modprobe nbd max_part=8 2>/dev/null || true
modprobe isofs 2>/dev/null || true
diag "nbd max_part=$(cat /sys/module/nbd/parameters/max_part 2>/dev/null || echo "?")"
udevadm settle --timeout=30 2>/dev/null || true

diag "NICs:"
for iface in /sys/class/net/*; do
    name=$(basename "$iface")
    [ "$name" = lo ] && continue
    diag "  $name carrier=$(cat "$iface/carrier" 2>/dev/null || echo "?")"
done
diag "IP addresses:"
ip -4 -o addr show scope global >&2 2>/dev/null || true

diag "waiting for /dev/tpmrm0 and $NBD_DEV"
tries=0
while { [ ! -e /dev/tpmrm0 ] || [ ! -e "$NBD_DEV" ]; } && [ "$tries" -lt 30 ]; do
    sleep 1
    tries=$((tries + 1))
done
diag "wait done (tries=$tries)"
[ -e /dev/tpmrm0 ] || fail "/dev/tpmrm0 is unavailable"
[ -e "$NBD_DEV" ] || fail "$NBD_DEV is unavailable (is nbd loaded?)"

mkdir -p /run/fdo /run/fdo/agama /tmp/fdo_payloads

# SSH host keys are generated here so fdo-endpoint can send the public halves to
# the owner via the fdo.credentials FSIM; the Agama profile copies them to the target.
if [ -x /usr/libexec/fdo/generate-ssh-host-keys.sh ]; then
    /usr/libexec/fdo/generate-ssh-host-keys.sh || fail "SSH host key generation failed"
fi

# Device IP (convenience, non-security-relevant) conveyed via fdo.credentials.
ip -4 -o addr show scope global 2>/dev/null | awk 'NR==1 {split($4, a, "/"); print a[1]}' > /run/fdo/device-ip.txt
echo "FDO installer: device IP address: $(cat /run/fdo/device-ip.txt)"

# The registration file holds a secret; keep everything FDO writes private.
umask 077

# Server address comes from the RvInfo in the TPM credential written during DI.
echo "FDO installer: starting TO2 (server address from TPM credential)"
/usr/local/bin/fdo-endpoint -config /etc/fdo/config.yaml
status=$?
[ "$status" -eq 0 ] || fail "endpoint exited with status $status"

[ -s "$PROFILE" ] || fail "Agama profile was not received"
[ -s "$NBD_CONF" ] || fail "NBD media config was not received"

# NBD media config (Owner-delivered over the FDO-encrypted channel). Unknown keys
# are rejected: a later version may carry TLS or dm-verity parameters, and a
# device that silently ignored them would install from unverified media.
jq -e '
    type == "object"
    and (keys - ["server", "port", "export"] | length == 0)
    and (.server | type == "string" and test("^[A-Za-z0-9.:-]{1,253}$"))
    and (.export | type == "string" and test("^[A-Za-z0-9._-]{1,64}$"))
    and ((.port // 10809) | type == "number" and . >= 1 and . <= 65535 and floor == .)
' "$NBD_CONF" >/dev/null || fail "invalid NBD media config: $(cat "$NBD_CONF")"
nbd_server=$(jq -r '.server' "$NBD_CONF")
nbd_port=$(jq -r '.port // 10809' "$NBD_CONF")
nbd_export=$(jq -r '.export' "$NBD_CONF")
echo "FDO installer: attaching ISO via NBD: $nbd_server:$nbd_port export '$nbd_export' (read-only)"

# Netlink mode: the kernel owns the socket once configured, so nothing has to
# survive switch_root. -systemd-mark keeps any helper process from being killed
# there anyway.
"$EXTRA_BIN/nbd-client" -N "$nbd_export" -readonly -systemd-mark \
    "$nbd_server" "$nbd_port" "$NBD_DEV" || fail "nbd-client failed"
diag "$NBD_DEV size: $(( $(cat /sys/block/nbd0/size) * 512 )) bytes, ro=$(cat /sys/block/nbd0/ro)"
[ "$(cat /sys/block/nbd0/ro)" = 1 ] || fail "$NBD_DEV is not read-only"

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

udevadm trigger --action=change "$NBD_DEV" 2>/dev/null || true
udevadm settle --timeout=30 2>/dev/null || true
media_type=$(blkid -p -s TYPE -o value "$NBD_DEV" 2>/dev/null)
media_label=$(blkid -p -s LABEL -o value "$NBD_DEV" 2>/dev/null)
diag "nbd0 TYPE=$media_type LABEL=$media_label"
[ "$media_type" = iso9660 ] || fail "NBD export is not ISO9660 media"
[ "$media_label" = "$ISO_LABEL" ] || fail "NBD export label '$media_label' != expected '$ISO_LABEL'"

# Make sure /dev/disk/by-label/<ISO_LABEL> exists before the initqueue runs.
[ -e "/dev/disk/by-label/$ISO_LABEL" ] || fail "/dev/disk/by-label/$ISO_LABEL did not appear"
diag "by-label link: $(readlink -f "/dev/disk/by-label/$ISO_LABEL")"

: > /run/fdo/installer-media.complete
echo "FDO installer: media and Agama profile ready; handing off to the live root"
exit 0
