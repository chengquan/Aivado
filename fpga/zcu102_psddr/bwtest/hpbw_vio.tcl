# hpbw_vio.tcl —— Vivado batch:按一组配置跑 HP 口纯读压测,结果写成 CSV(不重新烧 bit)。
#   vivado -mode batch -nojournal -nolog -source hpbw_vio.tcl -tclargs <ltx> <out.csv> <MHz>
#   每行配置 = {端口掩码 在途笔数 ARLEN log2(笔数)};每个口每次读 2^log2 × (ARLEN+1) × 16 字节。
set LTX [lindex $argv 0]
set OUT [lindex $argv 1]
set MHZ [lindex $argv 2]
set CFGS {
  {1 1 15 18} {1 2 15 18} {1 4 15 18} {1 8 15 18} {1 16 15 18}
  {1 1 255 14} {1 2 255 14} {1 4 255 14} {1 8 255 14} {1 16 255 14}
  {3 8 15 18} {5 8 15 18} {9 8 15 18} {6 8 15 18} {12 8 15 18} {15 8 15 18}
  {3 8 255 14} {5 8 255 14} {9 8 255 14} {15 8 255 14}
}
open_hw_manager
connect_hw_server
open_hw_target
set pl {}
foreach d [get_hw_devices] { if {[string match -nocase "*xczu*" $d]} { set pl $d; break } }
current_hw_device $pl
set_property PROBES.FILE $LTX $pl
set_property FULL_PROBES.FILE $LTX $pl
refresh_hw_device $pl
set vio [lindex [get_hw_vios -of_objects $pl] 0]
array set P {}
foreach p [get_hw_probes -of_objects $vio] { set P([get_property NAME $p]) $p }   ;# 按连到 VIO 的网线名找(PROBE_PORT 只是编号)
proc out {port val} { global P; set_property OUTPUT_VALUE_RADIX UNSIGNED $P($port); set_property OUTPUT_VALUE $val $P($port); commit_hw_vio $P($port) }
proc inp {port} { global P; set_property INPUT_VALUE_RADIX UNSIGNED $P($port); return [get_property INPUT_VALUE $P($port)] }
set f [open $OUT w]
puts $f "ports,max_out,arlen,log2_bursts,port,cycles,beats,errs,done,GBps"
foreach c $CFGS {
    lassign $c en mo len lg
    out v_start 0
    out v_en $en
    out v_max_out $mo
    out v_len $len
    out v_log2 $lg
    after 50
    out v_start 1
    after 1500
    refresh_hw_vio $vio
    set dn [inp dn]
    set tot 0.0
    for {set i 0} {$i < 4} {incr i} {
        if {!(($en >> $i) & 1)} continue
        set cy [inp "cyc\[$i\]"]
        set bt [inp "bts\[$i\]"]
        set er [inp "err\[$i\]"]
        set d  [expr {($dn >> $i) & 1}]
        set gb [expr {$cy > 0 ? $bt * 16.0 / ($cy / ($MHZ * 1e6)) / 1e9 : 0}]
        set tot [expr {$tot + $gb}]
        puts $f [format "%d,%d,%d,%d,HP%d,%d,%d,%d,%d,%.3f" $en $mo $len $lg $i $cy $bt $er $d $gb]
        puts [format "ports=0x%x out=%2d len=%3d  HP%d: cycles=%d beats=%d errs=%d done=%d  %.3f GB/s" $en $mo $len $i $cy $bt $er $d $gb]
    }
    puts [format "   -> total %.3f GB/s" $tot]
    out v_start 0
}
close $f
puts ">>> HPBW results in $OUT"
close_hw_manager
quit
