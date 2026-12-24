#!/bin/bash
# run_mx_soc.sh -- 整机仿真:biRISC-V 跑 acc_mx_selftest 固件,经 SoC 总线 → 控制 crossbar(窗口 4)→ mx_shell,
#   数据走 resizer → 数据 xbar → SoC 的 4KB 拆分器 / 仲裁器 → DRAM 模型。用的是 tb/tb_soc_mvm 那个台(同一套 RTL 文件选择),
#   编译开关 = 交付 LLM bit 里与总线有关的几个 + ACC_MX_OP。
#   用法(WSL):bash src/operator/ops/mx/tb/run_mx_soc.sh [nv|f6]
#     nv:MX 档多编进 NVFP4(MX_WT_FMT_SET = 0x3080 = 12416,和 zcu102_llm_mx_nv_pso.bit 同一个掩码),跑带 NVFP4 用例的固件
#     f6:MX 档多编进 MXFP6 E2M3(0x1880 = 6272,和 zcu102_llm_mx_f6_pso.bit 同一个掩码),跑带 MXFP6 用例的固件
set -e
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$_HERE/../../../../.." && pwd)"
SET=${1:-}
export EXTRA_DEFS="+define+ACC_MX_OP +define+MCIF_CREDIT_2X +define+ARB_MULTI_OUTSTANDING +define+SPLIT_MULTI_OUTSTANDING"
case "$SET" in
    nv) EXTRA_DEFS="$EXTRA_DEFS +define+MX_WT_FMT_SET=12416"; IMG=acc_mx_selftest_nv_sim.hex; FW=SIM_NV ;;
    f6) EXTRA_DEFS="$EXTRA_DEFS +define+MX_WT_FMT_SET=6272";  IMG=acc_mx_selftest_f6_sim.hex; FW=SIM_F6 ;;
    *)  IMG=acc_mx_selftest_sim.hex; FW=SIM ;;
esac
bash "$ROOT/sdk/baremetal/build_mx_selftest.sh" $FW
cd "$ROOT/tb/tb_soc_mvm"
SUF="_$(echo "$EXTRA_DEFS" | tr -cd '[:alnum:]' | tr 'A-Z' 'a-z')"
BIN="build_vl_dw256_v16$SUF/tb_soc_mvm"
[ -x "$BIN" ] || bash ./build.sh
SIMOUT=$("$BIN" +IMAGE="$ROOT/sdk/baremetal/build/mx/$IMG" +MAX_CYCLES=${MAX_CYCLES:-20000000} 2>&1)
printf '%s\n' "$SIMOUT" | grep -aE 'MXTEST|MX selftest|MAX_CYCLES|SIM_EXIT|exit|Error|error' | head -40
# 退出码 = 判据行在不在(不能拿 `… | grep | head` 的退出码当判据:那是 head 的,失败也是 0;见 formal/cosim/cosim_verdict.sh 的规矩)
printf '%s\n' "$SIMOUT" | grep -qaF "[MXTEST] RESULT PASS"
