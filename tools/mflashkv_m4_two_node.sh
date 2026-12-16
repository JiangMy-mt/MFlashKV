#!/usr/bin/env bash
# M4 Two-Node Cross-Host RoCEv2 Helper (aligned with main 7a13da6 examples/musa/{read,write}.cc)
# Usage:
#   Target host:    ./mflashkv_m4_two_node.sh target <SSD_BDF> <SSD_SERIAL> <HCA> <GID_INDEX> <RUN_DIR> [DEPTH=256]
#   Initiator host: ./mflashkv_m4_two_node.sh init <RUN_DIR> <GPU_ID> <HCA> <GID_INDEX> <BLOCK_ID> [DEPTH=256] [read|write] [INPUT_FILE]
set -euo pipefail

ROLE="${1:?Usage: $0 <target|init> ...}"
shift

if [ "$ROLE" = "target" ]; then
  BDF="${1:?Missing SSD_BDF}"
  SN="${2:?Missing SSD_SERIAL}"
  HCA="${3:?Missing HCA}"
  GID="${4:?Missing GID_INDEX}"
  DIR="${5:?Missing RUN_DIR}"
  DEPTH="${6:-256}"
  mkdir -p "$DIR"
  echo "[M4-TARGET] Loading mflashkv_target.ko (TRANSPORT=verbs) for $BDF ($SN) on $HCA gid=$GID depth=$DEPTH..."
  sudo insmod target/mflashkv_target.ko bdfs="$BDF" serials="$SN" hca="$HCA" gid_index="$GID" queue_count=1 queue_depth="$DEPTH"
  sudo target/target_ctl prepare 0 1 "$DIR/target.bin"
  echo "[M4-TARGET] Exported $DIR/target.bin. Copy it to initiator, then copy peer.bin back here."
  echo "[M4-TARGET] Waiting for $DIR/peer.bin..."
  while [ ! -s "$DIR/peer.bin" ]; do sleep 0.2; done
  sudo target/target_ctl connect 0 1 "$DIR/peer.bin"
  echo "[M4-TARGET] Connected! Press Enter on the initiator to run I/O; after initiator exits, run:"
  echo "            sudo target/target_ctl stop 0 && sudo rmmod mflashkv_target"
elif [ "$ROLE" = "init" ]; then
  DIR="${1:?Missing RUN_DIR}"
  GPU="${2:?Missing GPU_ID}"
  HCA="${3:?Missing HCA}"
  GID="${4:?Missing GID_INDEX}"
  BLK="${5:?Missing BLOCK_ID}"
  DEPTH="${6:-256}"
  OP="${7:-read}"
  INPUT="${8:-}"
  BIN="build/musa/mp_31/d${DEPTH}/${OP}"
  [ -x "$BIN" ] || { echo "Missing $BIN (build with: make -j musa DEPTH=${DEPTH})" >&2; exit 1; }
  echo "[M4-INIT] Running $BIN dir=$DIR gpu=$GPU hca=$HCA gid=$GID block=$BLK"
  if [ "$OP" = "write" ]; then
    [ -n "$INPUT" ] || { echo "Missing INPUT_FILE for write" >&2; exit 2; }
    exec "$BIN" "$DIR" "$GPU" "$HCA" "$GID" "$BLK" "$INPUT"
  else
    exec "$BIN" "$DIR" "$GPU" "$HCA" "$GID" "$BLK"
  fi
else
  echo "Unknown role '$ROLE' (expected target or init)" >&2
  exit 2
fi
