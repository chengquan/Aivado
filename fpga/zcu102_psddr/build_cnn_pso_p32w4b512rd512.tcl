# ★2026-12-16 预算切换实验补建(改进清单第 92 条):p32w4 + WT_BUF_LOG2_OVR=22 + ACC_CONV_WT_RD512 / CONV_HP23(32×32 INT4,512 KB,卷积 512 装载)。
#   DSE 在 LUT 等效预算上限下选中、此前没建过的一档;下面的注释是从源脚本抄来的,宏以本文件为准。
# build_cnn_pso_p32w4.tcl —— 纯 PS 平台上的 bit(p32w4 档):vgg16_t32 / resnet50_t32 用的 p32 那颗,INT8 卷积换成 INT4 权重档(W4A8)。
#   交付给:vgg16_t32、resnet50_t32(2026-12-09 起,改进清单第 28 条;INT8 那颗 build_cnn_pso_p32.tcl 留作对照,清单 *_t32_int8.json)。
#   和 build_cnn_pso_p32.tcl 只差一个宏:CONV_WT_FMT_SET=16'h0001(位号 = common/fmt/acc_fmt.vh 的 ACC_FMT:位 0 INT4;
#   缺省 16'h0002 = INT8)。权重 SRAM 一行 TIN 个 4 位权重、DRAM 里两两挤一个字节(低半字节在前),乘法前符号扩展成 8 位,
#   激活 / 累加 / 重量化 / 输出不变。
#   跑在它上面的:models/deploy/vgg16_t32.json、resnet50_t32.json(GPTQ 量化的权重 + W4 固件;
#   记录 docs/rtl-cleanup/2026-12-09-conv-WT_SCALE-W4A8.md §5、docs/rtl-cleanup/2026-12-09-cnn-w4.md)。还没建、还没上板。
#   用法:powershell -File run_cnn_ps.ps1 -Cfg p32w4 -Plat only(在 cnn_pso_p32w4/ 子目录里建,出 zcu102_cnn_pso_p32w4.bit)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>
set CFG     p32w4b512rd512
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
    -verilog_define WT_BUF_LOG2_OVR=22 \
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
set TAG  cnn_pso_p32w4b512rd512
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
