# build_cnn_pso_p32fb64w4.tcl —— 研究 bit(B6-6,不交付):交付给 resnet20 的 p32fb64 那颗,INT8 卷积换成 INT4 权重档(W4A8)。
#   和 build_cnn_pso_p32fb64.tcl 只差一个宏:CONV_WT_FMT_SET=16'h0001(位号 = common/fmt/acc_fmt.vh 的 ACC_FMT:位 0 INT4;
#   缺省 16'h0002 = INT8)。权重 SRAM 一行 TIN 个 4 位权重、DRAM 里两两挤一个字节(低半字节在前),乘法前符号扩展成 8 位,
#   激活 / 累加 / 重量化 / 输出不变。同样大小的权重缓存装下的权重多一倍、权重的 DRAM 字节少一半。
#   ResNet-20 要用它,权重得按通道量化成 INT4 —— 最近舍入掉约 9.7 个百分点,GPTQ 在容许内
#   (docs/rtl-cleanup/2026-12-09-conv-WT_SCALE-W4A8.md),固件用 pc_mode = 1(逐通道参数);这条打包链和 golden 还没做。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`。
#
#   用法:powershell -File run_cnn_ps.ps1 -Cfg p32fb64w4(在 cnn_pso_p32fb64w4/ 子目录里建,出 zcu102_cnn_pso_p32fb64w4.bit)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>
set CFG     p32fb64w4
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
    -verilog_define WT_BUF_LOG2_OVR=19 \
    -verilog_define DISABLE_DEPTHWISE \
    -verilog_define POOL_AVG_FLOOR \
    -verilog_define CONV_WT_FMT_SET=16'h0001 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set TAG  cnn_pso_p32fb64w4
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
