# build_cnn_pso_p64b512.tcl —— 纯 PS 平台上的 bit(p64b512 档):CNN 64×32 阵列 + 512 KB 权重缓存,三个修复。
#   不交付;给 models/deploy/vgg16_buf512.json(VGG-16)。加:重标后的 DSE 给 VGG-16 选的是 64×32 / 512 KB / DW256
#   (估 7.65 ms;交付的 1 MB 那颗估 7.97 ms),这一颗用来在板上比。
#   和 build_cnn_pso_p64.tcl(交付给 vgg16、resnet50,1 MB)只差一个宏:WT_BUF_LOG2_OVR=22(2^22 位 = 512 KB),
#   激活缓存和交付那颗一样用默认值。固件要配 -DWT_CACHE_BYTES=524288(按 512 KB 切批)。
#   models/dse_to_build.py 仍然把 64×32 档的权重缓存写死成 23(1 MB,板验过的那颗);这颗上板比完再决定改不改。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`。
#
#   用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_cnn_pso_p64b512.tcl     (出 zcu102_cnn_pso_p64b512.bit)
#         或 powershell -File run_cnn_ps.ps1 -Cfg p64b512(在 cnn_pso_p64b512/ 子目录里建)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>
set CFG     p64b512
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
    -verilog_define CI8_TIN_T64 \
    -verilog_define TIN_T64 \
    -verilog_define CI8_ARR_TIN=64 \
    -verilog_define CI8_ARR_TOUT=32 \
    -verilog_define WT_BUF_LOG2_OVR=22 \
    -verilog_define DISABLE_DEPTHWISE \
    -verilog_define I8_PC_GRP_FROM_DAT \
    -verilog_define I8_PC_PARAM_INTERLOCK \
    -verilog_define I8_DAT_ADDR \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set TAG  cnn_pso_p64b512
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
