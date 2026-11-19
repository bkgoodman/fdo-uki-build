#!/bin/bash
#
# Owner side: compute a dm-verity hash tree for an installer ISO, WITHOUT
# modifying the ISO, and write the NBD media config the device receives over FDO.
#
# Usage: make-verity.sh <iso> <out-dir> [server] [port] [export]
#   -> <out-dir>/<export>.verity      hash tree only (no superblock), served as a
#                                     second read-only NBD export "<export>-verity"
#      <out-dir>/nbd-media.json       {"server","port","export","verity":{...}}
#
# --no-superblock: every verity parameter (algorithm, block sizes, salt, sizes)
# is in the Owner-delivered config, so nothing on the (untrusted) hash export is
# interpreted except tree blocks, which the root hash authenticates.
#
# Env: SKIP_VERIFY=1 skips the full re-read with "veritysetup verify".

set -euo pipefail

iso=${1:?usage: make-verity.sh <iso> <out-dir> [server] [port] [export]}
out=${2:?usage: make-verity.sh <iso> <out-dir> [server] [port] [export]}
server=${3:-10.0.2.2}
port=${4:-10809}
export_name=${5:-sles-16.1}

command -v veritysetup >/dev/null || { echo "ERROR: veritysetup (cryptsetup) not installed" >&2; exit 1; }
command -v jq >/dev/null || { echo "ERROR: jq not installed" >&2; exit 1; }
[ -f "$iso" ] || { echo "ERROR: no such ISO: $iso" >&2; exit 1; }
mkdir -p "$out"

size=$(stat -c %s "$iso")
# The verity device's logical block size is the data block size, and isofs
# cannot mount a device with blocks larger than its 2 KiB sectors: ISO media
# need 2048. (VERITY_DATA_BLOCK_SIZE=4096 for other filesystems: smaller tree.)
bs=${VERITY_DATA_BLOCK_SIZE:-2048}
case "$bs" in 2048|4096) ;; *) echo "ERROR: VERITY_DATA_BLOCK_SIZE must be 2048 or 4096" >&2; exit 1 ;; esac
[ $((size % bs)) -eq 0 ] || { echo "ERROR: image size $size is not a multiple of $bs" >&2; exit 1; }
data_blocks=$((size / bs))
hash_file="$out/$export_name.verity"
salt=$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')
mtime_before=$(stat -c %Y "$iso")

echo "=== veritysetup format: $iso ($size bytes, $data_blocks x $bs-byte blocks) ==="
rm -f "$hash_file"
format_out=$(veritysetup format --no-superblock --hash sha256 \
    --data-block-size "$bs" --hash-block-size 4096 --data-blocks "$data_blocks" \
    --salt "$salt" "$iso" "$hash_file")
echo "$format_out"
root_hash=$(echo "$format_out" | sed -n 's/^Root hash:[[:space:]]*//p')
[[ "$root_hash" =~ ^[0-9a-f]{64}$ ]] || { echo "ERROR: could not parse root hash" >&2; exit 1; }
[ "$(stat -c %Y "$iso")" = "$mtime_before" ] || { echo "ERROR: ISO mtime changed" >&2; exit 1; }

if [ "${SKIP_VERIFY:-0}" != 1 ]; then
    echo "=== veritysetup verify (re-reads the whole ISO) ==="
    veritysetup verify --no-superblock --hash sha256 \
        --data-block-size "$bs" --hash-block-size 4096 --data-blocks "$data_blocks" \
        --salt "$salt" "$iso" "$hash_file" "$root_hash"
    echo "  verify OK"
fi

jq -n --arg server "$server" --argjson port "$port" --arg export "$export_name" \
    --arg hash_export "$export_name-verity" --argjson dbs "$bs" --argjson blocks "$data_blocks" \
    --argjson hash_size "$(stat -c %s "$hash_file")" --arg root "$root_hash" --arg salt "$salt" '{
        server: $server, port: $port, export: $export,
        verity: {
            hash_export: $hash_export, hash_alg: "sha256",
            data_block_size: $dbs, hash_block_size: 4096,
            data_blocks: $blocks, hash_size: $hash_size,
            root_hash: $root, salt: $salt
        }
    }' > "$out/nbd-media.json"
echo "=== Wrote $hash_file ($(stat -c %s "$hash_file") bytes) and $out/nbd-media.json ==="
cat "$out/nbd-media.json"
