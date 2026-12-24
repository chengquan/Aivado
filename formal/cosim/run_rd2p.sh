#!/bin/bash
# run_rd2p.sh —— 512 位读口拆两路 axi_rd_2path 的监视器(第五十六轮,lean_rd2p_monitor.v)挂在 MX 单元台的拆路模式上跑:
#       bash formal/cosim/run_rd2p.sh [模式 …]        # 默认 quick;模式同 run_mx_acc.sh(quick full perf nv f6 …)
#   固定 MX_RD_DW=512 MX_TB_2PATH=1;MX_ROWS 默认 8(交付的 MX bit 的行数)。不改 tb 脚本:经 VERILATOR=vl_extra.sh 把监视器追加进编译。
#   每个用例的数值仍由 run_mx_acc.sh 和 Python 参考逐位比;监视器违例打 MXTB ERROR(该用例 FAIL),每个用例结束追加一行总结到 rd2p.log。
#   环境变量:OUT(默认 /tmp/lean_cosim_rd2p)、MXSRC(换一棵 src,反向对照用)、XPLUS(追加运行参数,例如注入读错误 +rerr_path=0 +rerr_beat=4;
#     各模式自己设 PLUS,外面给的 PLUS 会被盖掉)、ONLY(同 run_mx_acc.sh)。
#   判据:run_mx_acc.sh 0 失败、rd2p.log 每行 PASS 且条数 > 0 → LEAN-COSIM rd2p: PASS。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim_rd2p}
mkdir -p "$OUT"
LOG="$OUT/rd2p.log"; : > "$LOG"
export REAL_VERILATOR="${REAL_VERILATOR:-$(. "$ROOT/src/operator/tb_common/verilator_env.sh" >/dev/null 2>&1; echo "$VERILATOR")}"
export VERILATOR="$HERE/vl_extra.sh"
export VL_EXTRA="$HERE/lean_rd2p_monitor.v -DRD2P_LOG=\"$LOG\""
export MX_RD_DW=512 MX_TB_2PATH=1 MX_ROWS=${MX_ROWS:-8}
rc=0
for m in ${*:-quick}; do
  R=$(OUT="$OUT/$m" bash "$ROOT/src/operator/ops/mx/tb/run_mx_acc.sh" "$m" 2>&1); r=$?
  echo "$R" | grep -E "^FAIL|MX_ACC|: pass=|compile errors|%Error" | head -${MAXSHOW:-12}
  [ $r = 0 ] || rc=1
done
n=$(grep -c "LEAN-MON rd2p" "$LOG"); nf=$(grep -c "| FAIL$" "$LOG")
NA=$(grep -o "up AR=[0-9]*" "$LOG" | awk -F= '{s+=$2} END {print s+0}'); NR=$(grep -o " R=[0-9]*" "$LOG" | awk -F= '{s+=$2} END {print s+0}')
MH=$(grep -o "max held [0-9]*" "$LOG" | awk '{if ($3>m) m=$3} END {print m+0}'); MB=$(grep -o "max bursts [0-9]*" "$LOG" | awk '{if ($3>m) m=$3} END {print m+0}')
echo "LEAN-MON rd2p: $n cases logged, $nf FAIL | $NA upstream ARs, $NR upstream R beats | most held per path $MH, most bursts in flight $MB"
grep "| FAIL$" "$LOG" | head -5 | cut -c1-300
[ "$n" -gt 0 ] && [ "$nf" = 0 ] && [ $rc = 0 ] && { echo "LEAN-COSIM rd2p: PASS"; exit 0; } || { echo "LEAN-COSIM rd2p: FAIL"; exit 1; }
