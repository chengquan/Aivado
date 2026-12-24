#!/bin/bash
# run_refuse.sh —— 起跑检查的对拍:每个算子拿一组本来能过的 Lean 向量,把一个被起跑检查盯着的维度在每个 op 里都改成 0,
#   用 +refuse=1 跑:每个 op 都应该被拒绝(STATUS 置 err、不 busy),输出区一个字都不许写。
#       bash formal/cosim/run_refuse.sh
#   环境变量:OUT(默认 /tmp/lean_cosim_refuse,不要用别的会话的目录)、OLDROOT(给了就把同一批向量用那棵树的
#     csr_legacy.py + 它编好的 $OLDOUT/vl_mvm/mvm 再跑一遍,应当 FAIL —— 没有起跑检查的 RTL 不拒绝)、OLDOUT。
#   为什么(改进清单 §22 第 19 条):维度为 0 进到 common_dma_nest,n − 1 是 CW 位减法,
#     0 − 1 绕成 2^CW − 1,那一层走 2^CW 次、地址越过缓冲区(DmaNest.rtl_radix_zero);不进 nest 的计数器则收不了尾。
#   覆盖:gemm m、激活缓存容量(m 改大);softmax heads;ln m;chpool n;elem t、rows;
#     filter 抽头组数超过抽头缓冲、S1 的 out_len 超过累加缓冲、in_len 超过行缓冲(只留要查的那种子功能的 op)。
#     pool 在另一个台(tb_pool_lean.v,没有拒绝判据),它的起跑检查见 pool_csr.v 头注。
#   浮点卷积(2026-12-10,冻结回归 D5):集合 1 的那个 op 复制 7 份,依次把 CHin / Win / Hin / Sx / Sy / Kx / Ky 写成 0,
#     用 run_convfp.sh(它自己的仿真程序,整个加速器按 FP16 档编)+refuse=1 跑:7 个都要被拒绝、一个字不写。
#   INT8 卷积(2026-12-10,docs/rtl-cleanup/2026-12-10-dw-burst.md §11):tb_convint8_pc 按默认档(16×8)编一次,
#     +zero_field=1..7 +refuse_mask=2:4 次 run 里第 1 次把 CHin / Win / Hin / Sx / Sy / Kx / Ky 之一写成 0,
#     这一次必须被拒、一笔不写,前后几次照常全对(没有这项检查的 RTL:CHin / Win / Kx / Ky 挂住,Hin 让下一个 op 算错,步长写出垃圾)。
#   最后一行 LEAN-COSIM refuse matrix: PASS / FAIL。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
export OUT=${OUT:-/tmp/lean_cosim_refuse}
mkdir -p "$OUT"
# 先各跑一次第 0 组:编仿真程序、生成向量(都要 PASS,不然后面的判据没有意义)
for s in "run_mvm.sh 37" "run_mvm.sh" "run_softmax.sh 0" "run_ln.sh 0" "run_chpool.sh 0" "run_elem.sh 0" "run_filter.sh 0"; do
  case "$s" in "run_mvm.sh 37") r=$(MVMSET=37 bash "$HERE/run_mvm.sh" 2>&1 | grep -E "^LEAN-COSIM [a-z]+: (PASS|FAIL)" | head -1)
                     cp "$OUT/mvm_vectors/mvm_ops.txt" "$OUT/mvm37_ops.txt"; echo "base run_mvm.sh 37: $r"
                     case "$r" in *PASS*) ;; *) echo "LEAN-COSIM refuse matrix: FAIL (base set did not pass)"; exit 1;; esac; continue;; esac
  r=$(bash "$HERE/${s%% *}" ${s#* } 2>&1 | grep -E "^LEAN-COSIM [a-z]+: (PASS|FAIL)" | head -1)
  echo "base ${s%% *}: $r"
  case "$r" in *PASS*) ;; *) echo "LEAN-COSIM refuse matrix: FAIL (base set did not pass)"; exit 1;; esac
done
mut() {  # $1 src(Lean 的旧寄存器号向量)  $2 dst  $3 旧寄存器号  $4 值  [$5 只留 reg17(旧启动值)在这个列表里的 op,逗号分隔]
  python3 - "$1" "$2" "$3" "$4" "${5:-}" <<'PY'
import sys
src, dst, reg, val, keep = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5]
keep = set(keep.split(',')) if keep else None
L = open(src).read().split('\n')
nops = int(L[0], 16); i = 1; out = []
for _ in range(nops):                     # 每个 op:op 行(模式 + reg2 .. reg17)、DRAM 初值(个数 + 行)、期望输出(个数 + 行)
    t = L[i].split(); j = i + 1; blk = []
    for _sec in range(2):
        cnt = int(L[j], 16); blk += L[j:j + 1 + cnt]; j += 1 + cnt
    i = j
    if keep is not None and t[16] not in keep:
        continue
    t[reg - 1] = val
    out.append([' '.join(t)] + blk)
open(dst, 'w').write('\n'.join(['%x' % len(out)] + [x for b in out for x in b]) + '\n')
PY
}
n=0; bad=0
one() {  # $1 名字  $2 向量  $3 旧寄存器号  $4 值  $5 族(matrix / elem)  [$6 只留哪些旧启动值]
  n=$((n+1))
  mut "$2" "$OUT/rf_$1.txt" "$3" "$4" "${6:-}"
  python3 "$ROOT/formal/cosim/csr_legacy.py" "$5" "$OUT/rf_$1.txt" "$OUT/rf_$1_b4.txt" >/dev/null 2>&1
  r=$("$OUT/vl_mvm/mvm" +ops="$OUT/rf_$1_b4.txt" +name="$1" +refuse=1 +maxpolls=3000 2>&1 | grep -E "refuse mode|LEAN-COSIM" | tr '\n' ' ')
  case "$r" in *": PASS"*) v=PASS;; *) v=FAIL; bad=$((bad+1));; esac
  echo "$1: $r-> $v"
  if [ -n "${OLDROOT:-}" ]; then
    OO=${OLDOUT:-/tmp/lean_cosim_old}
    python3 "$OLDROOT/formal/cosim/csr_legacy.py" "$5" "$OUT/rf_$1.txt" "$OO/rf_$1_b4.txt" >/dev/null 2>&1
    echo "  (OLDROOT 的 RTL) $("$OO/vl_mvm/mvm" +ops="$OO/rf_$1_b4.txt" +name="$1" +refuse=1 +maxpolls=3000 2>&1 | grep -E "refuse mode|LEAN-COSIM" | tr '\n' ' ')"
  fi
}
one gemm_m0     "$OUT/mvm_vectors/mvm_ops.txt"            13 0 matrix
one softmax_h0  "$OUT/softmax_vectors_0/softmax_ops.txt"  10 0 matrix
one ln_m0       "$OUT/ln_vectors_0/ln_ops.txt"            11 0 matrix
one chpool_n0   "$OUT/chpool_vectors_0/chpool_ops.txt"    10 0 matrix
one elem_t0     "$OUT/elem_vectors_0/elem_ops.txt"        11 0 elem
one elem_rows0  "$OUT/elem_vectors_0/elem_ops.txt"        10 0 elem
# 激活缓存:集合 37 的 k 是 512 / 257(32 / 17 个 k 组),m 改成 512 -> 17 × 512 = 8,704 行 > 4,096
one gemm_datbuf "$OUT/mvm37_ops.txt"                      13 200 matrix
# filter:旧启动值 2 = S0、4 = S1、8 = S2;抽头缓冲 8 组、累加缓冲 512 点、行缓冲 288 样本
one filter_taps9  "$OUT/filter_vectors_0/filter_ops.txt"  12 9   elem 2,4
one filter_out513 "$OUT/filter_vectors_0/filter_ops.txt"  14 201 elem 4
one filter_in289  "$OUT/filter_vectors_0/filter_ops.txt"  5  121 elem 4
# 浮点卷积:旧寄存器号 reg2 CHin、reg3 Win、reg4 Hin、reg21 Sx、reg22 Sy、reg23 Kx、reg24 Ky(formal/Main.lean genConvFp)
n=$((n+1))
r=$(bash "$HERE/run_convfp.sh" 1 2>&1 | grep -E "^LEAN-COSIM convfp matrix: (PASS|FAIL)" | head -1)
echo "base run_convfp.sh 1: $r"
case "$r" in *PASS*) ;; *) echo "LEAN-COSIM refuse matrix: FAIL (base set did not pass)"; exit 1;; esac
python3 - "$OUT/convfp_vectors_1/convfp_ops.txt" "$OUT/rf_convfp_zero.txt" <<'PY'
import sys
L = open(sys.argv[1]).read().split('\n')
assert int(L[0], 16) == 1
blk = [x for x in L[1:] if x != '']
out = []
for reg in (2, 3, 4, 21, 22, 23, 24):
    t = blk[0].split(); t[reg - 1] = '0'
    out += [' '.join(t)] + blk[1:]
open(sys.argv[2], 'w').write('\n'.join(['%x' % 7] + out) + '\n')
PY
r=$(OPS="$OUT/rf_convfp_zero.txt" PLUS="+refuse=1 +maxpolls=3000" bash "$HERE/run_convfp.sh" 2>&1)
rr=$(echo "$r" | grep -oE "refuse mode: [^|]*" | head -1)
case "$r" in *"LEAN-COSIM convfp matrix: PASS"*) v=PASS;; *) v=FAIL; bad=$((bad+1));; esac
echo "convfp_zero7 (CHin Win Hin Sx Sy Kx Ky = 0): ${rr:-$(echo "$r" | tail -3 | tr '\n' ' ')} -> $v"
# INT8 卷积:同一个仿真程序跑 7 次,每次换一个写 0 的寄存器
n=$((n+1))
OUT="$OUT/i8" bash "$ROOT/src/operator/ops/conv/tb/run_e2e_src.sh" > "$OUT/i8_base.log" 2>&1
r=$(grep -aE "=====|#####" "$OUT/i8_base.log" | head -1)
echo "base INT8 conv (16x8): $r"
case "$r" in *"端到端 PASS"*) ;; *) echo "LEAN-COSIM refuse matrix: FAIL (base set did not pass)"; exit 1;; esac
i8bad=0; i8msg=""
for z in 1 2 3 4 5 6 7; do
  r=$(cd "$ROOT/src" && "$OUT/i8/vl/e2e" +zero_field=$z +refuse_mask=2 2>&1 | grep -aE "=====|#####" | head -1)
  case "$r" in *"端到端 PASS"*) i8msg="$i8msg $z:ok";; *) i8msg="$i8msg $z:FAIL"; i8bad=$((i8bad+1));; esac
done
[ $i8bad = 0 ] && v=PASS || { v=FAIL; bad=$((bad+1)); }
echo "int8_zero7 (zero_field 1..7 = CHin Win Hin Sx Sy Kx Ky, run 1 of 4):$i8msg -> $v"
[ $bad = 0 ] && echo "LEAN-COSIM refuse matrix: PASS ($n sets)" || echo "LEAN-COSIM refuse matrix: FAIL ($bad / $n sets)"
[ $bad = 0 ]
