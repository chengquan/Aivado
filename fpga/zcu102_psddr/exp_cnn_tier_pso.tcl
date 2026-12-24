# exp_cnn_tier_pso.tcl —— 实验用(不是交付 bit,不进统一重建):同一套 ResNet-20 / VGG CNN SoC(convint8 + pool),只换卷积阵列档位 Tout×Tin,
#   纯 PS 平台。用来量 DSE 没选中的候选,检查 DSE 的排序和板上实测是否一致(论文「候选排序」那张图)。
#   取代 PL DDR4 平台上的 fpga/zcu102_cnn/build_cnn_tier.tcl(2026-12-09 随 PL 平台删了;那次的板测数据留在
#   formal/board/data-2026-12-02/exp/t*_*.txt,是 PL DDR4 上量的,models/verify_hwcost.py 的 DSP_EXP_BITS 出自那批 bit)。
#
#   用法:  cd fpga/zcu102_psddr && mkdir -p tier_t16i32 && cd tier_t16i32 && TIER_TOUT=16 TIER_TIN=32 vivado -mode batch -source ../exp_cnn_tier_pso.tcl
#          (出 zcu102_cnn_pso_t16i32.bit;几档可以在各自的子目录里并行)
#   RTL 约束 Tout <= Tin <= 2*Tout, Tout <= 32。宏和 build_cnn_pso_p32f.tcl(ResNet-20 那套,POOL_AVG_FLOOR、不带三个 pcfix)相同,只多两样:
#     ① 档位宏按 Tout/Tin 换(Tout=8 是默认档,不发 TOUT_T*);
#     ② 阵列尺寸显式传 CI8_ARR_TIN/CI8_ARR_TOUT(默认取 `Tout,非方阵时必须传)。
#   权重缓存保持默认(各档一样)—— 只比阵列。
#   宏集是按环境变量拼出来的,所以不叫 build_*_pso.tcl(那些入口的宏集逐字写死,供 check_recipe_vs_deploy / build_bit 静态读)。
if {![info exists env(TIER_TOUT)] || ![info exists env(TIER_TIN)]} { puts "ERROR: 要设 TIER_TOUT 和 TIER_TIN"; exit 1 }
set TOUT $env(TIER_TOUT)
set TIN  $env(TIER_TIN)
if {!($TOUT <= $TIN && $TIN <= 2*$TOUT && $TOUT <= 32)} { puts "ERROR: 要 Tout <= Tin <= 2*Tout、Tout <= 32(现在 $TOUT × $TIN)"; exit 1 }
set CFG     "t${TOUT}i${TIN}"
set FLAT    aivado_acc_flat_pc.v
set NO_CONV 0
set defs {DRAM_WIDE TS_WIDE CI8_NARROW_ACC DISABLE_CONV DISABLE_ELEM DISABLE_MATRIX DISABLE_DEPTHWISE
          SOC_100MHZ UART_BIT_DIV=99 SPLIT_POW2_SHIFT POOL_AVG_FLOOR}
if {$TOUT != 8} { lappend defs TOUT_T$TOUT }
lappend defs POOL_T$TOUT CI8_TIN_T$TIN TIN_T$TIN CI8_ARR_TIN=$TIN CI8_ARR_TOUT=$TOUT
set DEFS {}
foreach d $defs { lappend DEFS -verilog_define $d }
set PLAT only
set TAG  "cnn_pso_$CFG"
source [file join [file dirname [file normalize [info script]]] build_ps_common.tcl]
