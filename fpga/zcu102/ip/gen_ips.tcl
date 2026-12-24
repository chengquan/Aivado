# gen_ips.tcl —— 生成 ZCU102 阶段②(纯 PS 平台)板级顶层要的三个 IP:
#     axi_cdc    = AXI 时钟域转换器 128 位(SoC 时钟 ↔ S_AXI_HP0 时钟;DW = 128 / 64 的顶层用)
#     axi_cdc256 = 同上 256 位(DW = 256,TS_WIDE)
#     axi_dwconv = AXI 位宽转换 256 → 128(axi_cdc256 之后接 HP0 的 128 位口)
# 用法: vivado -mode batch -source gen_ips.tcl        (在 stage2 工作目录里跑)
# 前置: 本机 Vivado 装了 ZCU102 板卡文件(Vivado 自带 xhub 板库即有;
#        `get_board_parts *zcu102*` 应返回 xilinx.com:zcu102:part0:3.3/3.4)。
# 以前这里还生成 PL DDR4 控制器 ddr4_0(只有 PL DDR4 的板级顶层用),2026-12-09 随 PL DDR4 平台删了。
# 主仓库交付的 bit 用 fpga/zcu102_psddr/gen_ips_psddr.tcl(同样这三个 IP,参数也写在 Tcl 里)。
set PART       xczu9eg-ffvb1156-2-e
set BOARD_PART xilinx.com:zcu102:part0:3.4

file mkdir ./ip_repo
create_project managed_ip ./ip_proj -part $PART -force
# 板卡文件可能只装了 3.3;自动回退
if {[llength [get_board_parts -quiet $BOARD_PART]] == 0} {
    set cand [lsort [get_board_parts -quiet *zcu102*]]
    if {[llength $cand] == 0} {
        error "找不到 ZCU102 板卡文件。Vivado → Tools → Vivado Store → Boards 安装 zcu102,或 set_param board.repoPaths"
    }
    set BOARD_PART [lindex $cand end]
    puts "INFO: 回退到板卡 $BOARD_PART"
}
set_property board_part $BOARD_PART [current_project]

# --- AXI 时钟域转换器:SoC 时钟 ↔ HP0 时钟,128bit/ID4 ---
#     默认档(DW=128)用它,直连 HP0。
create_ip -name axi_clock_converter -vendor xilinx.com -library ip -module_name axi_cdc -dir ./ip_repo
set_property -dict [list \
    CONFIG.DATA_WIDTH {128} CONFIG.ID_WIDTH {4} \
    CONFIG.ADDR_WIDTH {32} \
    CONFIG.SI_CLK.FREQ_HZ {50000000} CONFIG.MI_CLK.FREQ_HZ {300000000} \
] [get_ips axi_cdc]
generate_target all [get_ips axi_cdc]

# --- DW = 256(TS_WIDE)的顶层:SoC 256 ─ axi_cdc256(跨时钟域)─ axi_dwconv(256→128)─ HP0 ---
create_ip -name axi_clock_converter -vendor xilinx.com -library ip -module_name axi_cdc256 -dir ./ip_repo
set_property -dict [list \
    CONFIG.DATA_WIDTH {256} CONFIG.ID_WIDTH {4} \
    CONFIG.ADDR_WIDTH {32} \
    CONFIG.SI_CLK.FREQ_HZ {50000000} CONFIG.MI_CLK.FREQ_HZ {300000000} \
] [get_ips axi_cdc256]
generate_target all [get_ips axi_cdc256]

create_ip -name axi_dwidth_converter -vendor xilinx.com -library ip -module_name axi_dwconv -dir ./ip_repo
set_property -dict [list \
    CONFIG.SI_DATA_WIDTH {256} CONFIG.MI_DATA_WIDTH {128} \
    CONFIG.ADDR_WIDTH {32} CONFIG.SI_ID_WIDTH {4} \
    CONFIG.SI_CLK.FREQ_HZ {300000000} CONFIG.MI_CLK.FREQ_HZ {300000000} \
] [get_ips axi_dwconv]
generate_target all [get_ips axi_dwconv]

synth_ip [get_ips axi_cdc]
synth_ip [get_ips axi_cdc256]
synth_ip [get_ips axi_dwconv]
puts "IPGEN_DONE"
