# fmt_fanout.tcl -- 综合后核对:每个算子的 FMT 寄存器(生成的 <op>_csr 里的 fmt_q)扇出到哪里。
#   docs/B6-逐算子精度-设计.md §3.4:某个角色(act / wt / out)只编进一种格式时没有运行时选择,
#   它的 FMT 位只该喂 CSR 自己(起跑检查 fmt_ok、读回);编进多种格式的角色(gemm 的 wt、mx 的 wt)才扇出到引擎。
#   本文件只出报告;哪些角色该是多格式、哪些越界,由 scripts/check_fmt_fanout.py 按注册表和这一份的宏集判。
#
# 用法(在已综合的设计上):
#   source scripts/fmt_fanout.tcl
#   fmt_fanout_report <输出.txt>
#   scripts/rtl_netlist_sig.tcl 在 opt_design 之后自动跑一次,输出 <前缀>_fmtfanout.txt;建 bit 的 build_ps_common.tcl 在综合之后跑一次。
#
# 报告每行:<CSR 模块名> <CSR 实例路径> <角色> <位> <端点数> <CSR 之外的端点数> [CSR 之外的前 3 个端点]
#   位 = fmt_q 的下标(0..11):[3:0] act、[7:4] wt、[11:8] out(scripts/gen_csr.py 的 FMT 布局)。
#   端点 = all_fanout -flat -endpoints_only:触发器 / RAM / DSP 的输入脚和顶层输出口。
#   opt_design 之后 fmt_q 的某一位可能整个没了(常数):那一位不出现在报告里,也就没有扇出。

proc fmt_fanout_report {out} {
    set fo [open $out w]
    set regs [get_cells -hier -quiet -filter {IS_PRIMITIVE && REF_NAME =~ FD* && NAME =~ *fmt_q_reg*}]
    foreach c [lsort $regs] {
        if {![regexp {^(.*)/fmt_q_reg\[(\d+)\]$} $c -> csr bit]} { continue }
        set role [lindex {act wt out} [expr {$bit / 4}]]
        set mod  [get_property REF_NAME [get_cells $csr]]
        set eps  [all_fanout -quiet -flat -endpoints_only -from [get_pins $c/Q]]
        set outside {}
        foreach e $eps {
            if {[string first "$csr/" $e] != 0} { lappend outside $e }
        }
        puts $fo [format "%s %s %s %d %d %d %s" $mod $csr $role $bit [llength $eps] [llength $outside] \
                      [join [lrange $outside 0 2] " "]]
    }
    close $fo
    puts "INFO: FMT 扇出 -> ${out}([llength $regs] 个 fmt_q 位)"   ;# ${out}:不写花括号时 $out( 会被当成数组元素
}
