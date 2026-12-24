# ooc_ci8.tcl -- 只把 conv_shell 单独综合一遍(out-of-context),拿它真实的资源占用。
#
# 为什么要这个数:讨论"做一个 conv+depthwise 融合算子"时,方案分两种 ——
#   ①独立的融合算子:要【另外再来一套 1×1 数据通路】(32×32 阵列 + 权重缓冲 + 激活缓冲
#     + per-channel requant),等于把 convint8 复制一份;
#   ②把 depthwise 融进 convint8 的输出级当 post-op:只把已有的 dw 级
#     (33,638 LUT / 36 BRAM / 70 DSP,见 ooc_dw_util.rpt)搬进去。
#   ①可不可行完全取决于 convint8 自己多大。整片是 150,436 LUT(54.9%)/ 1,244 DSP(49.4%),
#   dw 只占 70 DSP → DSP 几乎全在 convint8 的阵列上。这个数决定方案选择,别靠估。
#
# 文件表照抄 PL 版 build_cnn_dw.tcl(已删)的 collect_rtl(递归收全 src),只换顶层 ——
#   手工列文件会一个一个缺模块(common_csr_csb_lite / conv_dma …),白等好几轮综合。
set SRC [file normalize [file join [pwd] .. .. src]]
proc collect_rtl {root} {
    set out {}
    foreach f [glob -nocomplain -directory $root *] {
        if {[file isdirectory $f]} { set out [concat $out [collect_rtl $f]]
        } elseif {[string match *.v $f] || [string match *.sv $f]} {
            set b [file tail $f]
            if {[string match tb_* $b] || [string match *_tb.v $b]} { continue }
            if {[string match *flash_model* $f] || [string match *04_Perip* $f]} { continue }
            if {[string match */sim/* $f] || [string match */tb/* $f]} { continue }
            if {[string match */build/* $f]} { continue }
            if {[string match *aivado_acc_flat*.v $b] && $b ne "aivado_acc_flat_pc.v"} continue  ;# 白名单:src 下三个文件都定义 module aivado_acc_flat,只留本构建要的这个
            #   (不用黑名单"排除不要的":再加一个同名变体(如 _fuse.v),靠黑名单的构建
            #    就会按 glob 读取顺序静默换掉顶层)
            lappend out $f
        }
    }
    return $out
}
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
read_verilog [collect_rtl $SRC]
set_property include_dirs [vh_dirs $SRC] [current_fileset]
# 宏与 build_cnn_pso_pdw.tcl 一致(交付档:Tout=32、INT8 窄累加、三个算子 bug 修复全开)
synth_design -top conv_shell -part xczu9eg-ffvb1156-2-e -mode out_of_context \
    -verilog_define DRAM_WIDE -verilog_define TS_WIDE -verilog_define CI8_NARROW_ACC \
    -verilog_define TOUT_T32 -verilog_define POOL_T32 \
    -verilog_define CI8_TIN_T32 -verilog_define TIN_T32 \
    -verilog_define I8_PC_GRP_FROM_DAT -verilog_define I8_PC_PARAM_INTERLOCK -verilog_define I8_DAT_ADDR
puts "=================== conv_shell OOC utilization ==================="
report_utilization -hierarchical -file ooc_ci8_util.rpt
foreach line [split [report_utilization -return_string] "\n"] {
    if {[regexp {^\| +(CLB LUTs|CLB Registers|LUT as Logic|LUT as Memory|Block RAM Tile|DSPs)} $line]} { puts $line }
}
# 必须有时序基线:融合壳 OOC 报 WNS -9.719 / 26 个失败端点,
#   但没有 convint8 单独在【同一套 OOC 配方】下的数就无法判定那 26 个端点是融合带来的还是本来就有的。
#   没有基线的数不能用来定罪。
create_clock -period 10.000 -name clk [get_ports clk]
report_timing_summary -no_detailed_paths -file ooc_ci8_timing.rpt
puts "WNS(OOC, 100MHz) = [get_property SLACK [get_timing_paths -delay_type max]]"
