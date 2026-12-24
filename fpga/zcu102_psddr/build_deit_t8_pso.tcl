# build_deit_t8_pso.tcl —— 纯 PS 平台上的 Tout 8 DeiT bit(deit_t8):build_deit_pso.tcl 去掉 TOUT_T16 / MATRIX_TOUT_T16 / EL_TOUT_T16,
#   其余宏逐字相同。不是交付 bit:给论文的 Tout 8 实验(DeiT-Small / ViT-Small 在 8×8 阵列上的整次前向)和 DSE 的 Tout 8 锚点
#   在纯 PS 平台上重测用(混合平台上的对应脚本 build_deit_t8.tcl 2026-12-09 删了;GPT-2 那一颗是 build_llm_t8_pso.tcl)。
#   DRAM 仍是 256 位,矩阵 / 逐元素口 128 位过升宽转换器(DSE-逐算子标定 §1.7 / §1.9)。
#   部署清单 models/deploy/deit_small_t8.json:固件是 acc_deit.c 的 deit_small_t8 变体(Tout 8、deit_layout_t8.h),
#   权重是 TS_TOUT=8 打的 deit_small_hw.bin,输入是 deit_small_x0_t8.bin。
#
#   用法:fpga/zcu102_psddr/run_cnn_ps.ps1 -Cfg deit_t8     (出 deit_t8_pso/zcu102_deit_t8_pso.bit)
set CFG     deit_t8
set FLAT    aivado_acc_flat.v
set NO_CONV 1
set DEFS [list \
    -verilog_define DRAM_WIDE \
    -verilog_define TS_WIDE \
    -verilog_define ACC_MAXI_DW=256 \
    -verilog_define DISABLE_CONV \
    -verilog_define DISABLE_CONVINT8 \
    -verilog_define POOL_T8 \
    -verilog_define s_WT_BUF_LOG2BITS=17 \
    -verilog_define MCIF_CREDIT_2X \
    -verilog_define ARB_MULTI_OUTSTANDING \
    -verilog_define SPLIT_MULTI_OUTSTANDING \
    -verilog_define XBAR_INORDER_ID \
    -verilog_define ELEM_GELU \
    -verilog_define SOC_100MHZ \
    -verilog_define UART_BIT_DIV=99 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set TAG  deit_t8_pso
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
