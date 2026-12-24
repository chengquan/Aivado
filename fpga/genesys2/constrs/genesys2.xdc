# Genesys2(XC7K325T-2FFG900C)阶段①约束 —— 引脚取自 Digilent 官方 Genesys-2-Master.xdc
# 时钟:板载 200MHz 差分晶振
set_property -dict { PACKAGE_PIN AD12  IOSTANDARD LVDS } [get_ports { sysclk_p }]
set_property -dict { PACKAGE_PIN AD11  IOSTANDARD LVDS } [get_ports { sysclk_n }]
create_clock -name sysclk -period 5.000 [get_ports sysclk_p]

# 复位按键(低有效)
set_property -dict { PACKAGE_PIN R19   IOSTANDARD LVCMOS33 } [get_ports { cpu_resetn }]
set_false_path -from [get_ports cpu_resetn]

# UART(板载 FTDI;Digilent 命名为 FTDI 视角)
set_property -dict { PACKAGE_PIN Y20   IOSTANDARD LVCMOS33 } [get_ports { uart_tx_in }]
set_property -dict { PACKAGE_PIN Y23   IOSTANDARD LVCMOS33 } [get_ports { uart_rx_out }]
set_false_path -from [get_ports uart_tx_in]
set_false_path -to   [get_ports uart_rx_out]

# LED 0..3
set_property -dict { PACKAGE_PIN T28   IOSTANDARD LVCMOS33 } [get_ports { led[0] }]
set_property -dict { PACKAGE_PIN V19   IOSTANDARD LVCMOS33 } [get_ports { led[1] }]
set_property -dict { PACKAGE_PIN U30   IOSTANDARD LVCMOS33 } [get_ports { led[2] }]
set_property -dict { PACKAGE_PIN U29   IOSTANDARD LVCMOS33 } [get_ports { led[3] }]
set_false_path -to [get_ports {led[*]}]

# 配置电压(Genesys2:CFGBVS GND / 1.8V 配置)
set_property CFGBVS GND [current_design]
set_property CONFIG_VOLTAGE 1.8 [current_design]
