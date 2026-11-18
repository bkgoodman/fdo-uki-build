#!/bin/bash
#
# End-to-end FDO SLES 16.1 (Agama) installer test, with the ISO attached over NBD.
#
# Runs on the QEMU test host. Exports the Full ISO read-only with nbd-server,
# performs DI via quick-di-tpm, starts the FDO server with BMO + payload +
# credentials FSIMs, and boots the SLES installer UKI in QEMU with a software TPM.
# The device receives the Agama profile and a small NBD media config (plus an
# optional registration payload) over FDO; the ISO itself is never downloaded.
#
# Prerequisites (on the test host):
#   - server-installer binary    (FDO server, built from go-fdo examples/cmd)
#   - quick-di-tpm binary        (DI helper, built from go-fdo-quick-di)
#   - efi-disk-release.img       (UEFI FDO client disk, built from fdo-uefi-rs)
#   - SLES installer UKI + Agama profile + NBD media config in $FIRMWARE_DIR
#     (DEPLOY=1 DEPLOY_HOST=<host> ./build-sles-installer-uki.sh copies them)
#   - the SLES 16.1 Full ISO ($SLES_ISO)
#   - nbd-server, swtpm, qemu-system-x86_64, qemu-img
#
# Optional: SLES_REGISTRATION=<file.json> sends {"registrationCode", ...} as a
# separate application/vnd.suse.registration+json payload (see
# config/registration-example.json). Without it the install is unregistered.
#
# All paths are configurable via environment variables.

set -e

TIMESTAMP=$(date +%Y%m%d-%H%M%S)
WORKDIR=/tmp/fdo-sles-test-$TIMESTAMP
VOUCHER_DIR=/tmp/fdo-sles-vouchers-$TIMESTAMP
LATEST_LINK=/tmp/fdo-sles-test-latest

# Only ever kill processes this harness started (recorded in $WORKDIR/pids.txt);
# the test host may run other VMs, swtpm instances and FDO servers.
fdo_record_pid() { echo "$2 $3" >> "$1/pids.txt"; }
fdo_cleanup()
{
    local pidfile="$1/pids.txt"
    [ -f "$pidfile" ] || return 0
    while read -r pid name; do
        [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && { echo "  killing $name (PID $pid)"; sudo kill -9 "$pid" 2>/dev/null || true; }
    done < "$pidfile"
    rm -f "$pidfile"
}

# Paths — override via environment for your deployment layout
SERVER="${FDO_SERVER:-$HOME/server-installer}"
QUICK_DI="${FDO_QUICK_DI:-$HOME/quick-di-tpm}"
EFI_DISK="${FDO_EFI_DISK:-$HOME/efi-disk-release.img}"
FIRMWARE_DIR="${FDO_FIRMWARE_DIR:-/tmp/fdo-firmware-server}"
UKI="$FIRMWARE_DIR/${SLES_UKI_NAME:-sles-16.1-fdo.efi}"
PROFILE="$FIRMWARE_DIR/${SLES_PROFILE_NAME:-agama-profile-sles.json}"
NBD_MEDIA="$FIRMWARE_DIR/${SLES_NBD_MEDIA_NAME:-nbd-media-test.json}"
SLES_ISO="${SLES_ISO:-$HOME/suse/SLES-16.1-Full-x86_64-GM.install.iso}"
SLES_REGISTRATION="${SLES_REGISTRATION:-}"
PROFILE_MIME="${SLES_PROFILE_MIME:-application/vnd.opensuse.agama+json}"
NBD_MIME="${SLES_NBD_MIME:-application/vnd.fdo.nbd-media+json}"
REGISTRATION_MIME="${SLES_REGISTRATION_MIME:-application/vnd.suse.registration+json}"
# Must match the export name and port in $NBD_MEDIA. The guest reaches the
# host's loopback as 10.0.2.2 (QEMU user networking), so loopback is enough.
NBD_EXPORT="${NBD_EXPORT:-sles-16.1}"
NBD_LISTEN="${NBD_LISTEN:-127.0.0.1}"
NBD_PORT="${NBD_PORT:-10809}"
TARGET_DISK="$WORKDIR/target.qcow2"
# No pmem: the ISO is on NBD, so RAM only has to hold the Agama live system.
QEMU_MEM="${QEMU_MEM:-4096}"
# SLES 16 requires x86-64-v2; with KVM use the host CPU, with TCG "max".
if [ -z "${QEMU_ACCEL:-}" ]; then
    if [ -r /dev/kvm ] || sudo test -r /dev/kvm; then QEMU_ACCEL=kvm; else QEMU_ACCEL=tcg; fi
fi
if [ "$QEMU_ACCEL" = kvm ]; then QEMU_CPU="${QEMU_CPU:-host}"; else QEMU_CPU="${QEMU_CPU:-max}"; fi
QEMU_SMP="${QEMU_SMP:-4}"
VNC_DISPLAY="${VNC_DISPLAY:-:4}"
SSH_HOST_FWD="${SSH_HOST_FWD:-2223}"

# Validate
for f in "$SERVER" "$QUICK_DI" "$EFI_DISK" "$UKI" "$PROFILE" "$NBD_MEDIA" "$SLES_ISO" ${SLES_REGISTRATION:+"$SLES_REGISTRATION"}; do
    if [ ! -e "$f" ]; then
        echo "Missing: $f" >&2
        exit 1
    fi
done
command -v nbd-server >/dev/null || { echo "nbd-server not installed" >&2; exit 1; }
if [ "$(jq -r .export "$NBD_MEDIA")" != "$NBD_EXPORT" ] || [ "$(jq -r '.port // 10809' "$NBD_MEDIA")" != "$NBD_PORT" ]; then
    echo "$NBD_MEDIA does not match export $NBD_EXPORT / port $NBD_PORT" >&2
    exit 1
fi
if ss -ltn | awk '{print $4}' | grep -qE "[:.]$NBD_PORT\$"; then
    echo "Port $NBD_PORT is already in use (another nbd-server?)" >&2
    exit 1
fi

echo "=== Cleanup ==="
if [ -L "$LATEST_LINK" ] && [ -d "$LATEST_LINK" ]; then
    fdo_cleanup "$(readlink -f "$LATEST_LINK")"
fi
sleep 1
rm -rf "$WORKDIR" "$VOUCHER_DIR"
mkdir -p "$WORKDIR" "$VOUCHER_DIR"
ln -sfn "$WORKDIR" "$LATEST_LINK"
echo "Work directory: $WORKDIR"
qemu-img create -f qcow2 "$TARGET_DISK" 32G

echo "=== NBD: exporting $SLES_ISO read-only as '$NBD_EXPORT' on $NBD_LISTEN:$NBD_PORT ==="
cat > "$WORKDIR/nbd-server.conf" <<EOF
[generic]
    listenaddr = $NBD_LISTEN
    port = $NBD_PORT
    allowlist = false
[$NBD_EXPORT]
    exportname = $SLES_ISO
    readonly = true
    copyonwrite = false
    transactionlog = $WORKDIR/nbd-transactions.log
EOF
# -n: stay in the foreground (so the PID is ours) but still fork per client.
nbd-server -C "$WORKDIR/nbd-server.conf" -n > "$WORKDIR/nbd-server.log" 2>&1 &
NBD_PID=$!
fdo_record_pid "$WORKDIR" $NBD_PID nbd-server
sleep 1
kill -0 "$NBD_PID" 2>/dev/null || { cat "$WORKDIR/nbd-server.log"; echo "nbd-server failed to start" >&2; exit 1; }

echo "=== Init database ==="
timeout 10 "$SERVER" server -db "$WORKDIR/fdo.db" -http 127.0.0.1:8080 -initOnly 2>&1 || true

"$SERVER" server -db "$WORKDIR/fdo.db" -print-owner-public SECP256R1 2>/dev/null | grep -A100 "BEGIN PUBLIC" > "$WORKDIR/owner.pem"

swtpm socket --tpmstate dir="$WORKDIR" \
    --server type=unixio,path="$WORKDIR/swtpm-server" \
    --ctrl type=unixio,path="$WORKDIR/swtpm-ctrl" \
    --tpm2 --flags startup-clear &
SWTPM_PID=$!
fdo_record_pid "$WORKDIR" $SWTPM_PID swtpm
sleep 2

if [ ! -S "$WORKDIR/swtpm-ctrl" ]; then
    echo "swtpm socket was not created" >&2
    exit 1
fi

timeout 30 env FDO_TPM_DEVICE="$WORKDIR/swtpm-server" \
    "$QUICK_DI" -quick -protocol-version 2.0 -rv 10.0.2.2:8080:http \
    -device-info FDO-SLES-Installer -output-dir "$VOUCHER_DIR" \
    -signover-key "$WORKDIR/owner.pem"

VOUCHER=$(ls -t "$VOUCHER_DIR"/*.fdoov | head -1)
sed -i "s/FDO OWNERSHIP VOUCHER/OWNERSHIP VOUCHER/g" "$VOUCHER"
"$SERVER" server -db "$WORKDIR/fdo.db" -import-voucher "$VOUCHER" -initOnly

payloads=(-payload "$PROFILE_MIME:$PROFILE" -payload "$NBD_MIME:$NBD_MEDIA")
if [ -n "$SLES_REGISTRATION" ]; then
    payloads+=(-payload "$REGISTRATION_MIME:$SLES_REGISTRATION")
    echo "Registration payload: $SLES_REGISTRATION (keys: $(jq -c keys "$SLES_REGISTRATION"))"
else
    echo "Registration payload: none (unregistered install)"
fi
"$SERVER" server -http 0.0.0.0:8080 -db "$WORKDIR/fdo.db" -reuse-cred \
    -bmo "application/x-uefi-image:$UKI" \
    "${payloads[@]}" \
    -request-pubkey "device_info:device_info" \
    > "$WORKDIR/server.log" 2>&1 &
SERVER_PID=$!
fdo_record_pid "$WORKDIR" $SERVER_PID fdo-server
sleep 2

if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    cat "$WORKDIR/server.log"
    exit 1
fi

# TO0: register the RV blob so both the UEFI client and the installer-initrd
# endpoint can run TO1 -> TO2 (the endpoint has no RV-bypass fallback). The
# TO2 address must be the owner as seen from the guest (QEMU user-net host).
GUID=$(basename "$VOUCHER" .fdoov)
echo "=== TO0: registering RV blob for $GUID ==="
timeout 30 "$SERVER" server -db "$WORKDIR/fdo.db" -to0 http://127.0.0.1:8080 -to0-guid "$GUID" \
    -ext-http "${FDO_EXT_HTTP:-10.0.2.2:8080}" > "$WORKDIR/to0.log" 2>&1 || true
if ! grep -q "RV blob registered" "$WORKDIR/to0.log"; then
    cat "$WORKDIR/to0.log"
    echo "TO0 registration failed" >&2
    exit 1
fi

cp /usr/share/OVMF/OVMF_VARS_4M.fd "$WORKDIR/OVMF_VARS.fd"

echo "=== Starting SLES installer test ==="
echo "QEMU: accel=$QEMU_ACCEL cpu=$QEMU_CPU smp=$QEMU_SMP mem=${QEMU_MEM}M"
echo "VNC: $VNC_DISPLAY"
echo "SSH forward: localhost:$SSH_HOST_FWD -> guest:22"
echo "Serial log: $WORKDIR/qemu.log"
echo "Server log: $WORKDIR/server.log"
start=$(date +%s)

sudo qemu-system-x86_64 \
    -machine q35 -accel "$QEMU_ACCEL" -cpu "$QEMU_CPU" -smp "$QEMU_SMP" -m "$QEMU_MEM" -no-reboot \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,unit=1,file="$WORKDIR/OVMF_VARS.fd" \
    -drive file="$EFI_DISK",format=raw,index=0 \
    -drive file="$TARGET_DISK",format=qcow2,index=1 \
    -chardev socket,id=chrtpm,path="$WORKDIR/swtpm-ctrl" \
    -tpmdev emulator,id=tpm0,chardev=chrtpm \
    -device tpm-tis,tpmdev=tpm0 \
    -device virtio-rng-pci \
    -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:${SSH_HOST_FWD}-:22 \
    -vnc "127.0.0.1$VNC_DISPLAY" -serial mon:stdio 2>&1 | tee "$WORKDIR/qemu.log"

echo "=== Test complete ($(( ($(date +%s) - start) / 60 )) min) ==="
iso_bytes=$(stat -c %s "$SLES_ISO")
# Evidence of how much of the ISO actually crossed the network: the requests in
# nbd-server's transaction log (offsets and lengths only, no data).
if command -v nbd-trdump >/dev/null && [ -s "$WORKDIR/nbd-transactions.log" ]; then
    nbd-trdump < "$WORKDIR/nbd-transactions.log" 2>/dev/null | python3 -c '
import re, sys
iso = int(sys.argv[1])
reqs, total, spans = 0, 0, []
for line in sys.stdin:
    m = re.match(r"> .*NBD_CMD_READ.* O=([0-9a-f]+) L=([0-9a-f]+)", line)
    if m:
        off, ln = int(m.group(1), 16), int(m.group(2), 16)
        reqs += 1
        total += ln
        spans.append((off, off + ln))
spans.sort()
unique, end = 0, 0
for a, b in spans:
    if b > end:
        unique += b - max(a, end)
        end = b
print("NBD: %d read requests, %d MiB transferred, %d MiB distinct = %.1f%% of the %d MiB ISO"
      % (reqs, total >> 20, unique >> 20, 100.0 * unique / iso, iso >> 20))
' "$iso_bytes" | tee "$WORKDIR/nbd-read.txt"
fi
echo "Logs preserved in: $WORKDIR"
echo "  - Serial output: $WORKDIR/qemu.log"
echo "  - Server log: $WORKDIR/server.log"
echo "  - NBD server log: $WORKDIR/nbd-server.log"
echo "  - Database: $WORKDIR/fdo.db"
echo "  - TPM state: $WORKDIR/tpm2-00.permall"
echo "  - Installed disk: $TARGET_DISK (boot with ./boot-installed-vm.sh)"
echo ""
echo "=== SSH host keys / IP address received by owner during TO2 ==="
grep -A5 "Received public key registration" "$WORKDIR/server.log" || echo "  (none found - check server.log)"
echo ""
echo "To clean up: rm -rf $WORKDIR"

kill "$SERVER_PID" "$SWTPM_PID" "$NBD_PID" 2>/dev/null || true
rm -f "$WORKDIR/pids.txt"
