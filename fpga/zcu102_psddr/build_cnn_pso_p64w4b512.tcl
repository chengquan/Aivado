# build_cnn_pso_p64w4b512.tcl —— 纯 PS 平台上的 bit(p64w4b512 档):p64w4 那颗(64×32 + INT4 权重档 + 三个修复)把权重缓存换成 512 KB。
#   不交付,对照用(改进清单第 28 条,docs/rtl-cleanup/2026-12-09-cnn-w4.md §5):DSE 在 INT4 权重下给 VGG-16 选的是 64×32 / 512 KB
#   (估 516,550 拍 / 张,1 MB 517,836,只差 0.25%,在模型误差以内);交付的 vgg16.json 仍烧 p64w4(1 MB):那颗和 ResNet-50 共用
#   (ResNet-50 在 INT4 下 DSE 选的就是 1 MB),INT8 时板上 512 KB 反而慢 4.5%。这个入口让 `aivado build vgg16` 能照 DSE 选的建;
#   要不要建、上板比,owner 定(不在 2026-12-09 那次统一重建的必建清单里)。
#   和 build_cnn_pso_p64w4.tcl 只差一个宏:WT_BUF_LOG2_OVR=22(2^22 位 = 512 KB)。固件要按 512 KB 切批:-DWT_CACHE_BYTES=524288 -DC8_WTDW=4。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`。
#
#   用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_cnn_pso_p64w4b512.tcl     (出 zcu102_cnn_pso_p64w4b512.bit)
#         或 powershell -File run_cnn_ps.ps1 -Cfg p64w4b512 -Plat only(在 cnn_pso_p64w4b512/ 子目录里建)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>
set CFG     p64w4b512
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
    -verilog_define CONV_WT_FMT_SET=16'h0001 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set TAG  cnn_pso_p64w4b512
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
