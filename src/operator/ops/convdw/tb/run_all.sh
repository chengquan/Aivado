#!/bin/bash
# run_all.sh -- convdw_shell 的全部仿真判据,一条命令跑完并打表。
#   用法(WSL): bash src/operator/ops/convdw/tb/run_all.sh
#
# 为什么要有这个:交接文档里那张表有 10 行,散在 10 条命令里没人会全跑一遍。
# 三种配置(conv 独立 / 融合 / dw 独立)靠 reg19 切,形状和延迟靠 define 切。
#
# 其中两行是【反证】,必须 FAIL 才算对:
#     dw 独立但不给写端口(reg19=0) -> 必须 TIMEOUT
#   只验「正确输入下 PASS」等于没验(见 docs/踩坑总账 §9.5 / §9.17)。
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../../../../.." || exit 1
BASE='-DTOUT_T32 -DCI8_TIN_T32 -DTIN_T32 -DCI8_NARROW_ACC -DDRAM_WIDE -DTS_WIDE'
BASE="$BASE -DI8_PC_GRP_FROM_DAT -DI8_PC_PARAM_INTERLOCK -DI8_DAT_ADDR"
R=src/operator/ops/convdw/tb/run_convdw_fuse.sh
pass=0; fail=0

one() {           # one <名字> <期望 PASS|TIMEOUT> <额外 TIER defs> [SHAPE]
  local name="$1" want="$2" defs="$3" shape="${4:-}"
  local out=/tmp/ra_$(echo "$name" | tr -c 'a-zA-Z0-9' _)
  if [ -n "$shape" ]; then
    OUT=$out TIER="$BASE $defs" SHAPE="$shape" bash $R > "$out.log" 2>&1
  else
    OUT=$out TIER="$BASE $defs" bash $R > "$out.log" 2>&1
  fi
  local line got
  line=$(grep -aE 'PASS \(|FAIL \(|TIMEOUT' "$out.log" | head -1)
  case "$line" in
    *PASS*)    got=PASS ;;
    *TIMEOUT*) got=TIMEOUT ;;
    *)         got=FAIL ;;
  esac
  local n
  n=$(echo "$line" | grep -aoE '[0-9]+/[0-9]+' | head -1)
  if [ "$got" = "$want" ]; then
    printf '  %-34s %-8s %-12s ✓\n' "$name" "$got" "${n:-}"; pass=$((pass+1))
  else
    printf '  %-34s %-8s %-12s ✗ 期望 %s\n' "$name" "$got" "${n:-}" "$want"; fail=$((fail+1))
  fi
}

echo "== convdw_shell 仿真判据全表 =="
one '融合'                         PASS    '-DTB_MULTI_RUN=1'
one '融合 + dat_reuse'             PASS    '-DTB_MULTI_RUN=4 -DTB_DAT_REUSE'
one '融合 · 多像素块 16x16'        PASS    '-DTB_MULTI_RUN=1' '-DTB_KX=1 -DTB_KY=1 -DTB_WIN=16 -DTB_HIN=16 -DTB_CHIN=32 -DTB_CHOUT=32'
one '融合 · 长行 宽56'             PASS    '-DTB_MULTI_RUN=1' '-DTB_KX=1 -DTB_KY=1 -DTB_WIN=56 -DTB_HIN=8 -DTB_CHIN=32 -DTB_CHOUT=32'
one '融合 · Py=0(中间条带)'      PASS    '-DTB_MULTI_RUN=2 -DTB_DW_PY=0'
one '融合 · 读延迟 60'             PASS    '-DTB_MULTI_RUN=1 -DTB_RLAT=60'
one '融合 · 宽56 + 延迟 60'        PASS    '-DTB_MULTI_RUN=1 -DTB_RLAT=60' '-DTB_KX=1 -DTB_KY=1 -DTB_WIN=56 -DTB_HIN=8 -DTB_CHIN=32 -DTB_CHOUT=32'
one 'dw 独立'                      PASS    '-DTB_MULTI_RUN=1 -DTB_SOLO_DW'
one 'dw 独立 · 读延迟 60'          PASS    '-DTB_MULTI_RUN=1 -DTB_SOLO_DW -DTB_RLAT=60'
one 'dw 独立 · 反证(不给写端口)' TIMEOUT '-DTB_MULTI_RUN=1 -DTB_SOLO_DW -DTB_SOLO_NO_OWN -DTB_POLL_MAX=3000'


# 混合序列:偶数次融合、奇数次普通 conv(带 ResAdd)—— 4 轮全都必须 PASS。
#   这一档专门测「上一次调用会不会污染下一次」。要防的情形:
#   融合调用把 conv 的 wdma 掐死 -> wdma_done 永不来 -> 一族状态留在上次的值上 ->
#   紧随的普通 conv 第一个像素块没被写(§9.18)。
#   ⚠ 它【测不出】这种状态残留 —— tb 两侧的几何和权重一样,残留状态恰好等于正确状态(§9.19)。
#     它守的是「两次调用之间不许互相污染」这条契约的其余部分。
mixed() {
  local out=/tmp/ra_mixed
  OUT=$out TIER="$BASE -DTB_MIXED -DTB_MULTI_RUN=4 -DTB_POLL_MAX=20000" bash $R > "$out.log" 2>&1
  local np nf
  np=$(grep -acE "PASS \(|MIXED .*PASS" "$out.log")
  nf=$(grep -acE "FAIL|TIMEOUT" "$out.log")
  if [ "$np" -eq 4 ] && [ "$nf" -eq 0 ]; then
    printf "  %-34s %-8s %-12s ✓
" "混合序列(融合↔普通 conv)" "PASS" "4/4 轮"; pass=$((pass+1))
  else
    printf "  %-34s %-8s %-12s ✗ 期望 4 PASS / 0 FAIL
" "混合序列(融合↔普通 conv)" "FAIL" "$np PASS/$nf FAIL"; fail=$((fail+1))
  fi
}
mixed

echo
echo "  conv 独立那一行要单独跑(不同 tb):"
echo "    bash src/operator/ops/convdw/tb/run_convdw_e2e.sh   # 期望 1152/1152, done @cnt=343"
echo
echo "== 通过 $pass,不符合预期 $fail =="
[ "$fail" -eq 0 ]
