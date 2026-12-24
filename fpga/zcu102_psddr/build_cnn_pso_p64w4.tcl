# build_cnn_pso_p64w4.tcl —— 纯 PS 平台上的 bit(p64w4 档):CNN 64×32 阵列 + 1 MB 权重缓存,三个修复,INT8 卷积换成 INT4 权重档(W4A8)。
#   交付给:vgg16、resnet50(2026-12-09 起,改进清单第 28 条:每个模型用精度过线的最快格式;INT8 那颗 build_cnn_pso_p64.tcl 留作对照,
#   清单 models/deploy/vgg16_int8.json / resnet50_int8.json)。
#   和 build_cnn_pso_p64.tcl 只差一个宏:CONV_WT_FMT_SET=16'h0001(位号 = common/fmt/acc_fmt.vh 的 ACC_FMT:位 0 INT4;
#   缺省 16'h0002 = INT8)。权重 SRAM 一行 TIN 个 4 位权重、DRAM 里两两挤一个字节(低半字节在前),乘法前符号扩展成 8 位,
#   激活 / 累加 / 重量化 / 输出不变;1 MB 权重缓存装得下的权重个数翻倍。models/dse_to_build.py 在 DSE 选了 INT4 权重时指向这一个。
#   跑在它上面的:models/deploy/vgg16.json、resnet50.json(GPTQ 量化的 INT4 权重 + -DC8_WTDW=4 / wt_dw 4 的固件;
#   记录 docs/rtl-cleanup/2026-12-09-cnn-w4.md)。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`。
#
#   用法:cd fpga/zcu102_psddr && vivado -mode batch -source build_cnn_pso_p64w4.tcl     (出 zcu102_cnn_pso_p64w4.bit)
#         或 powershell -File run_cnn_ps.ps1 -Cfg p64w4 -Plat only(在 cnn_pso_p64w4/ 子目录里建)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>
set CFG     p64w4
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
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set TAG  cnn_pso_p64w4
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
