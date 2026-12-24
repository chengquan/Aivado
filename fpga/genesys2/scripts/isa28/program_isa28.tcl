# 一键 JTAG 烧写 ISA28 窗口版 bit(烧写即复位,loader 重新打 LDR1)
open_hw_manager
connect_hw_server
open_hw_target
current_hw_device [lindex [get_hw_devices] 0]
# ★2026-09-22:bit 路径不再写死开发机路径(别的机器跑不了)。优先级:
#   命令行 -tclargs <bit>  >  环境变量 BIT  >  下面的历史默认值(开发机,行为与以前一致)。
#   ★2026-10-03:默认值从写死的开发机路径改成**从本脚本自身位置推导** ——
#     本脚本运行时正是被拷进 staging 目录的那一份(board_isa28_test.py 调的是
#     $STAGE/program_isa28.tcl),所以 [info script] 的目录就是 staging,默认值天然正确,
#     而且 clone 到任何机器都成立(check_portable_paths 判据(2) 原来就卡在这一行)。
set BIT [file normalize [file join [file dirname [info script]] genesys2_isa28.bit]]
if {[info exists env(BIT)]} { set BIT $env(BIT) }
if {[info exists argv] && [llength $argv] > 0} { set BIT [lindex $argv 0] }
set_property PROGRAM.FILE $BIT [current_hw_device]
program_hw_devices [current_hw_device]
puts ">>> 烧写完成: genesys2_isa28.bit (ISA28 取指SECDED, 窗口 0x80000000..0x81000000)"
close_hw_manager
quit
