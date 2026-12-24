#!/bin/bash
#-----------------------------------------------------------------
# regress_more.sh —— 跑【tb/regress_all.sh 覆盖不到】的那些仿真台,打一张判据表。
#
#   bash tb/regress_more.sh                 全跑(约 10 分钟,大半是 periph_cut 编整颗 SoC)
#   ONLY="convdw dw_acc" bash tb/regress_more.sh
#   KEEP_BUILD=1 ...                        复用已编好的 build 目录(改过 RTL 就别用)
#
# 为什么要有这个:`regress_all.sh` 只跑 `tb/tb_soc_<op>/` 那 11 个台。
#   仓库里**还有 13 个台在别处**,其中包括 depthwise / convdw 两个算子自带的全部判据。
#   除 periph_cut 外它们**总共只要约 1 分钟**;不进回归就会烂掉而没人知道。
#
# ISA28 台依赖的三处周边约定(都不是 RTL,但坏了会让台报错或误报):
#   ① `tools/isa28/isa28.py` 按 `sdk/baremetal/riscv_env.sh` 找工具链(两套三元组都认),
#      不写死 `riscv64-unknown-elf-objcopy`。
#   ② `gen_vectors.py` 缺构建产物 ELF 时回退到现有 ELF 并打印用了哪些;
#      **一个 ELF 都没有时(干净的 clone)合成向量源**(7700 条逐位一致)。
#   ③ 向量条数由生成器显式写 `` `define ISA28_NVEC ``,tb 不靠"预填 `64'hx` 再数到第一个 X"
#      —— 那依赖 4-state,Verilator 是 2-state。
#
# Windows 上要在 WSL 里跑(Git Bash 看不见 Linux 的 Verilator)。
#-----------------------------------------------------------------
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
cd "$ROOT" || exit 1
LIST="${ONLY:-dw_mac dw_engine dw_acc convdw convdw_e2e gelu pc_e2e csrdrop isa28 cacheops axi_wfirst xbar_awonly periph_cut}"

#   --list:只打台名和总数,不跑。文档里「N 个台」的真相源就是上面这张表 ——
#     这个数烂过一次(仓库里另有 13 个台在别处,一键回归压根不碰,才有了另一个入口),
#     现在 scripts/check_claimed_numbers.py 盯着它。
if [ "${1:-}" = "--list" ]; then
    for _t in $LIST; do echo "  $_t"; done
    echo "共 $(echo $LIST | wc -w) 个台"
    exit 0
fi

#   名字 -> (命令, 判据正则, 一句话)
cmd_of() { case "$1" in
  dw_mac)     echo "bash src/operator/ops/dw/tb/run_dw.sh" ;;
  dw_engine)  echo "bash src/operator/ops/dw/tb/run_dw_engine.sh" ;;
  dw_acc)     echo "bash src/operator/ops/dw/tb/run_dw_acc.sh" ;;
  convdw)     echo "bash src/operator/ops/convdw/tb/run_all.sh" ;;
  convdw_e2e) echo "bash src/operator/ops/convdw/tb/run_convdw_e2e.sh" ;;
  gelu)       echo "bash src/operator/ops/gemm/tb/run_gelu.sh" ;;
  pc_e2e)     echo "bash src/operator/ops/conv/tb/run_e2e_src.sh" ;;
  csrdrop)    echo "bash tb/tb_acc_csrdrop/run.sh" ;;
  isa28)      echo "bash tb/tb_isa28/build_run_isa28.sh" ;;
  cacheops)   echo "bash tb/tb_cacheops/run.sh" ;;
  axi_wfirst) echo "bash tb/tb_axi_wfirst/run.sh" ;;
  xbar_awonly) echo "bash tb/tb_xbar_awonly/run.sh" ;;
  periph_cut) echo "bash tb/tb_periph_cut/run.sh" ;;
esac; }
crit_of() { case "$1" in
  dw_mac)     echo "DEPTHWISE MAC ARRAY PASS" ;;
  dw_engine)  echo "DW ENGINE PASS" ;;
  dw_acc)     echo "DEPTHWISE_ACC PASS" ;;
  convdw)     echo "通过 11,不符合预期 0" ;;
  convdw_e2e) echo "INT8 CONV 端到端 PASS" ;;
  gelu)       echo "GELU PASS" ;;
  pc_e2e)     echo "INT8 CONV 端到端 PASS" ;;
  csrdrop)    echo "DONE" ;;
  isa28)      echo "tb_isa28 PASS" ;;
  cacheops)   echo "CACHEOPS ALL PASS" ;;
  axi_wfirst) echo "AXI_WFIRST ALL PASS" ;;
  xbar_awonly) echo "XBAR_AWONLY matrix: PASS" ;;
  periph_cut) echo "PERIPHCUT PASS" ;;
esac; }
why_of() { case "$1" in
  dw_mac)     echo "depthwise MAC 阵列(25600 字节逐位)" ;;
  dw_engine)  echo "depthwise 引擎(行缓存+边界)" ;;
  dw_acc)     echo "dw_shell 整算子过 AXI" ;;
  convdw)     echo "融合算子 11 档,★含 1 档反证(必须 TIMEOUT)" ;;
  convdw_e2e) echo "融合树里 conv 独立那条路" ;;
  gelu)       echo "gemm_gelu 流水 vs 组合参考" ;;
  pc_e2e)     echo "per-channel requant 端到端" ;;
  csrdrop)    echo "加速器级 CSR-drop(F2W-after-TRP 挂死回归)" ;;
  isa28)      echo "ISA28 取指字 SECDED 编解码 vs Python 模型" ;;
  cacheops)   echo "CPU 的 D-cache 维护命令作用在哪一行(2026-12-06);从机先收 W 时也跑一遍" ;;
  axi_wfirst) echo "从机先收 W、后收 AW 时 dcache_axi + axi4_arb 不丢写不挂死(2026-12-07)" ;;
  xbar_awonly) echo "数据 xbar 的变宽口(AW_ONLY_GRANT)升宽 / 降宽 / 直通都写得完、写得对(2026-12-10;反向对照见台的 run.sh 头)" ;;
  periph_cut) echo "裁掉 SPI / GPIO 的整颗 SoC,CPU 读写这两个口不挂死(2026-12-07,要编整颗 SoC)" ;;
esac; }

pass=0; fail=0; t_all=$(date +%s)
printf "%-12s %-34s %8s  %s\n" "台" "判据" "耗时" "说明"
printf "%s\n" "--------------------------------------------------------------------------------"
for t in $LIST; do
    c=$(cmd_of "$t"); k=$(crit_of "$t")
    if [ -z "$c" ]; then printf "%-12s %-34s %8s  未知台\n" "$t" "-" "-"; continue; fi
    [ -n "${KEEP_BUILD:-}" ] || rm -rf $(dirname $(echo "$c" | awk '{print $2}'))/build_vl* 2>/dev/null
    t0=$(date +%s)
    out=$(eval "timeout ${TIMEOUT:-1800} $c" 2>&1)
    dt=$(( $(date +%s) - t0 ))
    if printf '%s' "$out" | grep -qa "$k"; then pass=$((pass+1)); res="PASS"; note=$(why_of "$t")
    else fail=$((fail+1)); res="★FAIL"; note="判据「$k」没出现,看该台输出"; fi
    printf "%-12s %-34s %7ss  %s %s\n" "$t" "$k" "$dt" "$res" "$note"
done
printf "%s\n" "--------------------------------------------------------------------------------"
echo "通过 $pass / $((pass+fail)),总耗时 $(( $(date +%s) - t_all ))s"
echo "★另外两条一键入口:bash tb/regress_all.sh(11 个全 SoC 算子台)、bash tb/tb_soc/run_qspi_all.sh(QSPI 三条路)"
exit $([ "$fail" -eq 0 ] && echo 0 || echo 1)
