#!/usr/bin/env bash
# MFlashKV NVMe Disk Preflight Safety Checker (fail-closed)
# Usage: mflashkv_disk_preflight.sh <PCI_BDF> <EXPECTED_SERIAL>
set -euo pipefail

BDF="${1:-}"
EXPECT_SN="${2:-}"
if [ -z "$BDF" ] || [ -z "$EXPECT_SN" ]; then
  echo "[PREFLIGHT FAIL] Usage: $0 <PCI_BDF e.g. 0000:1a:00.0> <EXPECTED_SERIAL> (non-empty serial is mandatory)" >&2
  exit 1
fi

DEV="/sys/bus/pci/devices/$BDF"

fail() { echo "[PREFLIGHT FAIL] $*" >&2; exit 1; }
info() { echo "[PREFLIGHT OK]   $*"; }

for cmd in findmnt lsblk blkid readlink getconf; do
  command -v "$cmd" >/dev/null 2>&1 || fail "Required safety tool '$cmd' is missing"
done

[ -d "$DEV" ] || fail "PCI device $BDF does not exist"

CLASS=$(cat "$DEV/class") || fail "Cannot read $DEV/class"
[ "$CLASS" = "0x010802" ] || fail "$BDF PCI class=$CLASS (expected 0x010802 NVMe; rejects SATA/RAID controllers)"
info "$BDF PCI class=$CLASS (NVMe)"

VID=$(cat "$DEV/vendor") || fail "Cannot read $DEV/vendor"
DID=$(cat "$DEV/device") || fail "Cannot read $DEV/device"
info "$BDF vendor=$VID device=$DID"

# BAR0 check
RES0=$(head -n 1 "$DEV/resource") || fail "Cannot read $DEV/resource"
read -r START END FLAGS <<< "$RES0"
SIZE=$((END - START + 1))
[ "$SIZE" -ge 16384 ] || fail "$BDF BAR0 size=$SIZE < 16384"
info "$BDF BAR0=[$START..$END] size=$SIZE bytes"

# Check bound driver & all namespaces (fail-closed on any probe error)
if [ -e "$DEV/driver" ]; then
  DRV=$(basename "$(readlink -f "$DEV/driver")")
else
  DRV="none"
fi
info "$BDF current driver=$DRV"

if [ "$DRV" = "nvme" ]; then
  CTRL=$(ls "$DEV/nvme" | head -n 1)
  [ -n "$CTRL" ] || fail "$BDF bound to nvme but no nvme controller under $DEV/nvme"
  SN=$(tr -d '\r\n' < "$DEV/nvme/$CTRL/serial" | xargs)
  MODEL=$(tr -d '\r\n' < "$DEV/nvme/$CTRL/model" | xargs)
  [ -n "$SN" ] || fail "$BDF reported empty NVMe serial"
  info "$BDF ctrl=$CTRL model='$MODEL' serial='$SN'"
  [ "$SN" = "$EXPECT_SN" ] || fail "$BDF serial mismatch: got '$SN', expected '$EXPECT_SN'"

  shopt -s nullglob
  NS_DEVS=(/sys/class/nvme/"$CTRL"/"${CTRL}"n*)
  shopt -u nullglob
  [ "${#NS_DEVS[@]}" -gt 0 ] || fail "$BDF controller $CTRL has no namespace entries under /sys/class/nvme/$CTRL"

  for ns_sys in "${NS_DEVS[@]}"; do
    bname=$(basename "$ns_sys")
    blk="/dev/$bname"
    [ -b "$blk" ] || fail "Expected block device $blk does not exist"

    # 1. Mount check (device itself and all children)
    if findmnt -n -S "$blk" >/dev/null 2>&1; then
      fail "$blk is mounted!"
    fi
    MP=$(lsblk -n -o MOUNTPOINT "$blk") || fail "lsblk MOUNTPOINT failed on $blk"
    if printf '%s\n' "$MP" | grep -q '[^[:space:]]'; then
      fail "$blk (or child) has an active mountpoint!"
    fi

    # 2. Holders check (mdadm RAID / LVM dm-* / dm-crypt / multipath)
    if [ -d "/sys/block/$bname/holders" ]; then
      HOLDERS=$(ls -A "/sys/block/$bname/holders")
      [ -z "$HOLDERS" ] || fail "$blk has active block holders (RAID/LVM/DM): $HOLDERS"
    else
      fail "/sys/block/$bname/holders missing; refusing to proceed"
    fi
    if [ -r /proc/mdstat ] && grep -qw "$bname" /proc/mdstat; then
      fail "$blk is a member of an active mdadm RAID!"
    fi

    # 3. Swap check
    if [ -r /proc/swaps ] && grep -q "^${blk}[[:space:]]" /proc/swaps; then
      fail "$blk is active swap!"
    fi

    # 4. Partition & signature check (lsblk + direct blkid)
    PARTS=$(lsblk -ln -o TYPE "$blk") || fail "lsblk TYPE failed on $blk"
    if printf '%s\n' "$PARTS" | grep -qx "part"; then
      fail "$blk has partition(s) (refuse partitioned disk)"
    fi
    FSTYPE=$(lsblk -dn -o FSTYPE,PTTYPE "$blk") || fail "lsblk FSTYPE/PTTYPE failed on $blk"
    if printf '%s\n' "$FSTYPE" | grep -q '[^[:space:]]'; then
      fail "$blk has filesystem/partition signature '$FSTYPE' (refuse non-raw disk)"
    fi
    set +e
    BLKID_OUT=$(blkid -p "$blk" 2>&1)
    BLKID_RC=$?
    set -e
    # blkid -p returns 2 when no superblock/partition signature is found; 0 means signature found; others are errors
    if [ "$BLKID_RC" -eq 0 ]; then
      fail "$blk has blkid signature: $BLKID_OUT"
    elif [ "$BLKID_RC" -ne 2 ]; then
      fail "blkid -p $blk failed (rc=$BLKID_RC): $BLKID_OUT (run with sudo/root for fail-closed check)"
    fi

    # 5. Active openers check (fuser / lsof)
    if command -v fuser >/dev/null 2>&1; then
      if fuser "$blk" >/dev/null 2>&1; then
        fail "$blk is currently opened by active process(es)!"
      fi
    elif command -v lsof >/dev/null 2>&1; then
      if lsof "$blk" >/dev/null 2>&1; then
        fail "$blk is currently opened by active process(es)!"
      fi
    else
      fail "Neither fuser nor lsof is installed to verify active openers on $blk"
    fi

    LBA_SZ=$(cat "/sys/block/$bname/queue/logical_block_size") || fail "Cannot read logical_block_size for $bname"
    info "$blk verified RAW/UNUSED (logical_block_size=${LBA_SZ}B, no mount/holders/blkid/openers)"
  done
elif [ "$DRV" = "none" ]; then
  info "$BDF currently unbound (no active Linux block device; kernel bdfs+serials will verify SN on takeover)"
else
  fail "$BDF bound to unexpected driver '$DRV'"
fi

PAGESZ=$(getconf PAGESIZE) || fail "Cannot query host PAGESIZE"
[ "$PAGESZ" = "4096" ] || fail "Host PAGESIZE=$PAGESZ (must be 4096)"
info "Host PAGESIZE=4096; $BDF PASSED all fail-closed safety checks."
