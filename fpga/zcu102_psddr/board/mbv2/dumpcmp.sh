#!/bin/bash
# dumpcmp.sh <prog.bin> <tag> -- 起 PS + 烧 bit(缺省 zcu102_cnn_pso_pdw.bit,BIT= 可换)→ 灌 blob/x0/prog → 抓 52 层 dump。
#   行数必须 == 52 才算跑完:串口失败时抓到的是【空文件】,而两个空文件 diff 是"通过"——
#     就这么骗过一次。判据里必须有"东西确实产生了"这一条。
#   Git Bash on Windows(调 xsct.bat 和 powershell)。xsct 不在 PATH 上时:XSCT=/c/.../xsct.bat bash dumpcmp.sh ...
set -u
. "$(dirname "${BASH_SOURCE[0]}")/board_env.sh"
PROG=$1; TAG=$2
prog_bit "${BIT:-$PSD/zcu102_cnn_pso_pdw.bit}" "$OUTD/prog_$TAG.log"
powershell -NoProfile -ExecutionPolicy Bypass -File "$MW/runcap_mbv2.ps1" \
  -Blob "$AW/models/mobilenetv2_im2col.bin" \
  -X0   "$AW/models/mobilenetv2_x0_im2col.bin" \
  -Prog "$AW/sdk/baremetal/build/$PROG" -CapSec 200 \
  > "$OUTD/cap_$TAG.txt" 2>&1
tr -d '\r' < "$OUTD/cap_$TAG.txt" | grep -aE "^L[0-9]+" > "$OUTD/trace_$TAG.layers"
n=$(wc -l < "$OUTD/trace_$TAG.layers")
p=$(tr -d '\r' < "$OUTD/cap_$TAG.txt" | grep -ao 'pred=[0-9]* logit=[0-9-]*')
echo "[$TAG] layers=$n  $p"
[ "$n" -eq 52 ] || { echo "[$TAG] FAIL: 只抓到 $n 层,不是 52 —— 这次运行无效"; exit 1; }
