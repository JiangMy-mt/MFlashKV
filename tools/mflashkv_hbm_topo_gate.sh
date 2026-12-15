#!/usr/bin/env bash
# Blocks unverified same-switch PEX890xx SSD->HBM P2P Write combinations for hbm=1
set -euo pipefail
GPU_BDF="${1:?Usage: $0 <GPU_BDF> <NVME_BDF>}"
NVME_BDF="${2:?Missing NVME_BDF}"
gpu_root=$(readlink -f "/sys/bus/pci/devices/$GPU_BDF" | awk -F/ '{print $5 "/" $6}')
nvme_root=$(readlink -f "/sys/bus/pci/devices/$NVME_BDF" | awk -F/ '{print $5 "/" $6}')
echo "[HBM_TOPO] GPU=$GPU_BDF ($gpu_root)  NVME=$NVME_BDF ($nvme_root)"
if [ "$gpu_root" = "$nvme_root" ]; then
  echo "[HBM_TOPO BLOCKED] Same PCIe Switch detected ($gpu_root) - refusing unverified same-switch hbm=1!" >&2
  exit 1
fi
echo "[HBM_TOPO OK] Cross-Switch via Root Complex verified - hbm=1 permitted."
