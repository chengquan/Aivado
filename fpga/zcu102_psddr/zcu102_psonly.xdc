# zcu102_psonly.xdc —— 纯 PS 平台(zcu102_top_psonly.v)的约束。
#   没有 MIG 了,以前由 ddr4_0 IP 自带 XDC 约束的 300 MHz Si570 时钟要自己约束(引脚取自板卡文件
#   zcu102/3.4/part0_pins.xml:user_si570_sysclk_p = AL8,_n = AL7,DIFF_SSTL12)。
#   其余外设与以前 PL DDR4 顶层的 zcu102_stage2.xdc(2026-12-09 删了)逐行相同(当时整段拷过来)。
set_property -dict { PACKAGE_PIN AL8 IOSTANDARD DIFF_SSTL12 } [get_ports sys_clk_p]
set_property -dict { PACKAGE_PIN AL7 IOSTANDARD DIFF_SSTL12 } [get_ports sys_clk_n]
create_clock -period 3.333 -name sys_clk_300 [get_ports sys_clk_p]

# 复位按键 高有效(板卡文件:CPU Reset Push Button, Active High)
set_property -dict { PACKAGE_PIN AM13 IOSTANDARD LVCMOS33 } [get_ports { cpu_reset }]
set_false_path -from [get_ports cpu_reset]

# UART:板载 CP2108 的 PL 通道(引脚名是 FPGA 视角)
set_property -dict { PACKAGE_PIN E13  IOSTANDARD LVCMOS33 } [get_ports { uart_rx_in }]
set_property -dict { PACKAGE_PIN F13  IOSTANDARD LVCMOS33 } [get_ports { uart_tx_out }]
set_false_path -from [get_ports uart_rx_in]
set_false_path -to   [get_ports uart_tx_out]

# 8 个用户 LED(高有效)
set_property -dict { PACKAGE_PIN AG14 IOSTANDARD LVCMOS33 } [get_ports { led[0] }]
set_property -dict { PACKAGE_PIN AF13 IOSTANDARD LVCMOS33 } [get_ports { led[1] }]
set_property -dict { PACKAGE_PIN AE13 IOSTANDARD LVCMOS33 } [get_ports { led[2] }]
set_property -dict { PACKAGE_PIN AJ14 IOSTANDARD LVCMOS33 } [get_ports { led[3] }]
set_property -dict { PACKAGE_PIN AJ15 IOSTANDARD LVCMOS33 } [get_ports { led[4] }]
set_property -dict { PACKAGE_PIN AH13 IOSTANDARD LVCMOS33 } [get_ports { led[5] }]
set_property -dict { PACKAGE_PIN AH14 IOSTANDARD LVCMOS33 } [get_ports { led[6] }]
set_property -dict { PACKAGE_PIN AL12 IOSTANDARD LVCMOS33 } [get_ports { led[7] }]
set_false_path -to [get_ports {led[*]}]

# 8 位用户 DIP 开关(GPIO bit8:1;bit0 在 RTL 里恒 1 = loader 走 UART)
set_property -dict { PACKAGE_PIN AN14 IOSTANDARD LVCMOS33 } [get_ports { dip_sw[0] }]
set_property -dict { PACKAGE_PIN AP14 IOSTANDARD LVCMOS33 } [get_ports { dip_sw[1] }]
set_property -dict { PACKAGE_PIN AM14 IOSTANDARD LVCMOS33 } [get_ports { dip_sw[2] }]
set_property -dict { PACKAGE_PIN AN13 IOSTANDARD LVCMOS33 } [get_ports { dip_sw[3] }]
set_property -dict { PACKAGE_PIN AN12 IOSTANDARD LVCMOS33 } [get_ports { dip_sw[4] }]
set_property -dict { PACKAGE_PIN AP12 IOSTANDARD LVCMOS33 } [get_ports { dip_sw[5] }]
set_property -dict { PACKAGE_PIN AL13 IOSTANDARD LVCMOS33 } [get_ports { dip_sw[6] }]
set_property -dict { PACKAGE_PIN AK13 IOSTANDARD LVCMOS33 } [get_ports { dip_sw[7] }]
set_false_path -from [get_ports {dip_sw[*]}]

# RISC-V 调试 JTAG → PMOD0(J55)接外部适配器(FT2232/HS2 等)
#   引脚取自公开的 pulp-platform/pulp ZCU102 工程(该工程正是把 PMOD0 当 JTAG 用)。
#   PMOD0 引脚序:[0]A20 [1]B20 [2]A22 [3]A21 [4]B21 [5]C21 [6]C22 [7]D21(均 LVCMOS33)
#   不接适配器时:TMS/TDI 上拉、TCK 下拉 → TAP 停在 test-logic-reset,不影响启动。
#   jtag_dtm 是在 clk 域过采样的伪 JTAG,tck 走 false_path 即可,不需要 create_clock。
set_property -dict { PACKAGE_PIN A21 IOSTANDARD LVCMOS33 PULLDOWN true } [get_ports { pmod_jtag_tck }]
set_property -dict { PACKAGE_PIN A20 IOSTANDARD LVCMOS33 PULLUP   true } [get_ports { pmod_jtag_tms }]
set_property -dict { PACKAGE_PIN B20 IOSTANDARD LVCMOS33 PULLUP   true } [get_ports { pmod_jtag_tdi }]
set_property -dict { PACKAGE_PIN A22 IOSTANDARD LVCMOS33 }              [get_ports { pmod_jtag_tdo }]
set_false_path -from [get_ports {pmod_jtag_tck pmod_jtag_tms pmod_jtag_tdi}]
set_false_path -to   [get_ports pmod_jtag_tdo]

# 跨时钟域约束(SoC 时钟对其余全部时钟异步)不在这里 —— 见 build_ps_common.tcl
#   (导出工程里是 fpga/zcu102/scripts/build_stage2.tcl)里 synth_design 之后的那段。
#   原因:XDC 文件不允许 `if`(Vivado 报 [Designutils 20-1307] 直接忽略),而稳健写法要判存在性;
#   放到 tcl 流程里就是普通 Tcl,能跑。用单 -group 的 set_clock_groups(该组对其余全部异步)。
