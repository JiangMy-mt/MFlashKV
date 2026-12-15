#!/usr/bin/env bash
# MFlashKV NVMe Disk Preflight Safety Checker (M1.0)
# Usage: mflashkv_disk_preflight.sh <PCI_BDF> [EXPECTED_SERIAL]
set -euo pipefail

BDF="${1:?Usage: $0 <PCI_BDF e.g. 0000:1a:00.0> [EXPECTED_SERIAL]}"
EXPECT_SN="${2:-}"
DEV="/sys/bus/pci/devices/$BDF"

fail() { echo "[PREFLIGHT FAIL] $*" >&2; exit 1; }
info() { echo "[PREFLIGHT OK]   $*"; }

[ -d "$DEV" ] || fail "PCI device $BDF does not exist"

CLASS=$(cat "$DEV/class")
[ "$CLASS" = "0x010802" ] || fail "$BDF PCI class=$CLASS (expected 0x010802 NVMe; rejects SATA/RAID controllers)"
info "$BDF PCI class=$CLASS (NVMe)"

VID=$(cat "$DEV/vendor")
DID=$(cat "$DEV/device")
info "$BDF vendor=$VID device=$DID"

# BAR0 check
RES0=$(head -n 1 "$DEV/resource")
read -r START END FLAGS <<< "$RES0"
SIZE=$((END - START + 1))
[ "$SIZE" -ge 16384 ] || fail "$BDF BAR0 size=$SIZE < 16384"
info "$BDF BAR0=[$START..$END] size=$SIZE bytes"

# Check bound driver & block devices
DRV=$(basename "$(readlink -f "$DEV/driver")" 2>/dev/null || echo "none")
info "$BDF current driver=$DRV"

if [ "$DRV" = "nvme" ]; then
  CTRL=$(ls "$DEV/nvme" 2>/dev/null | head -n 1 || true)
  [ -n "$CTRL" ] || fail "$BDF bound to nvme but no nvme controller under $DEV/nvme"
  SN=$(cat "$DEV/nvme/$CTRL/serial" | xargs)
  MODEL=$(cat "$DEV/nvme/$CTRL/model" | xargs)
  info "$BDF ctrl=$CTRL model='$MODEL' serial='$SN'"
  if [ -n "$EXPECT_SN" ] && [ "$SN" != "$EXPECT_SN" ]; then
    fail "$BDF serial mismatch: got '$SN', expected '$EXPECT_SN'"
  fi

  for blk in /dev/${CTRL}n*; do
    [ -e "$blk" ] || continue
    bname=$(basename "$blk")
    if findmnt -n -S "$blk" >/dev/null 2>&1; then
      fail "$blk is mounted!"
    fi
    if lsblk -n -o MOUNTPOINT "$blk" 2>/dev/null | grep -q '[^[:space:]]'; then
      fail "$blk (or child) has an active mountpoint!"
    fi
    if grep -qw "$bname" /proc/mdstat 2>/dev/null; then
      fail "$blk is a member of an active mdadm RAID!"
    fi
    if grep -q "^$blk " /proc/swaps 2>/dev/null; then
      fail "$blk is active swap!"
    fi
    FSTYPE=$(lsblk -dn -o FSTYPE "$blk" 2>/dev/null | xargs || true)
    if [ -n "$FSTYPE" ]; then
      fail "$blk has filesystem/signature FSTYPE='$FSTYPE' (refuse non-raw disk)"
    fi
    PARTS=$(lsblk -ln -o TYPE "$blk" 2>/dev/null | grep -c "^part$" || true)
    if [ "$PARTS" -gt 0 ]; then
      fail "$blk has $PARTS partition(s) (refuse partitioned disk)"
    fi
    LBA_SZ=$(cat "/sys/block/$bname/queue/logical_block_size" 2>/dev/null || echo "unknown")
    info "$blk verified RAW/UNUSED (logical_block_size=${LBA_SZ}B)"
  done
elif [ "$DRV" = "none" ]; then
  info "$BDF currently unbound (no active Linux block device)"
else
  fail "$BDF bound to unexpected driver '$DRV'"
fi

PAGESZ=$(getconf PAGESIZE)
[ "$PAGESZ" = "4096" ] || fail "Host PAGESIZE=$PAGESZ (must be 4096)"
info "Host PAGESIZE=4096; $BDF PASSED all safety checks."
