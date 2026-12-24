#!/bin/bash
# run_conv_w4_layers.sh —— INT4 权重档(W4A8,CONV_WT_FMT_SET=16'h0001)上真实层切片的对拍,交付的两档阵列都跑:
#   models/w4_layer_cosim.py 从 W4 整数流程(GPTQ 的 npz)切一层的一块(第 0 张图、真实输入、前 ROWS 行 / 列、前 CO_MAX 个输出通道),
#   tb_convint8_pc 用 TB_DATA_DIR 读进来、权重按半字节打包(TB_WT_INT4),判据两条:
#     ① 台自己的「端到端 PASS」= RTL 输出 == Python 整数 golden(逐位);
#     ② LEAN-COSIM conv: PASS = Lean 的 i8ref(Int8Mac / Int4Weight 那一套定义)重算 == RTL 输出(formal/cosim/run_conv.sh)。
#   在 WSL / Linux 里跑:
#       VGG_NPZ=<dir>/vgg16_pc_w4.npz R50_NPZ=<dir>/resnet50_pc_w4.npz AIVADO_MODEL_DIR=<dir> \
#           bash formal/cosim/run_conv_w4_layers.sh
#       TIERS="t64" CASES="vgg:0 r50:0" bash formal/cosim/run_conv_w4_layers.sh     # 只跑几个
#       NEG=1 ...:反向对照 —— 同一个切片在 INT8 档(不带 CONV_WT_FMT_SET)上跑,必须 FAIL
#   CASES 的写法:vgg:<层号 0..12> / r50:<op 号>(0 = 茎层,按部署的 im2col 1×1 跑;-1 = 分类层 FC)。
#   AIVADO_MODEL_DIR:ResNet-50 的 imagenette2-320/(切片要从第 0 张验证图算真实输入)。
#   判据行(每组一行):W4-LAYER <档> <切片>: PASS / FAIL;最后一行 W4-LAYERS: PASS (n/n) / FAIL
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
: "${VGG_NPZ:?VGG_NPZ=<vgg16_pc_w4.npz>}"
: "${R50_NPZ:?R50_NPZ=<resnet50_pc_w4.npz>}"
OUTB=${OUT:-/tmp/lean_cosim/conv_w4}
mkdir -p "$OUTB/data"
#   交付 CNN bit 的算子侧宏集:32×32 = build_cnn_pso_p32.tcl,64×32 = build_cnn_pso_p64.tcl(Tin 64、1 MB 权重缓存)
PCFIX="-DCI8_NARROW_ACC -DI8_PC_GRP_FROM_DAT -DI8_PC_PARAM_INTERLOCK -DI8_DAT_ADDR -DSPLIT_POW2_SHIFT"
T32="-DTOUT_T32 -DCI8_TIN_T32 -DTIN_T32 $PCFIX"
T64="-DTOUT_T32 -DCI8_TIN_T64 -DTIN_T64 -DCI8_ARR_TIN=64 -DCI8_ARR_TOUT=32 -DWT_BUF_LOG2_OVR=23 $PCFIX"
W4="-DCONV_WT_FMT_SET=16'h0001 -DTB_WT_INT4"
CASES=${CASES:-"vgg:0 vgg:4 vgg:12 r50:0 r50:29 r50:48 r50:49 r50:-1"}
TIERS=${TIERS:-"t32 t64"}

rc=0; n=0; ok=0
for c in $CASES; do
  kind=${c%%:*}; li=${c#*:}
  d="$OUTB/data/${kind}_${li}"
  npz=$([ "$kind" = vgg ] && echo "$VGG_NPZ" || echo "$R50_NPZ")
  python3 "$ROOT/models/w4_layer_cosim.py" "$kind" "$npz" "$d" "$li" "${ROWS:-4}" "${CO_MAX:-64}" || { echo "W4-LAYER slice $c: 切片失败"; rc=1; continue; }
done
for tier in $TIERS; do
  TM=$([ "$tier" = t32 ] && echo "$T32" || echo "$T64")
  for c in $CASES; do
    kind=${c%%:*}; li=${c#*:}
    d="$OUTB/data/${kind}_${li}"
    [ -f "$d/shape.txt" ] || continue
    if [ -n "${NEG:-}" ]; then FMT="-DTB_WT_INT4"; tag="NEG"; else FMT="$W4"; tag="W4"; fi
    o="$OUTB/${tier}_${tag}_${kind}_${li}"
    n=$((n+1))
    TIER="$TM $FMT -DTB_DATA_DIR=\"$d\" $(cat "$d/shape.txt")" OUT="$o" bash "$HERE/run_conv.sh" > "$o.log" 2>&1
    r=$?
    v="FAIL"
    if [ $r = 0 ] && grep -q "端到端 PASS" "$o.log" && grep -q "LEAN-COSIM conv: PASS" "$o.log"; then v="PASS"; fi
    if [ -n "${NEG:-}" ]; then
      #   反向对照:INT8 档读半字节打包的权重,必须对不上
      if [ "$v" = FAIL ]; then v="PASS (反向对照:INT8 档上对不上,对的)"; ok=$((ok+1)); else v="FAIL (反向对照没抓到)"; rc=1; fi
    else
      [ "$v" = PASS ] && ok=$((ok+1)) || rc=1
    fi
    echo "W4-LAYER $tier $kind:$li ($(head -c 200 "$d/shape.txt" | tr -d '\n')): $v"
    grep -aE "TB_DATA_DIR:|端到端|LEAN-COSIM" "$o.log" | head -4 | sed 's/^/    /'
  done
done
[ "$n" -gt 0 ] || rc=1   # 一个切片都没跑也算失败
[ $rc = 0 ] && echo "W4-LAYERS: PASS ($ok/$n)" || echo "W4-LAYERS: FAIL ($ok/$n)"
exit $rc
