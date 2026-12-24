# ooc_pool.tcl -- 只把 pool_shell 单独综合一遍(out-of-context),几分钟出真实资源数。
#
# 为什么要有这一步:pool 是**唯一没有裁剪宏的算子** —— RTL 顶层有
#   DISABLE_CONV / CONVINT8 / ELEM / MATRIX / DEPTHWISE 五个,**没有 DISABLE_POOL**。
#   于是 transformer 那几颗 bit(DeiT / ViT / GPT-2 / Qwen / Gemma)里 pool 是**裁不掉的死算子**:
#   固件从来不调它,面积却照付。要不要补一个 DISABLE_POOL,得先知道它值多少 —— 这个脚本就是出那个数。
#   配置按 transformer 档(POOL_T8,对外 128bit),因为要回答的问题是"LLM bit 能省多少"。
#   同一套做法见 ooc_dw.tcl / ooc_ci8.tcl / ooc_convdw.tcl;整档加速器见 ooc_acc_top.tcl。
#
# 用法(Vivado batch,不是 xsct):
#   cd fpga/ooc
#   vivado -mode batch -nojournal -nolog -source ooc_pool.tcl
#   -> ooc_pool_util.rpt / ooc_pool_timing.rpt
#
# ⚠ 这只是**算子自己**的面积。整片省多少还要看它拆掉之后 crossbar 少一个端口能省多少,
#   那要整档重综合(ooc_acc_top.tcl 加一个不带 pool 的配置)才算得准。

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

#   ops/pool 目录全收 + 它用到的公共件(与 ooc_dw.tcl 同一口径)
set files {}
foreach f [glob -nocomplain -directory $SRC/operator/ops/pool *.v] { lappend files $f }
#   B3起壳里用单口读 / 写 MCIF 和 ping-pong 缓冲;B5 起写回用公共的 common_dma_wr_frame
foreach f [list \
    $SRC/operator/common/mcif/mcif_rd_1r.v \
    $SRC/operator/common/mcif/mcif_wr_1w.v \
    $SRC/operator/common/misc/common_buf_pingpong.v \
    $SRC/operator/common/misc/common_buf_pingpong_bank.v \
    $SRC/operator/common/misc/common_misc_hs_fifo.v \
    $SRC/operator/common/misc/common_misc_fifo_dff.v \
    $SRC/operator/common/dma/common_dma_wr_frame.v \
    $SRC/operator/common/dma/common_dma_codec.v ] {
    if {[file exists $f]} { lappend files $f }
}
read_verilog $files
set_property include_dirs [vh_dirs $SRC] [current_fileset]

#   transformer 档:POOL_T8(对外 128bit),与 llm_t16 那颗 bit 的宏一致
synth_design -top pool_shell -part xczu9eg-ffvb1156-2-e -mode out_of_context \
    -verilog_define DRAM_WIDE -verilog_define TS_WIDE \
    -verilog_define TOUT_T16 -verilog_define POOL_T8

puts "=================== pool_shell OOC utilization (POOL_T8 / transformer 档) ==================="
report_utilization -hierarchical -file ooc_pool_util.rpt
foreach line [split [report_utilization -return_string] "\n"] {
    if {[regexp {^\| +(CLB LUTs|CLB Registers|LUT as Logic|LUT as Memory|Block RAM Tile|DSPs|RAMB36|RAMB18)} $line]} {
        puts $line
    }
}
create_clock -period 10.000 -name clk [get_ports clk]
report_timing_summary -no_detailed_paths -file ooc_pool_timing.rpt
puts "WNS(OOC, 100MHz) = [get_property SLACK [get_timing_paths -delay_type max]]"
puts "INFO: 报告 -> ooc_pool_util.rpt / ooc_pool_timing.rpt"
