#!/usr/bin/env bash
# M4 Two-Node Cross-Host RoCEv2 Verification Helper
# Usage (on Target host):    ./mflashkv_m4_two_node.sh target <SSD_BDF> <SSD_SERIAL> <HCA> <GID_INDEX> <SHARED_DIR> [DEPTH=256]
# Usage (on Initiator host): ./mflashkv_m4_two_node.sh init <HCA> <GID_INDEX> <SHARED_DIR> <BLOCK> <REF_FILE> [EXTRA_ARGS...]
set -euo pipefail
ROLE="${1:?Usage: $0 <target|init> ...}"
shift
if [ "$ROLE" = "target" ]; then
  BDF="$1"; SN="$2"; HCA="$3"; GID="$4"; DIR="$5"; DEPTH="${6:-256}"
  mkdir -p "$DIR"
  echo "[M4-TARGET] Preparing $BDF ($SN) on $HCA gid=$GID depth=$DEPTH..."
  sudo insmod target/mflashkv_target.ko bdfs="$BDF" serials="$SN" hca="$HCA" gid_index="$GID" queue_count=1 queue_depth="$DEPTH"
  sudo target/target_ctl prepare 0 1 "$DIR/target.bin"
  echo "[M4-TARGET] Waiting for $DIR/peer.bin from initiator..."
  while [ ! -s "$DIR/peer.bin" ]; do sleep 0.2; done
  sudo target/target_ctl connect 0 1 "$DIR/peer.bin"
  touch "$DIR/connected"
  echo "[M4-TARGET] Connected! Run target/target_ctl stop 0 && sudo rmmod mflashkv_target after initiator exits."
elif [ "$ROLE" = "init" ]; then
  HCA="$1"; GID="$2"; DIR="$3"; BLK="$4"; REF="$5"; shift 5
  echo "[M4-INIT] Running MUSA RoCEv2 read on $HCA gid=$GID block=$BLK..."
  exec build/musa/mp_31/read "$DIR" "$HCA" "$GID" "$BLK" "$REF" "$@"
else
  echo "Unknown role '$ROLE' (expected target or init)" >&2
  exit 2
fi
