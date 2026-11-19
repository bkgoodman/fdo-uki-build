#!/bin/bash
#
# Boot the disk installed by test-sles-installer.sh and check it over SSH, with
# a known_hosts built ONLY from the host keys the Owner received during TO2
# (server.log), so there is no trust-on-first-use.
#
# Usage: ./verify-installed-sles.sh [workdir]   (default /tmp/fdo-sles-test-latest)
# Needs the fdo onboarding private key (FDO_ONBOARDING_KEY, default
# config/fdo-onboarding-key next to this script).

set -euo pipefail

WORKDIR=$(readlink -f "${1:-/tmp/fdo-sles-test-latest}")
KEY="${FDO_ONBOARDING_KEY:-$(dirname "$0")/config/fdo-onboarding-key}"
PORT="${SSH_HOST_FWD:-2223}"
QEMU_MEM="${QEMU_MEM:-2048}"
BOOT_WAIT="${BOOT_WAIT:-120}"

[ -f "$WORKDIR/target.qcow2" ] || { echo "no target.qcow2 in $WORKDIR" >&2; exit 1; }
[ -f "$KEY" ] || { echo "onboarding key not found: $KEY" >&2; exit 1; }
install -m 0600 "$KEY" "$WORKDIR/verify.key"

# known_hosts from the keys registered with the Owner via fdo.credentials
python3 - "$WORKDIR/server.log" "$PORT" > "$WORKDIR/known_hosts" <<'PY'
import json, re, sys
keys = {}
for line in open(sys.argv[1], errors="replace"):
    m = re.search(r"Key:\s+(\{.*\})", line)
    if m:
        keys.update({k: v for k, v in json.loads(m.group(1)).items() if k.startswith("ssh_host_")})
if not keys:
    sys.exit("no registered host keys in server.log")
for v in keys.values():
    print("[127.0.0.1]:%s %s" % (sys.argv[2], " ".join(v.split()[:2])))
PY
echo "known_hosts from server.log: $(wc -l < "$WORKDIR/known_hosts") keys"

cp /usr/share/OVMF/OVMF_VARS_4M.fd "$WORKDIR/verify-vars.fd"
accel=tcg; cpu=max
if sudo test -r /dev/kvm; then accel=kvm; cpu=host; fi
sudo qemu-system-x86_64 -machine q35 -accel "$accel" -cpu "$cpu" -smp 2 -m "$QEMU_MEM" \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,unit=1,file="$WORKDIR/verify-vars.fd" \
    -drive file="$WORKDIR/target.qcow2",format=qcow2,index=0 \
    -device virtio-rng-pci \
    -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:${PORT}-:22 \
    -display none -serial file:"$WORKDIR/verify-boot.log" < /dev/null > /dev/null 2>&1 &
QEMU_PID=$!
trap 'sudo kill "$QEMU_PID" 2>/dev/null || true' EXIT

ssh_opts=(-i "$WORKDIR/verify.key" -o UserKnownHostsFile="$WORKDIR/known_hosts" -o StrictHostKeyChecking=yes
          -o BatchMode=yes -o ConnectTimeout=5 -p "$PORT")
for _ in $(seq "$BOOT_WAIT"); do
    ssh "${ssh_opts[@]}" fdo@127.0.0.1 true 2>/dev/null && break
    sleep 1
done

fails=0
check() { if eval "$2"; then echo "  [PASS] $1"; else echo "  [FAIL] $1"; fails=$((fails + 1)); fi; }
run() { ssh "${ssh_opts[@]}" fdo@127.0.0.1 "$@"; }

echo "=== Installed system ($WORKDIR) ==="
check "strict SSH (known_hosts only from server.log, no TOFU)" "run true"
check "SUSE Linux Enterprise Server 16.1" "run '. /etc/os-release; [ \"\$PRETTY_NAME\" = \"SUSE Linux Enterprise Server 16.1\" ]'"
check "hostname fdo-installed" "[ \"\$(run hostname)\" = fdo-installed ]"
check "completion marker" "run 'grep -qx FDO_AUTOINSTALL_COMPLETE /var/lib/fdo-autoinstall-complete'"
check "fdo has NOPASSWD sudo" "run 'sudo -n true'"
check "host keys identical to the FDO-registered keys" \
    "diff <(run 'cat /etc/ssh/ssh_host_*_key.pub' | awk '{print \$1, \$2}' | sort) <(awk '{print \$2, \$3}' '$WORKDIR/known_hosts' | sort)"
check "password auth rejected" "! ssh -o PreferredAuthentications=password -o PubkeyAuthentication=no -o UserKnownHostsFile='$WORKDIR/known_hosts' -o StrictHostKeyChecking=yes -o BatchMode=yes -p '$PORT' fdo@127.0.0.1 true 2>/dev/null"
check "SELinux enforcing" "[ \"\$(run cat /sys/fs/selinux/enforce)\" = 1 ]"
check "no installer-only kernel args" "! run cat /proc/cmdline | grep -qE 'memmap=|nokaslr|systemd\\.unit=|rd\\.shell=|inst\\.'"
check "no NBD device in use" "! run 'lsblk -dn -o NAME' | grep -q '^nbd'"
echo "  cmdline: $(run cat /proc/cmdline)"
echo "  registration: $(run 'sudo SUSEConnect --status 2>/dev/null' | head -c 300)"
echo "  disks: $(run 'lsblk -dn -o NAME,SIZE' | tr '\n' ' ')"
run 'sudo systemctl poweroff' 2>/dev/null || true
sleep 3
echo "=== $([ "$fails" -eq 0 ] && echo ALL PASS || echo "$fails FAILED") ==="
exit "$fails"
