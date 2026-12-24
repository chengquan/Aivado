# verilator_env.sh —— 算子级 tb 的 Verilator 定位 + 公共开关。被各 run_*.sh `source` 进去。
#
# 为什么要这个文件:算子级 tb 原本用 iverilog,统一迁到 Verilator
#   (全 SoC 层 tb/tb_soc_* 一直就是 Verilator,两层用同一个仿真器才好对账)。
#   Verilator 的可执行未必在 PATH 上(例如随 nix / oss-cad-suite 装的),
#   所以这里按「环境变量 → PATH → nix store」的顺序找,并把版本要求写死。
#
# 用法:
#   . "$(git rev-parse --show-toplevel)/src/operator/tb_common/verilator_env.sh"
#   $VERILATOR $VL_COMMON +incdir+... -DFOO=1 --top-module tb_x -o x --Mdir $OUT src.v ...
#   "$OUT/x"          # --binary 产出的可执行就在 --Mdir 下
#
# 覆盖:VERILATOR=/path/to/verilator bash run_xxx.sh

# 提示信息双语:AIVADO_LANG=en 时出英文(`python aivado.py --lang en …` 会把它带进子进程),否则中文。
_vl_say() { if [ "${AIVADO_LANG:-zh}" = "en" ]; then echo "$2" >&2; else echo "$1" >&2; fi; }

# ---- 1) 找 Verilator(必须 >=5.0:--binary 和 --timing 是 5.x 才有的)----
if [ -z "${VERILATOR:-}" ]; then
    VERILATOR="$(command -v verilator 2>/dev/null || true)"
fi
if [ -z "${VERILATOR:-}" ]; then
    # nix store(librelane / OpenLane 的 flake 会带一份);取版本号最大的那个
    VERILATOR="$(ls -d /nix/store/*-verilator-5.*/bin/verilator 2>/dev/null | sort -V | tail -1)"
fi
if [ -z "${VERILATOR:-}" ] || [ ! -x "$VERILATOR" ]; then
    _vl_say "✗ 找不到 Verilator。算子级 tb 需要 **Verilator >= 5.0**(--binary / --timing)。" \
            "✗ Verilator not found. The testbenches need **Verilator >= 5.0** (--binary / --timing)."
    #   站错壳的情况要单独说:Windows 的 Git Bash / MSYS 看不见 Linux 侧装的 Verilator
    #     (nix 装的那份就在 /nix/store 下,但只在 WSL 内可见)。不写这一句,报错看起来像
    #     「你没装」,而实际是「装了,只是你在 Windows 外壳里」—— 这条弯路真走过。
    #   $0 在被 source 时是【外层那个脚本】(run_sim.sh / build_run_*.sh);直接 `bash -c` 试的时候
    #   会是 "bash",那就退回一个通用名,免得提示里出现 "bash bash" 这种废话。
    VL_SELF="${0##*/}"
    case "$VL_SELF" in bash|sh|-bash|"") VL_SELF="run_sim.sh" ;; esac
    case "$(uname -s 2>/dev/null)" in
        MINGW*|MSYS*|CYGWIN*)
            _vl_say "  ★你现在在 Windows 的 Git Bash/MSYS 里。仿真要在 **WSL** 里跑(这个外壳看不见 Linux 侧的 Verilator,包括 /nix/store 下那份)。仓库在 C 盘时路径换成 /mnt/c/…:" \
                    "  ★You are in Windows Git Bash/MSYS. Run the simulation inside **WSL** (this shell cannot see the Linux-side Verilator, including the one under /nix/store). For a repo on drive C use /mnt/c/…:"
            echo "      wsl -d Ubuntu-22.04 -- bash -lc 'cd /mnt/c/<repo>/… && bash $VL_SELF …'" >&2
            ;;
    esac
    _vl_say "  ⚠ Ubuntu apt 源里通常是 4.038,【不够用】,要装 5.x(源码编译或 oss-cad-suite)。" \
            "  ⚠ Ubuntu apt usually ships 4.038, which is too old; install 5.x (build from source or use oss-cad-suite)."
    _vl_say "  已装但不在 PATH 上时,直接指过去:VERILATOR=/path/to/verilator bash $VL_SELF" \
            "  If it is installed but not on PATH, point at it: VERILATOR=/path/to/verilator bash $VL_SELF"
    return 1 2>/dev/null || exit 1
fi

VL_VER="$("$VERILATOR" --version 2>/dev/null | awk '{print $2}')"
case "$VL_VER" in
    5.*) : ;;
    *)   _vl_say "✗ Verilator 版本 $VL_VER 太低(需 >=5.0,--binary/--timing 是 5.x 才有的)" \
                 "✗ Verilator $VL_VER is too old (need >= 5.0: --binary/--timing exist only in 5.x)"
         return 1 2>/dev/null || exit 1 ;;
esac

# ---- 2) 公共开关 ----
#   --binary   : 直接产可执行(免写 C++ main),对应 iverilog 的 -o x.vvp + vvp x
#   --timing   : 吃 tb 里的 # 延时与事件控制(这些 tb 都用了 #10 之类)
#   -Wno-fatal : tb 是行为级写法,WIDTH/UNOPTFLAT 等告警不当致命错
#                (RTL 本身的 lint 另有其道,别靠 tb 兼职)
#   --timescale: iverilog 默认 1s/1s,这些 tb 靠 `timescale 指令;显式给个缺省更稳
VL_COMMON="--binary --timing -Wno-fatal --timescale 1ns/1ps -j ${VL_JOBS:-4}"

# ---- 3) 常用 include 目录(相对 src/)----
VL_INCS="+incdir+operator/common +incdir+operator/top +incdir+operator/ops/conv"

# ---- 4) 行为级 AXI DRAM 模型:用【仓库内】那份 ----
#   不用开发机上的路径(别人跑不了);tb/tb_convint8/dram128.v 就是那份模型,逐字节相同。
VL_DRAM128="../tb/tb_convint8/dram128.v"

# 注意 Verilator 与 iverilog 的三处写法差异:
#   -I dir   → **+incdir+dir**(Verilator 的 -I 必须紧贴目录名,写成 `-I dir`
#              会把目录当成源文件,进而 .vh 找不到、宏全空、报一串假语法错)
#   -Y .v    → +libext+.v
#   -y dir   → -y dir(相同)

# ---- 5) 多线程编译出内部错误时单线程再来一次(vl_binary_retry,tb/tb_soc_*/build.sh 用)----
#   Verilator 5.038 的多线程调度偶尔报 `%Error: Internal Error: ../V3TSP.cpp:353: No unmarked edges found in tour`
#   (2026-12-09,tb_soc_mvm Tout 16 / DRAM_DW 256、--threads 8;同一份 RTL 别的档编得过,单线程编得过 —— 工具的问题,不是 RTL)。
#   用法同 "$VERILATOR":编译失败、输出里有 Internal Error、参数里带 --threads N 时,去掉 --threads N 再编一次,并说一声。
vl_binary_retry() {
    local log rc x skip=0
    local a=()
    log=$(mktemp)
    "$VERILATOR" "$@" 2>&1 | tee "$log"; rc=${PIPESTATUS[0]}
    if [ "$rc" -ne 0 ] && grep -q "Internal Error" "$log"; then
        for x in "$@"; do
            if [ $skip = 1 ]; then skip=0; continue; fi
            if [ "$x" = "--threads" ]; then skip=1; continue; fi
            a+=("$x")
        done
        if [ ${#a[@]} -ne $# ]; then
            echo "[vl_binary_retry] Verilator 内部错误(多线程调度),去掉 --threads 单线程重编(仿真照样跑,只是慢一些)"
            "$VERILATOR" "${a[@]}"; rc=$?
        fi
    fi
    rm -f "$log"
    return "$rc"
}
