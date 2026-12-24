# board_env.tcl -- shared paths for the PS-DDR board loaders. Sourced by them, never run directly:
#     source [file join [file dirname [file normalize [info script]]] board_env.tcl]
#
# Every path is resolved from this file's own location, so the loaders work from any clone.
# (Until they named the dev checkout and C:/qsoc_fpga/ directly, i.e. worked on one machine.)
#
#   PSDDR     fpga/zcu102_psddr           where the build tcls write the .bit and psu_init.tcl
#   REPO      repository root             models/*.bin live under REPO/models
#   FSBL      board/fsbl.elf              tracked; brings up the PS DDR controller
#   PSU_INIT  PSDDR/psu_init.tcl          NOT tracked: every PS build (build_*_pso.tcl)
#                                         writes it into its working directory; all copies are identical --
#                                         copy one here (run_cnn_ps.ps1 builds in a <cfg>_pso/ subdirectory)
#   LLM_BIT   Qwen   GPT2_BIT  GPT-2 and Gemma (Gemma since GELU on the elem gelu_new LUT)   DEIT_BIT  DeiT, ViT
#   三者都是**纯 PS 平台**那颗(zcu102_<族>_pso.bit:SoC 的全部 DRAM 经 HP0 进 PS DDR,不用 PL DDR4;
#     docs/PS-DDR统一-CNN迁移.md)。平台只有这一种(PL DDR4 / 混合平台 2026-12-09 删了);要烧别的 bit 用 AIVADO_BIT_OVERRIDE=<那颗>。

set BOARD_DIR [file dirname [file normalize [info script]]]
set PSDDR     [file dirname $BOARD_DIR]
set REPO      [file normalize [file join $PSDDR .. ..]]
set FSBL      [file join $BOARD_DIR fsbl.elf]
set PSU_INIT  [file join $PSDDR psu_init.tcl]
#   纯 PS 平台(build_llm_pso.tcl,WNS +0.193):Qwen 8/8 golden,0.413 s/token(混合 0.405)。
set LLM_BIT   [file join $PSDDR zcu102_llm_pso.bit]
#   纯 PS 平台(build_deit_pso.tcl,WNS +0.144):DeiT / ViT top-5 与 golden 相同、301 ms(混合 306),Gemma 8/8。
set DEIT_BIT  [file join $PSDDR zcu102_deit_pso.bit]
#   GPT-2 换到自己的 bit:LLM 配置 + elem 查 gelu_new 表(ELEM_GELU + ELEM_GELU_NEW),
#     GELU 和 argmax 都上了加速器,0.181 → 0.135 s/token、20 个 token 与 golden 相同。Qwen 要 SiLU 表,仍用 LLM_BIT。
#   纯 PS 平台(build_gpt2_pso.tcl,WNS +0.266):20/20 golden,0.143 s/token(混合 0.134)。
set GPT2_BIT  [file join $PSDDR zcu102_gpt2_pso.bit]

#   MX 权重(qwenmx / qwenmx4)要带 ACC_MX_OP 的那颗,单列 MX_BIT;load_jtag_any / reprogram_keep_weights 据此选 bit
#     (LLM_BIT 不带 MX 算子,烧它跑 MX 权重是错的)。
#     纯 PS 平台(build_llm_mx_pso.tcl,WNS +0.273):自测 PASS,Qwen MX 8/8,0.196 s/token(混合 0.189)。
set MX_BIT    [file join $PSDDR zcu102_llm_mx_pso.bit]
set BUILD_HINT_MX   "build it first:  cd fpga/zcu102_psddr && vivado -mode batch -source build_llm_mx_pso.tcl"
#   GEMM 的 MX 档编进 NVFP4 的那颗(B6-2,build_llm_mx_nv_pso.tcl;不是交付 bit):Qwen gate/up NVFP4(qwennv4)要它。
set MX_NV_BIT [file join $PSDDR zcu102_llm_mx_nv_pso.bit]
set BUILD_HINT_MX_NV "build it first:  cd fpga/zcu102_psddr && vivado -mode batch -source build_llm_mx_nv_pso.tcl"
#   混合精度(2026-12-09 改进清单第 28 条,DSE 按精度容差给每类投影选格式):GPT-2 / Gemma 的那颗 = GPT2_BIT 的宏集 + MX 算子
#     (读口 512 位),DeiT / ViT 的那颗 = DEIT_BIT 的宏集 + MX 算子。清单 gpt2_small_mx / gemma3_270m_mx / deit_small_mx / vit_small_mx。
set GPT2_MX_BIT [file join $PSDDR zcu102_gpt2_mx_pso.bit]
set BUILD_HINT_GPT2_MX "build it first:  cd fpga/zcu102_psddr && vivado -mode batch -source build_gpt2_mx_pso.tcl"
set DEIT_MX_BIT [file join $PSDDR zcu102_deit_mx_pso.bit]
set BUILD_HINT_DEIT_MX "build it first:  cd fpga/zcu102_psddr && vivado -mode batch -source build_deit_mx_pso.tcl"
#   排序实验(研究,不交付;docs/rtl-cleanup/2026-12-10-dse-validation.md §8):同两颗去掉 512 位读口(MX_RD_DW / ACC_MX_RD512 / MX_HP23),
#     MX 读口 256 位 —— DSE 对 GPT-2 / DeiT 排第 2、3 的那一档。权重包按 256 位排(deitmx2 / gpt2mx2)。
set GPT2_MX256_BIT [file join $PSDDR zcu102_gpt2_mx256_pso.bit]
set BUILD_HINT_GPT2_MX256 "build it first:  cd fpga/zcu102_psddr && vivado -mode batch -source build_gpt2_mx256_pso.tcl"
set DEIT_MX256_BIT [file join $PSDDR zcu102_deit_mx256_pso.bit]
set BUILD_HINT_DEIT_MX256 "build it first:  cd fpga/zcu102_psddr && vivado -mode batch -source build_deit_mx256_pso.tcl"

#   缺 bit 时的提示按「<名字>_BIT → BUILD_HINT_<名字>」找(见 bit_hint)。
set BUILD_HINT_GPT2 "build it first:  cd fpga/zcu102_psddr && vivado -mode batch -source build_gpt2_pso.tcl"
set BUILD_HINT_LLM  "build it first:  cd fpga/zcu102_psddr && vivado -mode batch -source build_llm_pso.tcl"
set BUILD_HINT_DEIT "build it first:  cd fpga/zcu102_psddr && vivado -mode batch -source build_deit_pso.tcl"
set PSU_HINT        "it is exported next to the .bit by any build_*_pso.tcl (all PS builds write the same psu_init.tcl)"

# The build hint for a bit variable name (LLM_BIT -> BUILD_HINT_LLM, GPT2_BIT -> BUILD_HINT_GPT2, ...).
proc bit_hint {bitvar} {
    set v BUILD_HINT_[string map {_BIT ""} $bitvar]
    global $v
    if {[info exists $v]} { return [set $v] }
    return "build the bitstream named by $bitvar first"
}

# Check inputs BEFORE touching the board: a missing file found after the FSBL has run (or after a
# 40-minute JTAG weight load) costs a power-cycle.
proc need_file {path hint} {
    if {![file exists $path]} {
        puts "ERROR: missing [file nativename $path]"
        puts "       $hint"
        exit 1
    }
}

# FSBL -> DDR up. Leaves the A53 stopped so the caller can load weights or a copier next.
proc fsbl_ddr_up {settle_ms} {
    global FSBL
    connect
    catch { rst -system }
    after 3000
    targets -set -nocase -filter {name =~ "*Cortex-A53*#0*"}
    catch { rst -proc }
    dow $FSBL
    con
    after $settle_ms
    stop
    puts "STEP: FSBL done, DDR up"
}

# Program the PL, then drop the PS/PL isolation so the RISC-V can reach PS-DDR over HP0.
proc program_pl {bit} {
    global PSU_INIT
    fpga -file $bit
    uplevel #0 [list source $PSU_INIT]
    if {[llength [info procs ::psu_ps_pl_isolation_removal]]} { uplevel #0 psu_ps_pl_isolation_removal }
    puts "STEP: programmed [file tail $bit], PS/PL isolation removed"
}
