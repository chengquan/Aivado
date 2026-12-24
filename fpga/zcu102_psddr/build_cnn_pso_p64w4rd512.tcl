# build_cnn_pso_p64w4rd512.tcl —— 纯 PS 平台上的 bit(p64w4rd512 档):p64w4 那颗(64×32 + 1 MB + 三个修复 + INT4 权重档)
#   再加 ACC_CONV_WT_RD512:INT8 卷积的权重一拍 512 位,走 conv_shell 自己的 M_AXI_WT_* → 平铺顶层 dmax_* → axi_rd_2path → PS 的 HP2 / HP3
#   (CONV_HP23 让 block design 开这两个口);激活 / 输出 / 参数照旧走 HP0。
#   交付给:resnet50、vgg16(2026-12-09 DSE 定稿,docs/重建清单-2026-12-09.md):卷积 512 装载缺省可选以后 DSE 给两者都选
#   64×32 + INT4 + 平台 512 + 卷积 512(ResNet-50 1 MB,估 3,397,290 拍;VGG-16 选 512 KB,估 404,806,和这颗 1 MB 的 406,092 差 0.3%,
#   和 ResNet-50 共用这一颗,512 KB 那颗是 build_cnn_pso_p64w4b512rd512.tcl)。
#   和 build_cnn_pso_p64w4.tcl 只差一个宏 ACC_CONV_WT_RD512 和 tcl 变量 CONV_HP23。固件、权重包和 p64w4 的相同
#   (权重基址 64 字节对齐、每趟权重位数是 512 的整数倍,两个模型全部层都满足,docs/rtl-cleanup/2026-12-09-conv-rd512.md §2;
#   INT4 + 512 在算子台 32×32 / 64×32 都逐位对过,同文 §3)。和 ACC_WT_HP3 都用 HP3,不能一起开。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`。
#
#   用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_cnn_pso_p64w4rd512.tcl     (出 zcu102_cnn_pso_p64w4rd512.bit)
#         或 powershell -File run_cnn_ps.ps1 -Cfg p64w4rd512 -Plat only(在 cnn_pso_p64w4rd512/ 子目录里建)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>
set CFG     p64w4rd512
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
    -verilog_define CONV_WT_FMT_SET=16'h0001 \
    -verilog_define ACC_CONV_WT_RD512 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set CONV_HP23 1
set TAG  cnn_pso_p64w4rd512
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
