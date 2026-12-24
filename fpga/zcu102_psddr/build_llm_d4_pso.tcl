# build_llm_d4_pso.tcl —— multi-hp 研究 step A:交付的 build_llm_pso.tcl 宏集原样,只加 MCIF_WT_CREDIT_4X(矩阵权重口 4 个突发的 credit)
#   和 R_MAXOUT_VAL=4(SoC 仲裁器给加速器 4 笔在途)。回答 2026-08「4 笔在途,仿真过、板上挂死」(2026-12-08 板上不挂,快 0.3%);出 zcu102_llm_d4_pso.bit。不交付。
#
#   宏集逐字写在这里(不拼接),理由同 build_llm_pso.tcl。用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_llm_d4_pso.tcl
#   (或 run_cnn_ps.ps1 -Cfg llm_d4)。前置同 build_llm_pso.tcl。
set CFG     llm_d4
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
    -verilog_define MCIF_WT_CREDIT_4X \
    -verilog_define R_MAXOUT_VAL=4 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set TAG  llm_d4_pso
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
