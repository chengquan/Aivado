#!/bin/bash
# bringup_fuse.sh -- 融合 bit 的上板流程,一条命令跑完。
#
#   用法:  bash fpga/zcu102_psddr/board/mbv2/bringup_fuse.sh [variant]
#            variant = fuse(默认,15 对单条带) | multistrip(再加 L3->L4) | multistrip_stem
#
#   顺序是有讲究的:
#     1. 先跑【判据】(dump 版固件),因为它决定这颗 bit 到底对不对;
#     2. 再跑【计时】(干净的 -DPROF 版),因为 dump 版的 UART 打印会把墙钟撑大
#        —— 项目里吃过这个亏:VGG 的 22ms 系列全是被 DBGCFG 打印吹大 2.5 倍的假数
#        (见 memory 的 vgg-batching-latency-fix)。所以时间只认不带 dump 的那一版。
#
#   ⚠ 每次运行完 loader 就死了(固件跑完停在死循环),所以每一步前面都要重烧 bit。
#   ⚠ 固件必须是 -DUSE_FUSE_OP 那版:融合 bit 里 dw 的 CSR 在 convint8 窗口【内部】的
#     128..191 子窗口,不是 ACC_WIN_DEPTHWISE(5)。拿非融合固件跑它,CSR 会写进空窗口、
#     done 永远不来(表现是 run_dw 超时,不是算错)。
set -u
. "$(dirname "${BASH_SOURCE[0]}")/board_env.sh"
VAR=${1:-fuse}
case "$VAR" in
  fuse)            EXPF=15 ;;   # 15 对单条带
  multistrip)      EXPF=16 ;;   # + L3->L4
  multistrip_stem) EXPF=17 ;;   # + L0->L1
  *) echo "未知 variant: $VAR (fuse|multistrip|multistrip_stem)"; exit 2 ;;
esac
BIT=${BIT:-$PSD/zcu102_cnn_pso_fuse.bit}
[ -f "$BIT" ] || { echo "没有 $BIT —— 先建:powershell -File fpga/zcu102_psddr/run_cnn_ps.ps1 -Cfg fuse"; exit 1; }
for f in "$A/sdk/baremetal/build/mbv2_${VAR}.bin" "$A/sdk/baremetal/build/mbv2_${VAR}_dump.bin"; do
  [ -f "$f" ] || { echo "缺固件 $f —— 先跑 sdk/baremetal/build_mbv2_variants.sh"; exit 1; }
done

echo "=============== 1/2 判据:逐层全字节对拍(EXP_FUSED=$EXPF) ==============="
BIT=$BIT EXP_FUSED=$EXPF \
  bash "$M/fusecmp.sh" "mbv2_${VAR}_dump.bin" "$VAR" || {
    echo "### 判据没过 —— 时间就不用量了,先查数值 ###"; exit 1; }

echo
echo "=============== 2/2 计时:干净固件(无 dump 打印) ==============="
prog_bit "$BIT" "$OUTD/prog_bringup.log"
cd "$A" || exit 1
PYTHONIOENCODING=utf-8 python aivado.py deploy mobilenetv2 --skip-weights \
  --prog "sdk/baremetal/build/mbv2_${VAR}.bin" 2>&1 | tail -12

echo
echo "对照基线(交付 bit / 非融合固件):tot_cyc=1,127,308  calls=63  pred=217 logit=99"
echo "预期(融合 15 对):9.0~10.0ms —— 省 2.0~3.0ms、付 190x389=0.74ms"
echo "★run-to-run 抖动约 0.1%,别把 <0.1% 的差当成变化。"
