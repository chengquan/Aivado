# build_cnn_pso_p8w64.tcl —— 研究档(不交付):纯 PS 平台,CNN 8×8 阵列,读通路 / DRAM_DW = 64 位(tracker 27,窄平台)。
#   要量的:8×8 的 INT8 卷积一拍只收 64 位,DSE 说 64 位平台和 256 位一样快、省 1.5k LUT 左右(docs/DSE-逐算子标定.md §5.4.16);
#   统一重建那一轮建这一颗,和同一套宏换成 TS_WIDE 的 256 位那颗(或 128 位,两个宏都去掉)板上比 ResNet-20 的拍数。
#   宏集 = DSE 给 ResNet-20 钉 8×8 + rd=64 时导出的那一套(models/dse_to_build.py build_config;权重缓存 64 KB),
#   平台宏 TS_DW64:板级顶层 DW = 64,64 → 128 升宽后进 HP0(zcu102_top_psonly.v 的 g_hp64);装载器 ROM 64 位,
#   loader_init.hex 由 build_ps_common.tcl 在工作目录里重新打包(所以要在子目录里建)。
#   固件:ResNet-20 要按 8×8 阵列重编(-DTOUT=8 -DTIN=8,权重缓存 64 KB),交付的 32×32 固件不能直接用。
#
#   用法:mkdir -p run_p8w64 && cd run_p8w64 && vivado -mode batch -source ../build_cnn_pso_p8w64.tcl   (出 zcu102_cnn_pso_p8w64.bit)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。
set CFG     p8w64
set FLAT    aivado_acc_flat_pc.v
set NO_CONV 0
set DEFS [list \
    -verilog_define DRAM_WIDE \
    -verilog_define TS_DW64 \
    -verilog_define CI8_NARROW_ACC \
    -verilog_define TOUT_T8 \
    -verilog_define POOL_T8 \
    -verilog_define CI8_TIN_T8 \
    -verilog_define TIN_T8 \
    -verilog_define WT_BUF_LOG2_OVR=19 \
    -verilog_define DISABLE_CONV \
    -verilog_define DISABLE_ELEM \
    -verilog_define DISABLE_MATRIX \
    -verilog_define DISABLE_DEPTHWISE \
    -verilog_define SOC_100MHZ \
    -verilog_define UART_BIT_DIV=99 \
    -verilog_define SPLIT_POW2_SHIFT \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set TAG  cnn_pso_p8w64
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
