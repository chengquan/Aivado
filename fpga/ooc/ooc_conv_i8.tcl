# ooc_conv_i8.tcl -- 把 INT8 卷积 conv_shell 按交付 CNN bit 的宏集单独实现一遍(out-of-context:综合 + 布局 + 布线),
#   看「权重读口一拍几位」(conv_shell 的 WT_RD_DW)对面积和时序的影响。DSE 的读口宽度那一维用它的面积差当标定。
#
# 用法(Vivado batch,不是 xsct):
#   cd fpga/ooc
#   vivado -mode batch -nojournal -nolog -source ooc_conv_i8.tcl -tclargs p64 256   ;# 64×32 档(交付 build_cnn_pso_p64.tcl 的宏),权重读口 256 位
#   vivado -mode batch -nojournal -nolog -source ooc_conv_i8.tcl -tclargs p64 512   ;# 同一档,权重读口 512 位(单独读口 + 4 KB 拆分)
#   第一个参数 p32 = 32×32 档(build_cnn_pso_p32.tcl 的宏)。环境变量 OOC_OUT=<报告目录,默认当前目录>。
#   -> ooc_convi8_<档>_wt<宽>_{util,timing}.rpt;最后一行 OOC-CONVI8 … : ROUTE OK / FAILED,前面打 LUT / FF / BRAM / DSP 和布线后的 WNS。
#   时钟 100 MHz(和交付 bit 一样);OOC 的时序只看算子内部的路径,出入口按理想的寄存器算。

set TIER p64
set WTRD 256
if {[llength $argv] >= 1} { set TIER [lindex $argv 0] }
if {[llength $argv] >= 2} { set WTRD [lindex $argv 1] }
set SRC ../../src
set OUT .
if {[info exists ::env(OOC_OUT)]} { set OUT $::env(OOC_OUT) }
set tag "${TIER}_wt${WTRD}"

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
            if {[file tail $f] ne "tb" && [file tail $f] ne "sim" && [file tail $f] ne "04_Perip"} { set fs [concat $fs [v_files $f]] }
        } elseif {[string match *.v $f] || [string match *.sv $f]} {
            if {![string match tb_* [file tail $f]]} { lappend fs $f }
        }
    }
    return $fs
}

#   ops/conv + 公共件 + 权重宽读口用的 4 KB 拆分器(src/soc/axi_rd_4kb_split_mo.v,多笔在途)
set files [concat [v_files $SRC/operator/ops/conv] [v_files $SRC/operator/common] [list $SRC/soc/axi_rd_4kb_split_mo.v]]
read_verilog $files
set_property include_dirs [vh_dirs $SRC] [current_fileset]

#   交付 bit 的宏集(build_cnn_pso_p64.tcl / _p32.tcl 里和卷积有关的那几个;DISABLE_* / POOL_* / SoC 的不影响 conv_shell)
#   TS_WIDE(DRAM 256 位)ops/conv 和 common 都不看,带上是为了和交付宏集一致(scripts/check_axi_param_consistency.py 按它判 DRAM 位宽);
#   2026-12-09 那四个点是不带它跑的,网表不受影响
set defs [list -verilog_define DRAM_WIDE -verilog_define TS_WIDE -verilog_define CI8_NARROW_ACC -verilog_define TOUT_T32 -verilog_define SPLIT_POW2_SHIFT \
               -verilog_define I8_PC_GRP_FROM_DAT -verilog_define I8_PC_PARAM_INTERLOCK]
switch $TIER {
    p64 { lappend defs -verilog_define CI8_TIN_T64 -verilog_define TIN_T64 -verilog_define CI8_ARR_TIN=64 -verilog_define CI8_ARR_TOUT=32 -verilog_define WT_BUF_LOG2_OVR=23 }
    p32 { lappend defs -verilog_define CI8_TIN_T32 -verilog_define TIN_T32 -verilog_define I8_DAT_ADDR }
    default { puts "OOC-CONVI8 unknown tier $TIER (p32 | p64)"; exit 1 }
}
if {$WTRD != 256} { lappend defs -generic "WT_RD_DW=$WTRD" }

set xdc [file join $OUT ooc_convi8_clk.xdc]
set fh [open $xdc w]; puts $fh "create_clock -period 10.000 -name clk \[get_ports clk\]"; close $fh
read_xdc -mode out_of_context $xdc

if {[catch {synth_design -top conv_shell -part xczu9eg-ffvb1156-2-e -mode out_of_context {*}$defs} msg]} {
    puts "OOC-CONVI8 $tag : SYNTH FAILED"; puts $msg; exit 1
}
opt_design
place_design
phys_opt_design
if {[catch {route_design} msg]} { puts "OOC-CONVI8 $tag : ROUTE FAILED"; puts $msg; exit 1 }
report_utilization -hierarchical -file $OUT/ooc_convi8_${tag}_util.rpt
report_timing_summary -max_paths 10 -file $OUT/ooc_convi8_${tag}_timing.rpt
foreach line [split [report_utilization -return_string] "\n"] {
    if {[regexp {^\| +(CLB LUTs|CLB Registers|Block RAM Tile|DSPs)} $line]} { puts $line }
}
puts "WNS(OOC 布线后, 100MHz) = [get_property SLACK [get_timing_paths -delay_type max]]"
# 权重这一路各段最差的那条路径(单独权重口 g_wt_wide、权重 DMA、MCIF):512 位新加的逻辑不在全局前 10 条里时,从这里看余量
foreach {lab pat} {wt_port *g_wt_wide* wt_dma *u_dma_wt* mcif *u_mcif*} {
    set cs [get_cells -hier -quiet -filter "NAME =~ $pat && IS_PRIMITIVE"]
    if {[llength $cs] == 0} { puts "WNS-PART $lab : (没有这一段)"; continue }
    set p [get_timing_paths -quiet -delay_type max -through [get_pins -quiet -of_objects $cs]]
    if {[llength $p] == 0} { puts "WNS-PART $lab : (没有时序路径)"; continue }
    puts "WNS-PART $lab : [get_property SLACK $p]  ([get_property STARTPOINT_PIN $p] -> [get_property ENDPOINT_PIN $p])"
}
puts "OOC-CONVI8 $tag : ROUTE OK"
