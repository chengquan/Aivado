# build_hpbw.tcl —— HP 口带宽实验的 bit(不是交付 bit):PS(ZCU102 预设,4 GB PS-DDR)开 HP0..HP3(SAXIGP2..5,各 128 位),
#   每个口挂一个纯读压测主机,全部跑在 pl_clk0。VIO 控制和读数。
#   用法:cd fpga/zcu102_psddr/bwtest && vivado -mode batch -source build_hpbw.tcl      (HPBW_MHZ=250 可改时钟,默认 300)
#   输出:hpbw_<MHz>.bit / .ltx、psu_init.tcl、post_route_{timing,util,power}_hpbw_<MHz>.rpt、post_route_hpbw_<MHz>.dcp
#   (量数据用的那颗 bit 建于本脚本加 dcp / power 输出之前,其余步骤相同)
set PART xczu9eg-ffvb1156-2-e
set MHZ [expr {[info exists env(HPBW_MHZ)] ? $env(HPBW_MHZ) : 300}]
create_project -in_memory -part $PART
set bp [get_board_parts -quiet xilinx.com:zcu102:part0:3.4]
if {[llength $bp]==0} { set bp [lindex [lsort [get_board_parts -quiet *zcu102*]] end] }
set_property board_part $bp [current_project]

create_bd_design ps_sys
set ps [create_bd_cell -type ip -vlnv [lindex [get_ipdefs -quiet *:zynq_ultra_ps_e:*] end] zynq_ps]
apply_bd_automation -rule xilinx.com:bd_rule:zynq_ultra_ps_e -config {apply_board_preset "1"} [get_bd_cells zynq_ps]
set cfg [list CONFIG.PSU__USE__M_AXI_GP0 {0} CONFIG.PSU__USE__M_AXI_GP1 {0} CONFIG.PSU__USE__M_AXI_GP2 {0} \
              CONFIG.PSU__USE__IRQ0 {0} CONFIG.PSU__USE__IRQ1 {0} \
              CONFIG.PSU__FPGA_PL0_ENABLE {1} CONFIG.PSU__CRL_APB__PL0_REF_CTRL__FREQMHZ $MHZ]
foreach gp {2 3 4 5} { lappend cfg CONFIG.PSU__USE__S_AXI_GP$gp {1} CONFIG.PSU__SAXIGP${gp}__DATA_WIDTH {128} }
set_property -dict $cfg [get_bd_cells zynq_ps]
foreach n {0 1 2 3} {
    make_bd_intf_pins_external [get_bd_intf_pins zynq_ps/S_AXI_HP${n}_FPD]
    make_bd_pins_external      [get_bd_pins zynq_ps/saxihp${n}_fpd_aclk]
}
make_bd_pins_external [get_bd_pins zynq_ps/pl_clk0]
make_bd_pins_external [get_bd_pins zynq_ps/pl_resetn0]
validate_bd_design
generate_target all [get_files ps_sys.bd]
make_wrapper -files [get_files ps_sys.bd] -top -import
set psu [glob -nocomplain [get_property DIRECTORY [current_project]]/*.gen/sources_1/bd/ps_sys/ip/*/psu_init.tcl]
if {$psu ne ""} { file copy -force [lindex $psu 0] ./psu_init.tcl; puts "INFO: psu_init.tcl exported" }
puts "INFO: actual PL0 = [get_property CONFIG.PSU__CRL_APB__PL0_REF_CTRL__ACT_FREQMHZ [get_bd_cells zynq_ps]] MHz"

set vio_vlnv [lindex [lsort [get_ipdefs -quiet *:ip:vio:*]] end]
create_ip -vlnv $vio_vlnv -module_name vio_bw
set_property -dict [list CONFIG.C_NUM_PROBE_IN {11} CONFIG.C_NUM_PROBE_OUT {5} CONFIG.C_EN_PROBE_IN_ACTIVITY {0} \
    CONFIG.C_PROBE_IN0_WIDTH {32} CONFIG.C_PROBE_IN1_WIDTH {32} CONFIG.C_PROBE_IN2_WIDTH {32} CONFIG.C_PROBE_IN3_WIDTH {32} \
    CONFIG.C_PROBE_IN4_WIDTH {32} CONFIG.C_PROBE_IN5_WIDTH {32} CONFIG.C_PROBE_IN6_WIDTH {32} CONFIG.C_PROBE_IN7_WIDTH {32} \
    CONFIG.C_PROBE_IN8_WIDTH {32} CONFIG.C_PROBE_IN9_WIDTH {4} CONFIG.C_PROBE_IN10_WIDTH {16} \
    CONFIG.C_PROBE_OUT0_WIDTH {1} CONFIG.C_PROBE_OUT1_WIDTH {4} CONFIG.C_PROBE_OUT2_WIDTH {5} CONFIG.C_PROBE_OUT3_WIDTH {8} \
    CONFIG.C_PROBE_OUT4_WIDTH {5} CONFIG.C_PROBE_OUT1_INIT_VAL {0x1} CONFIG.C_PROBE_OUT2_INIT_VAL {0x8} \
    CONFIG.C_PROBE_OUT3_INIT_VAL {0xF} CONFIG.C_PROBE_OUT4_INIT_VAL {0x12}] [get_ips vio_bw]
generate_target all [get_ips vio_bw]
synth_ip [get_ips vio_bw]

read_verilog [list hp_rd_master.v hpbw_top.v]
synth_design -top hpbw_top -part $PART
opt_design
place_design -directive ExtraTimingOpt
phys_opt_design -directive AggressiveExplore
route_design -directive Explore
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
report_timing_summary -file post_route_timing_hpbw_$MHZ.rpt
report_utilization    -file post_route_util_hpbw_$MHZ.rpt
report_power          -file post_route_power_hpbw_$MHZ.rpt
write_checkpoint -force post_route_hpbw_$MHZ.dcp
write_bitstream -force hpbw_$MHZ.bit
write_debug_probes -force hpbw_$MHZ.ltx
puts "INFO: === HPBW BUILD DONE, MHz=$MHZ, WNS=$wns ==="
