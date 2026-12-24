# ooc_op_sweep.tcl -- 算子表征扫描的一个点:把某个算子的壳在某一档(Tout / Tin / 片上缓存)下单独综合一遍
#   (out-of-context),出 LUT / FF / DSP / BRAM。由 scripts/op_sweep.py 逐点调用;也可以手工跑一个点。
#
# 用法(Vivado batch,不是 xsct;当前目录随意,报告写到 <输出前缀>_util.rpt / _hier.rpt):
#   vivado -mode batch -nojournal -log <日志> -source ooc_op_sweep.tcl -tclargs <算子> <Tout> <Tin> <缓存log2> <src目录> <输出前缀>
#     算子      convint8 | convint8_ref | convfp | matrix | elem | elem_gelu | pool | depthwise | convdw | mx | acc_top:<配置名>
#     Tout/Tin  阵列档。没有 Tin 这一维的算子(matrix / elem / pool / depthwise / mx)Tin 填和 Tout 一样的数,不用
#     缓存log2  片上缓存总位数的 log2(19 = 64 KB … 23 = 1 MB);0 = 不覆盖,用 RTL 的默认值
#     acc_top:<配置名>  整个加速器,宏集取 ooc_acc_top.tcl 的那一个配置(cnn_t32 / cnn_t64 / cnn_t32_dw / llm_t16),其余参数不用
#   可选第 7 个参数:另加给壳的 generic,逗号分隔,名字和值之间写冒号(B6 的格式掩码,例 `mx … WT_FMT_SET:6272` 是
#     0x1880 = MXINT8 | MXFP4 | MXFP6 E2M3;写十进制)。不写等号是因为经 vivado.bat 传参时 cmd.exe 把 = 当分隔符,
#     值会丢(和 scripts/rtl_netlist_sig.tcl 带值的宏写成 NAME:VAL 同一个原因)。不给 = 壳的默认值(交付的掩码)。
#
# 各算子的宏集从哪里来(和交付的构建脚本对齐,不是另起一套):
#   convint8      fpga/zcu102_psddr/exp_cnn_tier_pso.tcl(档位宏 + CI8_ARR_TIN / CI8_ARR_TOUT)+ build_cnn_pso_p32.tcl 的三个 per-channel 修复和 SPLIT_POW2_SHIFT;
#                 缓存:WT_BUF_LOG2_OVR(权重)和 CI8_DAT_BUF_L2B(激活)取同一个值 —— DSE 的 buf 这个旋钮两样一起定(models/dse.py layer_cost)
#   convint8_ref  逐字照 ooc_ci8.tcl(32×32,不带 SPLIT_POW2_SHIFT),只用来和 dse.py 里 2026-09 的标定值对
#   convfp        conv_shell 的 FP16×INT4 档(PREC);缓存用顶层参数 WT_BUF_LOG2BITS / DAT_BUF_LOG2BITS
#   matrix        ooc_acc_top.tcl 的 llm_t16 配置里和矩阵算子有关的宏;缓存 = 数据缓存 MATRIX_S_DAT_BUF_LOG2BITS(权重缓存保持交付的 2^17)。
#                 矩阵乘、LayerNorm、Softmax、通道池化都在这一个壳里,各自占多少看 _hier.rpt
#   elem / elem_gelu  逐元素算子;_gelu 多一个 ELEM_GELU(查表激活)
#   pool          POOL_T<Tout>
#   depthwise     ooc_dw.tcl 的宏,档位跟着 Tout 换
#   convdw        ooc_convdw.tcl(融合算子)
#   mx            MX 算子的宏(只有 256 位这一档;出自混合平台的 build_llm_mx.tcl,已删;纯 PS 的 MX 入口是 build_llm_mx_pso.tcl)
#
# 它不回答的:时序、布不布得下(那是整颗 bit 的构建);功能(仿真和上板)。DRAM 位宽不在这里扫:它只改加速器顶层的
#   位宽转换,不改算子本身(算子对外的位宽由档位定)。

if {[llength $argv] < 6} { puts "usage: -tclargs <op> <Tout> <Tin> <buf_log2|0> <src> <out_prefix> \[generic=值,...\]"; exit 2 }
lassign $argv OP TOUT TIN BUFL2 SRC PFX XGEN
set SRC [file normalize $SRC]

# ---- 整个加速器:直接借 ooc_acc_top.tcl(宏集只在那里维护一份) ----
if {[string match acc_top:* $OP]} {
    set cfg [string range $OP 8 end]
    set here [file dirname [file normalize [info script]]]
    #   ooc_acc_top.tcl 用 [pwd]/../../src 找源码;这里不 cd(当前目录是这个点自己的工作目录),只在读它的时候让 pwd 指回本目录
    rename pwd _pwd_orig
    proc pwd {} "return {$here}"
    set argv [list $cfg $PFX]
    source [file join $here ooc_acc_top.tcl]
    report_utilization -file ${PFX}_flat.rpt
    puts "OPSWEEP-DONE $OP"
    exit 0
}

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
            # src 下三个文件都定义 module aivado_acc_flat,只留一个(这里的顶层都是算子的壳,留哪个都不进设计)
            if {[string match *aivado_acc_flat*.v $b] && $b ne "aivado_acc_flat_pc.v"} continue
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

# 激活缓存分几块:总位数 2^l2,一行 tin 个 dw 位的数,一块不超过 4096 行
proc dat_blocks {l2 tin dw} {
    set rows [expr {(1 << $l2) / $tin / $dw}]
    return [expr {$rows > 4096 ? $rows / 4096 : 1}]
}

set defs {}
set gens {}
set tier_tout {}
if {$TOUT != 8} { set tier_tout TOUT_T$TOUT }
switch -- $OP {
  convint8 {
    set TOP conv_shell
    set defs [list DRAM_WIDE TS_WIDE CI8_NARROW_ACC {*}$tier_tout POOL_T$TOUT CI8_TIN_T$TIN TIN_T$TIN \
                  CI8_ARR_TIN=$TIN CI8_ARR_TOUT=$TOUT SPLIT_POW2_SHIFT \
                  I8_PC_GRP_FROM_DAT I8_PC_PARAM_INTERLOCK I8_DAT_ADDR]
    if {$BUFL2 > 0} { lappend defs WT_BUF_LOG2_OVR=$BUFL2 CI8_DAT_BUF_L2B=$BUFL2 }
    #   激活缓存一块 SRAM 最多 4096 行:conv_buf 的外部口 mem0_waddr / mem0_raddr 固定 12 位,行数再多,位选越界、综合报
    #   Synth 8-524(带 I8_DAT_ADDR 的 Tin 16 默认配置就是 8192 行,过不了)。容量更大时分成几块(CONVINT8_DAT_BRAM_NUM),每块 4096 行。
    set dl2 [expr {$BUFL2 > 0 ? $BUFL2 : 20}]
    set nblk [dat_blocks $dl2 $TIN 8]
    if {$nblk > 1} { lappend gens DAT_BRAM_NUM=$nblk }
  }
  convint8_ref {
    set TOP conv_shell
    set defs {DRAM_WIDE TS_WIDE CI8_NARROW_ACC TOUT_T32 POOL_T32 CI8_TIN_T32 TIN_T32
              I8_PC_GRP_FROM_DAT I8_PC_PARAM_INTERLOCK I8_DAT_ADDR}
  }
  convdw {
    set TOP convdw_shell
    set defs [list DRAM_WIDE TS_WIDE CI8_NARROW_ACC {*}$tier_tout POOL_T$TOUT CI8_TIN_T$TIN TIN_T$TIN \
                  I8_PC_GRP_FROM_DAT I8_PC_PARAM_INTERLOCK I8_DAT_ADDR]
  }
  convfp {
    set TOP conv_shell
    lappend gens {PREC="FP16_INT4"}   ;# B5b:FP16×INT4 是 conv_shell 的一档
    set defs [list DRAM_WIDE {*}$tier_tout]
    if {$TIN != 16} { lappend defs TIN_T$TIN }
    if {$BUFL2 > 0} { lappend gens WT_BUF_LOG2BITS=$BUFL2 DAT_BUF_LOG2BITS=$BUFL2 }
    #   同 convint8:激活缓存一块最多 4096 行(一行 Tin 个 FP16),再大就分块
    set dl2 [expr {$BUFL2 > 0 ? $BUFL2 : 20}]
    set nblk [dat_blocks $dl2 $TIN 16]
    if {$nblk > 1} { lappend gens DAT_BRAM_NUM=$nblk }
  }
  matrix {
    set TOP matrix_group   ;# B4:ln + gemm + softmax + chpool 共用一个 MCIF
    set defs [list DRAM_WIDE TS_WIDE {*}$tier_tout ACC_MAXI_DW=256 POOL_T8 s_WT_BUF_LOG2BITS=17 MCIF_CREDIT_2X RSZ_OUT_RD_PIPE=1]
    if {$TOUT != 8} { lappend defs MATRIX_TOUT_T$TOUT EL_TOUT_T$TOUT }
    if {$BUFL2 > 0} { lappend gens MATRIX_S_DAT_BUF_LOG2BITS=$BUFL2 }
    #   环境变量 MATRIX_XDEFS(逗号分隔)另加宏,例 ACC_GEMM_WT_RD512(GEMM 宽装载那一档的面积,docs/rtl-cleanup/2026-12-09-GEMM-rd512.md)
    if {[info exists ::env(MATRIX_XDEFS)]} { foreach d [split $::env(MATRIX_XDEFS) ,] { if {$d ne ""} { lappend defs $d } } }
  }
  elem - elem_gelu {
    set TOP elem_group     ;# B4:elem + filter 共用一个 MCIF
    set defs [list DRAM_WIDE TS_WIDE {*}$tier_tout ACC_MAXI_DW=256 POOL_T8 MCIF_CREDIT_2X]
    if {$TOUT != 8} { lappend defs MATRIX_TOUT_T$TOUT EL_TOUT_T$TOUT }
    if {$OP eq "elem_gelu"} { lappend defs ELEM_GELU }
  }
  pool {
    set TOP pool_shell
    set defs [list DRAM_WIDE TS_WIDE {*}$tier_tout POOL_T$TOUT]
  }
  depthwise {
    set TOP dw_shell
    set defs [list DRAM_WIDE TS_WIDE CI8_NARROW_ACC {*}$tier_tout POOL_T$TOUT CI8_TIN_T$TOUT TIN_T$TOUT]
  }
  mx {
    set TOP mx_shell
    set defs {DRAM_WIDE TS_WIDE TOUT_T16 ACC_MAXI_DW=256 MATRIX_TOUT_T16 EL_TOUT_T16 POOL_T8 s_WT_BUF_LOG2BITS=17 MCIF_CREDIT_2X ACC_MX_OP RSZ_OUT_RD_PIPE=1}
    # 阵列行数:环境变量 MX_ROWS 给了就覆盖(缺省 1,见 MATRIX_defines.vh)
    if {[info exists ::env(MX_ROWS)]} { lappend defs MX_ROWS=$::env(MX_ROWS) }
  }
  default { puts "ERROR: 未知算子 $OP"; exit 2 }
}

# elem 的激活查表按相对路径在工作目录里找(见 ooc_acc_top.tcl 同一段);找不到时表当全 0、被优化掉。
set LUT_DIR [file normalize [file join $SRC .. fpga zcu102_psddr]]
if {[file normalize .] ne $LUT_DIR} {
    foreach h [glob -nocomplain -directory $LUT_DIR *_lut.hex] { file copy -force $h . }
}
read_verilog [collect_rtl $SRC]
set_property include_dirs [vh_dirs $SRC] [current_fileset]
set cmd [list synth_design -top $TOP -part xczu9eg-ffvb1156-2-e -mode out_of_context]
foreach d $defs { lappend cmd -verilog_define $d }
foreach g [concat $gens [split [string map {: =} $XGEN] ,]] { if {$g ne ""} { lappend cmd -generic $g } }
puts "OPSWEEP-CMD $cmd"
if {[catch {{*}$cmd} msg]} {
    puts $msg
    puts "OPSWEEP-FAILED $OP Tout $TOUT Tin $TIN buf $BUFL2"
    exit 1
}
report_utilization -file ${PFX}_util.rpt
report_utilization -hierarchical -file ${PFX}_hier.rpt
puts "OPSWEEP-DONE $OP Tout $TOUT Tin $TIN buf $BUFL2"
exit 0
