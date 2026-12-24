# load_sd_any.tcl -- load one PS-DDR model's weights from the SD card, check them, then program the bit.
#
#   usage:  xsct load_sd_any.tcl <model>        model = qwen | qwenmx | qwenbase | qwennv4 | gpt2 | gemma | deit | vit | gpt2mx | gemmamx | deitmx | vitmx | qwenbasemx | deitmx2 | gpt2mx2
#
# Each model has its own copier ELF with its filename compiled in (sd_copier_<model>.elf); all five
# read from the SAME FAT32 card, so you stage every blob once and just pick the model here.
#
# The copier sums every byte it wrote, as it now sits in DDR, and publishes the result in a small block
# at 0x5FF00000. This script polls that block over the JTAG AXI port and compares the sum32 with the
# table below (== `python board/blob_sum.py models/<blob>`); a mismatch stops before the bit is
# programmed. Progress and the same result line also go to the PS UART (COM9 @115200).
#
# Why a full-byte sum: the one historical SD failure passed a three-word check while silently missing
# 1.28MB, because an early copier had the blob length hardcoded (and mistyped). The length comes from
# f_size() now.
#
#   model  blob                  bytes        sum32     copy+sum   bit
#   qwen   qwen_hw.bin           989,204,480  ed54fa9d   ~2 min    LLM_BIT  = llm_pso
#   gpt2   gpt2_hw16.bin         328,585,728  c7ede98f   ~40 s     GPT2_BIT = gpt2_pso(起 GPT-2 用自己的 bit)
#   gemma  gemma_hw.bin          536,793,088  b576c757   ~1 min    GPT2_BIT = gpt2_pso(起 GELU 走 elem 查表)
#   deit   deit_small_hw16.bin    45,393,408  28e348ca   ~10 s     DEIT_BIT = deit_pso
#   vit    vit_small_hw16.bin     45,393,408  294e9828   ~10 s     DEIT_BIT = deit_pso
#   qwenmx qwen_m5.bin           801,615,872  d692af60             MX_BIT   = llm_mx_pso(MXINT8 权重,读口 512 位的布局:MX_DW=512 python3 models/pack_qwen_mx.py
#                                                                  出 models/qwen_mx512.bin,拷到卡上叫 qwen_m5.bin;2026-12-09 之前是 256 位布局的 qwen_mx.bin,
#                                                                  784,269,312 / d692af60。copier = sd_copier_qwen.elf 只换 11 字节的文件名,见 sd_copier_qwenmx.c)
#   qwenbase qwen_bs.bin         989,204,480  dfd018da   ~2 min    LLM_BIT  = llm_pso(加;Qwen2.5-0.5B base,models/qwen05b_base_hw.bin;
#                                                                  copier 同上只换文件名,见 sd_copier_qwenbase.c;名字须保持 11 个字符)
#   qwennv4 qwen_n5.bin          711,962,624  d41fdcf0             MX_NV_BIT = llm_mx_nv_pso(Qwen gate/up NVFP4,读口 512 位的布局 models/qwen_mx_nv4_512.bin;
#                                                                  2026-12-09 之前是 256 位的 qwen_mx_nv4.bin,卡上叫 qwen_n4.bin,687,144,960 / d41fdcf0;
#                                                                  copier 同上只换文件名(2 个字节),见 sd_copier_qwennv4.c)
#   混合精度(改进清单第 28 条;权重包都按 MX 读口 512 位排,copier 同上只换 11 字节的文件名,见 sd_copier_<model>.c):
#   gpt2mx    gpt2_m5.bin    247,808,000  cbeb63e7             GPT2_MX_BIT = gpt2_mx_pso(models/gpt2_mx512.bin,python3 models/pack_gpt2_mx.py)
#   gemmamx   gemma_5.bin    672,239,616  b9a471c5             GPT2_MX_BIT(models/gemma_mx512.bin,python3 models/pack_gemma_mx.py)
#   deitmx    deit_m5.bin     42,217,472  312b7f52             DEIT_MX_BIT = deit_mx_pso(models/deit_small_mx512.bin,python3 models/pack_vit_mx.py deit)
#   vitmx     vits_m5.bin     35,139,584  f6862227             DEIT_MX_BIT(models/vit_small_mx512.bin,python3 models/pack_vit_mx.py vit)
#   qwenbasemx qwen_b5.bin   801,615,872  d2975d0e             MX_BIT(models/qwen05b_base_mx512.bin,MX_DW=512 python3 models/pack_qwen_mx.py,Qwen2.5-0.5B base)
#   排序实验(研究,不交付;docs/rtl-cleanup/2026-12-10-dse-validation.md §8):同样的权重按 MX 读口 256 位排,烧读口 256 位的那两颗。
#     字节和与 512 位的包相同(只是重排 + 补零),靠大小区分 —— 卡上放错包时大小对不上,照样停。
#   deitmx2   deit_m2.bin     40,742,912  312b7f52             DEIT_MX256_BIT = deit_mx256_pso(models/deit_small_mx256.bin,MX_DW=256 python3 models/pack_vit_mx.py deit)
#   gpt2mx2   gpt2_m2.bin    244,563,968  cbeb63e7             GPT2_MX256_BIT = gpt2_mx256_pso(models/gpt2_mx256.bin,MX_DW=256 python3 models/pack_gpt2_mx.py)
#   qwenmx2   qwen_mx.bin    784,269,312  d692af60             MX_BIT(名义;实际用 AIVADO_BIT_OVERRIDE 烧 llm_mx256_pso / llm_mx4r256_pso,2026-12-17 预算实验):
#                                                                  读口 256 位布局的老包(2026-12-06 拷上卡,models/pack_qwen_mx.py 缺省 MX_DW=256);
#                                                                  copier = sd_copier_qwenmx.elf 在 a53a6b2b 之前的那一版(文件名 qwen_mx.bin,和现在那份只差 1 个字节)
#
# until this date the copier never reported completion (see main_qwen.c), so there was no
# sum32 to check and this script just waited a fixed time. The data was complete all along -- markers
# written past 256MB through the AXI port were overwritten by a subsequent copy -- and the copy runs at
# ~11MB/s on the current card. An earlier note here blamed a slow card for truncation at 256MB; that was
# the missing completion line misread as a stall, and has been removed.

if {[llength $argv] < 1} {
    puts "usage: xsct load_sd_any.tcl <qwen|qwenmx|qwenbase|qwennv4|gpt2|gemma|deit|vit|gpt2mx|gemmamx|deitmx|vitmx|qwenbasemx|deitmx2|gpt2mx2|qwenmx2>"
    exit 1
}
set MODEL [string tolower [lindex $argv 0]]

source [file join [file dirname [file normalize [info script]]] board_env.tcl]

#            bit       sum32      bytes
array set CFG {
    qwen  {LLM_BIT   ed54fa9d  989204480}
    gpt2  {GPT2_BIT   c7ede98f  328585728}
    gemma {GPT2_BIT  b576c757  536793088}
    deit  {DEIT_BIT  28e348ca   45393408}
    vit   {DEIT_BIT  294e9828   45393408}
    qwenmx {MX_BIT   d692af60  801615872}
    qwenbase {LLM_BIT dfd018da  989204480}
    qwennv4 {MX_NV_BIT d41fdcf0 711962624}
    gpt2mx  {GPT2_MX_BIT cbeb63e7 247808000}
    gemmamx {GPT2_MX_BIT b9a471c5 672239616}
    deitmx  {DEIT_MX_BIT 312b7f52  42217472}
    vitmx   {DEIT_MX_BIT f6862227  35139584}
    qwenbasemx {MX_BIT   d2975d0e 801615872}
    deitmx2 {DEIT_MX256_BIT 312b7f52  40742912}
    gpt2mx2 {GPT2_MX256_BIT cbeb63e7 244563968}
    qwenmx2 {MX_BIT   d692af60 784269312}
}
if {![info exists CFG($MODEL)]} {
    puts "unknown model '$MODEL' -- expected one of: qwen qwenmx qwenbase qwennv4 gpt2 gemma deit vit gpt2mx gemmamx deitmx vitmx qwenbasemx deitmx2 gpt2mx2 qwenmx2"
    exit 1
}
lassign $CFG($MODEL) BITVAR SUM32 BYTES
#   a blob that is not the shipped one (a model made by `aivado new`, copied onto the SD card under the
#   family's file name -- the copier takes the length from the file itself) has its own size and sum32:
#   AIVADO_BLOB_SUM32=<8 hex digits> AIVADO_BLOB_BYTES=<n> (both, from the manifest's blob_sum32 and the file size).
#   Unset = the shipped values above.
if {[info exists ::env(AIVADO_BLOB_SUM32)] && $::env(AIVADO_BLOB_SUM32) ne ""} {
    if {![info exists ::env(AIVADO_BLOB_BYTES)] || $::env(AIVADO_BLOB_BYTES) eq ""} {
        puts "AIVADO_BLOB_SUM32 is set but AIVADO_BLOB_BYTES is not -- set both (sum32 and the blob's size in bytes)"
        exit 1
    }
    set SUM32 [string tolower $::env(AIVADO_BLOB_SUM32)]
    set BYTES $::env(AIVADO_BLOB_BYTES)
    puts "STEP: expecting a non-shipped blob on the SD card: $BYTES bytes, sum32 $SUM32 (AIVADO_BLOB_SUM32 / AIVADO_BLOB_BYTES)"
}
# Timeout only (the poll returns as soon as the copier is done): a 1.5MB/s floor plus 60s.
set TIMEOUT_MS [expr {int($BYTES / (1.5 * 1048576.0) * 1000) + 60000}]
set BIT [set $BITVAR]
#   probe escape hatch: AIVADO_BIT_OVERRIDE=<path> programs that bitstream instead of
#   the shipped one. Added because probing a rebuilt bit (different WT_BUF depth, a lower SoC clock)
#   used to mean copying this whole script -- and the copy then rots. One env var covers every probe;
#   the delivery path is byte-for-byte unchanged when the variable is unset. The banner is loud on
#   purpose: programming the wrong bit and then reading golden tokens is a silent way to fool yourself.
if {[info exists ::env(AIVADO_BIT_OVERRIDE)] && $::env(AIVADO_BIT_OVERRIDE) ne ""} {
    set BIT $::env(AIVADO_BIT_OVERRIDE)
    puts "STEP: *** PROBE MODE -- programming [file tail $BIT], NOT the shipped bit ***"
    puts "      (AIVADO_BIT_OVERRIDE is set; unset it to go back to the delivered bitstream)"
}
set COPIER [file join $BOARD_DIR sd_copier_$MODEL.elf]
need_file $BIT      [bit_hint $BITVAR]
need_file $PSU_INIT $PSU_HINT
need_file $FSBL     "tracked in the repo -- restore it with: git checkout -- fpga/zcu102_psddr/board/fsbl.elf"
need_file $COPIER   "tracked in the repo -- restore it with: git checkout -- fpga/zcu102_psddr/board/"

# Result block written by the copier (main_qwen.c): {magic, bytes, sum32, err}
set RES     0x5FF00000
set RES_OK  0x53444F4B
set RES_ERR 0x53444552
proc on_axi {} { targets -set -nocase -filter {name =~ "PSU"} }
proc on_a53 {} { targets -set -nocase -filter {name =~ "*Cortex-A53*#0*"} }

fsbl_ddr_up 8000

on_axi
mwr $RES 0                      ;# a result left over from an earlier run must not count
on_a53
catch { rst -proc }
dow $COPIER
con
puts "STEP: sd_copier_$MODEL running ([format %.0f [expr {$BYTES/1048576.0}]]MB; progress on COM9 @115200) ..."

on_axi
set t0 [clock milliseconds]
set res {}
while {[clock milliseconds] - $t0 < $TIMEOUT_MS} {
    after 2000
    set r [mrd -value $RES 4]
    if {[lindex $r 0] == $RES_OK || [lindex $r 0] == $RES_ERR} { set res $r; break }
}
set secs [expr {([clock milliseconds] - $t0) / 1000.0}]
on_a53
catch { stop }

if {$res eq ""} {
    puts "ERROR: the copier did not report within [expr {$TIMEOUT_MS/1000}]s -- check COM9 (is the blob on the card?)"
    exit 1
}
lassign $res magic bytes sum err
if {$magic == $RES_ERR} {
    puts [format "ERROR: the copier failed (code %d at offset 0x%08x; 1=mount 2=open 3=read) -- see COM9" $err $bytes]
    exit 1
}
set got [format %08x $sum]
puts [format "STEP: copied %d bytes in %.0fs, sum32=%s (expected %s, %d bytes)" $bytes $secs $got $SUM32 $BYTES]
if {$bytes != $BYTES || $got ne $SUM32} {
    puts "ERROR: the weights in DDR do not match models/<blob> -- not programming the bit"
    exit 1
}

program_pl $BIT
puts "STEP: ready -- run the firmware with --skip-weights (python aivado.py deploy <manifest> --skip-weights)"
exit
