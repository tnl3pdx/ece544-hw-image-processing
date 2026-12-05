#!/usr/bin/env bash
# Runs the testbenches in tb/ against the current hdl/ sources.
# Usage: run_regression.sh [bench ...]   (no args runs all)
# Env: VIVADO_BIN (default /tools/Xilinx/Vivado/2024.2/bin), WORK (default: new temp dir)
set -u

TB_DIR="$(cd "$(dirname "$0")" && pwd)"
HDL_DIR="$(cd "$TB_DIR/../hdl" && pwd)"
VIVADO_BIN="${VIVADO_BIN:-/tools/Xilinx/Vivado/2024.2/bin}"
WORK="${WORK:-$(mktemp -d /tmp/hip_regress.XXXXXX)}"

SV_CORE="$HDL_DIR/convolution_unit.sv $HDL_DIR/execution_unit.sv $HDL_DIR/fifo_param.sv $HDL_DIR/line_buffer.sv $HDL_DIR/magnitude_unit.sv $HDL_DIR/pt_op_transform.sv $HDL_DIR/sliding_window_2d.sv $HDL_DIR/transform_ctrl.sv"
V_RTL="$HDL_DIR/hip_transform_ctrl.v $HDL_DIR/hip_transform_ctrl_master_full_v1_0_M00_AXI.v $HDL_DIR/hip_transform_ctrl_slave_lite_v1_0_S00_AXI.v"

ALL_BENCHES=(hip_transform_ctrl_TB execution_unit_TB execution_unit_TB_lanes3 convolution_unit_golden_tb)

# name tb.sv sv-sources v-sources
run_bench() {
  local name=$1 tb=$2 sv=$3 v=$4
  local dir="$WORK/$name" top
  mkdir -p "$dir"
  top=$(grep -m1 -oP '^\s*module\s+\K\w+' "$tb")
  echo "== $name (top=$top)"
  (
    cd "$dir" || exit 1
    "$VIVADO_BIN/xvlog" -sv $sv "$tb" > xvlog_sv.log 2>&1 \
      || { echo "  compile failed: $dir/xvlog_sv.log"; exit 1; }
    if [ -n "$v" ]; then
      "$VIVADO_BIN/xvlog" $v > xvlog_v.log 2>&1 \
        || { echo "  compile (.v) failed: $dir/xvlog_v.log"; exit 1; }
    fi
    "$VIVADO_BIN/xelab" -timescale 1ns/1ps -debug off "$top" -s "sim_$name" > xelab.log 2>&1 \
      || { echo "  elaboration failed: $dir/xelab.log"; exit 1; }
    "$VIVADO_BIN/xsim" "sim_$name" -runall > sim.log 2>&1 \
      || { echo "  simulation did not run: $dir/sim.log"; exit 1; }
  ) || return 1

  if grep -Eq 'RESULT: PASS|^PASS' "$dir/sim.log" && ! grep -Eq 'RESULT: FAIL|^FAIL|ERROR|Error:|Fatal' "$dir/sim.log"; then
    echo "  PASS"
  else
    echo "  FAIL: see $dir/sim.log"
    return 1
  fi
}

select_bench() {
  case $1 in
    hip_transform_ctrl_TB)
      run_bench "$1" "$TB_DIR/hip_transform_ctrl_TB.sv" "$SV_CORE" "$V_RTL" ;;
    execution_unit_TB)
      run_bench "$1" "$TB_DIR/execution_unit_TB.sv" "$SV_CORE" "" ;;
    execution_unit_TB_lanes3)
      run_bench "$1" "$TB_DIR/execution_unit_TB.sv" "-d TB_NUM_LANES=3 $SV_CORE" "" ;;
    convolution_unit_golden_tb)
      run_bench "$1" "$TB_DIR/convolution_unit_golden_tb.sv" "$HDL_DIR/convolution_unit.sv" "" ;;
    *)
      echo "unknown bench: $1"; return 1 ;;
  esac
}

if [ $# -eq 0 ]; then
  set -- "${ALL_BENCHES[@]}"
fi

fail=0
for b in "$@"; do
  select_bench "$b" || fail=1
done

echo "logs: $WORK"
if [ $fail -eq 0 ]; then
  echo "ALL PASS"
else
  echo "REGRESSION FAILED"
fi
exit $fail
