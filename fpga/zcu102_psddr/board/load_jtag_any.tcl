# load_jtag_any.tcl -- load one PS-DDR model's weights over JTAG, then program the matching bit.
#
#   usage:  xsct load_jtag_any.tcl <model> [bit]      model = qwen | qwenmx | qwenmx4 | qwennv4 | gpt2 | gemma | deit | vit | gpt2mx | gemmamx | deitmx | vitmx | qwenbasemx | deitmx2 | gpt2mx2
#           [bit] overrides the default bit (e.g. a non-multi-outstanding build for an A/B run)
#
# The slow but dependency-free alternative to load_sd_any.tcl (no SD card, no copier): the blob goes
# from models/<blob> straight into PS-DDR 0x0 (= RISC-V weight window 0xC0000000) at ~0.2 MB/s.
# Weights persist across bit/ELF swaps (an FSBL reboot only clobbers the low 16MB), so this is a
# one-time cost; afterwards deploy with --skip-weights.
#
#   model  blob                  ~JTAG time   bit
#   qwen   qwen_hw.bin             ~78 min    LLM_BIT  = llm_pso
#   qwenmx qwen_mx512.bin          ~65 min    MX_BIT = llm_mx_pso(MX 权重,读口 512 位的布局:MX_DW=512 python3 models/pack_qwen_mx.py;2026-12-09 之前是 256 位的 qwen_mx.bin)
#   qwenmx4 qwen_mx4.bin           ~55 min    MX_BIT = llm_mx_pso(gate/up MXFP4 + GPTQ、其余 MXINT8;MX_FFN=mxfp4 MX_DOWN=mxint8 MX_GPTQ_NPZ=…;研究用。
#                                            ★交付的 MX bit 2026-12-09 起读口 512 位,这个包要加 MX_DW=512 重打才配得上)
#   qwennv4 qwen_mx_nv4_512.bin    ~55 min    MX_NV_BIT = llm_mx_nv_pso(gate/up NVFP4、其余 MXINT8,读口 512 位的布局;MX_DW=512 MX_FFN=nvfp4 MX_DOWN=mxint8;SD 卡上叫 qwen_n5.bin,见 load_sd_any.tcl)
#   gpt2   gpt2_hw16.bin           ~26 min    GPT2_BIT = gpt2_pso(起 GPT-2 用自己的 bit)
#   gemma  gemma_hw.bin            ~42 min    GPT2_BIT = gpt2_pso(起)
#   deit   deit_small_hw16.bin     ~3.5 min   DEIT_BIT = deit_pso
#   vit    vit_small_hw16.bin      ~3.5 min   DEIT_BIT = deit_pso
#   混合精度(改进清单第 28 条,权重包按 MX 读口 512 位排;时间按 ~0.2 MB/s 估):
#   gpt2mx  gpt2_mx512.bin         ~20 min    GPT2_MX_BIT = gpt2_mx_pso
#   gemmamx gemma_mx512.bin        ~55 min    GPT2_MX_BIT
#   deitmx  deit_small_mx512.bin   ~3.5 min   DEIT_MX_BIT = deit_mx_pso
#   vitmx   vit_small_mx512.bin    ~3 min     DEIT_MX_BIT
#   qwenbasemx qwen05b_base_mx512.bin ~65 min MX_BIT = llm_mx_pso
#   排序实验(研究;docs/rtl-cleanup/2026-12-10-dse-validation.md §8,权重包按 MX 读口 256 位排):
#   deitmx2 deit_small_mx256.bin   ~3.5 min   DEIT_MX256_BIT = deit_mx256_pso
#   gpt2mx2 gpt2_mx256.bin         ~20 min    GPT2_MX256_BIT = gpt2_mx256_pso
#
# After the load, four words spread across the blob are read back from DDR and compared with the
# same offsets read from the file itself -- a check against the input, not against remembered values.

if {[llength $argv] < 1} {
    puts "usage: xsct load_jtag_any.tcl <qwen|qwenmx|qwenmx4|qwennv4|gpt2|gemma|deit|vit|gpt2mx|gemmamx|deitmx|vitmx|qwenbasemx|deitmx2|gpt2mx2> \[bit\]"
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
#   AIVADO_BLOB=<path> loads that blob instead of models/<blob> (a model made by `aivado new`,
#   which keeps the format of the family's shipped blob under another name). The read-back check below compares
#   with the file actually loaded, so it covers the override too. Unset = the delivery path, byte-for-byte unchanged.
if {[info exists ::env(AIVADO_BLOB)] && $::env(AIVADO_BLOB) ne ""} {
    set BLOB [file normalize $::env(AIVADO_BLOB)]
    puts "STEP: weights from $BLOB (AIVADO_BLOB is set), not models/$BLOBNAME"
    set BLOBNAME [file tail $BLOB]   ;# 后面的进度 / 回读行写实际灌的文件(2026-12-09 前仍写表里的默认名;reprogram_keep_weights.tcl 本来就这样做)
}
set BIT  [expr {[llength $argv] > 1 ? [file normalize [lindex $argv 1]] : [set $BITVAR]}]
need_file $BLOB     "produce it with the model's pack step (see REPRODUCE.md), or copy it into models/"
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

set sz    [file size $BLOB]
set words [expr {($sz + 3) / 4}]
puts "STEP: loading [expr {$sz/1048576}]MB $BLOBNAME ($words words) over JTAG ..."
configparams force-mem-access 1
set t0 [clock milliseconds]
mwr -bin -file $BLOB 0x0 $words
puts [format "STEP: %s loaded in %.1fs" $BLOBNAME [expr {([clock milliseconds]-$t0)/1000.0}]]

set bad 0
foreach off [list 0 [expr {($sz/3) & ~3}] [expr {(2*$sz/3) & ~3}] [expr {($sz - 4) & ~3}]] {
    set got [lindex [mrd -value $off] 0]
    set exp [file_word $BLOB $off]
    set ok  [expr {$got == $exp}]
    if {!$ok} { incr bad }
    puts [format "  @0x%08x  ddr=0x%08x  file=0x%08x  %s" $off $got $exp [expr {$ok ? "ok" : "MISMATCH"}]]
}
configparams force-mem-access 0
if {$bad} {
    puts "ERROR: $bad of 4 read-back words differ from the file -- weights are NOT loaded correctly"
    exit 1
}

program_pl $BIT
puts "STEP: ready -- run the firmware with --skip-weights (python aivado.py deploy <manifest> --skip-weights)"
exit
