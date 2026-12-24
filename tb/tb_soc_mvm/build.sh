#!/bin/bash
#-----------------------------------------------------------------
# 构建 tb_soc_mvm:与 tb_soc 相同的 DUT(biRISC-V + 全 RTL 外设 +
# Aivado 加速器),但顶层 testbench 多了 Softmax 协同验证逻辑
# (tb 生成 $random 输入 + $exp golden + 逐元素比对)。
#   ./build.sh                 verilator --binary --timing(默认)
#   ./build.sh verilator-trace 带 --trace 的版本(导出 FST 波形)
#-----------------------------------------------------------------
set -e
# Verilator 未必在 PATH 上(本机那份在 nix store 里),
#   统一用定位器找,并卡死 >=5.0(裸调 verilator 在这种机器上会直接「缺 verilator」退出)。
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../src/operator/tb_common" && pwd)/verilator_env.sh" || exit 1
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SRC="$ROOT/src"
BACKEND="${1:-verilator}"

CORE="$SRC/top/riscv_top.v $(ls $SRC/core/*.v) $(ls $SRC/icache/*.v) $(ls $SRC/dcache/*.v)"
SOC="$(ls $SRC/soc/*.v) $(ls $SRC/soc/debug/*.v)"
# aivado_acc_flat_pc.v 也声明 module aivado_acc_flat(重名!)。不排除的话
#   Verilator/Vivado 只警告一次就【静默挑一个】,对 CONV/BUF 的修改会像没生效。
# 白名单:src 下多个文件都声明 module aivado_acc_flat(_pc / _fuse ...),只留精确的那个。
#   不用黑名单(「排除不要的」):再加一个同名变体(如 _fuse.v)就会同时收进两份 →
#   'aivado_acc_flat has already been declared',这一批 tb 全部编不过。
# 与交付的 LLM/DeiT 构建取【同一套文件和宏】(fpga/zcu102_psddr/build_llm_pso.tcl 排除 ops/conv、
#   定义 DISABLE_CONV/CONVINT8)。若把所有算子目录一起编:ops/conv 的头文件把全局宏
#   AXI_BURST_LEN 从 128 改写成 64,排在它后面编译的 Matrix/Elem 模块拿到 64 → MVM 读完数据后
#   权重/输出拍数对不上、永远等不到 done。交付构建本就不读 ops/conv,板上不受影响。
#   也排除各算子目录下的 tb/(那里有与正牌同名的 FP16 替身模块)。
# 文件表按字典序排(LC_ALL=C sort),不依赖 find 的目录枚举顺序。Verilator 把所有文件当一个编译单元,
#   宏会跨文件漏;find 在 NTFS(/mnt/c)上恰好按字母序、在 WSL 自己的 ext4(如 /tmp)上是哈希序。ext4 序把
#   aivado_acc_flat.v 排在 group/elem / group/matrix 之前,它读不到那两个头文件推出来的 EL_TOUT_T16 /
#   MATRIX_TOUT_T16,Elem / Matrix 的 M_AXI 就按 128 位接、核内是 256 位 → 写包截断、syn_wdma_done 永远不来
#   (现象:带 elem / matrix 的台在 /tmp 下卡到 MAX_CYCLES,在 /mnt/c 下通过)。见 docs/性能优化与问题定位-台账.md。
ACC="$(find $SRC/operator -name '*.v' -o -name '*.sv' | grep -vE '/aivado_acc_flat[^/]+[.]v$' | grep -vE '/(tb|ops/conv)/' | LC_ALL=C sort)"
FLASH="$SRC/soc/flash_model/w25q_lite_model.v"
TB="$HERE/tb_soc_mvm.v $ROOT/tb/common/axi4_ram_wide.v"
CPP="$ROOT/tb/common/jtag_rbb.cpp"

# DRAM 数据位宽:DRAM_DW=64/128/256 ./build.sh 覆盖(默认 32)。每档独立 Mdir,互不覆盖。
# 加速器只有宽路(u_dma_wide),没有 DRAM_DW==32 的 u_dma_downsizer 通路。
#   故 +define+DRAM_WIDE 【恒开】(它关掉的是引用 u_dma_downsizer 的探针)。
# 默认 = 交付配置(Tout16 + 256 位 DDR,与 LLM/DeiT bit 一致)。窄配置(TOUT_DW=8 / DRAM_DW=32)不是任何
#   交付 bit 的配置:MVM 在那里读完权重后 F2W 散写一直等「补零尾巴」、永不报完成(实测,未修)。
: "${TOUT_DW:=16}"; : "${DRAM_DW:=256}"; export TOUT_DW DRAM_DW
DRAM_DEF="+define+DRAM_WIDE +define+DISABLE_CONV +define+DISABLE_CONVINT8"; DW_SUF=""
[ -n "$DRAM_DW" ] && { DRAM_DEF="$DRAM_DEF +define+DRAM_DW=$DRAM_DW"; DW_SUF="_dw$DRAM_DW"; }
# 额外 define(环境变量 EXTRA_DEFS,如 EXTRA_DEFS="+define+RSZ_RDBG")透传给 verilator
DRAM_DEF="$DRAM_DEF $EXTRA_DEFS"
# EXTRA_DEFS 必须进 Mdir 后缀,否则带/不带 ECC 的两个 build 互相覆盖
#   —— 会拿着上一次的产物当这一次的结果(陈旧二进制陷阱)。
EXTRA_SUF=""
[ -n "$EXTRA_DEFS" ] && EXTRA_SUF="_$(echo "$EXTRA_DEFS" | tr -cd '[:alnum:]' | tr 'A-Z' 'a-z')"

# 阵列档:TOUT_DW=16/32 ./build.sh → +define+TOUT_T16/T32(全局 Tout 档),独立 Mdir 互不覆盖。
#   默认(不传)= Tout=8(零回归)。
TOUT_DEF=""; TOUT_SUF=""
# Elem / Matrix 的档位宏同时显式给出(和交付的 llm_t16 bit 一样,见 fpga/ooc/ooc_acc_top.tcl):
#   aivado_acc_flat.v 按 EL_TOUT_T* / MATRIX_TOUT_T* 定这两个算子的对外位宽,但不 include 它们的头文件,
#   只给 TOUT_T* 时就靠「头文件先被别的文件读过」,和编译顺序绑在一起。
[ -n "$TOUT_DW" ] && { TOUT_DEF="+define+TOUT_T$TOUT_DW +define+EL_TOUT_T$TOUT_DW +define+MATRIX_TOUT_T$TOUT_DW"; TOUT_SUF="_v$TOUT_DW"; }

INCS="-I$HERE -I$ROOT/tb/common -I$SRC/soc -I$SRC/soc/debug -I$SRC/core -I$SRC/icache -I$SRC/dcache -I$SRC/top -I$SRC/operator -I$SRC/operator/common -I$SRC/operator/ops/gemm -I$SRC/operator/ops/conv -I$SRC/operator/group/elem -I$SRC/operator/group/matrix -I$SRC/operator/ops/mx -I$SRC/operator/ops/pool"

cd "$HERE"
mkdir -p build

if [ "$BACKEND" = "verilator" ]; then
    : # Verilator 由 verilator_env.sh 定位并校验版本
    SIM_THREADS="${SIM_THREADS:-8}"
    [ "$SIM_THREADS" -gt 1 ] 2>/dev/null && THREADS_OPT="--threads $SIM_THREADS" || THREADS_OPT=""
    # VL_JOBS:C++ 编译并行数(-j),默认 0 = 全部核;几个仿真同时编、内存紧时给 2(同 tb/tb_soc/build.sh)
    VL_JOBS="${VL_JOBS:-0}"
    echo "== verilator --binary 编译 tb_soc_mvm (仿真线程=$SIM_THREADS) =="
    vl_binary_retry --binary --timing -j "$VL_JOBS" $THREADS_OPT +define+SIM_SELFTEST $DRAM_DEF $TOUT_DEF \
        -Wno-fatal -Wno-lint -Wno-style -Wno-WIDTH -Wno-CASEINCOMPLETE \
        --unroll-count 512 \
        --top-module tb_soc_mvm \
        $INCS \
        --Mdir build_vl$DW_SUF$TOUT_SUF$EXTRA_SUF -o tb_soc_mvm \
        $TB $SOC $ACC $FLASH $CORE $CPP
    echo "✅ 完成: build_vl$DW_SUF$TOUT_SUF$EXTRA_SUF/tb_soc_mvm   (用 ./build_run_softmax.sh 运行)"

elif [ "$BACKEND" = "verilator-trace" ]; then
    : # Verilator 由 verilator_env.sh 定位并校验版本
    TD="${TRACE_DEPTH:-1}"
    [ "$TD" = "0" ] && DEPTH_OPT="" || DEPTH_OPT="--trace-depth $TD"
    echo "== verilator --binary --trace-fst $DEPTH_OPT 编译 tb_soc_mvm =="
    # trace 分支也必须带 $DRAM_DEF $TOUT_DEF:DRAM_WIDE 未定义时,引用 g_dma32/u_dma_downsizer
    #   (不存在的模块)的探针不被 ifndef 屏蔽 → 编译错。
    "$VERILATOR" --binary --timing -j 0 +define+SIM_SELFTEST $DRAM_DEF $TOUT_DEF --trace-fst $DEPTH_OPT \
        -Wno-fatal -Wno-lint -Wno-style -Wno-WIDTH -Wno-CASEINCOMPLETE \
        --unroll-count 512 \
        --top-module tb_soc_mvm \
        $INCS \
        --Mdir "build_vl_trace_d$TD" -o tb_soc_mvm \
        $TB $SOC $ACC $FLASH $CORE $CPP
    echo "✅ 完成: build_vl_trace_d$TD/tb_soc_mvm"
else
    echo "未知后端: $BACKEND"; exit 1
fi
