# build_stage2_isa28_linux.tcl  (派生自 build_stage2_isa28.tcl) —— 阶段② + ISA28 取指字 SECDED(保护窗口版)。
# 由 build_stage2.tcl 派生,仅加 3 个 ISA28 define、产物改名 genesys2_isa28_linux.bit。
# 窗口 = [0x80000000, 0x81000000):UART loader 灌进 DRAM 低 16MB 的【转码】裸机程序
# 受保护;loader 本体在 0x8F000000 boot BRAM(窗外,标准编码,零改动)。
# ★此 bit 窗内只能跑转码程序;SW0 必须拨上(UART loader);flash 自启动 Linux(未转码,
#   落窗内)会 fatal——属预期,别用 SW0=下。
set PART xc7k325tffg900-2

set fp [open "rtl.f" r]
set rtl_files {}
while {[gets $fp line] >= 0} {
    set line [string trim $line]
    if {$line eq "" || [string match "#*" $line]} { continue }
    if {[string match "*flash_model*" $line]} { continue }
    if {[string match "*04_Perip*" $line]} { continue }
    # per-channel requant 版互联硬 include convint8 defines,pool-only 导出没有该头
    # 且与 aivado_acc_flat.v 同名模块——本 bit 无 convint8,过滤之。
    # ★2026-09-23 复查:当年记的「导出器缺口,另报」**已经不成立** —— 现在的
    #   gui/export_project.py 只导出该配置对应的那一个 flat 顶层(src/ 里三个
    #   aivado_acc_flat*.v 都声明 module aivado_acc_flat,导出器会挑),新导出的 rtl.f
    #   里根本不会同时出现 _pc 与非 _pc。本过滤保留,只为兼容【旧的】导出树。
    if {[string match "*aivado_acc_flat_pc*" $line]} { continue }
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

# BIT_DIV 默认 24 → 25MHz/25 = 1M baud(send_image --baud 1000000)
synth_design -top genesys2_top_ddr -part $PART \
    -verilog_define DRAM_WIDE \
    -verilog_define POOL_T8 \
    -verilog_define UART_BIT_DIV=24 \
    -verilog_define ISA28 \
    -verilog_define {ISA28_WIN_BASE=32'h80000000} \
    -verilog_define {ISA28_WIN_END=32'h84000000} \
    -include_dirs $incdirs
report_utilization -file isa28l_post_synth_util.rpt
report_utilization -hierarchical -hierarchical_depth 3 -file isa28l_post_synth_hier.rpt

opt_design
place_design
route_design
report_utilization    -file isa28l_post_route_util.rpt
report_timing_summary -file isa28l_post_route_timing.rpt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
puts "INFO: post-route WNS = $wns ns"
# 取指路径专项:isa28 解码器穿越路径的时序单独报一份
report_timing -from [get_pins -hier -filter {NAME =~ *u_isa28_dec*}] -max_paths 8 \
    -file isa28l_dec_paths.rpt -quiet
# ★2026-10-02 补齐「每次 build 留 post-route dcp + util/timing/power」(用户硬性要求)。
#   漏了的代价:bit 出了却无法事后换角重分析时序、无法对照资源/功耗 ——
#   当年 build_cnn.tcl 只出 bit 不出 dcp 就吃过一次。守卫:scripts/check_build_artifacts.py
write_checkpoint -force post_route_genesys2_isa28_linux.dcp
report_power -file post_route_power_genesys2_isa28_linux.rpt
write_bitstream -force genesys2_isa28_linux.bit
puts "INFO: bitstream = [file normalize genesys2_isa28_linux.bit]"
