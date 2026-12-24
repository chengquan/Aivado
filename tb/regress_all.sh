#!/bin/bash
#-----------------------------------------------------------------
# regress_all.sh —— 一条命令跑完【11 个全 SoC 算子协同验证仿真台】,打一张判据表。
#
#   bash tb/regress_all.sh                 全部重编重跑(默认强制删 build 目录)
#   KEEP_BUILD=1 bash tb/regress_all.sh    复用已编好的 build 目录(快,但改过 RTL 就别用)
#   ONLY="mvm pool" bash tb/regress_all.sh 只跑列出的几个
#   MAX_CYCLES=... / TIMEOUT=...           每个台的周期上限 / 墙钟上限(秒)
#
# 为什么默认删 build 目录:这些台用 `[ -x $BIN ] || ./build.sh` 判断要不要重编 ——
#   改了 RTL 但 build_vl* 还在,就会拿旧二进制跑出"通过"。
#
# 判据口径(各台自己打的那一行):
#     convint8 / pool            -> "PASS (bit-exact)"  逐位
#     其余 FP16 一族             -> "result small error" 相对误差 ≤1e-3(FP16 舍入)
#     失败                       -> "result mismatch" / 没有判据行(多半是跑到 MAX_CYCLES 卡住)
#
# 另外两条一键入口(本脚本不含):
#     bash tb/regress_more.sh          —— 别处那 13 个台(depthwise/convdw/gelu/pc-e2e/csrdrop/ISA28/cacheops/axi_wfirst/xbar_awonly/periph_cut)
#     bash tb/tb_soc/run_qspi_all.sh   —— QSPI/flash 三条路
#
# 不在本脚本里的:tb/tb_soc 是通用 SoC/Linux 台(没有算子判据,用 tb/tb_soc/run.sh);
#   板级 golden 要真板子;综合要 Vivado。离线的其它自检见 `python scripts/check_all.py`。
#
# Windows 上必须在 WSL 里跑(Git Bash/MSYS 看不见 Linux 侧的 Verilator,包括 /nix/store 那份):
#     wsl -d Ubuntu-22.04 -- bash -c 'cd /mnt/c/<repo> && bash tb/regress_all.sh'
#
# 跑这一轮要 20~60 分钟,期间**别编辑本文件**:bash 是边读边执行的,行数一变,它的读取
#   偏移就落到别的 token 上 —— 现象是台全跑完、判据全对,收尾却报
#   `syntax error near unexpected token ';;'`,连汇总行都没打出来。看着像脚本坏了,其实是
#   "跑着的时候被改了"。要改就等它跑完。
#
# 依赖:Verilator ≥5.0(src/operator/tb_common/verilator_env.sh 会自己找)+ 裸机 RISC-V 工具链
#      (sdk/baremetal/riscv_env.sh 两套三元组都认)。整轮大约 30–60 分钟。
#-----------------------------------------------------------------
set -u
HERE=$(cd "$(dirname "$0")" && pwd)

ALL="chpool convint8 conv convres elementwise filter layernorm mvm mvmtrp pool softmax"
LIST="${ONLY:-$ALL}"
MAX_CYCLES="${MAX_CYCLES:-2000000}"
TIMEOUT="${TIMEOUT:-2400}"

#   --list:只打台名和总数,不跑。文档里「N 个算子台」的真相源就是上面这张表 ——
#     这个数烂过一次(仓库里另有 13 个台在别处,一键回归压根不碰,才有了另一个入口),
#     现在 scripts/check_claimed_numbers.py 盯着它。
if [ "${1:-}" = "--list" ]; then
    for _t in $LIST; do echo "  $_t"; done
    echo "共 $(echo $LIST | wc -w) 个算子台"
    exit 0
fi

pass=0; fail=0; t_all=$(date +%s)
printf "%-14s %-22s %8s  %s\n" "算子台" "判据" "耗时" "说明"
printf "%s\n" "----------------------------------------------------------------------"
for op in $LIST; do
    d="$HERE/tb_soc_$op"
    r=$(ls "$d"/build_run_*.sh 2>/dev/null | head -1)
    if [ -z "$r" ]; then
        printf "%-14s %-22s %8s  %s\n" "$op" "跳过" "-" "没有 runner"; continue
    fi
    [ -n "${KEEP_BUILD:-}" ] || rm -rf "$d"/build_vl*
    t0=$(date +%s)
    out=$( cd "$d" && MAX_CYCLES="$MAX_CYCLES" timeout "$TIMEOUT" bash "./$(basename "$r")" 2>&1 )
    dt=$(( $(date +%s) - t0 ))
    v=$(printf '%s' "$out" | grep -aoE "PASS \(bit-exact\)|result small error|result mismatch|FAIL|到达 MAX_CYCLES" | tail -1)
    case "$v" in
        "PASS (bit-exact)"|"result small error") pass=$((pass+1)); note="";;
        "")   v="<无判据行>"; fail=$((fail+1)); note="看 $d 的输出";;
        *)    fail=$((fail+1)); note="看 $d 的输出";;
    esac
    printf "%-14s %-22s %7ss  %s\n" "$op" "$v" "$dt" "$note"
done
printf "%s\n" "----------------------------------------------------------------------"
echo "通过 $pass / $((pass+fail)),总耗时 $(( $(date +%s) - t_all ))s"
[ "$fail" -eq 0 ] || echo "★有失败:先确认不是 MAX_CYCLES 太小(默认 $MAX_CYCLES),再看对应台的输出。"
exit $([ "$fail" -eq 0 ] && echo 0 || echo 1)
