# 生成阶段② IP:MIG DDR3(Digilent 预设+ID 宽 4) + AXI 时钟域转换器(256bit)
# 用法: vivado -mode batch -source gen_ips.tcl   (在含 mig_qsoc.prj 的目录跑)
set PART xc7k325tffg900-2
file mkdir ./ip_repo
create_project managed_ip ./ip_proj -part $PART -force
set_property board_part digilentinc.com:genesys2:part0:1.1 [current_project]

# --- MIG DDR3(吃 Digilent mig.prj 预设,颗粒/引脚/1800MT 全配好) ---
create_ip -name mig_7series -vendor xilinx.com -library ip -module_name mig_ddr3 -dir ./ip_repo
set_property CONFIG.XML_INPUT_FILE [file normalize ./mig_qsoc.prj] [get_ips mig_ddr3]
generate_target all [get_ips mig_ddr3]

# --- AXI 时钟域转换器:SoC 50MHz ↔ MIG ui_clk(225MHz),256bit/ID4 ---
create_ip -name axi_clock_converter -vendor xilinx.com -library ip -module_name axi_cdc -dir ./ip_repo
set_property -dict [list \
    CONFIG.DATA_WIDTH {256} CONFIG.ID_WIDTH {4} \
    CONFIG.ADDR_WIDTH {32} \
] [get_ips axi_cdc]
generate_target all [get_ips axi_cdc]

synth_ip [get_ips mig_ddr3]
synth_ip [get_ips axi_cdc]
puts "IPGEN_DONE"
