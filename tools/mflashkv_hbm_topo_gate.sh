#!/usr/bin/env bash
# MFlashKV HBM (hbm=1) Topology Gate (default-deny for unverified combinations)
# Checks GPU & NVMe PCIe Switch/Root Port ancestry AND physical Switch Device Serial Number:
#   1) Blocks unverified GPU/SSD PCI ID combinations unless explicitly allowlisted
#   2) Blocks Same-Physical-Switch GPU <-> NVMe (covers BOTH Same-VS and
#      Cross-VS internal bridge paths on PEX890xx switches where SSD -> HBM P2P
#      writes exhibit periodic corruption)
#      UNLESS ACSCtl=0x001c (ReqRedir|CmpltRedir|UpstreamFwd) is active on BOTH the
#      NVMe downstream port and its Root Port (forces safe CPU RC bypass).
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

get_dsn() {
  local bdf="$1"
  lspci -s "$bdf" -vvv 2>/dev/null | awk '/Device Serial Number/{print $NF; exit}' || true
}

has_acs_redirect() {
  local bdf="$1"
  local line
  line="$(lspci -s "$bdf" -vvv 2>/dev/null | awk '/ACSCtl:/{print; exit}' || true)"
  [[ "$line" == *"ReqRedir+"* && "$line" == *"CmpltRedir+"* && "$line" == *"UpstreamFwd+"* ]]
}

gpu_sw_dsn="$(get_dsn "$gpu_parent")"
nvme_sw_dsn="$(get_dsn "$nvme_parent")"

echo "[HBM_TOPO] GPU=$GPU_BDF ($gpu_id, rp=$gpu_rp, parent=$gpu_parent, sw_dsn=${gpu_sw_dsn:-none})"
echo "[HBM_TOPO] NVME=$NVME_BDF ($nvme_id, rp=$nvme_rp, parent=$nvme_parent, sw_dsn=${nvme_sw_dsn:-none})"

# 1. Verified hardware combination allowlist (default-deny unknown combinations unless explicitly overridden)
case "${gpu_id}|${nvme_id}" in
  "0x1ed5:0x0400|0x144d:0xa80a")
    ;; # MTT S5000 (PH1) + Samsung PM9A3
  *)
    if [ "${MFLASHKV_HBM_ALLOW_UNVERIFIED:-0}" = "1" ]; then
      echo "[HBM_TOPO WARN] Unverified GPU/NVMe combination (${gpu_id} <-> ${nvme_id}) permitted via MFLASHKV_HBM_ALLOW_UNVERIFIED=1; continuing topology check." >&2
    else
      echo "[HBM_TOPO BLOCKED] Unverified GPU/NVMe combination (${gpu_id} <-> ${nvme_id}); default-deny for hbm=1 (set MFLASHKV_HBM_ALLOW_UNVERIFIED=1 to override)." >&2
      exit 1
    fi
    ;;
esac

# 2. Detect same logical switch OR same physical multi-VS switch (shared Device Serial Number)
same_phys_switch=0
same_reason=""
if [ "$gpu_rp" = "$nvme_rp" ] || [ "$gpu_parent" = "$nvme_parent" ]; then
  same_phys_switch=1
  same_reason="same Root Port/VS ($gpu_rp)"
elif [ -n "$gpu_sw_dsn" ] && [ "$gpu_sw_dsn" = "$nvme_sw_dsn" ]; then
  same_phys_switch=1
  same_reason="same physical Switch DSN ($gpu_sw_dsn, Cross-VS $nvme_rp <-> $gpu_rp)"
fi

if [ "$same_phys_switch" -eq 1 ]; then
  if has_acs_redirect "$nvme_parent" && has_acs_redirect "$nvme_rp"; then
    echo "[HBM_TOPO OK] ${same_reason}, but ACSCtl=0x001c bypass active on NVMe DSP ($nvme_parent) & RP ($nvme_rp) - hbm=1 permitted."
    exit 0
  fi
  echo "[HBM_TOPO BLOCKED] ${same_reason} detected without ACSCtl=0x001c on NVMe DSP ($nvme_parent) & RP ($nvme_rp) - hbm=1 disabled (same-switch P2P write hazard)!" >&2
  exit 1
fi

echo "[HBM_TOPO OK] Verified cross-physical-switch GPU/NVMe combination ($gpu_rp != $nvme_rp, DSN ${gpu_sw_dsn:-none} != ${nvme_sw_dsn:-none}) - hbm=1 permitted."
