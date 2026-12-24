#!/bin/bash
#-----------------------------------------------------------------
# run_stage1_bringup.sh —— 阶段①【新板首次亮机探针】:片上 BRAM(无 DDR/无算子)
#   一键导出→编 hello→摆 staging→调 Vivado 出 genesys2_top.bit。
#   ★日常构建用 run_stage2.sh(DDR3+全算子+Linux);本脚本仅移植新板时验"这板活没活"。
#   ★但 --stage-only 的【导出 RTL】步骤是 run_stage2.sh 的前置,勿删。
# 用法:
#   ./run_stage1_bringup.sh                 全流程(导出+软件+综合到 bitstream)
#   OPS='["conv","pool"]' ./run_stage1_bringup.sh   换算子组合(JSON 数组)
#   PROG=xxx.c ./run_stage1_bringup.sh      换裸机程序(默认 hello_uart.c)
#   ./run_stage1_bringup.sh --stage-only    只摆 staging 不跑 Vivado
# 产物: $STAGE/genesys2_top.bit + 时序/资源报告
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
FPGA=$(cd "$HERE/.." && pwd)                 # fpga/genesys2
ROOT=$(cd "$FPGA/../.." && pwd)              # 仓库根
STAGE="${STAGE:-/mnt/c/qsoc_fpga/stage1}"    # Vivado 工作区(放 C: 盘,Windows 侧路径干净)
VIVADO="${VIVADO:-/mnt/c/AMDDesignTools/2025.2/Vivado/bin/vivado.bat}"
OPS="${OPS:-[\"pool\"]}"                     # 阶段①默认最小算子
PROG="${PROG:-hello_uart.c}"
#   ★2026-09-25:工具链用 sdk/baremetal/riscv_env.sh 定位(两套三元组都认)。
#     原先写死 riscv64-unknown-elf-gcc,只装 xPack 的机器上一律「缺 riscv 工具链」退出。
. "$ROOT/sdk/baremetal/riscv_env.sh" || exit 1
CC="${RV}gcc"

[ -f "$VIVADO" ] || { echo "找不到 Vivado: $VIVADO(可用 VIVADO= 覆盖)"; exit 1; }

echo "== [1/4] 导出算子组合 $OPS 的自包含工程 =="
rm -rf "$STAGE"; mkdir -p "$STAGE"
export QSOC_ROOT="$ROOT"
QT_QPA_PLATFORM=offscreen python3 - "$STAGE" "$OPS" <<'EOF'
import sys, os, json
stage, ops = sys.argv[1], json.loads(sys.argv[2])
sys.path.insert(0, os.path.join(os.environ["QSOC_ROOT"], "gui"))
sys.path.insert(0, os.path.join(os.environ["QSOC_ROOT"], "src/operator/top"))
import export_project as ep
ep.export(ops, os.path.join(stage, "export"), tout_tier=8)
print("导出 OK:", ops)
EOF

echo "== [2/4] 编裸机程序 $PROG → mem_init.hex(256KB BRAM 链接脚本) =="
BM="$ROOT/sdk/baremetal"
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
    -Wall -T "$FPGA/sw/link_bram.ld" \
    "$BM/crt0.S" "$BM/examples/$PROG" -o "$STAGE/prog.elf" -lgcc
python3 "$ROOT/scripts/make_hex.py" "$STAGE/prog.elf" "$STAGE/mem_init.hex" 0x80000000 >/dev/null
echo "OK: $(wc -l < "$STAGE/mem_init.hex") 行 hex"

echo "== [3/4] 摆 staging =="
cp -r "$STAGE/export/rtl" "$STAGE/rtl"
cp    "$STAGE/export/rtl.f" "$STAGE/rtl.f"
mkdir -p "$STAGE/fpga_rtl"
cp "$FPGA/rtl/"*.v            "$STAGE/fpga_rtl/"
cp "$FPGA/constrs/genesys2.xdc" "$STAGE/"
cp "$FPGA/scripts/build_stage1.tcl"    "$STAGE/"

[ "$1" = "--stage-only" ] && { echo "staging 就绪: $STAGE"; exit 0; }

echo "== [4/4] Vivado 批处理(综合→布线→bitstream,pool 单算子约 15-40 分钟) =="
cd "$STAGE"
# .bat 必须经 cmd.exe 调(bash 直接执行会按 shell 解释);cmd 继承映射后的 C: 工作目录
VIVADO_WIN=$(wslpath -w "$VIVADO")
# ★2026-10-02 修引号:原来写成 cmd.exe /c "\"$VIVADO_WIN\" ..." —— WSL 的 interop
#   把整串当**一个** argv 交给 cmd.exe,那对转义引号就成了字面量,于是 cmd 报
#     '"C:\AMDDesignTools\...\vivado.bat"' is not recognized as an internal or
#     external command
#   而它是在**导出/编程序/摆 staging 三步都成功之后**才炸的,每次都像"就快成了"。
#   正解:别自己再包一层引号,按 argv 传,cmd.exe 自己拼。
#   ⚠ 若你的 Vivado 装在带空格的路径下,改用 `cmd.exe /c call "<短路径>"`
#     或先 `subst` 映射一个盘符 —— 别回去加转义引号。
/mnt/c/Windows/System32/cmd.exe /c "$VIVADO_WIN" -mode batch -source build_stage1.tcl -log vivado.log -journal vivado.jou
echo "== 完成:$STAGE/genesys2_top.bit"
grep -E 'WNS|CRITICAL' "$STAGE/vivado.log" | tail -5 || true
