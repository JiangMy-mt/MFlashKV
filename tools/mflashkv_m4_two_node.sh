#!/usr/bin/env bash
set -euo pipefail
umask 077

fail() { echo "[M4] $*" >&2; exit 1; }
usage() {
  cat >&2 <<EOF
Usage: $0 ROLE ... (from the repository root)
  probe-hbm  SSD_BDF HCA GID_INDEX TARGET_GPU
  target     SSD_BDF SSD_SERIAL HCA GID_INDEX RUN_DIR [DEPTH]
  target-hbm SSD_BDF SSD_SERIAL HCA GID_INDEX RUN_DIR TARGET_GPU [DEPTH]
  init|init-hbm RUN_DIR GPU_ID HCA GID_INDEX BLOCK_ID [DEPTH] [read|write|verify] [INPUT_FILE]
EOF
  exit 2
}

check_depth() { [[ $1 =~ ^(256|512|1024|2048)$ ]] || usage; }
check_hbm() {
  local port="/sys/class/infiniband/$HCA/ports/1" info
  [[ $BDF =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ && $GPU =~ ^[0-9]+$ ]] || usage
  [[ $HCA =~ ^mlx5_(bond_)?[0-9]+$ && $GID =~ ^[0-9]{1,3}$ ]] || usage
  [[ -x target/target_hbm_musa ]] || fail 'Build make target-hbm-musa TRANSPORT=verbs first'
  [[ $(cat "$port/state") == '4: ACTIVE' && $(cat "$port/gid_attrs/types/$GID") == 'RoCE v2' ]] ||
    fail "$HCA port 1 must be ACTIVE with a RoCE v2 GID at index $GID"
  echo "[M4] HCA=$HCA PCI=$(basename "$(readlink -f "/sys/class/infiniband/$HCA/device")") GID=$GID"
  info=$(target/target_hbm_musa probe "$GPU" "$HCA")
  echo "$info"
  GPU_BDF=$(awk '/^HBM BDF: / {print tolower($3)}' <<< "$info")
  [[ $GPU_BDF =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]] || fail 'Cannot identify target GPU'
  tools/mflashkv_hbm_topo_gate.sh "$GPU_BDF" "$BDF"
}

abort_setup() {
  echo '[M4] Setup failed. Stopping target before unloading; NVMe rebind remains manual.' >&2
  if ! target/target_ctl stop 0; then
    echo '[M4] STOP failed. Keep owner and module alive; retry STOP before unloading.' >&2
    return
  fi
  if [[ -n ${OWNER_PID:-} ]]; then wait "$OWNER_PID" || true; fi
  rmmod mflashkv_target
}

start_hbm() {
  [[ $EUID == 0 ]] || fail 'Run target-hbm as root'
  [[ $SN != *,* && -n $SN && ${#SN} -le 20 ]] || usage
  [[ ! -d /sys/module/mflashkv_target ]] || fail 'mflashkv_target is already loaded'
  [[ -x target/target_ctl && -f target/mflashkv_target.ko ]] || fail 'Missing verbs target build'
  check_hbm
  [[ ! -L /sys/bus/pci/devices/$BDF/driver ]] || fail 'SSD still bound; no automatic unbind'
  tools/mflashkv_disk_preflight.sh "$BDF" "$SN"
  mkdir -m 700 -- "$DIR" || fail 'Use a fresh private target directory'
  insmod target/mflashkv_target.ko "${PARAMS[@]}" hbm=1
  trap abort_setup EXIT
  nohup target/target_hbm_musa --verbs "$GPU" 0 1 >"$DIR/owner.log" 2>&1 </dev/null &
  OWNER_PID=$!
  local deadline=$((SECONDS + 30))
  until grep -q '^HBM READY: .*probe=0$' "$DIR/owner.log"; do
    kill -0 "$OWNER_PID" 2>/dev/null && (( SECONDS < deadline )) || fail "HBM owner not ready; see $DIR/owner.log"
    sleep 0.2
  done
  [[ $(awk '/^HBM BDF: / {print tolower($3)}' "$DIR/owner.log") == "$GPU_BDF" ]] || fail 'GPU changed after probe'
  target/target_ctl prepare 0 1 "$DIR/target.bin"
}

ROLE=${1:-}
[[ -n $ROLE ]] || usage
shift

if [[ $ROLE == probe-hbm ]]; then
  [[ $# == 4 ]] || usage
  BDF=$1 HCA=$2 GID=$3 GPU=$4
  check_hbm
elif [[ $ROLE == target || $ROLE == target-hbm ]]; then
  BDF="${1:?Missing SSD_BDF}"
  SN="${2:?Missing SSD_SERIAL}"
  HCA="${3:?Missing HCA}"
  GID="${4:?Missing GID_INDEX}"
  DIR="${5:?Missing RUN_DIR}"
  if [[ $ROLE == target-hbm ]]; then
    (( $# == 6 || $# == 7 )) || usage
    GPU=$6 DEPTH=${7:-256}
  else
    (( $# <= 6 )) || usage
    DEPTH=${6:-256}
  fi
  check_depth "$DEPTH"
  PARAMS=(bdfs="$BDF" serials="$SN" hca="$HCA" gid_index="$GID" queue_count=1 queue_depth="$DEPTH")
  if [[ $ROLE == target-hbm ]]; then
    start_hbm
  else
    mkdir -p -- "$DIR"
    [[ ! -e $DIR/target.bin && ! -e $DIR/peer.bin ]] || fail 'Use a fresh target directory'
    sudo insmod target/mflashkv_target.ko "${PARAMS[@]}"
    sudo target/target_ctl prepare 0 1 "$DIR/target.bin"
  fi
  echo "[M4-TARGET] Exported $DIR/target.bin. Copy it to initiator, then copy peer.bin back here."
  echo "[M4-TARGET] Waiting for $DIR/peer.bin..."
  SIZE=$(stat -c %s -- "$DIR/target.bin")
  DEADLINE=$((SECONDS + 300))
  until [[ -f $DIR/peer.bin && ! -L $DIR/peer.bin && $(stat -c %s -- "$DIR/peer.bin") == "$SIZE" ]]; do
    (( SECONDS < DEADLINE )) || fail 'Timed out waiting for peer.bin'
    if [[ $ROLE == target-hbm ]]; then
      kill -0 "$OWNER_PID" 2>/dev/null || fail 'Lost HBM owner while waiting for peer.bin'
    fi
    sleep 0.2
  done
  if [[ $ROLE == target-hbm ]]; then
    target/target_ctl connect 0 1 "$DIR/peer.bin"
    trap - EXIT
    echo '[M4] Connected. Press Enter on initiator. After it exits, run sudo target/target_ctl stop 0 in another shell.'
    wait "$OWNER_PID" || fail "HBM owner failed; check $DIR/owner.log before unloading"
    echo '[M4] HBM owner exited. Unload with sudo rmmod mflashkv_target before rebinding the SSD.'
  else
    sudo target/target_ctl connect 0 1 "$DIR/peer.bin"
    echo '[M4] Connected. Press Enter on initiator. After it exits: sudo target/target_ctl stop 0 && sudo rmmod mflashkv_target'
  fi
elif [[ $ROLE == init || $ROLE == init-hbm ]]; then
  DIR="${1:?Missing RUN_DIR}"
  GPU="${2:?Missing GPU_ID}"
  HCA="${3:?Missing HCA}"
  GID="${4:?Missing GID_INDEX}"
  BLK="${5:?Missing BLOCK_ID}"
  DEPTH="${6:-256}"
  OP="${7:-read}"
  INPUT="${8:-}"
  check_depth "$DEPTH"
  [[ $OP == read && $# -le 7 || ( $OP == write || $OP == verify ) && $# == 8 && -n $INPUT ]] || usage
  [[ ! -e $DIR/peer.bin && ! -L $DIR/peer.bin ]] || fail 'Use a fresh initiator directory'
  BIN="build/musa/mp_31/d${DEPTH}/${OP}"
  if [[ $OP == verify ]]; then
    BIN="build/musa/mp_31/d${DEPTH}/test_roce_read"
    [ -x "$BIN" ] || { echo "Missing $BIN (build with: make -j musa musa-tests DEPTH=${DEPTH})" >&2; exit 1; }
  else
    [ -x "$BIN" ] || { echo "Missing $BIN (build with: make -j musa DEPTH=${DEPTH})" >&2; exit 1; }
  fi
  echo "[M4-INIT] Running $BIN dir=$DIR gpu=$GPU hca=$HCA gid=$GID block=$BLK"
  ARGS=("$DIR" "$GPU" "$HCA" "$GID" "$BLK")
  if [[ $OP != read ]]; then ARGS+=("$INPUT"); fi
  if [[ $ROLE == init-hbm ]]; then ARGS+=(--hbm); fi
  exec "$BIN" "${ARGS[@]}"
else
  usage
fi
