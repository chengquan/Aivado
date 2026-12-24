# build_llm_hp3_pso.tcl —— multi-hp 研究 step B:交付的 build_llm_pso.tcl 宏集 + ACC_WT_HP3:矩阵组的权重读单独一路
#   (matrix_mcif 的 u_mcif_rd_wt → SoC 的 u_accwt_rd_split → 顶层 cdc256 / dwidth_conv → PS 的 HP3),其余照旧走 HP0(2026-12-08 板上快 1.2%)。
#   出 zcu102_llm_hp3_pso.bit。不交付。和 ACC_MX_RD512 都用 HP3,不能一起开。
#
#   宏集逐字写在这里(不拼接),理由同 build_llm_pso.tcl。用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_llm_hp3_pso.tcl
#   (或 run_cnn_ps.ps1 -Cfg llm_hp3)。前置同 build_llm_pso.tcl。
set CFG     llm_hp3
set FLAT    aivado_acc_flat.v
set NO_CONV 1
set DEFS [list \
    -verilog_define DRAM_WIDE \
    -verilog_define TS_WIDE \
    -verilog_define TOUT_T16 \
    -verilog_define ACC_MAXI_DW=256 \
    -verilog_define MATRIX_TOUT_T16 \
    -verilog_define EL_TOUT_T16 \
    -verilog_define DISABLE_CONV \
    -verilog_define DISABLE_CONVINT8 \
    -verilog_define POOL_T8 \
    -verilog_define s_WT_BUF_LOG2BITS=17 \
    -verilog_define MCIF_CREDIT_2X \
    -verilog_define ARB_MULTI_OUTSTANDING \
    -verilog_define SPLIT_MULTI_OUTSTANDING \
    -verilog_define XBAR_INORDER_ID \
    -verilog_define RSZ_OUT_RD_PIPE=1 \
    -verilog_define SOC_100MHZ \
    -verilog_define UART_BIT_DIV=99 \
    -verilog_define GELU_PIPE7 \
    -verilog_define ACC_WT_HP3 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set WT_HP3 1
set TAG  llm_hp3_pso
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
