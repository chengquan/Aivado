# rtl_netlist_sig.tcl -- 给加速器顶层的综合网表拍一张「与信号名无关」的指纹,用来证明一次 RTL 重构没有改变电路。
#
# 做法:把加速器顶层单独综合(out-of-context),导出
#     CELL    <原语类型> <个数>           各类原语的个数
#     LUTINIT <LUTn>:<真值表> <个数>      全部 LUT 真值表的直方图
#     NETS / PINS                         网线数、叶子引脚数
# 这组数不含任何信号名 / 实例名,所以改名前后应当逐字节相同;删死代码前后,在 opt_design 之后应当相同。
# 两份指纹用 scripts/rtl_netlist_cmp.py 比。
#
# 用法(Vivado batch,不是 xsct;一次 6–15 分钟,约 8 GB 内存,可以几个并行):
#   vivado -mode batch -nojournal -nolog -source scripts/rtl_netlist_sig.tcl -tclargs <仓库根> <输出前缀> cfg  <配置名>
#   vivado -mode batch -nojournal -nolog -source scripts/rtl_netlist_sig.tcl -tclargs <仓库根> <输出前缀> flat <平铺顶层文件名> [宏 ...]
#     (带值的宏在 Windows 上写成 NAME:VAL,见 flat 分支里的注释)
#
#   cfg  : 配置名取自 fpga/ooc/ooc_acc_top.tcl(cnn_t32 / cnn_t32_dw / cnn_t64 / llm_t16),宏集就是那颗 bit 的。
#   flat : 自己指定平铺顶层和宏。`flat aivado_acc_flat.v DRAM_WIDE` 是「全算子」配置 ——
#          只有它把 ops/conv 和 ConvInt8 的基础版(非逐通道)编进去,上面四个配置都不覆盖这两块。
#   <仓库根> 单独给,是因为「改之前」那一份通常在另一个工作副本里(git worktree),脚本却想用同一份。
#
# 输出:<前缀>_sig.txt(综合后)、<前缀>_optsig.txt(opt_design 后)、<前缀>_util.rpt、<前缀>_optutil.rpt(分层资源)、
#       <前缀>_fmtfanout.txt(opt_design 后各算子 FMT 寄存器的扇出,scripts/fmt_fanout.tcl;用 scripts/check_fmt_fanout.py 判)。
#
# 该比哪一份(踩出来的):
#   · 改名 / 只动注释:比 _sig.txt,应当逐字节相同。
#   · 删死代码:比 _optsig.txt。综合后的网表会留着「跨模块才失去负载」的触发器和 LUT,opt_design 的清扫才去掉它们,
#     所以删掉一段死逻辑会改变 _sig.txt 而不改变 _optsig.txt。
#   · 两份 _optsig.txt 字面不同也未必是电路不同:综合器可以把同一个 LUT 函数按不同的输入引脚顺序接。
#     rtl_netlist_cmp.py 会先把每个真值表按输入置换归一化再比。
#   · 归一化后仍不同 = 没有证明。删掉一个没人读的端口就可能让映射结果不同(行为没变);
#     用 rtl_netlist_cmp.py hier 看差在哪个实例,把那一处退回去再比。
#
# 它证明不了的:没有被这个配置编进去的代码(别的宏分支、别的算子)。所以要挑能盖住改动的配置,盖不住就多跑几个。

if {[llength $argv] < 4} {
    puts "ERROR: 用法见文件头: -tclargs <仓库根> <输出前缀> cfg <配置名> | flat <平铺顶层> \[宏 ...\]"
    exit 1
}
set ROOT [file normalize [lindex $argv 0]]
set PFX  [file normalize [lindex $argv 1]]
set MODE [lindex $argv 2]

proc dump_sig {path} {
    set fo [open $path w]
    array set h {}
    foreach r [get_property REF_NAME [get_cells -hier -filter {IS_PRIMITIVE}]] { incr h($r) }
    foreach k [lsort [array names h]] { puts $fo "CELL $k $h($k)" }
    array set li {}
    set luts [get_cells -hier -filter {IS_PRIMITIVE && REF_NAME =~ LUT*}]
    foreach r [get_property REF_NAME $luts] i [get_property INIT $luts] { incr li($r:$i) }
    foreach k [lsort [array names li]] { puts $fo "LUTINIT $k $li($k)" }
    puts $fo "NETS [llength [get_nets -hier]]"
    puts $fo "PINS [llength [get_pins -hier -filter {IS_LEAF}]]"
    close $fo
}

if {$MODE eq "cfg"} {
    # 借用 ooc_acc_top.tcl:它按配置名读源文件、综合、写 <前缀>_util.rpt,然后把设计留在内存里。
    # 不 cd 进 fpga/ooc:工作目录留在输出目录(rtl_netlist_baseline.py 把 cwd 设成它),
    #   源码根经 SRC 传给 ooc_acc_top.tcl。cd 过去的话,Vivado 的 .Xil/Vivado-<pid>/realtime/ 落在仓库里,
    #   opt_design 开头会偶发报空的「ERROR: [Synth 20-411]」退出,retry_open_fs.log 里留下
    #   「Retry open file channel … realtimeivado_acc_flat.tcl」—— 那个文件被别的进程占着打不开。详见
    #   scripts/netlist_sig_baseline/README.md。
    set SRC [file normalize [file join $ROOT src]]
    set argv [list [lindex $argv 3] $PFX]
    #   ooc_acc_top.tcl 2026-12-09 从 fpga/zcu102_cnn/ 挪到 fpga/ooc/(PL DDR4 平台删了,OOC 脚本与平台无关);
    #   对挪动之前的旧提交做基线(git archive <旧提交> src scripts fpga/zcu102_cnn)时还在旧位置,两处都找。
    set ooc_top [file join $ROOT fpga ooc ooc_acc_top.tcl]
    if {![file exists $ooc_top]} { set ooc_top [file join $ROOT fpga zcu102_cnn ooc_acc_top.tcl] }
    source $ooc_top
} elseif {$MODE eq "flat"} {
    set FLAT [lindex $argv 3]
    # 带值的宏可以写成 NAME:VAL(等价于 NAME=VAL)。Windows 上经 vivado.bat 传参时,cmd 会把 = 当成参数分隔符,
    # NAME=VAL 到这里就变成了两个参数、宏的值是空的(llm_t16_notout 第一次跑就因此综合失败)。
    set DEFS {}
    foreach d [lrange $argv 4 end] { lappend DEFS [regsub {^([A-Za-z_][A-Za-z0-9_]*):} $d {\1=}] }
    set SRC  [file join $ROOT src]
    # 下面两个过程与 ooc_acc_top.tcl 里的同名过程一致(那边是脚本不是库,没法直接引用):
    # 收集 src 下全部可综合 RTL,三份都叫 aivado_acc_flat 的平铺顶层只留指定的那一份。
    proc collect_rtl {root keep_flat} {
        set out {}
        foreach f [glob -nocomplain -directory $root *] {
            if {[file isdirectory $f]} { set out [concat $out [collect_rtl $f $keep_flat]]
            } elseif {[string match *.v $f] || [string match *.sv $f]} {
                set b [file tail $f]
                if {[string match tb_* $b] || [string match *_tb.v $b]} { continue }
                if {[string match *flash_model* $f] || [string match *04_Perip* $f]} { continue }
                if {[string match */sim/* $f] || [string match */tb/* $f]} { continue }
                if {[string match */build/* $f]} { continue }
                if {[string match aivado_acc_flat*.v $b] && $b ne $keep_flat} continue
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
    # elem 的激活查表按相对路径在工作目录里找(见 ooc_acc_top.tcl 同一段);找不到时表当全 0、被优化掉。
    foreach h [glob -nocomplain -directory [file join $ROOT fpga zcu102_psddr] *_lut.hex] { file copy -force $h . }
    read_verilog [collect_rtl $SRC $FLAT]
    set_property include_dirs [vh_dirs $SRC] [current_fileset]
    set cmd "synth_design -top aivado_acc_flat -part xczu9eg-ffvb1156-2-e -mode out_of_context"
    foreach d $DEFS { append cmd " -verilog_define $d" }
    puts "INFO: flat $FLAT -> $cmd"
    eval $cmd
    report_utilization -hierarchical -file ${PFX}_util.rpt
} else {
    puts "ERROR: 第三个参数只能是 cfg 或 flat,收到 $MODE"
    exit 1
}

dump_sig ${PFX}_sig.txt
opt_design
dump_sig ${PFX}_optsig.txt
report_utilization -hierarchical -file ${PFX}_optutil.rpt
puts "INFO: 指纹 -> ${PFX}_sig.txt(综合后), ${PFX}_optsig.txt(opt_design 后)"
# FMT 寄存器的扇出(B6 设计 §3.4;判定在 scripts/check_fmt_fanout.py)。指纹已经写完,这一步只读网表。
#   比的「改前」那棵树里没有这个脚本时跳过。
set _ff [file join $ROOT scripts fmt_fanout.tcl]
if {[file exists $_ff]} {
    source $_ff
    fmt_fanout_report ${PFX}_fmtfanout.txt
}
