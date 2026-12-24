#!/bin/bash
# frozen_regress_zero.sh —— 冻结回归(改进清单 §22 第 59 条)用的零字段起跑检查:正向在别的档位上跑,反向拿修复前的 RTL 跑。
#   run_refuse.sh 只在 INT8 默认档(16×8)、FP16 默认档(16/16)上各跑一组 7 个零字段;这里补:
#     i8    <档位宏> <refuse_mask>  INT8 卷积 tb_convint8_pc 在给定档位编一次,+zero_field=1..7 各跑一次(mask 里的 run 写 0),
#                                   每个字段都要「恰好 mask 那几次被拒、一笔不写,其余 run 全对」;7 个都过 → 退出 0。
#     i8neg <src.tar>               同一个台(本树的 tb_convint8_pc.v)配修复前的 src(378abdaf = 54cb3484^,INT8 档没有零字段检查):
#                                   7 个字段每个都必须判 FAIL(印 "<字段>: caught" / "<字段>: NOT caught");全抓到 → 退出 0。
#     fpneg <src.tar> <convfp_ops>  FP16 卷积:把集合 1 的那个 op 依次把 CHin / Win / Hin / Sx / Sy / Kx / Ky 写 0,各成一个单 op 文件,
#                                   先在本树 RTL 上 +refuse=1 跑(必须被拒,正向),再配修复前的 src(d43b1e52 = 8f1c91d0^)跑(必须 FAIL,反向)。
#   OUT 由 frozen_regress.py 给;src.tar 在 Windows 那边用 git archive 做好放进 $OUT(WSL 的 git 读不了 Windows 路径的 worktree)。
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT=${OUT:?OUT}
NAMES=(x CHin Win Hin Sx Sy Kx Ky)
mode=$1; shift
verdict() { grep -aE "=====|#####" | head -1; }

case $mode in
i8)
  D="$1"; M="$2"; O="$OUT/zf_$(echo "$D $M" | md5sum | cut -c1-8)"; mkdir -p "$O"
  echo "tier: $D  refuse_mask=$M  build: $O"
  OUT="$O" TIER="$D" bash "$ROOT/src/operator/ops/conv/tb/run_e2e_src.sh" > "$O/base.log" 2>&1
  echo "base (no zero field): $(verdict < "$O/base.log")"
  grep -qaF "端到端 PASS" "$O/base.log" || { echo "ZERO-FIELD i8: FAIL (base run did not pass)"; exit 1; }
  bad=0
  for z in 1 2 3 4 5 6 7; do
    r=$(cd "$ROOT/src" && timeout 1800 "$O/vl/e2e" +zero_field=$z +refuse_mask=$M 2>&1 | verdict)
    case "$r" in *"端到端 PASS"*) v=PASS;; *) v=FAIL; bad=$((bad+1));; esac
    echo "zero_field=$z (${NAMES[$z]}): $r -> $v"
  done
  [ $bad = 0 ] && echo "ZERO-FIELD i8: PASS (7 fields)" || echo "ZERO-FIELD i8: FAIL ($bad / 7 fields)"
  [ $bad = 0 ];;
i8neg)
  TAR="$1"; P="$OUT/pre_i8"; rm -rf "$P"; mkdir -p "$P"
  test -s "$TAR" || { echo "missing $TAR"; exit 1; }
  tar -xf "$TAR" -C "$P" || exit 1
  ln -s "$ROOT/tb" "$P/tb"   # run_e2e_src.sh takes the DRAM model from <repo>/tb/tb_convint8/ (tb/ is the same tree in both versions)
  cp "$ROOT/src/operator/ops/conv/tb/tb_convint8_pc.v" "$P/src/operator/ops/conv/tb/tb_convint8_pc.v"
  OUT="$P/b" bash "$P/src/operator/ops/conv/tb/run_e2e_src.sh" > "$P/base.log" 2>&1
  echo "pre-fix RTL, base (no zero field): $(verdict < "$P/base.log")"
  grep -qaF "端到端 PASS" "$P/base.log" || { echo "ZERO-FIELD i8neg: FAIL (pre-fix base run did not pass, control not meaningful)"; exit 1; }
  miss=0
  for z in 1 2 3 4 5 6 7; do
    r=$(cd "$P/src" && timeout 1800 "$P/b/vl/e2e" +zero_field=$z +refuse_mask=2 2>&1 | verdict); rc=$?
    [ -z "$r" ] && r="(no verdict line: timeout or crash)"
    case "$r" in *"端到端 PASS"*) echo "${NAMES[$z]}: NOT caught ($r)"; miss=$((miss+1));; *) echo "${NAMES[$z]}: caught ($r)";; esac
  done
  [ $miss = 0 ] && echo "ZERO-FIELD i8neg: PASS (7 / 7 caught)" || echo "ZERO-FIELD i8neg: FAIL ($miss missed)"
  [ $miss = 0 ];;
fpneg)
  TAR="$1"; OPS1="$2"; P="$OUT/pre_fp"; rm -rf "$P"; mkdir -p "$P"
  test -s "$TAR" || { echo "missing $TAR"; exit 1; }
  test -s "$OPS1" || { echo "missing $OPS1 (run_refuse.sh makes it)"; exit 1; }
  tar -xf "$TAR" -C "$P" || exit 1
  python3 - "$OPS1" "$P" <<'PY'
import sys
L = open(sys.argv[1]).read().split('\n')
assert int(L[0], 16) == 1
blk = [x for x in L[1:] if x != '']
for z, reg in enumerate((2, 3, 4, 21, 22, 23, 24), 1):
    t = blk[0].split(); t[reg - 1] = '0'
    open('%s/z%d.txt' % (sys.argv[2], z), 'w').write('\n'.join(['1', ' '.join(t)] + blk[1:]) + '\n')
PY
  # 每棵树只编一次:z1 走 run_convfp.sh(编 $O/vl_convfp<TAG>),z2..z7 直接用那个程序跑(参数和 run_convfp.sh 相同)
  one() {  # $1 树标签(new / old)  $2 z  -> 印 PASS / FAIL
    local O="$P/$1" S=""; [ "$1" = old ] && S="$P/src"
    if [ "$2" = 1 ]; then
      OUT="$O" SRCROOT="${S:-$ROOT/src}" OPS="$P/z1.txt" PLUS="+refuse=1 +maxpolls=3000" TAG=_$1 bash "$ROOT/formal/cosim/run_convfp.sh" > "$O.z1.log" 2>&1
      grep -q "LEAN-COSIM convfp matrix: PASS" "$O.z1.log" && echo PASS || echo FAIL
    else
      python3 "$ROOT/formal/cosim/csr_legacy.py" conv "$P/z$2.txt" "$P/z$2_b4.txt" > /dev/null 2>&1 || { echo FAIL; return; }
      timeout 1800 "$O/vl_convfp_$1/convfp" +refuse=1 +maxpolls=3000 +ops="$P/z$2_b4.txt" +cfgerr=36 +name=convfp +stall=0 +seed=1 +guard=1 > "$O.z$2.log" 2>&1
      if grep -q "LEAN-COSIM convfp: PASS" "$O.z$2.log" && ! grep -q "LEAN-MON .*: FAIL" "$O.z$2.log"; then echo PASS; else echo FAIL; fi
    fi
  }
  mkdir -p "$P/new" "$P/old"
  bad=0; miss=0
  for z in 1 2 3 4 5 6 7; do
    vn=$(one new $z); vo=$(one old $z)
    [ "$vn" = PASS ] && pn=refused || { pn="NOT refused"; bad=$((bad+1)); }
    if [ "$vo" = FAIL ]; then echo "${NAMES[$z]}: caught (frozen RTL $pn; pre-fix RTL FAIL)"
    else echo "${NAMES[$z]}: NOT caught (frozen RTL $pn; pre-fix RTL PASS)"; miss=$((miss+1)); fi
  done
  grep -q "compile errors" "$P/old.z1.log" && { echo "pre-fix build failed:"; grep -A5 "compile errors" "$P/old.z1.log"; echo "ZERO-FIELD fpneg: FAIL (pre-fix build)"; exit 1; }
  [ $bad = 0 ] && [ $miss = 0 ] && echo "ZERO-FIELD fpneg: PASS (7 / 7 refused on the frozen RTL, 7 / 7 caught on pre-fix)" \
    || echo "ZERO-FIELD fpneg: FAIL ($bad not refused on the frozen RTL, $miss missed on pre-fix)"
  [ $bad = 0 ] && [ $miss = 0 ];;
*) echo "usage: $0 i8 <defs> <mask> | i8neg <src.tar> | fpneg <src.tar> <convfp_ops.txt>"; exit 2;;
esac
