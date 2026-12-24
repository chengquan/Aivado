# build_llm_t8mx4r256_pso.tcl —— 2026-12-18 补实验 F4(改进清单第 97 条):Qwen2.5-0.5B 在 C_LUTeq 上限 6.5e5 / 7.0e5 下 DSE 选中、此前没建过的一档。
#   矩阵 / 逐元素阵列 8×8 + MX 算子(4 行 × 64 路,读口 256 位,权重全走 MXINT8),平台读通路 256 位。
#   宏集 = models/dse_to_build.py 的 build_config 在预算工具(scripts/paper_exp/zcu102_budget_switches.py)的上限下、阵列钉成 8×8、
#   权重格式取这一档的 MXINT8 时给的,逐字照抄(次序也是它的);和 build_llm_mx4r256_pso.tcl 比:三个 *_T16 换成 *_T8,MX_ROWS=4。
#   不是交付 bit。8×8 阵列配 MX 算子以前没建过、没上过板。
#   预测在建之前登记:docs/paper-data-2026-12-18/f4-prereg.json(提交 d9c142c1);结果见 docs/FPGA-补实验-结果-2026-12-18.md 第 3 节。
#
#   用法:fpga/zcu102_psddr/run_cnn_ps.ps1 -Cfg llm_t8mx4r256     (出 llm_t8mx4r256_pso/zcu102_llm_t8mx4r256_pso.bit)
set CFG     llm_t8mx4r256
set FLAT    aivado_acc_flat.v
set NO_CONV 1
set DEFS [list \
    -verilog_define DRAM_WIDE \
    -verilog_define TS_WIDE \
    -verilog_define TOUT_T8 \
    -verilog_define ACC_MAXI_DW=256 \
    -verilog_define MATRIX_TOUT_T8 \
    -verilog_define EL_TOUT_T8 \
    -verilog_define DISABLE_CONV \
    -verilog_define DISABLE_CONVINT8 \
    -verilog_define POOL_T8 \
    -verilog_define s_WT_BUF_LOG2BITS=17 \
    -verilog_define MCIF_CREDIT_2X \
    -verilog_define SOC_100MHZ \
    -verilog_define UART_BIT_DIV=99 \
    -verilog_define ARB_MULTI_OUTSTANDING \
    -verilog_define SPLIT_MULTI_OUTSTANDING \
    -verilog_define XBAR_INORDER_ID \
    -verilog_define RSZ_OUT_RD_PIPE=1 \
    -verilog_define GELU_PIPE7 \
    -verilog_define ACC_MX_OP \
    -verilog_define MX_ROWS=4 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set TAG  llm_t8mx4r256_pso
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
