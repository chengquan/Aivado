# build_cnn_pso_p32fb64t.tcl —— 研究 bit(B6-5,不交付):交付给 resnet20 的 p32fb64 那颗,INT8 卷积只编进整层缩放(TENSOR)。
#   和 build_cnn_pso_p32fb64.tcl 只差一个宏:CONV_WT_SCALE_SET=8'h02(位号 = common/fmt/acc_fmt.vh 的 WT_SCALE 编码,
#   缺省 8'h06 = TENSOR + CHANNEL)。ResNet-20 的固件(acc_r20pack)用 pc_mode = 0(整层右移),用不到逐通道参数的
#   装载 / 缓冲 / 延迟线,这颗 bit 把它们去掉:数值不变,只省面积。设计依据 docs/B6-逐算子精度-设计.md §2.4、附录 A.2
#   (16×16 档这套通路约 14.0k LUT / 9.3k FF);32×32 档省多少要这颗 bit 的 post-route 报告来定。
#   上板判据(设计 §5.2):ResNet-20 的 20 张 resF 与交付 golden 逐字节相同 —— 交付清单 resnet20.json 换这颗 bit 跑。
#   在这颗 bit 上写 pc_mode = 1 会报配置错误 cfg_err[5](STATUS.err),见 src/operator/ops/conv/conv_top.v 第 6 节。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   宏集逐字写在这里(不拼接),是因为 scripts/check_recipe_vs_deploy.py 和 scripts/build_bit.py 静态读 `-verilog_define`。
#
#   用法:powershell -File run_cnn_ps.ps1 -Cfg p32fb64t(在 cnn_pso_p32fb64t/ 子目录里建,出 zcu102_cnn_pso_p32fb64t.bit)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>
set CFG     p32fb64t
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
    -verilog_define CONV_WT_SCALE_SET=8'h02 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set TAG  cnn_pso_p32fb64t
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
