# build_deit_t8p128_pso.tcl —— 2026-12-18 补实验 F4(改进清单第 97 条):DeiT-Small 在 C_LUTeq 上限 4.0e5 下 DSE 选中、此前没建过的一档。
#   矩阵 / 逐元素阵列 8×8(FP16),平台读通路 128 位(不带 TS_WIDE:SoC 的 DRAM 路 128 位,矩阵 / 逐元素口 128 位直通,没有升宽转换器)。
#   宏集 = models/dse_to_build.py 的 build_config 在预算工具(scripts/paper_exp/zcu102_budget_switches.py)的上限下、阵列钉成这一档时给的,
#   逐字照抄(次序也是它的);和 build_deit_t8_pso.tcl 只差 TS_WIDE(那颗多写的 TOUT_T8 / MATRIX_TOUT_T8 / EL_TOUT_T8 是 RTL 缺省档)。
#   不是交付 bit。纯 PS 平台上第一颗不带 TS_WIDE 的 transformer bit:装载器 ROM 由 build_ps_common.tcl 按 128 位重新打包。
#   预测在建之前登记:docs/paper-data-2026-12-18/f4-prereg.json(提交 d9c142c1);结果见 docs/FPGA-补实验-结果-2026-12-18.md 第 3 节。
#
#   用法:fpga/zcu102_psddr/run_cnn_ps.ps1 -Cfg deit_t8p128     (出 deit_t8p128_pso/zcu102_deit_t8p128_pso.bit)
set CFG     deit_t8p128
set FLAT    aivado_acc_flat.v
set NO_CONV 1
set DEFS [list \
    -verilog_define DRAM_WIDE \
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
    -verilog_define ELEM_GELU \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set TAG  deit_t8p128_pso
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
