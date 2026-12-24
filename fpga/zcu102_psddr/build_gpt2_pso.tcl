# build_gpt2_pso.tcl —— 纯 PS 平台上的 bit(gpt2档):transformer 16×16,gelu_new 查表(GPT-2)。
#   交付给:gpt2_small、gemma3_270m(两者的 GELU 都是 tanh 式,查同一张 gelu_new 表)。
#   同一套算子侧宏集以前还有混合平台版 build_gpt2_soc100.tcl(2026-12-09 随混合平台删了)。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`
#   来核对「DSE 选的 / 实际烧的」。
#
#   用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_gpt2_pso.tcl     (出 zcu102_gpt2_pso.bit)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>
set CFG     gpt2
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
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set TAG  gpt2_pso
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
