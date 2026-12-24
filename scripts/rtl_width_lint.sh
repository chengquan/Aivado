#!/bin/bash
# rtl_width_lint.sh —— 加速器的位宽检查:Verilator 只做 lint、只开 WIDTH 一类警告,按档位各跑一遍,和登记的基线比。
#
#   bash scripts/rtl_width_lint.sh              和基线(scripts/rtl_width_baseline.txt)比:多出来的警告列出来,非零退出
#   bash scripts/rtl_width_lint.sh --update     重新登记基线(确认多出来的那几条无害之后)
#   bash scripts/rtl_width_lint.sh --tier-only  列出「只在某个非默认档位才有」的截断类警告(右边比左边宽)—— 最该看的一类
#   TIERS="16/16 32/32" bash scripts/rtl_width_lint.sh    只跑列出的档(Tout/Tin);默认 8/16 16/16 16/32 32/32 32/64
#
# 为什么要有它:仓库里所有仿真脚本都带 -Wno-WIDTH(存量的位宽警告有几千条,开着没法看)。
#   代价是位宽截断完全没有人看 —— 浮点卷积的激活缓存在 Tin = 32 / 64 时把 512 / 1024 位的字截成 256 位,
#   每个 Tin 组只有低 16 个通道参加运算,这件事 Verilator 一直知道(WIDTH 警告),只是被关掉了。
#   这里的做法:存量的登记成基线,只报新增的;并且**按档位跑** —— 默认档位宽恰好相等、换一档才截断的,是最危险的一类。
#
# 判据:一条警告的「键」= 文件名 + 警告正文(去掉行号列号;正文里有信号名和两边的位宽),所以挪行不算新增,位宽变了算。
# 不是 check_all 的自检项:要 Verilator(Windows 上在 WSL 里跑),五个档跑一遍约几分钟。
# 它不保证什么:基线里的几千条没有逐条看过(只看了「只在非默认档出现的截断」那一类,见 docs/改进清单-2026-12-01.md);
#   位宽对不代表功能对。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
. "$ROOT/src/operator/tb_common/verilator_env.sh" || exit 1
MODE="${1:-check}"
BASE="$HERE/rtl_width_baseline.txt"
OUT="${OUT:-/tmp/rtl_width_lint}"
mkdir -p "$OUT"
ACCDIR="$ROOT/src/operator"
ACC=$(find "$ACCDIR" \( -name '*.v' -o -name '*.sv' \) | grep -vE '/aivado_acc_flat[^/]+[.]v$' | grep -v '/tb/' | grep -v 'tb_common' | grep -v '/04_Perip/' | sort)
INCS="+incdir+$ACCDIR +incdir+$ACCDIR/common +incdir+$ACCDIR/ops/gemm +incdir+$ACCDIR/ops/conv +incdir+$ACCDIR/group/elem +incdir+$ACCDIR/group/matrix +incdir+$ACCDIR/ops/mx +incdir+$ACCDIR/ops/pool"
: > "$OUT/all.txt"
for tier in ${TIERS:-8/16 16/16 16/32 32/32 32/64}; do
  to=${tier%/*}; ti=${tier#*/}
  case $to in 4) D="-DTOUT_T4";; 8) D="";; 16) D="-DTOUT_T16";; 32) D="-DTOUT_T32";; *) echo "bad Tout in $tier"; exit 2;; esac
  case $ti in 8) D="$D -DTIN_T8";; 16) ;; 32) D="$D -DTIN_T32";; 64) D="$D -DTIN_T64";; *) echo "bad Tin in $tier"; exit 2;; esac
  # 只开 WIDTH:-Wno-lint 关掉全部 lint 类,再把 WIDTH 三个子类单独打开。DRAM 256 位、五个算子都在(不带 DISABLE_*)。
  "$VERILATOR" --lint-only -Wno-fatal -Wno-lint -Wno-style -Wwarn-WIDTHTRUNC -Wwarn-WIDTHEXPAND -Wwarn-WIDTHXZEXPAND \
      --unroll-count 512 -DDRAM_WIDE -DDRAM_DW=256 $D $INCS --top-module aivado_acc_flat $ACC > "$OUT/raw_${to}_${ti}.txt" 2>&1
  # %Warning-WIDTHTRUNC: <路径>:<行>:<列>: <正文>   →   <档> <类> <相对路径> <正文>
  grep -E '^%Warning-WIDTH' "$OUT/raw_${to}_${ti}.txt" \
    | sed -E "s#^%Warning-(WIDTH[A-Z]*): $ROOT/([^:]+):[0-9]+:[0-9]+: #\1 \2 #" \
    | sort | uniq -c | sed -E "s#^ *([0-9]+) #$tier \1 #" >> "$OUT/all.txt"
  nerr=$(grep -c '^%Error' "$OUT/raw_${to}_${ti}.txt")
  echo "档 $tier: $(grep -c "^$tier " "$OUT/all.txt") 种警告(共 $(grep "^$tier " "$OUT/all.txt" | awk '{s+=$2} END {print s+0}') 条)$([ "$nerr" != 0 ] && echo ",★$nerr 个 %Error(看 $OUT/raw_${to}_$ti.txt)")"
done
case "$MODE" in
  --update)
    cp "$OUT/all.txt" "$BASE"; echo "基线已登记:$(wc -l < "$BASE") 行 -> scripts/rtl_width_baseline.txt" ;;
  --tier-only)
    # 默认档(8/16、16/16)都没有、别的档有的 WIDTHTRUNC:键 = 类 + 文件 + 正文
    python3 - "$OUT/all.txt" <<'PY'
import collections, re, sys
# 同一处在不同档位宽不同,正文里的数字跟着变 —— 比的时候把数字抹掉(「处」= 类 + 文件 + 抹掉数字的正文),
# 这样剩下的才是「默认档根本没有这条警告、换了档才冒出来」的地方。
seen = collections.defaultdict(set)
example = {}
for l in open(sys.argv[1], encoding="utf-8", errors="replace"):
    tier, n, rest = l.rstrip("\n").split(" ", 2)
    site = re.sub(r"[0-9]+", "#", rest)
    seen[site].add(tier)
    example.setdefault((site, tier), rest)
rows = [(k, sorted(v)) for k, v in seen.items() if k.startswith("WIDTHTRUNC") and not (v & {"8/16", "16/16"})]
rows.sort()
for k, v in rows:
    print("[%s] %s" % (" ".join(v), example[(k, v[0])][:230]))
print("只在非默认档出现的截断类警告:%d 处" % len(rows))
PY
    ;;
  *)
    [ -f "$BASE" ] || { echo "没有基线:先 bash scripts/rtl_width_lint.sh --update"; exit 2; }
    python3 - "$OUT/all.txt" "$BASE" "${TIERS:-}" <<'PY'
import sys
def load(p):
    d = {}
    for l in open(p, encoding="utf-8", errors="replace"):
        tier, n, rest = l.rstrip("\n").split(" ", 2)
        d[(tier, rest)] = int(n)
    return d
now, base = load(sys.argv[1]), load(sys.argv[2])
tiers = set(sys.argv[3].split()) if sys.argv[3] else None
new = [(k, n, base.get(k, 0)) for k, n in sorted(now.items()) if n > base.get(k, 0)]
gone = [k for k in base if k not in now and (tiers is None or k[0] in tiers)]
for (tier, rest), n, b in new[:60]:
    print("★新增 [%s] ×%d(基线 %d) %s" % (tier, n, b, rest[:220]))
if len(new) > 60:
    print("  … 还有 %d 条" % (len(new) - 60))
print("位宽警告:新增 %d 种,消失 %d 种(消失的不算错;想收紧基线就 --update)" % (len(new), len(gone)))
print("RTL-WIDTH-LINT: %s" % ("PASS" if not new else "FAIL"))
sys.exit(1 if new else 0)
PY
    ;;
esac
