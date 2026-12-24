# build_stage2.tcl —— ZCU102 阶段②(纯 PS 平台 + UART 装载器)非工程模式构建,在 stage2 staging 目录跑。
#   纯 PS 平台:RISC-V 的全部 DRAM 地址都经 S_AXI_HP0 进 PS DDR4(axi_router_psonly:0x8000_0000.. → PS 0x4000_0000..,
#   0xC000_0000.. → PS 0x0..);只有 0x8F00_0000 的装载器 ROM 在 PL 里。板上不用 PL DDR4(PL DDR4 平台 2026-12-09 删了,
#   以前这份脚本建的是只有 PL DDR4 的板级顶层,产物 zcu102_linux.bit;那一版在 git 历史里)。
#   PS 配置、Pblock 和实现策略与主仓库交付的 bit(fpga/zcu102_psddr/build_ps_common.tcl)同一套。
# 布局:rtl.f rtl/ fpga_rtl/{axi4_bram,axi_router_psonly,zcu102_top_psonly}.v
#      zcu102_psonly.xdc loader_init.hex ip_repo/*/*.xci
#      (gen_ips.tcl 出三个:axi_cdc / axi_cdc256 / axi_dwconv;下面按 ip_repo 实有的读,不写死)
# 产物:zcu102_ps.bit + psu_init.tcl(上板:xsct program_ps.tcl,FSBL 起 PS DDR → 烧 bit → psu_init → 解除 PS/PL 隔离)。
# 导出工程:导出器把本工程的宏写进下面的 synth_design,把「@HP_PORTS@」那一行换成读通路宏要另开的 HP 口(没有就保留)。
set PART xczu9eg-ffvb1156-2-e

# 必须建 in-memory 工程并设 board_part —— PS 块按板卡预设(apply_board_preset)配 PS DDR4 / MIO / 时钟。
create_project -in_memory -part $PART
set bp [get_board_parts -quiet xilinx.com:zcu102:part0:3.4]
if {[llength $bp] == 0} { set bp [lindex [lsort [get_board_parts -quiet *zcu102*]] end] }
if {$bp eq ""} { error "找不到 ZCU102 板卡文件,PS 块无法按板卡预设配置" }
set_property board_part $bp [current_project]
puts "INFO: board_part = $bp"

# ---- PS 块(PS DDR4 4 GB + S_AXI_HP0 128 位;读通路 512 的宏另开 HP2 / HP3,见 @HP_PORTS@ 那一行),wrapper 跟着综合 ----
create_bd_design ps_sys
set ps [create_bd_cell -type ip -vlnv [lindex [get_ipdefs -quiet *:zynq_ultra_ps_e:*] end] zynq_ps]
apply_bd_automation -rule xilinx.com:bd_rule:zynq_ultra_ps_e -config {apply_board_preset "1"} [get_bd_cells zynq_ps]
set_property -dict [list \
    CONFIG.PSU__USE__M_AXI_GP0 {0} CONFIG.PSU__USE__M_AXI_GP1 {0} CONFIG.PSU__USE__M_AXI_GP2 {0} \
    CONFIG.PSU__USE__S_AXI_GP2 {1} CONFIG.PSU__SAXIGP2__DATA_WIDTH {128} \
    CONFIG.PSU__USE__IRQ0 {0} CONFIG.PSU__USE__IRQ1 {0} \
    CONFIG.PSU__FPGA_PL0_ENABLE {1} CONFIG.PSU__CRL_APB__PL0_REF_CTRL__FREQMHZ {100} \
] [get_bd_cells zynq_ps]
make_bd_intf_pins_external [get_bd_intf_pins zynq_ps/S_AXI_HP0_FPD]
make_bd_pins_external      [get_bd_pins zynq_ps/saxihp0_fpd_aclk]
make_bd_pins_external      [get_bd_pins zynq_ps/pl_clk0]
make_bd_pins_external      [get_bd_pins zynq_ps/pl_resetn0]
# @HP_PORTS@ 读通路 256(只用 HP0):不另开 HP 口
validate_bd_design
generate_target all [get_files ps_sys.bd]
make_wrapper -files [get_files ps_sys.bd] -top -import
# psu_init.tcl:上板时 xsct 用它起 PS DDR、解除 PS/PL 隔离(program_ps.tcl)
set psu [glob -nocomplain [get_property DIRECTORY [current_project]]/*.gen/sources_1/bd/ps_sys/ip/*/psu_init.tcl]
if {$psu ne ""} { file copy -force [lindex $psu 0] ./psu_init.tcl; puts "INFO: psu_init.tcl -> [file normalize ./psu_init.tcl]" }

set fp [open "rtl.f" r]
set rtl_files {}
while {[gets $fp line] >= 0} {
    set line [string trim $line]
    if {$line eq "" || [string match "#*" $line]} { continue }
    if {[string match "*flash_model*" $line]} { continue }
    if {[string match "*04_Perip*" $line]} { continue }
    lappend rtl_files $line
}
close $fp
read_verilog $rtl_files
read_verilog [glob fpga_rtl/*.v]

# 【读 ip_repo 里实际有的那些 IP】,不写死:顶层按 DW 例化 axi_cdc(128)或 axi_cdc256 + axi_dwconv(256),
#   缺一个就是 ERROR: [Synth 8-439] module '...' not found —— 这类错只有真跑一次综合才看得见。
#   深度是 ip_repo/<ip>/<ip>.xci。
set _xcis [lsort [glob -nocomplain ip_repo/*/*.xci]]
if {[llength $_xcis] == 0} { error "ip_repo 下没有 .xci —— 先跑 gen_ips.tcl" }
foreach _x $_xcis { read_ip $_x ; puts "INFO: read_ip $_x" }

proc vh_dirs {root} {
    set dirs {}
    foreach f [glob -nocomplain -directory $root *] {
        if {[file isdirectory $f]} {
            set dirs [concat $dirs [vh_dirs $f]]
        } elseif {[string match *.vh $f] || [string match *_defs.v $f] || [string match *_defines.v $f]} {
            set d [file dirname $f]
            if {[lsearch -exact $dirs $d] < 0} { lappend dirs $d }
        }
    }
    return $dirs
}
set incdirs [vh_dirs rtl]
set_property include_dirs $incdirs [current_fileset]

read_xdc zcu102_psonly.xdc

# 把时钟档与波特率**显式写出**(100 MHz / 100 = 1M baud),不靠顶层与 uart_lite.v 的默认值碰巧配上 ——
#   「靠默认」在 Genesys2 上弄断过波特率(见那边脚本)。
#   换档必须两条一起改:SOC_50MHZ↔49 / SOC_80MHZ↔79 / SOC_87MHZ↔86,否则串口全乱码。
#   守卫:scripts/check_mmcm_divide.py 的判据④⑤。
#   -retiming 与主仓库纯 PS 那几颗相同(build_ps_common.tcl)。
synth_design -top zcu102_top_psonly -retiming \
    -verilog_define DRAM_WIDE \
    -verilog_define POOL_T8 \
    -verilog_define SOC_100MHZ \
    -verilog_define UART_BIT_DIV=99 \
    -include_dirs $incdirs
# (RISC-V JTAG 默认走 PMOD0 外接适配器,见 scripts/openocd_pmod.cfg。)
report_utilization -file post_synth_util.rpt
report_utilization -hierarchical -hierarchical_depth 3 -file post_synth_hier.rpt

# ---- 跨时钟域:SoC 时钟对其余全部时钟(HP 口时钟 / 系统时钟)声明异步 ----
# 跨域通路只有 axi_cdc / axi_cdc256 双时钟 FIFO。这段放在这里而不是 XDC 里:XDC 不支持 `if`。
# 单 -group 写法:Vivado 语义为「该组内时钟对设计里其余所有时钟异步」,正是所需。
set soc_clk [get_clocks -quiet -of_objects [get_pins -quiet u_mmcm_soc/CLKOUT0]]
if {[llength $soc_clk] > 0} {
    set_clock_groups -asynchronous -group $soc_clk
    puts "INFO: 异步时钟组已设:SoC 时钟 [get_property NAME $soc_clk] 对其余全部时钟异步"
} else {
    puts "CRITICAL WARNING: 没认出 SoC 时钟,跨域约束未设!"
}

opt_design
# ---- HP0 那条 256 位链(axi_cdc256 + axi_dwconv;读通路 512 时连同 HP2 / HP3 那几条)圈在靠近 PS 的时钟区域里,再用交付 bit 那套实现策略 ----
#   (fpga/zcu102_psddr/build_ps_common.tcl;不圈的话 HP 时钟域收不了口)
set pb_cells [get_cells -quiet -hier -filter \
    {(NAME =~ "*g_hp256.u_cdc256_hp*" || NAME =~ "*g_hp256.u_dwidth_conv_hp*" || NAME =~ "*u_cdc256_mx*" || NAME =~ "*u_dwidth_conv_mx*" || NAME =~ "*u_cdc256_hp3*" || NAME =~ "*u_dwidth_conv_hp3*") && IS_PRIMITIVE}]
puts "INFO: pblock 要圈的叶子单元数 = [llength $pb_cells]"
if {[llength $pb_cells] >= 1000} {
    create_pblock pb_hp256
    add_cells_to_pblock pb_hp256 $pb_cells
    resize_pblock pb_hp256 -add {CLOCKREGION_X1Y0:CLOCKREGION_X1Y2}
    set_property IS_SOFT FALSE [get_pblocks pb_hp256]
}
place_design -directive ExtraTimingOpt
phys_opt_design -directive AggressiveExplore
route_design -directive AggressiveExplore
phys_opt_design -directive AggressiveExplore
report_utilization    -file post_route_util.rpt
report_timing_summary -file post_route_timing.rpt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
puts "INFO: post-route WNS = $wns ns"
# 补齐「每次 build 留 post-route dcp + util/timing/power」(用户硬性要求)。
#   漏了的代价:bit 出了却无法事后换角重分析时序、无法对照资源/功耗。
#   守卫:scripts/check_build_artifacts.py
write_checkpoint -force post_route_zcu102_ps.dcp
report_power -file post_route_power_zcu102_ps.rpt
write_bitstream -force zcu102_ps.bit
puts "INFO: bitstream = [file normalize zcu102_ps.bit]"
