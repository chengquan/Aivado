# reprogram_keep_weights.tcl -- re-boot the PS and program another bit WITHOUT reloading the weights.
#
#   usage:  xsct reprogram_keep_weights.tcl <model> [bit]      model = qwen | qwenmx | qwenmx4 | qwennv4 | gpt2 | gemma | deit | vit | gpt2mx | gemmamx | deitmx | vitmx | qwenbasemx | deitmx2 | gpt2mx2
#           [bit] overrides the default bit (e.g. the "before" bit of an A/B run)
#
# For A/B runs between two bits in one session. The weights must already sit in PS-DDR from an earlier
# load_jtag_any.tcl / load_sd_any.tcl of the SAME model. An FSBL boot only clobbers the low ~16 MB of
# PS-DDR, so only that part of the blob is written again (~80 s over JTAG instead of 26 / 78 minutes
# for GPT-2 / Qwen).
#
# "The rest survived the reboot" is checked, not assumed: 64 words spread evenly over the whole blob
# are read back from DDR and compared with the same offsets of the file. On a mismatch the bit is NOT
# programmed -- do a full load instead.
#
# Sequence = load_jtag_any.tcl with the full write replaced by the 16 MB one:
#     FSBL -> rewrite low 16 MB -> read-back check -> program the bit -> remove PS/PL isolation
# Used on (ZCU102) for the GPT-2 / Qwen before/after runs of the FP-library merge.

if {[llength $argv] < 1} {
    puts "usage: xsct reprogram_keep_weights.tcl <qwen|qwenmx|qwenmx4|qwennv4|gpt2|gemma|deit|vit|gpt2mx|gemmamx|deitmx|vitmx|qwenbasemx|deitmx2|gpt2mx2> \[bit\]"
    exit 1
}
set MODEL [string tolower [lindex $argv 0]]

source [file join [file dirname [file normalize [info script]]] board_env.tcl]

array set CFG {
    qwen  {qwen_hw.bin          LLM_BIT}
    qwenmx {qwen_mx512.bin      MX_BIT }
    qwenmx4 {qwen_mx4.bin       MX_BIT }
    qwennv4 {qwen_mx_nv4_512.bin MX_NV_BIT }
    gpt2  {gpt2_hw16.bin        GPT2_BIT}
    gemma {gemma_hw.bin         GPT2_BIT}
    deit  {deit_small_hw16.bin  DEIT_BIT}
    vit   {vit_small_hw16.bin   DEIT_BIT}
    gpt2mx  {gpt2_mx512.bin       GPT2_MX_BIT}
    gemmamx {gemma_mx512.bin      GPT2_MX_BIT}
    deitmx  {deit_small_mx512.bin DEIT_MX_BIT}
    vitmx   {vit_small_mx512.bin  DEIT_MX_BIT}
    qwenbasemx {qwen05b_base_mx512.bin MX_BIT}
    deitmx2 {deit_small_mx256.bin DEIT_MX256_BIT}
    gpt2mx2 {gpt2_mx256.bin       GPT2_MX256_BIT}
}
if {![info exists CFG($MODEL)]} {
    puts "unknown model '$MODEL' -- expected one of: qwen qwenmx qwenmx4 qwennv4 gpt2 gemma deit vit gpt2mx gemmamx deitmx vitmx qwenbasemx deitmx2 gpt2mx2"
    exit 1
}
lassign $CFG($MODEL) BLOBNAME BITVAR
set BLOB [file join $REPO models $BLOBNAME]
#   AIVADO_BLOB=<path> -- same override as load_jtag_any.tcl (the blob loaded earlier under another name,
#   e.g. a model made by `aivado new`). It is both the source of the low 16 MB and the reference for the read-back.
if {[info exists ::env(AIVADO_BLOB)] && $::env(AIVADO_BLOB) ne ""} {
    set BLOB [file normalize $::env(AIVADO_BLOB)]
    set BLOBNAME [file tail $BLOB]
    puts "STEP: weights from $BLOB (AIVADO_BLOB is set)"
}
set BIT  [expr {[llength $argv] > 1 ? [file normalize [lindex $argv 1]] : [set $BITVAR]}]
need_file $BLOB     "the blob that was loaded earlier must still be in models/ -- it is the reference for the read-back"
need_file $BIT      [bit_hint $BITVAR]
need_file $PSU_INIT $PSU_HINT
need_file $FSBL     "tracked in the repo -- restore it with: git checkout -- fpga/zcu102_psddr/board/fsbl.elf"

proc file_word {path off} {
    set f [open $path rb]
    seek $f $off
    set b [read $f 4]
    close $f
    binary scan $b iu w
    return $w
}

fsbl_ddr_up 8000

set LOW_WORDS 4194304                       ;# 16 MB; mwr counts WORDS
set sz    [file size $BLOB]
set words [expr {($sz + 3) / 4}]
set low   [expr {$words < $LOW_WORDS ? $words : $LOW_WORDS}]
configparams force-mem-access 1
set t0 [clock milliseconds]
mwr -bin -file $BLOB 0x0 $low
puts [format "STEP: low %d words of %s rewritten in %.1fs" $low $BLOBNAME [expr {([clock milliseconds]-$t0)/1000.0}]]

set NCHK 64
set bad  0
for {set i 0} {$i < $NCHK} {incr i} {
    set off [expr {(wide($sz - 4) * $i / ($NCHK - 1)) & ~3}]
    set got [lindex [mrd -value $off] 0]
    set exp [file_word $BLOB $off]
    if {$got != $exp} {
        incr bad
        puts [format "  @0x%08x  ddr=0x%08x  file=0x%08x  MISMATCH" $off $got $exp]
    }
}
configparams force-mem-access 0
puts "STEP: read-back of $NCHK words spread over the blob: [expr {$NCHK - $bad}] ok, $bad mismatch"
if {$bad} {
    puts "ERROR: the weights in DDR do not match $BLOBNAME -- do a full load (load_jtag_any.tcl $MODEL) instead"
    exit 1
}

program_pl $BIT
puts "STEP: ready -- run the firmware with --skip-weights (python aivado.py deploy <manifest> --skip-weights)"
exit
