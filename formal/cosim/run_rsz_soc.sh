#!/bin/bash
# run_rsz_soc.sh <导出工程目录> —— 把 lean_rsz_monitor 挂进一份导出的工程(整个 SoC:CPU + 固件 + 平铺顶层 + DRAM),
#   用真实的流量看每一个 axi_width_resizer 实例(formal/README.md §5.20)。导出工程 = GUI「导出」或 `aivado generate` 的产物(里面有 run_sim.sh 和 sim/tb_soc_*)。
#   不动给定的目录:拷一份到 $WORK(不带 build 目录),监视器文件放进每个 tb 目录 —— run_sim.sh 会把 tb 目录里的 .v 都编进去,bind 自动挂上。
#       bash formal/cosim/run_rsz_soc.sh <导出工程目录>
#   环境变量:WORK(默认 /tmp/rsz_soc)、TIERS(DRAM_DW 的列表,默认 "64 dflt";dflt = 不设,用工程自己的默认)、
#     OPS(算子的列表,默认取 sim/tb_soc_* 的名字)。含矩阵算子的工程 DRAM 32 位会被 run_sim.sh 自动提到 128 位,所以降宽用 64 那一档。
#   每组一行(工程自己的判据 + 变宽实例的个数和 FAIL 数),下面是各实例的 LEAN-MON 行;最后一行 LEAN-COSIM rsz-soc: PASS / FAIL。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC=${1:?用法: run_rsz_soc.sh <导出工程目录>}
D=${WORK:-/tmp/rsz_soc}
rm -rf "$D"; mkdir -p "$D"
rsync -a --exclude 'build_vl*' "$SRC"/ "$D"/ || exit 1
for t in "$D"/sim/tb_soc_*; do cp "$HERE/lean_rsz_monitor.v" "$t"/; done
cd "$D" || exit 1
OPS=${OPS:-$(ls -d sim/tb_soc_* | sed 's#sim/tb_soc_##' | xargs)}
rc=0; n=0
for tier in ${TIERS:-64 dflt}; do for op in $OPS; do
  n=$((n+1)); log="$D/rsz_soc_${op}_${tier}.log"
  if [ "$tier" = dflt ]; then timeout ${TMO:-3000} bash run_sim.sh $op > "$log" 2>&1; r=$?
  else DRAM_DW=$tier timeout ${TMO:-3000} bash run_sim.sh $op > "$log" 2>&1; r=$?; fi
  nf=$(grep -a -c 'LEAN-MON rsz.*: FAIL' "$log")
  [ $r = 0 ] && [ "$nf" = 0 ] || rc=1
  echo "== $op [$tier] rc=$r: $(grep -a -c 'LEAN-MON rsz .*: ' "$log") 个变宽的实例, FAIL $nf"
  grep -a 'LEAN-MON rsz .*: ' "$log" | sed -E 's/^LEAN-MON rsz [a-zA-Z_0-9]+\.//; s/\.u_lean_rsz\.g_chk//' | cut -c1-260 | sed 's/^/     /'
done; done
[ "$n" -gt 0 ] || rc=1   # 一组都没跑也算失败
[ $rc = 0 ] && echo "LEAN-COSIM rsz-soc: PASS ($n runs)" || echo "LEAN-COSIM rsz-soc: FAIL ($n runs)"
exit $rc
