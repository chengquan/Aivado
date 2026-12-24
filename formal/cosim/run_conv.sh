#!/bin/bash
# run_conv.sh —— INT8 卷积端到端对拍:
#   现有的 tb_convint8_pc(conv_shell + 行为级 DRAM,随机激活 / 权重)照常跑,带 +lean_dump 把输入和 RTL 实际写回的
#   输出导出来;i8ref 用 Lean 证明里的同一套定义(convAt、runGroup、requant*)重算,和 RTL 的输出逐个比。
#   在 WSL / Linux 里跑:
#       bash formal/cosim/run_conv.sh                                      # 默认档 Tin16/Tout8,pc_mode=1
#       TIER='-DTB_PC_MODE=0 -DTB_RELU=1' bash formal/cosim/run_conv.sh    # 整层右移 + ReLU
#       # 交付的 CNN bit 的配置(fpga/zcu102_psddr/build_cnn_pso_p32.tcl):阵列档位 + 三个 pcfix 宏,少了后三个测的是旧支路
#       TIER='-DTOUT_T32 -DCI8_TIN_T32 -DTIN_T32 -DCI8_NARROW_ACC -DI8_PC_GRP_FROM_DAT -DI8_PC_PARAM_INTERLOCK -DI8_DAT_ADDR -DSPLIT_POW2_SHIFT' \
#           bash formal/cosim/run_conv.sh
#       # 尾组不满(CHout 不是 TOUT 的倍数、寄存器填原值、尾组权重紧排;任一档、可加 INT4 / pc_mode 0):
#       TIER='-DTB_CHOUT=21 -DTB_CHOUT_REG=21 -DTB_WT_COMPACT_TAIL' bash formal/cosim/run_conv.sh
#   判据行:LEAN-COSIM conv: PASS(另外会带出 tb 自己的 PASS / FAIL 行)
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
export OUT=${OUT:-/tmp/lean_cosim/conv}
mkdir -p "$OUT"
[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"

(cd "$ROOT/formal" && lake build i8ref) || exit 1

# 编译 + 跑一遍(tb 自己的 golden 判据)
# 先看构建脚本自己的退出码,不用 `run_e2e_src.sh | grep … || exit 1`:管道的退出码是 grep 的,编译失败时 grep 照样匹配到
#   「compile errors」那一行,后面会拿 $OUT/vl/e2e 里上一次编出来的旧程序导出数据、判成 PASS。
bash "$ROOT/src/operator/ops/conv/tb/run_e2e_src.sh" > "$OUT/e2e_run.log" 2>&1; E2E_RC=$?
grep -E "PASS|FAIL|TIMEOUT|compile|STATUS.berr" "$OUT/e2e_run.log"
[ "$E2E_RC" = 0 ] || { echo "LEAN-COSIM conv: FAIL (run_e2e_src.sh rc=$E2E_RC)"; exit 1; }
# 反向对照的台(TB_EXPECT_SCALE_ERR:没编进 CHANNEL 却写 pc_mode = 1;TB_EXPECT_REFUSE:起跑检查应当拒绝)输出本来就不对,
#   判据只看台自己的那一行(run_e2e_src.sh 的退出码就是它),不拿 Lean 复算去比输出(比了必然 FAIL)
case " ${TIER:-} " in *TB_EXPECT_SCALE_ERR*|*TB_EXPECT_REFUSE*)
  echo "LEAN-COSIM conv: PASS (反向对照:判据是台自己的那一行)"; exit 0;;
esac
# 再跑一遍,导出数据
(cd "$ROOT/src" && "$OUT/vl/e2e" +lean_dump="$OUT/lean_dump.txt" | grep -E "lean dump|TIMEOUT")
[ -s "$OUT/lean_dump.txt" ] || { echo "没有导出 lean_dump.txt"; exit 1; }
R=$("$ROOT/formal/.lake/build/bin/i8ref" conv "$OUT/lean_dump.txt")
echo "$R"
echo "$R" | grep -q "LEAN-COSIM conv: PASS"
