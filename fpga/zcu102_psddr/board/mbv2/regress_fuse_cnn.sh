#!/bin/bash
# regress_fuse_cnn.sh -- 融合 bit 的【跨模型回归】:VGG16 与 ResNet-20 必须照旧过。
#
#   为什么这一步不能省:convdw_shell 是【替换】而不是并列 —— 这颗 bit 里没有独立的
#   conv_shell 也没有 dw_shell(并列要再来一套 1x1 通路,OOC 实测整片 DSP 93.8%,
#   布不下)。三个 CNN 模型现在共用 convdw,靠的是「fuse_en=0 时它与 conv_shell 逐位相同」。
#   那个结论原是在 iverilog 上验的(端到端 tb 1152/1152、done @cnt=343,验过三次);
#   全部 tb 迁到 Verilator 后已在 Verilator 5.038 上复验,同样 1152/1152、
#   done @cnt=343 ——
#   **仿真结论不等于硅片结论**,所以要在板上兑现一次。
#
#   VGG/ResNet 的固件【不需要任何改动】:它们从不碰 dw 的 CSR 窗口,而 reg19 上电是 0
#     (fuse_en=0 且 dw_solo=0 → 写通道归 conv),正是它们要的行为。
#     顺带:MobileNetV2 的融合固件跑完最后一层(L51,非 dw)时会把 reg19 写回 0,
#     所以哪怕不重烧 bit 直接接着跑 VGG 也是干净的 —— 但下面照旧每步重烧,别依赖这个。
#
#   用法: bash fpga/zcu102_psddr/board/mbv2/regress_fuse_cnn.sh
set -u
. "$(dirname "${BASH_SOURCE[0]}")/board_env.sh"
BIT=${BIT:-$PSD/zcu102_cnn_pso_fuse.bit}
[ -f "$BIT" ] || { echo "没有 $BIT —— 先建:powershell -File fpga/zcu102_psddr/run_cnn_ps.ps1 -Cfg fuse"; exit 1; }

for m in vgg16 resnet20; do
  echo "=============== $m on zcu102_cnn_pso_fuse.bit ==============="
  prog_bit "$BIT" "$OUTD/prog_regress_$m.log"
  cd "$A" || exit 1
  # 不加 --skip-weights:这块 DDR 里现在是 MobileNetV2 的 blob,得重新灌
  PYTHONIOENCODING=utf-8 python aivado.py deploy "$m" 2>&1 | tail -14
  echo
done
echo "判据:"
echo "  VGG16     -> feat byte-exact 2/2"
echo "  ResNet-20 -> resF byte-exact PASS;hw==golden 要 20/20 的前提是【bit 带 POOL_AVG_FLOOR】"
echo "               不带这个宏时硬件 pool avg 走 round,会翻 14/20 -> 6/20(不是融合的问题)。"
echo "               交付的 zcu102_cnn_pso_pdw.bit 也不带它 —— ResNet 平时跑 zcu102_cnn_pso_p32fb64.bit。"
echo "两者都过,才算「融合 bit 对三个 CNN 模型都是可交付的」。"
