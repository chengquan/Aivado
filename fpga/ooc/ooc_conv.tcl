# ooc_conv.tcl -- 只把浮点卷积 conv_shell 单独综合一遍(out-of-context),看它在某一档能不能综合、占多少。
#
# 为什么要有这一步:交付的 bit 全部带 DISABLE_CONV,浮点卷积从来不进 Vivado。它的缓存 conv_buf 里
#   调试口(mem0 / mem1)的位宽若写成字面量,Tout ≥ 16 时权重那一组的取片越界(Synth 8-524 part-select out of range),
#   Tin = 32 / 64 时激活那一组把字截成 256 位(见 formal/README.md「浮点卷积的各档、DRAM 里的排布和 reuse」);
#   这个脚本是各档「能综合」的凭据,
#   仿真(Verilator 带 -Wno-WIDTH)看不到综合期的越界。同一套做法见 ooc_pool.tcl / ooc_dw.tcl。
#
# 用法(Vivado batch,不是 xsct):
#   cd fpga/ooc
#   vivado -mode batch -nojournal -nolog -source ooc_conv.tcl                     ;# 默认档:Tout 16 / Tin 16
#   vivado -mode batch -nojournal -nolog -source ooc_conv.tcl -tclargs 32 32      ;# Tout 32 / Tin 32
#   环境变量 OOC_SRC=<另一份 src 目录>(比如旧版本的,用来对照)、OOC_OUT=<报告放哪,默认当前目录>
#   -> ooc_conv_t<Tout>i<Tin>_util.rpt / _timing.rpt;最后一行 OOC-CONV … : SYNTH OK / SYNTH FAILED

set TOUT 16
set TIN 16
if {[llength $argv] >= 1} { set TOUT [lindex $argv 0] }
if {[llength $argv] >= 2} { set TIN [lindex $argv 1] }
set SRC ../../src
if {[info exists ::env(OOC_SRC)]} { set SRC $::env(OOC_SRC) }
set OUT .
if {[info exists ::env(OOC_OUT)]} { set OUT $::env(OOC_OUT) }
set tag "t${TOUT}i${TIN}"

proc vh_dirs {root} {
    set dirs {}
    foreach f [glob -nocomplain -directory $root *] {
        if {[file isdirectory $f]} { set dirs [concat $dirs [vh_dirs $f]]
        } elseif {[string match *.vh $f]} {
            set d [file dirname $f]
            if {[lsearch -exact $dirs $d] < 0} { lappend dirs $d }
        }
    }
    return $dirs
}
proc v_files {root} {
    set fs {}
    foreach f [glob -nocomplain -directory $root *] {
        if {[file isdirectory $f]} {
            # 不收测试台和 04_Perip(仿真用的外设模型,SystemVerilog 写法;与 ooc_acc_top.tcl 同一口径)
            if {[file tail $f] ne "tb" && [file tail $f] ne "sim" && [file tail $f] ne "04_Perip"} { set fs [concat $fs [v_files $f]] }
        } elseif {[string match *.v $f] || [string match *.sv $f]} {
            if {![string match tb_* [file tail $f]]} { lappend fs $f }
        }
    }
    return $fs
}

#   ops/conv 整个目录 + 公共件(浮点库、访存接口、FIFO 等;用不到的模块 Vivado 自己丢)。
#   (不读 top/:那里放着三个同名的平铺顶层,不能整目录读。)
set files [concat [v_files $SRC/operator/ops/conv] [v_files $SRC/operator/common]]
read_verilog $files
set_property include_dirs [vh_dirs $SRC] [current_fileset]

set defs [list -verilog_define DRAM_WIDE -generic {PREC="FP16_INT4"}]   ;# B5b:FP16×INT4 是 conv_shell 的一档
switch $TOUT { 4 { lappend defs -verilog_define TOUT_T4 } 8 { } 16 { lappend defs -verilog_define TOUT_T16 } 32 { lappend defs -verilog_define TOUT_T32 } }
switch $TIN { 8 { lappend defs -verilog_define TIN_T8 } 16 { } 32 { lappend defs -verilog_define TIN_T32 } 64 { lappend defs -verilog_define TIN_T64 } }

if {[catch {synth_design -top conv_shell -part xczu9eg-ffvb1156-2-e -mode out_of_context {*}$defs} msg]} {
    puts "OOC-CONV Tout $TOUT Tin $TIN : SYNTH FAILED"
    puts $msg
    exit 1
}
report_utilization -hierarchical -file $OUT/ooc_conv_${tag}_util.rpt
foreach line [split [report_utilization -return_string] "\n"] {
    if {[regexp {^\| +(CLB LUTs|CLB Registers|LUT as Logic|LUT as Memory|Block RAM Tile|DSPs|RAMB36|RAMB18)} $line]} {
        puts $line
    }
}
create_clock -period 10.000 -name clk [get_ports clk]
report_timing_summary -no_detailed_paths -file $OUT/ooc_conv_${tag}_timing.rpt
puts "WNS(OOC 综合后估计, 100MHz) = [get_property SLACK [get_timing_paths -delay_type max]]"
puts "OOC-CONV Tout $TOUT Tin $TIN : SYNTH OK"
