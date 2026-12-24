# ★2026-12-16 预算切换实验补建(改进清单第 92 条):p32fb64rd512(ResNet-20 交付)的阵列换成 64×32 + 三个 per-channel 修复(64 KB,卷积 512 装载;DSE 不设预算时给 ResNet-20 选的就是这一档)。
#   DSE 在 LUT 等效预算上限下选中、此前没建过的一档;下面的注释是从源脚本抄来的,宏以本文件为准。
# build_cnn_pso_p32fb64rd512.tcl —— 纯 PS 平台上的 bit(p32fb64rd512 档):ResNet-20 那颗(32×32 + POOL_AVG_FLOOR + 64 KB,不带三个修复)
#   再加 ACC_CONV_WT_RD512:INT8 卷积的权重一拍 512 位,经 HP2 / HP3(CONV_HP23)。
#   交付给:resnet20(2026-12-09 DSE 定稿,docs/重建清单-2026-12-09.md):卷积 512 装载缺省可选以后 DSE 在 32×32 上选它,
#   估 96,839 拍 / 张,256 位 100,277(快 3.4%,过 min_gain 3%)。p32fb64(256 位)那颗留作对照,清单 resnet20_rd256.json。
#   和 build_cnn_pso_p32fb64.tcl 只差一个宏 ACC_CONV_WT_RD512 和 tcl 变量 CONV_HP23。固件、权重包相同;
#   ⚠ ResNet-20 的权重布局没有像 VGG-16 / ResNet-50 那样逐层核对过 512 位的两条对齐要求(基址 64 字节、每趟位数 512 的整数倍;
#   段基址 4 KB 对齐、32×32 时一组 9·32·32 字节,按算式满足),不满足的那趟起跑检查拒绝(STATUS.err),上板第一张图就能看出来。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`。
#
#   用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_cnn_pso_p32fb64rd512.tcl     (出 zcu102_cnn_pso_p32fb64rd512.bit)
#         或 powershell -File run_cnn_ps.ps1 -Cfg p32fb64rd512 -Plat only(在 cnn_pso_p32fb64rd512/ 子目录里建)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>
set CFG     p64fb64rd512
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
    -verilog_define WT_BUF_LOG2_OVR=19 \
    -verilog_define DISABLE_DEPTHWISE \
    -verilog_define POOL_AVG_FLOOR \
    -verilog_define I8_PC_GRP_FROM_DAT \
    -verilog_define I8_PC_PARAM_INTERLOCK \
    -verilog_define I8_DAT_ADDR \
    -verilog_define ACC_CONV_WT_RD512 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set CONV_HP23 1
set TAG  cnn_pso_p64fb64rd512
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
