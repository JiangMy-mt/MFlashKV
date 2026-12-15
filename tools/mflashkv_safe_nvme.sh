#!/usr/bin/env bash
# MFlashKV Safe Unbind / Rebind Helper (M1.0)
# Usage:
#   mflashkv_safe_nvme.sh unbind <PCI_BDF> [EXPECTED_SERIAL]
#   mflashkv_safe_nvme.sh rebind <PCI_BDF>
set -euo pipefail

ACTION="${1:?Usage: $0 <unbind|rebind> <PCI_BDF> [EXPECTED_SERIAL]}"
BDF="${2:?Missing PCI_BDF}"
SN="${3:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case "$ACTION" in
  unbind)
    "$SCRIPT_DIR/mflashkv_disk_preflight.sh" "$BDF" "$SN"
    if [ -e "/sys/bus/pci/devices/$BDF/driver" ]; then
      DRV=$(basename "$(readlink -f "/sys/bus/pci/devices/$BDF/driver")")
      [ "$DRV" = "nvme" ] || { echo "ERROR: $BDF bound to $DRV, not nvme" >&2; exit 1; }
      echo "$BDF" | sudo -n tee /sys/bus/pci/drivers/nvme/unbind >/dev/null
      echo "[SAFE_NVME] Unbound $BDF from native nvme driver"
    else
      echo "[SAFE_NVME] $BDF already unbound"
    fi
    ;;
  rebind)
    if [ -d /sys/module/mflashkv_target ]; then
      echo "ERROR: mflashkv_target module is still loaded! Run target_ctl stop & rmmod first." >&2
      exit 1
    fi
    if [ ! -e "/sys/bus/pci/devices/$BDF/driver" ]; then
      echo "$BDF" | sudo -n tee /sys/bus/pci/drivers/nvme/bind >/dev/null
      sleep 0.5
      echo "[SAFE_NVME] Rebound $BDF to native nvme driver"
    else
      echo "[SAFE_NVME] $BDF already bound to $(basename "$(readlink -f "/sys/bus/pci/devices/$BDF/driver")")"
    fi
    if [ -e /dev/mflashkv_target ]; then
      PERM=$(stat -c '%a' /dev/mflashkv_target)
      [ "$PERM" = "600" ] || echo "[WARN] /dev/mflashkv_target mode=$PERM (expected 600)"
    fi
    ;;
  *)
    echo "Usage: $0 <unbind|rebind> <PCI_BDF> [EXPECTED_SERIAL]" >&2
    exit 2
    ;;
esac
