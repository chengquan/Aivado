# build_cnn_pso_p64rd512.tcl —— 卷积权重宽装载研究(conv-rd512 分支,2026-12-09):交付的 build_cnn_pso_p64.tcl(64×32 阵列 + 1 MB 权重缓存)
#   宏集 + ACC_CONV_WT_RD512:INT8 卷积的权重一拍 512 位,走 conv_shell 自己的 M_AXI_WT_* → 平铺顶层 dmax_* → axi_rd_2path → PS 的 HP2 / HP3
#   (CONV_HP23 让 block design 开这两个口);激活 / 输出 / 参数照旧走 HP0。给 vgg16_rd512 / resnet50_rd512 两份研究清单用,出 zcu102_cnn_pso_p64rd512.bit。
#   **不交付、没有建过**。固件、权重 blob 和交付的相同(权重基址 64 字节对齐、每层位数是 512 的整数倍,两个模型全部层都满足,
#   docs/rtl-cleanup/2026-12-09-conv-rd512.md §2);不满足的 op 起跑检查拒绝(STATUS.err,不起跑)。
#   和 ACC_WT_HP3 都用 HP3,不能一起开。
#
#   宏集逐字写在这里(不拼接),理由同 build_cnn_pso_p64.tcl。用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_cnn_pso_p64rd512.tcl
#   (或 powershell -File fpga/zcu102_psddr/run_cnn_ps.ps1 -Cfg p64rd512 -Plat only)。前置同 build_cnn_pso_p64.tcl。
set CFG     p64rd512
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
    -verilog_define WT_BUF_LOG2_OVR=23 \
    -verilog_define DISABLE_DEPTHWISE \
    -verilog_define I8_PC_GRP_FROM_DAT \
    -verilog_define I8_PC_PARAM_INTERLOCK \
    -verilog_define I8_DAT_ADDR \
    -verilog_define ACC_CONV_WT_RD512 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set CONV_HP23 1
set TAG  cnn_pso_p64rd512
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
