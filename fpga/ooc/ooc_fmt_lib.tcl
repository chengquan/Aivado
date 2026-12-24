# ooc_fmt_lib.tcl -- 共享格式库 common/fmt/ 的乘加阵列 fmt_mac_array 单独综合(out-of-context),按 TOUT 与 WT_FMT_SET
#   逐点出 LUT / FF / DSP / BRAM 和综合后的时序估计(100 MHz 约束)。给 DSE 估「编进哪些格式要多少面积」用。
#
# 用法(Vivado batch;一次调用一个点 —— 同一个会话里第二次 synth_design 会因 .Xil/…/realtime 被锁而失败,
#   所以多个点由外面的循环逐个调用,前一个退出再起下一个,始终只占一个 Vivado):
#   vivado -mode batch -nojournal -log <日志> -source ooc_fmt_lib.tcl -tclargs <src目录> <输出目录> <点>
#     点 = <名字>:<TOUT>:<WT_FMT_SET 十六进制>,例如 all_t16:16:3FB0、mxfp4_t16:16:1000
#     WT_FMT_SET 的值用 python3 models/mx/mx_tb_mac.py mask MXFP4,NVFP4 算(位号见 common/fmt/acc_fmt.vh)
#   写 <输出目录>/<名字>_util.rpt、_hier.rpt、_timing.rpt,并在日志里打一行 FMTOOC <名字> TOUT <n> SET <hex>。
#
# 它不回答的:接进某个算子之后的整体面积(缓存、DMA、FSM 不在这里);布局布线后的时序。

if {[llength $argv] != 3} { puts "usage: -tclargs <src> <out_dir> <name:TOUT:SET>"; exit 2 }
set SRC [file normalize [lindex $argv 0]]
set OUT [file normalize [lindex $argv 1]]
file mkdir $OUT
set LIB [file join $SRC operator common fmt]
set FILES {fmt_mac_array.v fmt_block_mac.v fmt_elem_dec.v fmt_row_acc.v fmt_out_scale.v fmt_acc_to_fp16.v}

lassign [split [lindex $argv 2] :] NAME TOUT SET
foreach f $FILES { read_verilog [file join $LIB $f] }
set_property include_dirs [list $LIB [file dirname $LIB]] [current_fileset]   ;# fmt 的 .v 写 `include "fmt/acc_fmt.vh"
set synth [list synth_design -top fmt_mac_array -part xczu9eg-ffvb1156-2-e -mode out_of_context]
lappend synth -generic TOUT=$TOUT -generic WT_FMT_SET=16'h$SET
if {[catch {{*}$synth} msg]} {
    puts $msg
    puts "FMTOOC-FAILED $NAME"
    exit 1
}
create_clock -name clk -period 10.0 [get_ports clk]
report_utilization -file [file join $OUT ${NAME}_util.rpt]
report_utilization -hierarchical -hierarchical_depth 3 -file [file join $OUT ${NAME}_hier.rpt]
report_timing_summary -no_detailed_paths -file [file join $OUT ${NAME}_timing.rpt]
puts "FMTOOC $NAME TOUT $TOUT SET $SET"
exit 0
