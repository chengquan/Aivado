#!/bin/bash
#-----------------------------------------------------------------
# 构建 tb_soc_convint8:与 tb_soc 相同的 DUT(biRISC-V + 全 RTL 外设 +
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
# aivado_acc_flat_pc.v 与 aivado_acc_flat.v 声明同名模块 aivado_acc_flat(靠文件列表二选一切换)。
#   两者同时喂给 verilator 只会出一条 %Warning-MODDUP,然后静默取其一 —— 取到 _pc 版时,
#   对正牌 conv_top/conv_buf 的任何改动都不生效,且现象是"改了没反应",极难定位。
#   本 tb 用正牌版,故显式排除 _pc。
# 白名单:src 下多个文件都声明 module aivado_acc_flat(_pc / _fuse ...),只留精确的那个。
#   不用黑名单(「排除不要的」):再加一个同名变体(如 _fuse.v)就会同时收进两份 →
#   'aivado_acc_flat has already been declared',这一批 tb 全部编不过。
# 排除各算子目录下的 tb/(与所有 Vivado 构建一致)。那里有只给 INT8 单元仿真用的
#   FP16 运算替身(输出恒 0,与 common/fp 的正牌同名),收进来后 Verilator 只报一条 MODDUP 就静默挑一个。
# 文件表按字典序排(LC_ALL=C sort),不依赖 find 的目录枚举顺序。Verilator 把所有文件当一个编译单元,
#   宏会跨文件漏;find 在 NTFS(/mnt/c)上恰好按字母序、在 WSL 自己的 ext4(如 /tmp)上是哈希序。ext4 序把
#   aivado_acc_flat.v 排在 group/elem / group/matrix 之前,它读不到那两个头文件推出来的 EL_TOUT_T16 /
#   MATRIX_TOUT_T16,Elem / Matrix 的 M_AXI 就按 128 位接、核内是 256 位 → 写包截断、syn_wdma_done 永远不来
#   (现象:带 elem / matrix 的台在 /tmp 下卡到 MAX_CYCLES,在 /mnt/c 下通过)。见 docs/性能优化与问题定位-台账.md。
ACC="$(find $SRC/operator -name '*.v' -o -name '*.sv' | grep -vE '/aivado_acc_flat[^/]+[.]v$' | grep -v '/tb/' | LC_ALL=C sort)"
FLASH="$SRC/soc/flash_model/w25q_lite_model.v"
TB="$HERE/tb_soc_convint8.v $ROOT/tb/common/axi4_ram_wide.v"
CPP="$ROOT/tb/common/jtag_rbb.cpp"

# DRAM 数据位宽:DRAM_DW=64/128/256 ./build.sh 覆盖(默认 32)。每档独立 Mdir,互不覆盖。
# 加速器只有宽路(u_dma_wide),没有 DRAM_DW==32 的 u_dma_downsizer 通路。
#   故 +define+DRAM_WIDE 【恒开】(它关掉的是引用 u_dma_downsizer 的探针)。
DRAM_DEF="+define+DRAM_WIDE"; DW_SUF=""
[ -n "$DRAM_DW" ] && { DRAM_DEF="+define+DRAM_DW=$DRAM_DW +define+DRAM_WIDE"; DW_SUF="_dw$DRAM_DW"; }

# 阵列档:TOUT_DW=16/32 ./build.sh → +define+TOUT_T16/T32(全局 Tout 档),独立 Mdir 互不覆盖。
#   默认(不传)= Tout=8(零回归)。
TOUT_DEF=""; TOUT_SUF=""
# Elem / Matrix 的档位宏同时显式给出(和交付的 llm_t16 bit 一样,见 fpga/ooc/ooc_acc_top.tcl):
#   aivado_acc_flat.v 按 EL_TOUT_T* / MATRIX_TOUT_T* 定这两个算子的对外位宽,但不 include 它们的头文件,
#   只给 TOUT_T* 时就靠「头文件先被别的文件读过」,和编译顺序绑在一起。
[ -n "$TOUT_DW" ] && { TOUT_DEF="+define+TOUT_T$TOUT_DW +define+EL_TOUT_T$TOUT_DW +define+MATRIX_TOUT_T$TOUT_DW"; TOUT_SUF="_v$TOUT_DW"; }
# 输入并行度档:TIN_DW=8/16/32 → +define+TIN_T8/16/32(base_Tin)。默认(不传)=16。
#   阵列要求 Tout ≤ Tin ≤ 2·Tout:TOUT_DW ≥ 32 而没给 TIN_DW 时自动取 TIN_DW = TOUT_DW(以前不给就是 Tin 16,Tout 32 的结果全错,
#   和别的旋钮无关;2026-12-09)。build_run_convint8.sh 同一条,两边的 Mdir 名字才对得上。
[ -z "$TIN_DW" ] && [ -n "$TOUT_DW" ] && [ "$TOUT_DW" -gt 16 ] && { TIN_DW=$TOUT_DW; export TIN_DW; echo "[build] TOUT_DW=$TOUT_DW → TIN_DW=$TIN_DW(Tout ≤ Tin ≤ 2·Tout)"; }
TIN_DEF=""; TIN_SUF=""
[ -n "$TIN_DW" ] && { TIN_DEF="+define+TIN_T$TIN_DW"; TIN_SUF="_ti$TIN_DW"; }

# (阵列档 × DRAM 档):以前这里拦「DRAM_DW < 4*Tout」—— INT8 一笔突发 128*Tout 字节降到 DRAM_DW 位宽要 1024*Tout/DRAM_DW 拍,
#   超过 256(AXI 长度 8 位)时 axi_width_resizer 截掉高位 → 静默死锁。2026-12-09 起转换器把这种突发拆成每段 ≤ 256 拍的几笔
#   (tracker 27;formal/cosim/run_rsz.sh +ovf=1、AivadoFormal/Resizer.lean rzd_split_*),不再拦,只说一声。
_tout_eff=${TOUT_DW:-8}
_dram_eff=${DRAM_DW:-32}
if [ "$_dram_eff" -lt "$((4*_tout_eff))" ]; then
    echo "[build] TOUT_DW=$_tout_eff 配 DRAM_DW=$_dram_eff:一笔突发降宽后 $((1024*_tout_eff/_dram_eff)) 拍 > 256,转换器拆成几段发(慢,但不挂)" >&2
fi
# 中断链探针:IRQ_PROBE=1 ./build.sh → +define+IRQ_PROBE(独立 Mdir,调试用)
WTECC_DEF=""; WTECC_SUF=""
[ -n "$WT_ECC" ] && { WTECC_DEF="+define+WT_ECC"; WTECC_SUF="_wtecc"; }
[ -n "$WT_RAD_ON" ] && { WTECC_DEF="$WTECC_DEF +define+WT_RAD_ON"; WTECC_SUF="${WTECC_SUF}on"; }
IRQ_DEF=""; IRQ_SUF=""
[ -n "$IRQ_PROBE" ] && { IRQ_DEF="+define+IRQ_PROBE"; IRQ_SUF="_irqp"; }

# INCS 必须含 ops/pool:全量 $ACC 收了 POOL 的 .v,它们 include POOL_defines.vh,
#   缺此路径 → "Cannot find include file: POOL_defines.vh" 编译失败。
INCS="-I$HERE -I$ROOT/tb/common -I$SRC/soc -I$SRC/soc/debug -I$SRC/core -I$SRC/icache -I$SRC/dcache -I$SRC/top -I$SRC/operator -I$SRC/operator/common -I$SRC/operator/ops/gemm -I$SRC/operator/ops/conv -I$SRC/operator/group/elem -I$SRC/operator/group/matrix -I$SRC/operator/ops/mx -I$SRC/operator/ops/pool"

cd "$HERE"
mkdir -p build

if [ "$BACKEND" = "verilator" ]; then
    : # Verilator 由 verilator_env.sh 定位并校验版本
    SIM_THREADS="${SIM_THREADS:-8}"
    [ "$SIM_THREADS" -gt 1 ] 2>/dev/null && THREADS_OPT="--threads $SIM_THREADS" || THREADS_OPT=""
    echo "== verilator --binary 编译 tb_soc_convint8 (仿真线程=$SIM_THREADS) =="
    vl_binary_retry --binary --timing -j 0 $THREADS_OPT +define+SIM_SELFTEST $WTECC_DEF $DRAM_DEF $TOUT_DEF $TIN_DEF $IRQ_DEF \
        -Wno-fatal -Wno-lint -Wno-style -Wno-WIDTH -Wno-CASEINCOMPLETE \
        --unroll-count 512 \
        --top-module tb_soc_convint8 \
        $INCS \
        --Mdir build_vl$DW_SUF$TOUT_SUF$TIN_SUF$IRQ_SUF$WTECC_SUF -o tb_soc_convint8 \
        $TB $SOC $ACC $FLASH $CORE $CPP
    echo "✅ 完成: build_vl$DW_SUF$TOUT_SUF/tb_soc_convint8"

elif [ "$BACKEND" = "verilator-trace" ]; then
    : # Verilator 由 verilator_env.sh 定位并校验版本
    TD="${TRACE_DEPTH:-1}"
    [ "$TD" = "0" ] && DEPTH_OPT="" || DEPTH_OPT="--trace-depth $TD"
    echo "== verilator --binary --trace-fst $DEPTH_OPT 编译 tb_soc_convint8 =="
    "$VERILATOR" --binary --timing -j 0 +define+SIM_SELFTEST --trace-fst $DEPTH_OPT \
        -Wno-fatal -Wno-lint -Wno-style -Wno-WIDTH -Wno-CASEINCOMPLETE \
        --unroll-count 512 \
        --top-module tb_soc_convint8 \
        $INCS \
        --Mdir "build_vl_trace_d$TD" -o tb_soc_convint8 \
        $TB $SOC $ACC $FLASH $CORE $CPP
    echo "✅ 完成: build_vl_trace_d$TD/tb_soc_convint8"
else
    echo "未知后端: $BACKEND"; exit 1
fi
