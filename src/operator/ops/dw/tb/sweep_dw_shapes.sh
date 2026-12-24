#!/bin/bash
# sweep_dw_shapes.sh -- 把【MobileNetV2 真实的 10 种 depthwise 形状】全部跑一遍逐位对拍。
#
# 为什么要有这个:板上 17 个 depthwise 层【全都】是 k=3 p=1、宽度最大 112,而宽度 8、Px=0
#   的小形状覆盖不到行缓冲深度(按地址位宽开会是 2^18 拍 = 64Mbit,片上放不下)和
#   AXI 4KB 跨页 —— 这两类错小形状永远碰不到、上板才暴露。
#
# 每个形状后面跟着的是它在网络里对应的层(通道数只影响调用次数,不影响引擎行为:
#   引擎一次算一个 32 通道组)。BOFF 把 base 推离 4KB 边界,逼引擎真的去切 burst。
#
# HCAP:把输出高度截到这么多行(默认 16),否则 112x112 那个形状光 golden 就是 360 万次
#   整数乘加,跑满要很久(iverilog 近一小时;Verilator 快得多但仍不必跑满)。
#   截高【不影响本 tb 想验的东西】:行缓冲深度、4KB 切块、
#   槽位递推都只跟【宽度/步长/对齐】有关,16 行已经让 row_head 绕了 5 圈以上。
#   真实高度的那一版单独跑(HCAP=0),放到综合的三小时里做。
set -u
cd "$(dirname "$0")" || exit 1
HCAP=${HCAP:-16}

#        WIN HOUT  S PX   说明
SHAPES=(
  "112 112 1 1   cout=32   (第一层 dw)"
  "112  56 2 1   cout=96"
  " 56  56 1 1   cout=144"
  " 56  28 2 1   cout=144"
  " 28  28 1 1   cout=192  x2"
  " 28  14 2 1   cout=192"
  " 14  14 1 1   cout=384 x4 / 576 x2"
  " 14   7 2 1   cout=576"
  "  7   7 1 1   cout=960  x3"
  "  8   6 1 0   (Px=0 的小形状)"
)

pass=0; fail=0
for s in "${SHAPES[@]}"; do
  set -- $s
  W=$1; H=$2; ST=$3; P=$4; shift 4
  if [ "$HCAP" -gt 0 ] && [ "$H" -gt "$HCAP" ]; then H=$HCAP; fi
  for BO in 0 32; do          # 0 = 4KB 对齐;32 = 偏一拍,强制跨页切块
    out=$(WIN=$W HOUT=$H S=$ST PX=$P BOFF=$BO bash ./run_dw_engine.sh 2>&1)
    if echo "$out" | grep -q "DW ENGINE PASS"; then
      pass=$((pass+1))
      echo "  PASS  win=$W hout=$H s=$ST px=$P boff=$BO   $(echo "$out" | grep -o 'rd_burst=[0-9]*(max [0-9]*)')  $*"
    else
      fail=$((fail+1))
      echo "  FAIL  win=$W hout=$H s=$ST px=$P boff=$BO   $*"
      echo "$out" | sed 's/^/        /' | head -8
    fi
  done
done
echo "==== dw shape sweep: $pass passed, $fail failed ===="
[ "$fail" -eq 0 ]
