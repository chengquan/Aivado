#!/bin/bash
# run_rsz_neg.sh —— 位宽转换器对拍的反向对照(formal/README.md §5.20):每个变异一份临时的 src(rsz_mutate.py),挑能触发它的配置和时序跑,
#   应当每一组都 FAIL。另外:写响应只在 WB 态收(OLDB)在「BREADY 一直是 1」的上游下应当全部 PASS(交付的 bit 的上游就是这样)。
#       bash formal/cosim/run_rsz_neg.sh
#   环境变量:T=<放临时 src 的目录,默认 /tmp/rsz_neg>、OUT(同 run_rsz.sh,默认 /tmp/lean_cosim_neg)
#   每个变异先打印改动后的那一行(确认变异真的落在文件上),再打一行矩阵的结论;最后一行 LEAN-COSIM rsz-neg: PASS / FAIL。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
T=${T:-/tmp/rsz_neg}
export OUT=${OUT:-/tmp/lean_cosim_neg}
mkdir -p "$T" "$OUT"
rc=0
run() {  # 名字  配置  时序  BMODES  预期
  local name=$1 cfgs=$2 times=$3 bm=$4 exp=$5
  python3 "$HERE/rsz_mutate.py" "$ROOT" "$T/$name" "$name" > "$T/$name.diff" 2>&1 || { echo "[$name] MUTATION DID NOT APPLY: $(cat "$T/$name.diff")"; rc=1; return; }
  echo "[$name → 应当 $exp] $(grep -c '^  +' "$T/$name.diff") 处改动: $(grep '^  +' "$T/$name.diff" | head -1 | cut -c1-90)"
  SRCROOT="$T/$name" TAG=_$name CFGS="$cfgs" TIMES="$times" BMODES="$bm" SEEDS="1 2" EXPECT=$exp MAXSHOW=1     bash "$HERE/run_rsz.sh" > "$T/$name.log" 2>&1 || rc=1
  grep -v "^S[0-9]" "$T/$name.log" | sed 's/^/    /' | cut -c1-330
}
ALL="128:32:0 256:128:1 32:128:0 64:128:0"
run OLDB    "$ALL"                 "+rlat=1|+blat=3 +swstall=40" "1" FAIL
run OLDB    "$ALL"                 "+rlat=1|+blat=3 +swstall=40" "0" PASS
run DNLEN   "128:32:0 256:128:1"   "+rlat=1"                      "0" FAIL
run DNSLICE "128:32:0"             "+rlat=1"                      "0" FAIL
run DNSKID  "128:32:0 256:128:0"   "+mrstall=100"                 "0" FAIL
run DNSKID2 "256:128:1"            "+mrstall=100"                 "0" FAIL
run DNFULL  "256:128:1"            "+rlat=40 +srgap=110"          "0" FAIL
run DNRLAST "128:32:0"             "+rlat=1"                      "0" FAIL
#   降宽拆段(2026-12-09):+ovf=1 发折算后超过 256 拍的读写。拆段之前的转换器挂死 / 数据错;两处拆段的变异各自被抓到
run OLDSPLIT  "128:32:0 256:64:0 256:128:1" "+ovf=1 +rlat=1|+ovf=1 +blat=3 +swstall=40" "0" FAIL
run SPLITB    "128:32:0 256:64:0"           "+ovf=1 +rlat=1"                               "0" FAIL
run SPLITADDR "128:32:0 256:64:0"           "+ovf=1 +rlat=1"                               "0" FAIL
run UPSUB   "32:128:0 64:128:0"    "+rlat=1"                      "0" FAIL
run UPLEN   "32:128:0"             "+rlat=1"                      "0" FAIL
run UPRSUB  "32:128:0 64:128:0 128:256:1"    "+rlat=1"               "0" FAIL
# ---- 升宽读路(描述符队列,UP_RD_PIPE)----
#   NONE = 不改的真设计:在会乱序返回的从机(+reorder)下应当全部 PASS(不同 ID 不叠加,所以从机没机会乱序)
run NONE      "32:128:1 64:128:1 128:256:1 32:256:1" "+reorder=64 +aridmod=2 +rlat=8 +srgap=20|+reorder=100 +aridmod=3 +rlat=20 +mrstall=60" "0" PASS
run UPOVR     "32:128:0 128:256:1"   "+mrstall=100"                             "0" FAIL
run UPSAMEID  "32:128:1 128:256:1"   "+reorder=64 +aridmod=2 +rlat=8 +srgap=20" "0" FAIL
run UPNEXTSUB "32:128:1 128:256:1"   "+aridmod=1 +rlat=20"                      "0" FAIL
run UPQOVF    "32:128:1 128:256:1"   "+aridmod=1 +rlat=40 +srgap=100"           "0" FAIL
run UPWACC  "32:128:0"             "+rlat=1"                      "0" FAIL
run WEARLY  "128:32:0"             "+rlat=1"                      "0" FAIL
[ $rc = 0 ] && echo "LEAN-COSIM rsz-neg: PASS (每个变异都按预期)" || echo "LEAN-COSIM rsz-neg: FAIL"
exit $rc
