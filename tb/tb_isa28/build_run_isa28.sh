#!/bin/bash
# isa28_fetch_dec 对拍:生成向量(Python 真相) → Verilator 仿真比对
#   iverilog -> Verilator(全仓库统一一个仿真器)
set -e
cd "$(dirname "$0")"
. "$(cd ../../src/operator/tb_common && pwd)/verilator_env.sh" || exit 1
python3 gen_vectors.py || exit 1
$VERILATOR $VL_COMMON --top-module tb_isa28 -o tb_isa28 --Mdir build_vl \
  tb_isa28.v ../../src/core/isa28_fetch_dec.v || exit 1
SIMOUT=$(./build_vl/tb_isa28 2>&1)
printf '%s\n' "$SIMOUT"
# 退出码 = 判据行在不在(编译失败、仿真失败也都非 0;规矩见 formal/cosim/cosim_verdict.sh)
printf '%s\n' "$SIMOUT" | grep -qF "tb_isa28 PASS"
