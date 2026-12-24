# build_stage1.tcl —— Genesys2 阶段①(新板亮机探针)非工程模式构建(staging 目录内跑)
# staging 布局(由 run_stage1_bringup.sh 摆好):
#   rtl.f  rtl/<导出RTL树>  fpga_rtl/{genesys2_top.v,axi4_bram.v}
#   genesys2.xdc  mem_init.hex(程序镜像,$readmemh 烤进 bitstream)
# 用法: vivado -mode batch -source build_stage1.tcl
set PART xc7k325tffg900-2

# 1) 读导出 RTL(rtl.f 每行一个相对路径)
set fp [open "rtl.f" r]
set rtl_files {}
while {[gets $fp line] >= 0} {
    set line [string trim $line]
    if {$line eq "" || [string match "#*" $line]} { continue }
    # 仿真专用件不综合:flash 行为模型(真板是外部芯片)+ 04_Perip(tb 侧总线模型/任务库)
    if {[string match "*flash_model*" $line]} { continue }
    if {[string match "*04_Perip*" $line]} { continue }
    lappend rtl_files $line
}
close $fp
puts "INFO: rtl.f 共 [llength $rtl_files] 个文件"
read_verilog $rtl_files

# 2) 板级 RTL
read_verilog [glob fpga_rtl/*.v]

# 3) include 目录 = rtl/ 下所有含头文件的目录(.vh / *_defs.v / *_defines.v,
#    与 run 脚本的 VHINC 收集模式一致 —— CPU 侧头文件叫 biriscv_defs.v)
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
puts "INFO: include dirs: $incdirs"
set_property include_dirs $incdirs [current_fileset]

# 4) 约束
read_xdc genesys2.xdc

# 5) 综合(DRAM_WIDE=恒开配置,与全部 tb 一致;UART_BIT_DIV=433 → 50MHz/434≈115200)
synth_design -top genesys2_top -part $PART \
    -verilog_define DRAM_WIDE \
    -verilog_define UART_BIT_DIV=433 \
    -include_dirs $incdirs
report_utilization      -file post_synth_util.rpt
report_utilization -hierarchical -hierarchical_depth 4 -file post_synth_hier.rpt
report_timing_summary   -file post_synth_timing.rpt

# 6) 实现 + bitstream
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
write_checkpoint -force post_route_genesys2_top.dcp
report_power -file post_route_power_genesys2_top.rpt
write_bitstream -force genesys2_top.bit
puts "INFO: bitstream = [file normalize genesys2_top.bit]"
