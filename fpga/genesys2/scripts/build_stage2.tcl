# build_stage2.tcl —— 阶段②(DDR3+装载器)非工程模式构建,在 stage2 staging 目录跑。
# 布局:rtl.f rtl/ fpga_rtl/{axi4_bram,axi_router2,genesys2_top_ddr}.v
#      genesys2_stage2.xdc loader_init.hex ip_repo/{mig_ddr3,axi_cdc}/*.xci
set PART xc7k325tffg900-2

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

read_ip ip_repo/mig_ddr3/mig_ddr3.xci
read_ip ip_repo/axi_cdc/axi_cdc.xci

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

read_xdc genesys2_stage2.xdc

# UART_BIT_DIV=24 → 25.00MHz/25 = 1M baud(host --baud 1000000)(装载 11MB 镜像 ~70s)
# ★2026-10-02:UART_BIT_DIV 从「靠 uart_lite.v 的默认值」改成**显式传**。
#   原因:那个**共享**默认 2026-10-01 被从 24 改成 99(为治 ZCU102 忘传档位宏就掉档),
#   而本脚本一个 UART define 都不传、本板时钟是 25MHz(genesys2_top_ddr 默认 ÷36)
#   ⇒ 波特率**无声从 1M 掉成 250k**,而本板是上过硅的(README.md:18,九算子全 PASS @1M baud)。
#   教训:改共享默认 = 改所有没显式传值的调用方。时钟与波特率是成对的量,成对地显式写。
#   ★本板顶层只有 SOC_50MHZ 一档可选、默认 25MHz,**没有 100MHz 档**;
#     TS_WIDE/256bit 通路本板也不存在 —— 别从 ZCU102 的脚本抄档位过来。
#   守卫:scripts/check_mmcm_divide.py 的判据④⑤ 机械核对本仓库每个板级 synth 脚本。
synth_design -top genesys2_top_ddr -part $PART \
    -verilog_define DRAM_WIDE \
    -verilog_define POOL_T8 \
    -verilog_define UART_BIT_DIV=24 \
    -include_dirs $incdirs
# (要走 J17 免外接适配器的 BSCAN 调试,在上面加一行 -verilog_define FPGA_BSCAN_JTAG,
#  并注意该模式下 PMOD JTAG 引脚不用;OpenOCD 配置见 openocd_genesys2.cfg 注释)
report_utilization -file post_synth_util.rpt
report_utilization -hierarchical -hierarchical_depth 3 -file post_synth_hier.rpt

opt_design
place_design
route_design
report_utilization    -file post_route_util.rpt
report_timing_summary -file post_route_timing.rpt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
puts "INFO: post-route WNS = $wns ns"
# ★2026-10-02 补齐「每次 build 留 post-route dcp + util/timing/power」(用户硬性要求)。
#   漏了的代价:bit 出了却无法事后换角重分析时序、无法对照资源/功耗 ——
#   当年 build_cnn.tcl 只出 bit 不出 dcp 就吃过一次。守卫:scripts/check_build_artifacts.py
write_checkpoint -force post_route_genesys2_linux.dcp
report_power -file post_route_power_genesys2_linux.rpt
write_bitstream -force genesys2_linux.bit
puts "INFO: bitstream = [file normalize genesys2_linux.bit]"
