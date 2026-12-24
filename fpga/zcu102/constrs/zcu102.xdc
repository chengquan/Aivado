# ZCU102(XCZU9EG-2FFVB1156E)阶段①约束
#   引脚全部取自 Vivado 自带的板卡文件 xilinx.com:zcu102:part0:3.4
#   (data/xhub/boards/XilinxBoardStore/boards/Xilinx/zcu102/3.4/part0_pins.xml),
#   已与公开的 ZCU102 工程(pulp-platform/pulp 的 zcu102.xdc)交叉核对一致。
#   ZU+ 是 Zynq MPSoC:没有 CFGBVS / CONFIG_VOLTAGE(PL 配置由 PS 负责),故不设。

# 时钟:板载 125MHz 差分 sysclk
# 时钟脚从 G21/F21(125MHz,LVDS_25)改到 AL8/AL7:
#   G21/F21 在 **HD(高密度)IO bank**,那里没有能驱动 MMCM 的站点 ->
#   place_design 被 [DRC PLHDIO-4] 直接拒跑(综合查不出来,DRC 在 place 前才做)。
#   AL8/AL7 = user_si570_sysclk,是本板**板卡文件里唯一的**时钟接口,300MHz。
set_property -dict { PACKAGE_PIN AL8  IOSTANDARD DIFF_SSTL12 } [get_ports { sys_clk_p }]
set_property -dict { PACKAGE_PIN AL7  IOSTANDARD DIFF_SSTL12 } [get_ports { sys_clk_n }]
create_clock -name sysclk -period 3.332 [get_ports sys_clk_p]
# 若 place 报 "CLOCK_DEDICATED_ROUTE"(G21 与 MMCM 不同 clock region),放开下面一行:
# set_property CLOCK_DEDICATED_ROUTE ANY_CMT_COLUMN [get_nets clk125_ibuf]

# 复位按键 高有效(板卡文件:CPU Reset Push Button, Active High / rst_polarity=1)
set_property -dict { PACKAGE_PIN AM13 IOSTANDARD LVCMOS33 } [get_ports { cpu_reset }]
set_false_path -from [get_ports cpu_reset]

# UART:板载 CP2108 的 PL 通道(引脚名是 FPGA 视角)
#   uart2_PL_RX = 进 FPGA = SoC 的 RX;uart2_PL_TX = 出 FPGA = SoC 的 TX
set_property -dict { PACKAGE_PIN E13  IOSTANDARD LVCMOS33 } [get_ports { uart_rx_in }]
set_property -dict { PACKAGE_PIN F13  IOSTANDARD LVCMOS33 } [get_ports { uart_tx_out }]
set_false_path -from [get_ports uart_rx_in]
set_false_path -to   [get_ports uart_tx_out]

# 8 个用户 LED(GPIO_LED_0..7_LS,高有效)
set_property -dict { PACKAGE_PIN AG14 IOSTANDARD LVCMOS33 } [get_ports { led[0] }]
set_property -dict { PACKAGE_PIN AF13 IOSTANDARD LVCMOS33 } [get_ports { led[1] }]
set_property -dict { PACKAGE_PIN AE13 IOSTANDARD LVCMOS33 } [get_ports { led[2] }]
set_property -dict { PACKAGE_PIN AJ14 IOSTANDARD LVCMOS33 } [get_ports { led[3] }]
set_property -dict { PACKAGE_PIN AJ15 IOSTANDARD LVCMOS33 } [get_ports { led[4] }]
set_property -dict { PACKAGE_PIN AH13 IOSTANDARD LVCMOS33 } [get_ports { led[5] }]
set_property -dict { PACKAGE_PIN AH14 IOSTANDARD LVCMOS33 } [get_ports { led[6] }]
set_property -dict { PACKAGE_PIN AL12 IOSTANDARD LVCMOS33 } [get_ports { led[7] }]
set_false_path -to [get_ports {led[*]}]
