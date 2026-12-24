open_hw_manager
connect_hw_server
open_hw_target
current_hw_device [lindex [get_hw_devices] 0]
# ★2026-09-22:bit 路径不再写死开发机路径(别的机器跑不了)。优先级:
#   命令行 -tclargs <bit>  >  环境变量 BIT  >  $env(ST)/genesys2_ts_isa28.bit($ST = 构建脚本的 staging 变量)。
# ★2026-09-25:**去掉最后那个开发机默认值**。留着它的坏处不是"别人跑不了",
#   而是**别人会静默地烧错东西**(或拿着一个不存在的路径去猜),而这一步是真往板子上写。
#   三种方式都没给就报错退出,不猜(同 program_wtbuf17.tcl)。
set BIT ""
if {[info exists env(ST)]} { set BIT [file join $env(ST) genesys2_ts_isa28.bit] }
if {[info exists env(BIT)]} { set BIT $env(BIT) }
if {[info exists argv] && [llength $argv] > 0} { set BIT [lindex $argv 0] }
if {$BIT eq "" || ![file exists $BIT]} {
    puts "ERROR: 找不到要烧的 bit。三种指定方式(任一):"
    puts "  vivado -mode batch -source [info script] -tclargs <path-to-genesys2_ts_isa28.bit>"
    puts "  BIT=<path> vivado -mode batch -source [info script]"
    puts "  ST=<staging 目录> vivado -mode batch -source [info script]"
    exit 1
}
set_property PROGRAM.FILE $BIT [current_hw_device]
program_hw_devices [current_hw_device]
puts ">>> program done: TS+ISA28"
close_hw_manager
quit
