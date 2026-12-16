#!/usr/bin/env bash
# MFlashKV HBM (hbm=1) Topology Gate (default-deny for unverified combinations)
# Checks GPU & NVMe PCIe Switch/Root Port ancestry and blocks:
#   1) Same-Switch GPU <-> NVMe (reproduced 256B periodic zero-overwrite on S5000 + PEX890xx)
#   2) Unverified GPU/SSD PCI ID combinations unless explicitly overridden
# Usage: mflashkv_hbm_topo_gate.sh <GPU_BDF> <NVME_BDF>
set -euo pipefail

GPU_BDF="${1:?Usage: $0 <GPU_BDF> <NVME_BDF>}"
NVME_BDF="${2:?Missing NVME_BDF}"
GPU_DEV="/sys/bus/pci/devices/$GPU_BDF"
NVME_DEV="/sys/bus/pci/devices/$NVME_BDF"

[ -d "$GPU_DEV" ] || { echo "[HBM_TOPO FAIL] GPU $GPU_BDF not found" >&2; exit 1; }
[ -d "$NVME_DEV" ] || { echo "[HBM_TOPO FAIL] NVMe $NVME_BDF not found" >&2; exit 1; }

gpu_id="$(cat "$GPU_DEV/vendor"):$(cat "$GPU_DEV/device")"
nvme_id="$(cat "$NVME_DEV/vendor"):$(cat "$NVME_DEV/device")"
gpu_path="$(readlink -f "$GPU_DEV")"
nvme_path="$(readlink -f "$NVME_DEV")"

# Extract Root Port BDF (first PCI device after /sys/devices/pciXXXX:YY/)
gpu_rp="$(printf '%s\n' "$gpu_path" | awk -F/ '{print $5}')"
nvme_rp="$(printf '%s\n' "$nvme_path" | awk -F/ '{print $5}')"
# Extract upstream Switch/Bridge BDF (immediate parent of endpoint)
gpu_parent="$(basename "$(dirname "$gpu_path")")"
nvme_parent="$(basename "$(dirname "$nvme_path")")"

echo "[HBM_TOPO] GPU=$GPU_BDF ($gpu_id, rp=$gpu_rp, parent=$gpu_parent)"
echo "[HBM_TOPO] NVME=$NVME_BDF ($nvme_id, rp=$nvme_rp, parent=$nvme_parent)"

# 1. Verified hardware combination allowlist (default-deny unknown combinations)
case "${gpu_id}|${nvme_id}" in
  "0x1ed5:0x0400|0x144d:0xa80a")
    ;; # MTT S5000 (PH1) + Samsung PM9A3 (cross-switch verified)
  *)
    echo "[HBM_TOPO BLOCKED] Unverified GPU/NVMe combination (${gpu_id} <-> ${nvme_id}); default-deny for hbm=1." >&2
    exit 1
    ;;
esac

# 2. Block same Root Port / same PCIe Switch
if [ "$gpu_rp" = "$nvme_rp" ] || [ "$gpu_parent" = "$nvme_parent" ]; then
  echo "[HBM_TOPO BLOCKED] Same Root Port/Switch ($gpu_rp) detected - hbm=1 disabled for same-switch topology!" >&2
  exit 1
fi

echo "[HBM_TOPO OK] Verified cross-switch GPU/NVMe combination ($gpu_rp != $nvme_rp) - hbm=1 permitted."
