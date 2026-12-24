#!/bin/bash
# fusecmp.sh <prog.bin> <tag> -- 融合 bit 的判据。
#   和 dumpcmp.sh 的区别只有一条:被融合掉的 pointwise 层【没有 DRAM 输出】,固件对它打
#   " sum=FUSED" 而不是一个数。那一层的正确性由【下一层(dw)】兑现 —— dw 的输出是真写了
#   DRAM 的,而它的每一个字节都取决于 conv 流给它的每一个字节。
#   所以判据是:
#     (1) 抓到的层数必须 == 52(空文件 diff 空文件会判成"通过",骗过一次);
#     (2) FUSED 的层数必须 == 预期的 15(多了/少了说明融合判定变了,得知道);
#     (3) 其余 37 层的 sum 必须与 py_sum52.txt 【逐字节相同】。
#   ⚠ 不许拿缓冲里的残留数据给 FUSED 层算 sum 充数:那个值既可能碰巧对上也可能对不上,
#     两种都是误导。宁可少 15 个判据点,也不要 15 个假的。
set -u
. "$(dirname "${BASH_SOURCE[0]}")/board_env.sh"
PROG=$1; TAG=$2
BIT=${BIT:-$PSD/zcu102_cnn_pso_fuse.bit}
EXP_FUSED=${EXP_FUSED:-15}
# DRYPARSE=1:跳过烧 bit 和串口抓取,直接拿现成的 trace_$TAG.layers 走对拍逻辑。
#   用途是【测这个脚本自己】—— 判据脚本本身有 bug 的话,一次上板就白跑了
#   (而一颗 bit 要综合几小时)。
if [ "${DRYPARSE:-0}" = "1" ]; then
  echo "[$TAG] DRYPARSE:只跑对拍逻辑,不碰板子"
  T="$OUTD/trace_$TAG.layers"
else
  prog_bit "$BIT" "$OUTD/prog_$TAG.log"
  powershell -NoProfile -ExecutionPolicy Bypass -File "$MW/runcap_mbv2.ps1" \
    -Blob "$AW/models/mobilenetv2_im2col.bin" \
    -X0   "$AW/models/mobilenetv2_x0_im2col.bin" \
    -Prog "$AW/sdk/baremetal/build/$PROG" -CapSec 200 \
    > "$OUTD/cap_$TAG.txt" 2>&1
  T="$OUTD/trace_$TAG.layers"
  tr -d '\r' < "$OUTD/cap_$TAG.txt" | grep -aE "^L[0-9]+" > "$T"
fi
n=$(wc -l < "$T")
nf=$(grep -c "sum=FUSED" "$T" || true)
# pred/logit 只用来打印,不是判据;DRYPARSE 下没有 cap 文件,所以先判存在再取。
p=''
if [ -f "$OUTD/cap_$TAG.txt" ]; then
  p=$(tr -d '\r' < "$OUTD/cap_$TAG.txt" | grep -ao 'pred=[0-9]* logit=[0-9-]*')
fi
echo "[$TAG] layers=$n fused=$nf  $p"
[ "$n" -eq 52 ] || { echo "[$TAG] FAIL: 只抓到 $n 层,不是 52 —— 这次运行无效"; exit 1; }
[ "$nf" -eq "$EXP_FUSED" ] || { echo "[$TAG] FAIL: FUSED 层数 $nf != 预期 $EXP_FUSED"; exit 1; }
# 逐层比对(跳过 FUSED)
bad=0; chk=0
while read -r ln; do
    idx=$(echo "$ln" | sed -n 's/^L\([0-9]*\).*/\1/p')
    got=$(echo "$ln" | grep -ao 'sum=0x[0-9a-f]*' | head -1 | cut -d= -f2)
    [ -z "$got" ] && continue                       # FUSED 层:没有 sum,跳过
    exp=$(grep -a "^L$idx sum=" "$M/py_sum52.txt" | cut -d= -f2)
    chk=$((chk+1))
    if [ "$got" != "$exp" ]; then
        echo "  L$idx 板=$got 参考=$exp  <<< 不一致"; bad=$((bad+1))
    fi
done < "$T"
echo "[$TAG] 比对了 $chk 层(其余 $nf 层被融合、无 DRAM 输出),不一致 $bad 层"
[ "$bad" -eq 0 ] && [ "$chk" -eq $((52-EXP_FUSED)) ] \
  && echo "[$TAG] ===== PASS:$chk/$chk 层逐字节等于整数参考 =====" \
  || { echo "[$TAG] ===== FAIL ====="; exit 1; }
