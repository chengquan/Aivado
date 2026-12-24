#!/bin/bash
# run.sh —— tb_xbar_awonly:数据互联的 AW_ONLY_GRANT 口(变宽的位宽转换器后面)写不写得完、写得对不对。
#       bash tb/tb_xbar_awonly/run.sh            四种位宽 × 3 种压力 × 3 个种子 = 36 组,约 2 分钟(WSL)
#   环境变量:
#     CONFIGS   "口1位宽:总线位宽" 的列表,缺省 "64:128 256:128 128:128 32:256"
#               (升宽 = Tout 8 的 INT8 卷积口接 16·Tout 总线;降宽;直通 = 交付 bit 的形状;升宽 8 倍)
#     SEEDS     缺省 "1 2 3";STALLS 从机 READY 压的强度,缺省 "0 40 100"
#     OUT       输出目录,缺省 /tmp/tb_xbar_awonly
#   反向对照(必须至少一组 FAIL;EXPECT=FAIL 时最后一行写「反向对照 … 应当如此」,退出码 0):
#     MUT=m08 EXPECT=FAIL CONFIGS=64:128 bash tb/tb_xbar_awonly/run.sh
#         把 axi_xbar_Nto1.v 第 137 行的 `(S_WVALID[k] | AW_ONLY_GRANT[k])` 改成 `S_WVALID[k]`(盲变异 M08)的副本来编
#     AWO_RULE=lt EXPECT=FAIL CONFIGS=256:128 bash tb/tb_xbar_awonly/run.sh
#         AW_ONLY_GRANT 用 2026-12-10 以前的式子(位宽 < 总线位宽):降宽的口拿不到 AW-only 授权,挂死
#     SRCROOT=<另一份 src>  用别的 RTL(比如别处做好的变异副本)
#   每组一行;最后一行 XBAR_AWONLY matrix: PASS / FAIL。为什么有这个台:docs/rtl-cleanup/2026-12-10-m08-check.md。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SRC="${SRCROOT:-$ROOT/src}"
OUT=${OUT:-/tmp/tb_xbar_awonly}
mkdir -p "$OUT"
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
XBAR="$SRC/operator/common/axi/axi_xbar_Nto1.v"
TAG=""
if [ "${MUT:-}" = m08 ]; then
  mkdir -p "$OUT/mut"
  sed 's/S_AWVALID\[k\] & (S_WVALID\[k\] | AW_ONLY_GRANT\[k\])/S_AWVALID[k] \& S_WVALID[k]/' "$XBAR" > "$OUT/mut/axi_xbar_Nto1.v"
  cmp -s "$XBAR" "$OUT/mut/axi_xbar_Nto1.v" && { echo "MUT=m08: 变异没打上(第 137 行的写法变了?)"; exit 1; }
  XBAR="$OUT/mut/axi_xbar_Nto1.v"; TAG="_m08"
elif [ -n "${MUT:-}" ]; then echo "MUT 只认 m08"; exit 1; fi
RULE=""
if [ "${AWO_RULE:-ne}" = lt ]; then RULE="+define+AWO_OLD_LT"; TAG="${TAG}_lt"; fi
n=0; nbad=0
for cfg in ${CONFIGS:-64:128 256:128 128:128 32:256}; do
  OPW=${cfg%%:*}; BUS=${cfg##*:}
  BIN="$OUT/vl_${OPW}_${BUS}${TAG}"
  $VERILATOR $VL_COMMON -Wno-lint -Wno-style -Wno-WIDTH +incdir+$SRC/operator/common +incdir+$SRC/operator \
    +define+OPW=$OPW +define+BUS=$BUS $RULE --top-module tb_xbar_awonly -o tb --Mdir "$BIN" \
    "$HERE/tb_xbar_awonly.v" "$XBAR" "$SRC/operator/common/axi/axi_width_resizer.v" \
    > "$OUT/compile_${OPW}_${BUS}${TAG}.log" 2>&1 || { echo "=== compile errors ($cfg) ==="; grep -v -i warning "$OUT/compile_${OPW}_${BUS}${TAG}.log" | head -30; exit 1; }
  for st in ${STALLS:-0 40 100}; do for sd in ${SEEDS:-1 2 3}; do
    n=$((n+1))
    r=$(timeout 600 "$BIN/tb" +seed=$sd +stall=$st 2>&1)
    v=FAIL; echo "$r" | grep -q "XBAR_AWONLY PASS" && v=PASS
    [ $v = PASS ] || nbad=$((nbad+1))
    echo "opw=$OPW bus=$BUS stall=$st seed=$sd: $(echo "$r" | grep -m1 'XBAR_AWONLY' | cut -c1-200) -> $v"
  done; done
done
if [ "${EXPECT:-PASS}" = FAIL ]; then
  [ $nbad -gt 0 ] && { echo "XBAR_AWONLY matrix: PASS (反向对照:$nbad / $n 组 FAIL,应当如此)"; exit 0; }
  echo "XBAR_AWONLY matrix: FAIL (反向对照:没有一组 FAIL)"; exit 1
fi
[ $nbad = 0 ] && echo "XBAR_AWONLY matrix: PASS ($n runs)" || echo "XBAR_AWONLY matrix: FAIL ($nbad / $n runs)"
[ $n -gt 0 ] && [ $nbad = 0 ]
