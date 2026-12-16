#!/usr/bin/env bash
# One-command safe reproducer for Same-Switch SSD -> GPU HBM P2P 256B Periodic Corruption
#
# Performs:
#   1. Fail-closed NVMe disk preflight (requires raw/unused disk + exact serial)
#   2. Prints PCIe topology (GPU vs NVMe Root Port, upstream switch, MPS/MRRS, ACS)
#   3. Unbinds NVMe, loads mflashkv_target.ko (TRANSPORT=local, hbm=1), starts target_hbm_musa
#   4. Runs test_hbm_p2p_256b_repro (Write FUA + 0xAA pre-filled Read with 64B chunk map & 256B hex dump)
#   5. Stops owner & target, unloads module, rebinds native nvme driver
#   6. Independently reads the FUA-written block via CPU (/dev/nvmeXn1) to prove GPU HBM -> SSD Write was 100% intact
#
# Usage (must run as root / sudo):
#   sudo ./tools/repro_hbm_p2p_256b.sh <GPU_ID> <GPU_BDF> <NVME_BDF> <NVME_SERIAL> [BLOCK_ID=777] [ROUNDS=3] [SLEEP_SEC=0]
#
# Example on 10.20.32.17:
#   Same-Switch  (REPRO FAIL): sudo ./tools/repro_hbm_p2p_256b.sh 0 0000:18:00.0 0000:1a:00.0 S63UN30L201378
#   Cross-Switch (CTRL  PASS): sudo ./tools/repro_hbm_p2p_256b.sh 0 0000:18:00.0 0000:4d:00.0 S63UN30L201380

set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: Please run with sudo / root." >&2
  exit 2
fi

GPU_ID="${1:?Usage: $0 <GPU_ID> <GPU_BDF> <NVME_BDF> <NVME_SERIAL> [BLOCK_ID=777] [ROUNDS=3]}"
GPU_BDF="${2:?Missing GPU_BDF e.g. 0000:18:00.0}"
NVME_BDF="${3:?Missing NVME_BDF e.g. 0000:1a:00.0}"
NVME_SN="${4:?Missing NVME_SERIAL e.g. S63UN30L201378}"
BLOCK_ID="${5:-777}"
ROUNDS="${6:-3}"
SLEEP_SEC="${7:-0}"
DEPTH="${DEPTH:-256}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_DIR"

REPRO_BIN="build/musa-local/mp_31/d${DEPTH}/test_hbm_p2p_256b_repro"
for f in target/mflashkv_target.ko target/target_hbm_musa target/target_ctl "$REPRO_BIN"; do
  [ -e "$f" ] || { echo "ERROR: Missing $f. Build first: make target-hbm-musa TRANSPORT=local && make -j musa-local DEPTH=${DEPTH}" >&2; exit 1; }
done

echo "======================================================================"
echo "MFlashKV HBM P2P 256B Periodic Corruption Reproducer"
echo "  GPU:  id=$GPU_ID bdf=$GPU_BDF"
echo "  NVMe: bdf=$NVME_BDF serial=$NVME_SN"
echo "  Test: block=$BLOCK_ID rounds=$ROUNDS sleep_sec=$SLEEP_SEC depth=$DEPTH"
echo "======================================================================"

echo "=== [1/6] PCIe Topology & Link Parameters ==="
gpu_path="$(readlink -f "/sys/bus/pci/devices/$GPU_BDF")"
nvme_path="$(readlink -f "/sys/bus/pci/devices/$NVME_BDF")"
gpu_rp="$(printf '%s\n' "$gpu_path" | awk -F/ '{print $5}')"
nvme_rp="$(printf '%s\n' "$nvme_path" | awk -F/ '{print $5}')"
if [ "$gpu_rp" = "$nvme_rp" ]; then
  TOPO="SAME-SWITCH (RootPort=$gpu_rp)"
else
  TOPO="CROSS-SWITCH (GPU_RP=$gpu_rp != NVME_RP=$nvme_rp)"
fi
echo "Topology: $TOPO"
echo "GPU  sysfs: $gpu_path"
echo "NVMe sysfs: $nvme_path"
if command -v lspci >/dev/null 2>&1; then
  echo "--- GPU PCIe DevCtl/LnkSta ---"
  lspci -s "$GPU_BDF" -vv 2>/dev/null | grep -E "MaxPayload|MaxReadReq|LnkSta:|ACS" | head -n 6 || true
  echo "--- NVMe PCIe DevCtl/LnkSta ---"
  lspci -s "$NVME_BDF" -vv 2>/dev/null | grep -E "MaxPayload|MaxReadReq|LnkSta:|ACS" | head -n 6 || true
fi

HBM_PID=""
REPRO_RC=0
cleanup() {
  set +e
  if [ -n "$HBM_PID" ]; then
    kill -TERM "$HBM_PID" 2>/dev/null || true
    for _ in $(seq 1 15); do
      kill -0 "$HBM_PID" 2>/dev/null || break
      sleep 0.5
    done
    kill -KILL "$HBM_PID" 2>/dev/null || true
    wait "$HBM_PID" 2>/dev/null || true
  fi
  if [ -e /dev/mflashkv_target ]; then
    ./target/target_ctl stop 0 >/dev/null 2>&1 || true
  fi
  if [ -d /sys/module/mflashkv_target ]; then
    rmmod mflashkv_target || true
  fi
  if [ ! -e "/sys/bus/pci/devices/$NVME_BDF/driver" ]; then
    bash "$SCRIPT_DIR/mflashkv_safe_nvme.sh" rebind "$NVME_BDF" || true
  fi
  rm -f /tmp/repro_hbm_owner.log
}
trap cleanup EXIT

echo "=== [2/6] Fail-closed Disk Preflight & Unbind ==="
bash "$SCRIPT_DIR/mflashkv_safe_nvme.sh" unbind "$NVME_BDF" "$NVME_SN"

echo "=== [3/6] Load mflashkv_target.ko (hbm=1) & Start HBM Owner ==="
insmod target/mflashkv_target.ko bdfs="$NVME_BDF" serials="$NVME_SN" hbm=1 queue_count=1 queue_depth="$DEPTH"
./target/target_hbm_musa "$GPU_ID" 0 1 > /tmp/repro_hbm_owner.log 2>&1 &
HBM_PID=$!
for _ in $(seq 1 20); do
  if grep -q "HBM READY" /tmp/repro_hbm_owner.log 2>/dev/null; then break; fi
  sleep 0.25
done
cat /tmp/repro_hbm_owner.log
grep -q "HBM READY" /tmp/repro_hbm_owner.log || { echo "ERROR: target_hbm_musa failed to initialize"; exit 1; }

echo "=== [4/6] Run test_hbm_p2p_256b_repro ($TOPO) ==="
set +e
"$REPRO_BIN" "$GPU_ID" 0 1 "$BLOCK_ID" "$ROUNDS" "$SLEEP_SEC"
REPRO_RC=$?
set -e

echo "=== [5/6] Clean Stop, Unload & Rebind Native nvme ==="
kill -TERM "$HBM_PID"
wait "$HBM_PID" || true
HBM_PID=""
rmmod mflashkv_target
bash "$SCRIPT_DIR/mflashkv_safe_nvme.sh" rebind "$NVME_BDF"
trap - EXIT
rm -f /tmp/repro_hbm_owner.log

echo "=== [6/6] Independent CPU Verification of FUA-Written Block $BLOCK_ID ==="
sleep 1
CTRL="$(ls "/sys/bus/pci/devices/$NVME_BDF/nvme" | head -n 1)"
BLKDEV="/dev/${CTRL}n1"
python3 - "$BLKDEV" "$BLOCK_ID" "$((ROUNDS - 1))" <<'PY'
import sys
dev, blk, last_round = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
def pat(b, off, r):
    v = ((b * 37 + off * 13 + r * 29 + 0x5A) ^ 0xA5) & 0xFF
    if v in (0x00, 0xAA):
        v ^= 0x3C
    return v
exp = bytes(pat(blk, k, last_round) for k in range(4096))
with open(dev, "rb") as f:
    f.seek(blk * 4096)
    got = f.read(4096)
match = sum(1 for a, b in zip(got, exp) if a == b)
print(f"[CPU-VERIFY] {dev} block {blk} (last round={last_round}): {match}/4096 bytes match")
if match == 4096:
    print("[CPU-VERIFY] PASS: GPU HBM -> SSD (PCIe MRd by SSD) landed 4096/4096 intact on disk!")
else:
    print(f"[CPU-VERIFY] FAIL: {4096 - match} bytes differ on disk!")
    sys.exit(1)
PY

echo "======================================================================"
echo "Done ($TOPO): repro exit_code=$REPRO_RC (0=PASS, 1=CORRUPTION_REPRODUCED)"
echo "======================================================================"
exit "$REPRO_RC"
