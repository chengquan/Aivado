# build_linux_pso.tcl —— 纯 PS 平台上起 biRISC-V Linux 的 bit(linux 档):SoC + 默认加速器(aivado_acc_flat.v,五个算子都编,Tout 8),
#   给板上 Linux 用:image/biriscv-linux-5.4-hvc0.elf(或 -ttyul0.elf),驱动 /dev/aivado_operator,用户态 acc_demo(sdk/linux/examples)。
#   取代 PL DDR4 平台上的 zcu102_linux.bit(fpga/zcu102 阶段②,2026-12-09 删了;改进清单 §22 第 26 条)。
#
#   宏集的来由:
#     DRAM_WIDE / TS_WIDE         SoC 侧 DRAM 256 位,走纯 PS 顶层的 g_hp256 那条路(cdc256 + dwconv + Pblock,所有交付 bit 都是这条)
#     POOL_T8 SOC_100MHZ UART_BIT_DIV=99   与交付 bit 相同的时钟 / 串口档(串口 1,000,000 波特)
#     不加 TOUT_T16 等:acc_demo 按 Tout 8 / Tin 16 写死(sdk/linux/examples/acc_demo.c 头注)。
#   仿真对照:tb/tb_soc 以同样的位宽和宏编(DRAM_DW=256 EXTRA_DEF="+define+TS_WIDE +define+POOL_T8 +define+SOC_100MHZ +define+UART_BIT_DIV=99"),
#     hvc0 镜像起到 shell,记录见 docs/rtl-cleanup/2026-12-09-pl-ddr-rm.md。
#   上板:xsct fpga/zcu102_psddr/board/boot_ps_program.tcl <bit>,再按 fpga/zcu102/上板操作-从零到Linux.md 用串口装载器灌镜像。
#
#   本文件只定档位、平铺顶层、要不要裁卷积、宏集;平台、IP、约束、实现策略全在 build_ps_common.tcl。
#   用法:powershell -File fpga/zcu102_psddr/run_cnn_ps.ps1 -Cfg linux     (出 linux_pso/zcu102_linux_pso.bit)
#   前置:先在 fpga/zcu102_psddr 跑过 gen_ips_psddr.tcl。
set CFG     linux
set FLAT    aivado_acc_flat.v
set NO_CONV 0
set DEFS [list \
    -verilog_define DRAM_WIDE \
    -verilog_define TS_WIDE \
    -verilog_define POOL_T8 \
    -verilog_define SPLIT_POW2_SHIFT \
    -verilog_define SOC_100MHZ \
    -verilog_define UART_BIT_DIV=99 \
]
if {[info exists CNN_PS_DEFS_ONLY]} { return }
set PLAT only
set TAG  linux_pso
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
