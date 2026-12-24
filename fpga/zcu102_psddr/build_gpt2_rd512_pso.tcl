# build_gpt2_rd512_pso.tcl —— GEMM 宽装载研究(gemm-rd512 分支,2026-12-09):交付的 build_gpt2_pso.tcl 宏集 + ACC_GEMM_WT_RD512:
#   矩阵组 GEMM 的 F2W + FP16 权重一拍两行(512 位),经 matrix_mcif 的读口 2 → 平铺顶层 dmax_* → axi_rd_2path → PS 的 HP2 / HP3
#   (GEMM_HP23 让 block design 开这两个口);其余照旧走 HP0。给 gpt2_small_rd512、gemma3_270m_rd512 用,出 zcu102_gpt2_rd512_pso.bit。**不交付、没有建过**。
#   和 ACC_WT_HP3 都用 HP3,不能一起开。固件、权重包和交付的相同(权重基址 / 步长不按 64 字节对齐的 op 自动走一拍一行)。
#
#   宏集逐字写在这里(不拼接),理由同 build_llm_pso.tcl。用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_gpt2_rd512_pso.tcl
#   (或 run_cnn_ps.ps1 -Cfg gpt2_rd512)。前置同 build_llm_pso.tcl。
set CFG     gpt2_rd512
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
    -verilog_define ELEM_GELU \
    -verilog_define ELEM_GELU_NEW \
    -verilog_define GELU_PIPE7 \
    -verilog_define ACC_GEMM_WT_RD512 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set GEMM_HP23 1
set TAG  gpt2_rd512_pso
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
