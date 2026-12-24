#!/usr/bin/env bash
# formal/dse/run_dse_check.sh —— DSE 的 Python 实现(models/dse.py)和 Lean 模型(AivadoFormal/Dse.lean)逐项对拍。
#   1) formal/dse/dse_dump.py 把 dse.py 对 models/nets/*.json 的成本、预算、档位、层延迟、整网选型导成文本;
#   2) i8ref dse-check 用 Dse.lean / DseRd.lean 里定理用的那几个函数逐项重算、逐项比(含读通路的登记表、层延迟、两段选择),
#      并查选出来的配置满足卷积定理的前提、位宽规则和 array.read_half;
#   3) FUZZ="1 7"(缺省)时再用 formal/dse/dse_fuzz.py 造随机形状的层,每个种子比一遍层延迟;FUZZ= 不跑这一步。
# 用法(WSL,仓库根目录或任意目录):bash formal/dse/run_dse_check.sh;任一项不一致退出码非 0。
# check_all 里跑的是快档:python scripts/check_dse_lean.py;整套选择由 lake exe dseselect 重做的是 scripts/check_dse_select_lean.py。
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
FORMAL="$(cd "$HERE/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FUZZ="${FUZZ-1 7}"
python3 "$HERE/dse_dump.py" "$TMP/dse_dump.txt"
cd "$FORMAL"
source ~/.elan/env 2>/dev/null || true
lake build i8ref >/dev/null
lake exe i8ref dse-check "$TMP/dse_dump.txt"
for s in $FUZZ; do
  python3 "$HERE/dse_fuzz.py" "$TMP/dse_fuzz_$s.txt" "$s"
  lake exe i8ref dse-check "$TMP/dse_fuzz_$s.txt"
done
