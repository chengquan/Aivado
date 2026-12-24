# elab_acc_tiers.tcl -- 整个加速器(五个算子都在,不带任何 DISABLE_*)在某一档下过一遍 Vivado 的 RTL 展开(synth_design -rtl)。
#
# 为什么要有这一步:交付的 bit 各自只带用得到的算子、只建自己那一档,所以「某个算子在某一档根本过不了综合」
#   可以长期没人知道 —— 浮点卷积在 Tout ≥ 16 时综合报 Synth 8-524(part-select 越界),记了几个月,一直靠不带这个算子绕开。
#   仿真看不出这一类(Verilator 对选不到的那一支越界不报错)。这个脚本只做展开、不做映射,几分钟一档,
#   用来回答一个问题:这一档下每个算子的 RTL,Vivado 认不认。
#
# 用法(Vivado batch,不是 xsct):
#   cd fpga/ooc
#   vivado -mode batch -nojournal -nolog -source elab_acc_tiers.tcl -tclargs 16 16     ;# Tout Tin;默认 16 16
#   环境变量 ELAB_SRC=<另一份 src>、ELAB_TOP=<顶层模块名,默认 aivado_acc_flat>(只放了部分目录的 src 用它指一个算子的壳)
#   最后一行 ELAB-ACC Tout <t> Tin <i> : OK(错误 0)/ FAILED;并打出 ERROR 和 CRITICAL WARNING 的条数。
#
# 它不回答的:资源、时序、放不放得下(那是 ooc_acc_top.tcl / ooc_conv.tcl 和整颗 bit 的构建);功能对不对(那是仿真和上板)。

set TOUT 16
set TIN 16
if {[llength $argv] >= 1} { set TOUT [lindex $argv 0] }
if {[llength $argv] >= 2} { set TIN [lindex $argv 1] }
set SRC [file normalize [file join [pwd] .. .. src]]
if {[info exists ::env(ELAB_SRC)]} { set SRC $::env(ELAB_SRC) }
set TOP aivado_acc_flat
if {[info exists ::env(ELAB_TOP)]} { set TOP $::env(ELAB_TOP) }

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
            # 不收测试台和 04_Perip(仿真用的外设模型);与 ooc_acc_top.tcl 同一口径
            if {[file tail $f] ne "tb" && [file tail $f] ne "sim" && [file tail $f] ne "04_Perip" && [file tail $f] ne "build"} {
                set fs [concat $fs [v_files $f]]
            }
        } elseif {[string match *.v $f] || [string match *.sv $f]} {
            set b [file tail $f]
            if {[string match tb_* $b]} { continue }
            # src 下三个文件都声明 module aivado_acc_flat,只留不带后缀的那一个(五算子的手写顶层)
            if {[string match aivado_acc_flat?*.v $b]} { continue }
            lappend fs $f
        }
    }
    return $fs
}

read_verilog [v_files $SRC/operator]
set_property include_dirs [vh_dirs $SRC] [current_fileset]

set defs [list -verilog_define DRAM_WIDE]
switch $TOUT { 4 { lappend defs -verilog_define TOUT_T4 } 8 { } 16 { lappend defs -verilog_define TOUT_T16 } 32 { lappend defs -verilog_define TOUT_T32 } }
switch $TIN { 8 { lappend defs -verilog_define TIN_T8 } 16 { } 32 { lappend defs -verilog_define TIN_T32 } 64 { lappend defs -verilog_define TIN_T64 } }

set rc [catch {synth_design -rtl -top $TOP -part xczu9eg-ffvb1156-2-e -mode out_of_context {*}$defs} msg]
puts "ELAB-ACC errors=[get_msg_config -count -severity ERROR] critical=[get_msg_config -count -severity {CRITICAL WARNING}]"
if {$rc} {
    puts $msg
    puts "ELAB-ACC Tout $TOUT Tin $TIN top $TOP : FAILED"
    exit 1
}
puts "ELAB-ACC Tout $TOUT Tin $TIN top $TOP : OK"
