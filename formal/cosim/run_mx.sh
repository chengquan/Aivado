#!/bin/bash
# run_mx.sh —— GEMM 的 MX 档(MX 矩阵 × 向量,ops/mx)对 Lean 模型(AivadoFormal/Mx.lean;formal/README.md §5.21):
#   台用仓库自己的 src/operator/ops/mx/tb/tb_mx_acc.v(刁钻的内存模型),用例由 models/mx/mx_tb_gen.py(随机)和
#   formal/cosim/mx_special.py(手工的角落)生成;RTL 跑完把输出区读回成 out.hex,i8ref mx-check 用 Mx.lean 的 mxRowOut 逐个算、逐位比
#   (同时和 Python 参考的 expect.hex 比:模型 = 参考)。公共访存接口的监视器(lean_mcif_monitor.v)和引擎的监视器(lean_mx_monitor.v,MxFlow.lean)带着。
#       bash formal/cosim/run_mx.sh [quick|full]
#   quick:仓库单元台的 12 个随机用例 + 10 组手工用例(各跑刁钻 / 满速两种内存时序;其中三组是 11 个 token 的)+ 5 个写回压慢 / 短行的用例;full:再加 16 个随机形状和 4 个满速用例。
#   环境变量:OUT(默认 /tmp/lean_cosim/mx)、SRCROOT=<另一份 src>(反向对照)、EXPECT=FAIL(反向对照:至少一组 FAIL 才算对)、
#     ONLY=<用例名的前缀>、PLUS(追加给仿真的 plusarg)、SPECIALS=<手工用例名 …>(换掉默认那组;unaltok 是查问题用的,见 mx_special.py)
#   每个用例一行;最后一行 LEAN-COSIM mx matrix: PASS / FAIL。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
OUT=${OUT:-/tmp/lean_cosim/mx}
MODE=${1:-quick}
EXPECT=${EXPECT:-PASS}
mkdir -p "$OUT"
[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"
(cd "$ROOT/formal" && lake build i8ref >/dev/null 2>&1) || { echo "lake build i8ref failed"; exit 1; }
I8="$ROOT/formal/.lake/build/bin/i8ref"
GEN="python3 $ROOT/models/mx/mx_tb_gen.py"
cd "${SRCROOT:-$ROOT/src}" || exit 1
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
MX=operator/ops/mx   # mx_*.v = 外壳、生成的 CSR 和各层;另用共享格式库的两个件
$VERILATOR $VL_COMMON --top-module tb_mx_acc -o a --Mdir "$OUT/obj${TAG:-}" \
  +incdir+operator/common +incdir+operator/group/matrix +incdir+operator/ops/mx +incdir+"$HERE" -DMCIF_CREDIT_2X -DLEAN_MCIF_NO_2R -DLEAN_MCIF_NO_4R ${EXTRA_DEFS:-} \
  "$ROOT/src/$MX/tb/tb_mx_acc.v" "$HERE/lean_mcif_monitor.v" "$HERE/lean_mx_monitor.v" "$HERE/lean_mxrd_monitor.v" ${EXTRA_SRCS:-} \
  $MX/mx_*.v operator/common/fmt/fmt_elem_dec.v operator/common/fmt/fmt_acc_to_fp16.v \
  operator/common/mcif/mcif_rd_1r.v operator/common/mcif/mcif_wr_1w.v \
  operator/common/misc/common_misc_hs_fifo.v operator/common/misc/common_misc_fifo_dff.v >"$OUT/compile.log" 2>&1 \
  || { echo "=== compile errors ==="; grep -E '^%Error' "$OUT/compile.log" | head -30; exit 1; }
BIN="$OUT/obj${TAG:-}/a"

n=0; nbad=0; nout=0
one() {   # 名字  仿真的 plusarg  —— 用例目录 $OUT/<名字> 已经生成好
  local name=$1 plus=$2 d="$OUT/$1"
  n=$((n+1))
  "$BIN" +dir="$d" $plus ${PLUS:-} > "$d/sim.log" 2>&1
  "$I8" mx-check "$d" > "$d/lean.log" 2>&1
  local v="FAIL"
  if grep -q "LEAN-COSIM mx: PASS" "$d/lean.log" && ! grep -q "MXTB ERROR" "$d/sim.log" \
     && ! grep -q "LEAN-MON .*: FAIL" "$d/sim.log"; then v="PASS"; fi
  [ "$v" = PASS ] || nbad=$((nbad+1))
  nout=$((nout + $(grep -oE "[0-9]+ 个输出" "$d/lean.log" | grep -oE "[0-9]+" | head -1)))
  [ -n "${SHOWMON:-}" ] && grep 'LEAN-MON mx' "$d/sim.log" | sed 's/^LEAN-MON mx [a-zA-Z_0-9.]*: /    mon: /'
  echo "$name [$plus]: $(grep -E '^lean_mx' "$d/lean.log" | sed 's/^lean_mx: //') | 拍数 $(grep 'MXTB done' "$d/sim.log" | sed 's/.*cycles=\([0-9]*\).*/\1/' | tr '\n' ' ')| 监视器 $(grep -c 'LEAN-MON .*: PASS' "$d/sim.log") PASS / $(grep -c 'LEAN-MON .*: FAIL' "$d/sim.log") FAIL -> $v"
  [ "$v" = PASS ] || { grep -E "MISMATCH|MXTB ERROR|LEAN-MON .*FAIL" "$d/lean.log" "$d/sim.log" | head -${MAXSHOW:-4} | sed 's/^/    /'; }
}
rnd() {   # 名字 种子 K N fmt NT 布局 仿真的 plusarg
  case "$1" in ${ONLY:-}*) ;; *) return ;; esac
  $GEN gen "$OUT/$1" "$2" "$3" "$4" "$5" "$6" "$7" >/dev/null || { echo "gen failed $1"; nbad=$((nbad+1)); return; }
  one "$1" "$8"
}
spc() {   # 名字 仿真的 plusarg
  case "s_$1" in ${ONLY:-}*) ;; *) return ;; esac
  python3 "$HERE/mx_special.py" "$1" "$OUT/s_$1" >/dev/null || { echo "special gen failed $1"; nbad=$((nbad+1)); return; }
  one "s_$1" "$2"
}
H="+hostile=1 +seed=11"
rnd q_fp4_64      1 64   16 fp4  1 contig "$H"
rnd q_int8_64     2 64   16 int8 1 contig "$H"
rnd q_fp4_896     3 896  48 fp4  1 contig "$H"
rnd q_int8_896    4 896  48 int8 1 contig "$H"
rnd q_fp4_1088    5 1088 32 fp4  1 contig "$H"
rnd q_int8_2112   6 2112 16 int8 1 contig "$H"
rnd q_fp4_feat3   7 640  32 fp4  3 feat   "$H"
rnd q_int8_feat2  8 768  32 int8 2 feat   "$H"
rnd q_int8_ctg2   9 320  16 int8 2 contig "$H"
rnd q_fp4_8192   11 8192 16 fp4  1 contig "$H"
rnd q_int8_8192  12 8192 16 int8 1 contig "$H"
rnd q_fp4_twice  10 256  32 fp4  1 contig "+hostile=1 +seed=12 +calls=2"
for c in ${SPECIALS:-sat cancel extreme zero tiny shift ties multitok fmaptok pagetok}; do spc $c "+hostile=1 +seed=31"; spc $c "+hostile=0 +rlat=3"; done
# 握手:写回压得很慢(+wslow),把输出 FIFO 顶到信用的上限;短行(K = 64)一个接一个,T_max 的 FIFO 最吃紧
rnd w_fp4_64a   51 64  256 fp4  1 contig "+hostile=0 +rlat=3 +wslow=300"
rnd w_fp4_64b   52 64  256 fp4  2 feat   "+hostile=1 +seed=5 +wslow=150"
rnd w_int8_64a  53 64  256 int8 1 contig "+hostile=0 +rlat=1 +maxout=4 +wslow=400"
rnd w_int8_128  54 128 128 int8 2 contig "+hostile=1 +seed=6 +wslow=90"
rnd w_fp4_128   55 128 256 fp4  1 contig "+hostile=0 +rlat=3"
if [ "$MODE" = full ]; then
  for s in 21 22 23 24 25 26 27 28 41 42 43 44 45 46 47 48; do
    K=$(( (s % 7 + 1) * 192 )); N=$(( (s % 3 + 1) * 16 )); NT=$(( s % 3 + 1 ))
    f=fp4; [ $((s % 2)) = 0 ] && f=int8
    l=contig; [ $((s % 4)) -ge 2 ] && l=feat
    rnd f_$s $s $K $N $f $NT $l "+hostile=1 +seed=$s +maxout=$(( s % 4 + 1 ))"
  done
  rnd p_fp4_896   1 896  256 fp4  1 contig "+hostile=0 +rlat=30 +maxout=4"
  rnd p_int8_896  2 896  256 int8 1 contig "+hostile=0 +rlat=30 +maxout=4"
  rnd p_fp4_4864  3 4864 64  fp4  1 contig "+hostile=0 +rlat=30 +maxout=4"
  rnd p_int8_4864 4 4864 64  int8 1 contig "+hostile=0 +rlat=30 +maxout=4"
fi
if [ "$EXPECT" = FAIL ]; then
  [ $nbad -gt 0 ] && { echo "LEAN-COSIM mx matrix: PASS (反向对照:$nbad / $n 组 FAIL,应当如此)"; exit 0; }
  echo "LEAN-COSIM mx matrix: FAIL (反向对照:$n 组没有一组 FAIL)"; exit 1
fi
[ $nbad = 0 ] && echo "LEAN-COSIM mx matrix: PASS ($n runs, $nout 个输出逐位相同)" || echo "LEAN-COSIM mx matrix: FAIL ($nbad / $n runs)"
[ $n -gt 0 ] && [ $nbad = 0 ]   # 一组都没跑也算失败
