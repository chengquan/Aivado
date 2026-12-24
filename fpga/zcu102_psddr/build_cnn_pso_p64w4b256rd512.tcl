# ★2026-12-16 预算切换实验补建(改进清单第 92 条):p64w4b512rd512 改 WT_BUF_LOG2_OVR=21(64×32 INT4,256 KB,卷积 512 装载)。
#   DSE 在 LUT 等效预算上限下选中、此前没建过的一档;下面的注释是从源脚本抄来的,宏以本文件为准。
# build_cnn_pso_p64w4b512rd512.tcl —— 纯 PS 平台上的 bit(p64w4b512rd512 档):p64w4rd512 那颗把权重缓存换成 512 KB。
#   2026-12-09 DSE 定稿时 DSE 给 VGG-16 选的就是这一套(64×32 + INT4 + 512 KB + 平台 512 + 卷积 512,估 404,806 拍 / 张);
#   交付的 vgg16.json 烧 1 MB 的 p64w4rd512(估 406,092,差 0.3%,在模型误差以内,和 ResNet-50 共用一颗、固件不用改)。
#   这个入口让 `aivado build vgg16` 能照 DSE 选的建;不在统一重建的必建清单里(docs/重建清单-2026-12-09.md),要不要建 owner 定。
#   固件要按 512 KB 切批:-DWT_CACHE_BYTES=524288 -DC8_WTDW=4。和 build_cnn_pso_p64w4b512.tcl 只差 ACC_CONV_WT_RD512 + CONV_HP23。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`。
#
#   用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_cnn_pso_p64w4b512rd512.tcl     (出 zcu102_cnn_pso_p64w4b512rd512.bit)
#         或 powershell -File run_cnn_ps.ps1 -Cfg p64w4b512rd512 -Plat only(在 cnn_pso_p64w4b512rd512/ 子目录里建)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>
set CFG     p64w4b256rd512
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
    -verilog_define WT_BUF_LOG2_OVR=21 \
    -verilog_define DISABLE_DEPTHWISE \
    -verilog_define I8_PC_GRP_FROM_DAT \
    -verilog_define I8_PC_PARAM_INTERLOCK \
    -verilog_define I8_DAT_ADDR \
    -verilog_define CONV_WT_FMT_SET=16'h0001 \
    -verilog_define ACC_CONV_WT_RD512 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set CONV_HP23 1
set TAG  cnn_pso_p64w4b256rd512
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
