#!/bin/bash
#-----------------------------------------------------------------
# 构建 biRISC-V + riscv_soc(全 RTL 外设)仿真。
#   ./build.sh                 verilator --binary --timing(唯一后端)
#   删掉 iverilog 后端 —— 全仓库统一用 Verilator;
#     且它本就不支持 DPI/C++,JTAG 调试一直只能走 verilator。
#   ./build.sh verilator-trace 带 --trace 的版本(能导出 VCD 波形,慢)
#   ./build.sh iverilog        iverilog(慢,主要用于调试/短程序)
#-----------------------------------------------------------------
set -e
# Verilator 未必在 PATH 上(本机那份在 nix store 里),
#   统一用定位器找,并卡死 >=5.0(裸调 verilator 在这种机器上会直接「缺 verilator」退出)。
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../src/operator/tb_common" && pwd)/verilator_env.sh" || exit 1
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SRC="$ROOT/src"
BACKEND="${1:-verilator}"

# biriscv 核 RTL
CORE="$SRC/top/riscv_top.v $(ls $SRC/core/*.v) $(ls $SRC/icache/*.v) $(ls $SRC/dcache/*.v)"
# SoC 设计:riscv_soc 外设+互联 + biriscv_soc 集成顶层 + JTAG 调试子系统(都在 src/soc/)
SOC="$(ls $SRC/soc/*.v) $(ls $SRC/soc/debug/*.v)"
# Aivado AI 加速器:加速器 RTL(行为级 SRAM 回退,不定义 T22NM)+ 桥接/包装 + 私有 128bit DMA RAM
# (04_Perip/*.vh 是测试任务文件,非综合 include,无需加入源码列表)
# aivado_acc_flat_pc.v 也声明 module aivado_acc_flat(重名!)。不排除的话
#   Verilator/Vivado 只警告一次就【静默挑一个】,对 CONV/BUF 的修改会像没生效。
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
# QSPI flash 器件模型(精简 W25Q 行为模型,专为 Verilator;模块名/端口与官方一致)
FLASH="$SRC/soc/flash_model/w25q_lite_model.v"
# tb(测试平台:顶层 + 行为级 DRAM)+ JTAG remote_bitbang DPI 桥(C++)
# axi4_ram_wide(参数化宽 DRAM)替代固定 32-bit axi4_ram —— 统一宽路后 mem_* 口是 DRAM_DW 宽。
TB="$HERE/tb_soc.v $ROOT/tb/common/axi4_ram_wide.v"
CPP="$ROOT/tb/common/jtag_rbb.cpp"

# DRAM 数据位宽:DRAM_DW=64/128/256 ./build.sh 覆盖(默认 32)。每档独立 Mdir,互不覆盖。
# 加速器只有宽路,没有 DRAM_DW==32 的 u_dma_downsizer 通路;
#   +define+DRAM_WIDE 【恒开】(关掉引用 u_dma_downsizer 的探针)。
DRAM_DEF="+define+DRAM_WIDE"; DW_SUF=""
[ -n "$DRAM_DW" ] && { DRAM_DEF="+define+DRAM_DW=$DRAM_DW +define+DRAM_WIDE"; DW_SUF="_dw$DRAM_DW"; }
# EXTRA_DEF:额外编译期定义透传(如 EXTRA_DEF="+define+RSZ_AUDIT" 开 resizer 审计探针,仿真专用)
[ -n "$EXTRA_DEF" ] && DRAM_DEF="$DRAM_DEF $EXTRA_DEF"
POOL_SUF=""; echo "$EXTRA_DEF" | grep -q POOL_T8 && POOL_SUF="_pt8"
# matrix 阵列档 MATRIX_TOUT_T16/T32(板级 tout16 位流用 MATRIX_TOUT_T16)独立 Mdir,避免与
#   同 DRAM_DW/POOL 的默认(MATRIX_TOUT_T8)二进制互相覆盖(MATRIX_TOUT 不进 verilator 生成的
#   目录名,故必须在此显式加后缀,否则 build_vl_dw256_pt8 会被不同 Tout 档共用而错版)。
#   (旧名 MX_TOUT_T* 也认:MATRIX_defines.vh 的过渡别名会把它当成同一档 MATRIX_TOUT_T*)
MATRIX_SUF=""; echo "$EXTRA_DEF" | grep -qE "(MATRIX|MX)_TOUT_T16" && MATRIX_SUF="_matrix16"
echo "$EXTRA_DEF" | grep -qE "(MATRIX|MX)_TOUT_T32" && MATRIX_SUF="_matrix32"
# elem 阵列档 EL_TOUT_T16/T32(elem 也跑 Tout16,配合 matrix 全硬件累加)独立后缀,
#   与 MATRIX_SUF 完全对称:EL_TOUT 不进 verilator 目录名,须显式加后缀避免不同 elem 档共用错版。
EL_SUF=""; echo "$EXTRA_DEF" | grep -q EL_TOUT_T16 && EL_SUF="_el16"
echo "$EXTRA_DEF" | grep -q EL_TOUT_T32 && EL_SUF="_el32"
# DISABLE_CONVINT8:编译期裁掉 INT8 卷积算子(顶层 u_convint8/u_rsz_1 换空窗 stub+tie-off)。
#   与 MATRIX_SUF/EL_SUF 同理独立后缀,裁/不裁二进制不互相覆盖。板级 tout16 位流走这条(省面积)。
#   不传 EXTRA_DEF 时无本 define → 5 算子全例化(零回归)。convint8 自身 tb 严禁传本 define。
DIS_SUF=""; echo "$EXTRA_DEF" | grep -q DISABLE_CONVINT8 && DIS_SUF="_noi8"
# ISA28:取指字 SECDED(重编码指令流)。独立后缀,与默认二进制严格分仓——
#   ISA28 二进制只能跑转码后的程序,默认二进制只能跑原始程序,混用必错。
ISA_SUF=""; echo "$EXTRA_DEF" | grep -q ISA28 && ISA_SUF="_isa28"
# 外设裁剪(DISABLE_SPI / DISABLE_GPIO,GUI 导出用;tb/tb_periph_cut 跑这一档)同理独立后缀。
CUT_SUF=""; echo "$EXTRA_DEF" | grep -qE "DISABLE_(SPI|GPIO)" && CUT_SUF="_cut"
POOL_SUF="$POOL_SUF$MATRIX_SUF$EL_SUF$DIS_SUF$ISA_SUF$CUT_SUF"

# 加速器 include 目录:TOP_defines.vh(根,仅共享件用)+ 各算子目录私有 defines
INCS="-I$HERE -I$ROOT/tb/common -I$SRC/soc -I$SRC/soc/debug -I$SRC/core -I$SRC/icache -I$SRC/dcache -I$SRC/top -I$SRC/operator -I$SRC/operator/common -I$SRC/operator/ops/gemm -I$SRC/operator/ops/conv -I$SRC/operator/group/elem -I$SRC/operator/group/matrix -I$SRC/operator/ops/mx -I$SRC/operator/ops/pool"

cd "$HERE"
mkdir -p build

if [ "$BACKEND" = "verilator" ]; then
    : # Verilator 由 verilator_env.sh 定位并校验版本
    # 多线程仿真:--threads N 让生成的二进制运行时用 N 个线程跑仿真(不是编译并行,
    #   编译并行是 -j 0)。SIM_THREADS 环境变量可调,默认 4。注意:对这种串行依赖重的
    #   SoC,线程切分有同步开销,N 太大可能不升反降;1=纯单线程(等价原行为)。
    SIM_THREADS="${SIM_THREADS:-4}"
    [ "$SIM_THREADS" -gt 1 ] 2>/dev/null && THREADS_OPT="--threads $SIM_THREADS" || THREADS_OPT=""
    # VL_JOBS:C++ 编译并行数(-j),默认 0 = 全部核;几个仿真同时编、内存紧时给 2
    VL_JOBS="${VL_JOBS:-0}"
    echo "== verilator --binary 编译 (仿真线程数=$SIM_THREADS, DRAM_DW=${DRAM_DW:-32}) =="
    "$VERILATOR" --binary --timing -j "$VL_JOBS" $THREADS_OPT +define+SIM_SELFTEST $DRAM_DEF \
        -Wno-fatal -Wno-lint -Wno-style -Wno-WIDTH -Wno-CASEINCOMPLETE \
        --unroll-count 512 \
        --top-module tb_soc \
        $INCS \
        --Mdir build_vl$DW_SUF$POOL_SUF -o tb_soc \
        $TB $SOC $ACC $FLASH $CORE $CPP
    echo "✅ 完成: build_vl$DW_SUF$POOL_SUF/tb_soc   (用 ./run.sh 运行,仿真线程数=$SIM_THREADS)"

elif [ "$BACKEND" = "verilator-trace" ]; then
    : # Verilator 由 verilator_env.sh 定位并校验版本
    # TRACE_DEPTH:录波形的层次深度。1=只顶层 tb_soc(到 DRAM 的 AXI/uart 串行/中断,最小最快);
    #             2=再下一层(SoC 的 cpu_i/cpu_d 接口);0/大值=全层次(巨大)。默认 1。
    TD="${TRACE_DEPTH:-1}"
    # 0 = 全层次(--trace-depth 不传);否则限定前 TD 层。按深度分目录缓存。
    [ "$TD" = "0" ] && DEPTH_OPT="" || DEPTH_OPT="--trace-depth $TD"
    # 多线程仿真(同非录波形分支):SIM_THREADS 可调,默认 4。录波形也能多线程。
    SIM_THREADS="${SIM_THREADS:-4}"
    [ "$SIM_THREADS" -gt 1 ] 2>/dev/null && THREADS_OPT="--threads $SIM_THREADS" || THREADS_OPT=""
    # VCD(非 FST):tb_soc.v 用 $dumpfile/$dumpvars,run.sh 传 +VCD=...vcd;--trace 生成 VCD。
    #   带上 $DRAM_DEF(含 DRAM_DW / DRAM_WIDE / EXTRA_DEF 里的 MATRIX_TOUT_T16 等)——原缺失会
    #     编成默认 Tout8/DRAM32,与非 trace 二进制配置不一致(抓错档波形)。Mdir 带配置后缀区分。
    echo "== verilator --binary --trace $DEPTH_OPT 编译(深度 $TD, DRAM_DW=${DRAM_DW:-32}, 仿真线程=$SIM_THREADS) =="
    "$VERILATOR" --binary --timing -j 0 $THREADS_OPT +define+SIM_SELFTEST $DRAM_DEF --trace $DEPTH_OPT \
        -Wno-fatal -Wno-lint -Wno-style -Wno-WIDTH -Wno-CASEINCOMPLETE \
        --unroll-count 512 \
        --top-module tb_soc \
        $INCS \
        --Mdir "build_vl_trace_d$TD$DW_SUF$POOL_SUF" -o tb_soc \
        $TB $SOC $ACC $FLASH $CORE $CPP
    echo "✅ 完成: build_vl_trace_d$TD$DW_SUF$POOL_SUF/tb_soc   (录波形用,深度 $TD)"

else
    echo "未知后端: $BACKEND"; exit 1
fi
