# Genesys2 阶段②约束:DDR3/200MHz 系统时钟引脚由 MIG 生成的 XDC 管,这里只管外设。
set_property -dict { PACKAGE_PIN R19   IOSTANDARD LVCMOS33 } [get_ports { cpu_resetn }]
set_false_path -from [get_ports cpu_resetn]

set_property -dict { PACKAGE_PIN Y20   IOSTANDARD LVCMOS33 } [get_ports { uart_tx_in }]
set_property -dict { PACKAGE_PIN Y23   IOSTANDARD LVCMOS33 } [get_ports { uart_rx_out }]
set_false_path -from [get_ports uart_tx_in]
set_false_path -to   [get_ports uart_rx_out]

set_property -dict { PACKAGE_PIN T28   IOSTANDARD LVCMOS33 } [get_ports { led[0] }]
set_property -dict { PACKAGE_PIN V19   IOSTANDARD LVCMOS33 } [get_ports { led[1] }]
set_property -dict { PACKAGE_PIN U30   IOSTANDARD LVCMOS33 } [get_ports { led[2] }]
set_property -dict { PACKAGE_PIN U29   IOSTANDARD LVCMOS33 } [get_ports { led[3] }]
set_false_path -to [get_ports {led[*]}]

# QSPI flash(SCK 无约束——走 STARTUPE2/CCLK 配置引脚)
set_property -dict { PACKAGE_PIN U19   IOSTANDARD LVCMOS33 } [get_ports { qspi_cs }]
set_property -dict { PACKAGE_PIN P24   IOSTANDARD LVCMOS33 } [get_ports { qspi_dq[0] }]
set_property -dict { PACKAGE_PIN R25   IOSTANDARD LVCMOS33 } [get_ports { qspi_dq[1] }]
set_property -dict { PACKAGE_PIN R20   IOSTANDARD LVCMOS33 } [get_ports { qspi_dq[2] }]
set_property -dict { PACKAGE_PIN R21   IOSTANDARD LVCMOS33 } [get_ports { qspi_dq[3] }]
set_false_path -to   [get_ports {qspi_cs qspi_dq[*]}]
set_false_path -from [get_ports {qspi_dq[*]}]

# SW0:启动源选择(注意该 bank 为 LVCMOS12)
set_property -dict { PACKAGE_PIN G19   IOSTANDARD LVCMOS12 } [get_ports { sw0 }]
set_false_path -from [get_ports sw0]

# RISC-V 调试 JTAG —— 板载 USB(J17)FT2232 通道 B 直连 fabric(2026-07-11 换正解):
#   FT2232 通道 A=FPGA 配置 JTAG(专用引脚);通道 B 走普通 IO:AD27=SCK W27=MOSI
#   W28=MISO W29=SS,MPSSE 引擎按 JTAG 用即 TCK/TDI/TDO/TMS 一一对应 → 一根 USB
#   线直接 GDB,无需外接适配器、无需 BSCAN(jtag_dtm 为 clk 域过采样,tck 走
#   false_path 即可,不需 create_clock)。
set_property -dict { PACKAGE_PIN AD27 IOSTANDARD LVCMOS33 PULLDOWN true } [get_ports { ja_jtag_tck }]
set_property -dict { PACKAGE_PIN W29  IOSTANDARD LVCMOS33 PULLUP   true } [get_ports { ja_jtag_tms }]
set_property -dict { PACKAGE_PIN W27  IOSTANDARD LVCMOS33 PULLUP   true } [get_ports { ja_jtag_tdi }]
set_property -dict { PACKAGE_PIN W28  IOSTANDARD LVCMOS33 } [get_ports { ja_jtag_tdo }]
set_false_path -from [get_ports {ja_jtag_tck ja_jtag_tms ja_jtag_tdi}]
set_false_path -to   [get_ports ja_jtag_tdo]
# (备选:外接适配器走 PMOD JA 上排 —— JA1=TCK U27 / JA2=TMS U28 / JA3=TDI T26 / JA4=TDO T27,
#  把上面四行 PACKAGE_PIN 换回即可。)

set_property CFGBVS GND [current_design]
set_property CONFIG_VOLTAGE 1.8 [current_design]

# SoC 时钟(MMCM 从 ui_clk 分出)与 MIG 时钟域之间全走 axi_cdc 双时钟 FIFO,声明异步
set_clock_groups -asynchronous \
    -group [get_clocks -of_objects [get_pins u_mmcm_soc/CLKOUT0]] \
    -group [get_clocks -of_objects [get_pins u_mig/u_mig_ddr3_mig/u_ddr3_infrastructure/gen_mmcm.mmcm_i/CLKFBOUT]]
