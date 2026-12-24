# build_cnn_pso_p32.tcl —— 纯 PS 平台上的 bit(p32档):CNN 32×32,三个 per-channel 修复。
#   交付给:vgg16_t32、resnet50_t32。
#   同一套算子侧宏集以前还有 PL DDR4 平台版 build_cnn_from_src.tcl(2026-12-09 随 PL 平台删了)。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`
#   来核对「DSE 选的 / 实际烧的」。
#
#   用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_cnn_pso_p32.tcl     (出 zcu102_cnn_pso_p32.bit)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>
set CFG     p32
set FLAT    aivado_acc_flat_pc.v
set NO_CONV 0
set DEFS [list \
    -verilog_define DRAM_WIDE \
    -verilog_define TS_WIDE \
    -verilog_define CI8_NARROW_ACC \
    -verilog_define TOUT_T32 \
    -verilog_define POOL_T32 \
    -verilog_define DISABLE_CONV \
    -verilog_define DISABLE_ELEM \
    -verilog_define DISABLE_MATRIX \
    -verilog_define SOC_100MHZ \
    -verilog_define UART_BIT_DIV=99 \
    -verilog_define SPLIT_POW2_SHIFT \
    -verilog_define CI8_TIN_T32 \
    -verilog_define TIN_T32 \
    -verilog_define DISABLE_DEPTHWISE \
    -verilog_define I8_PC_GRP_FROM_DAT \
    -verilog_define I8_PC_PARAM_INTERLOCK \
    -verilog_define I8_DAT_ADDR \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set TAG  cnn_pso_p32
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
