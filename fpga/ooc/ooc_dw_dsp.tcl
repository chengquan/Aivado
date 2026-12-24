# ooc_dw_dsp.tcl  (派生自 ooc_dw.tcl) -- 只把 dw_shell 单独综合一遍(out-of-context),几分钟出真实资源数。
#
# 为什么要有这一步:"尺寸级"错误(例如行缓冲写成 2^18 拍 × 256bit = 64 Mbit,
#   而 ZU9EG 全片 BRAM 只有 32.1 Mbit,根本布不下)整片综合要跑 40 分钟才暴露;
#   算子级 OOC 综合几分钟就能把它挡在三小时的整片综合之前。
#   行缓冲是 9 个异步读口(K*K 个窗口像素同时取),会落成分布式 RAM,LUT 开销要盯住。
set SRC ../../src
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
read_verilog [list \
    $SRC/operator/ops/dw/dw_shell.v \
    $SRC/operator/ops/dw/dw_csr.v \
    $SRC/operator/ops/dw/dw_engine.v \
    $SRC/operator/ops/dw/dw_mac_array.v \
    $SRC/operator/common/core/common_core_requant.v \
    $SRC/operator/common/mcif/mcif_rd_1r.v \
    $SRC/operator/common/mcif/mcif_wr_1w.v \
    $SRC/operator/common/misc/common_misc_hs_fifo.v \
    $SRC/operator/common/misc/common_misc_fifo_dff.v ]
set_property include_dirs [vh_dirs $SRC] [current_fileset]

synth_design -top dw_shell -part xczu9eg-ffvb1156-2-e -mode out_of_context \
    -verilog_define DRAM_WIDE -verilog_define TS_WIDE -verilog_define CI8_NARROW_ACC \
    -verilog_define TOUT_T32 -verilog_define POOL_T32 \
    -verilog_define CI8_TIN_T32 -verilog_define TIN_T32 -verilog_define DW_USE_DSP

puts "=================== dw_shell OOC utilization ==================="
report_utilization -hierarchical -file ooc_dw_dsp_util.rpt
foreach line [split [report_utilization -return_string] "\n"] {
    if {[regexp {^\| +(CLB LUTs|CLB Registers|LUT as Logic|LUT as Memory|Block RAM Tile|DSPs|RAMB36|RAMB18)} $line]} {
        puts $line
    }
}
# 100MHz 是本项目所有 bit 的固定时钟,先看算子自己撑不撑得住
create_clock -period 10.000 -name clk [get_ports clk]
report_timing_summary -no_detailed_paths -file ooc_dw_dsp_timing.rpt
puts "WNS(OOC, 100MHz) = [get_property SLACK [get_timing_paths -delay_type max]]"
