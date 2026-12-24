#!/bin/bash
#-----------------------------------------------------------------
# run_stage1_bringup.sh —— ZCU102 阶段①【新板首次亮机探针】:片上 BRAM(无 DDR4/无算子)
#   一键导出→编 hello→摆 staging→调 Vivado 出 zcu102_top.bit。
#   日常构建:导出工程里用导出器生成的 fpga/zcu102/scripts/run_stage2.sh(纯 PS 平台 + 导出的算子);
#   主仓库的 bit 用 fpga/zcu102_psddr/build_*_pso*.tcl(Linux 那颗是 build_linux_pso.tcl)。本脚本仅移植新板时验"这板活没活"。
#   主仓库以前的 run_stage2.sh(PL DDR4 + 全算子 + Linux,--stage-only 的【导出 RTL】是它的前置)2026-12-09 删了。
# 用法:
#   ./run_stage1_bringup.sh                 全流程(导出+软件+综合到 bitstream)
#   OPS='["conv","pool"]' ./run_stage1_bringup.sh   换算子组合(JSON 数组)
#   TOUT_TIER=16 WIN='{"elem":2,"matrix":3,"pool":4}' OPS='["elem","matrix","pool"]' ./run_stage1_bringup.sh --stage-only
#                                           全局 Tout 档(默认 8)和每个算子的 CSR 窗口号(默认自动分配);
#                                           以前 TinyStories 那颗 PL bit 的导出就是这一条(tinystories/ 2026-12-09 删了;
#                                           TinyStories 现在跑 zcu102_deit_pso.bit,见 models/deploy/tinystories.json)
#   PROG=xxx.c ./run_stage1_bringup.sh      换裸机程序(默认 hello_uart.c)
#   ./run_stage1_bringup.sh --stage-only    只摆 staging 不跑 Vivado
# 产物: $STAGE/zcu102_top.bit + 时序/资源报告
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
FPGA=$(cd "$HERE/.." && pwd)                 # fpga/zcu102
GEN=$(cd "$FPGA/../genesys2" && pwd)         # 共用的板级通用件(见文末说明)
ROOT=$(cd "$FPGA/../.." && pwd)              # 仓库根
STAGE="${STAGE:-/mnt/c/qsoc_fpga/zcu102_stage1}"   # Vivado 工作区(放 C: 盘,Windows 侧路径干净)
VIVADO="${VIVADO:-/mnt/c/AMDDesignTools/2025.2/Vivado/bin/vivado.bat}"
OPS="${OPS:-[\"pool\"]}"                     # 阶段①默认最小算子
PROG="${PROG:-hello_uart.c}"
#   工具链用 sdk/baremetal/riscv_env.sh 定位(两套三元组都认)。
#     不写死 riscv64-unknown-elf-gcc(只装 xPack 的机器上没有它)。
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
#   读 TOUT_TIER / WIN 两个环境变量:以前 tinystories/README.md(2026-12-09 删了)的导出命令靠它们定全局 Tout 档和窗口分配,
#     不读的话导出的是全局 Tout8、窗口自动分配的工程,和 ts_pfrow.bin 对不上。
#     不设这两个变量时 = tout_tier=8、不传 op_win。
tier = int(os.environ.get("TOUT_TIER") or 8)
win  = json.loads(os.environ.get("WIN") or "null")
ep.export(ops, os.path.join(stage, "export"), tout_tier=tier, op_win=win)
print("导出 OK:", ops, "tout_tier =", tier, "op_win =", win)
EOF

echo "== [2/4] 编裸机程序 $PROG → mem_init.hex(256KB BRAM 链接脚本) =="
BM="$ROOT/sdk/baremetal"
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
    -Wall -T "$GEN/sw/link_bram.ld" \
    "$BM/crt0.S" "$BM/examples/$PROG" -o "$STAGE/prog.elf" -lgcc
python3 "$ROOT/scripts/make_hex.py" "$STAGE/prog.elf" "$STAGE/mem_init.hex" 0x80000000 >/dev/null
echo "OK: $(wc -l < "$STAGE/mem_init.hex") 行 hex"

echo "== [3/4] 摆 staging =="
cp -r "$STAGE/export/rtl" "$STAGE/rtl"
cp    "$STAGE/export/rtl.f" "$STAGE/rtl.f"
mkdir -p "$STAGE/fpga_rtl"
# 板级通用 RTL(axi4_bram / axi_router2)与 Genesys2 端口共用同一份源,不复制以免分叉
cp "$GEN/rtl/axi4_bram.v" "$GEN/rtl/axi_router2.v" "$STAGE/fpga_rtl/"
cp "$FPGA/rtl/zcu102_top.v"      "$STAGE/fpga_rtl/"
cp "$FPGA/constrs/zcu102.xdc"    "$STAGE/"
cp "$FPGA/scripts/build_stage1.tcl" "$STAGE/"

[ "$1" = "--stage-only" ] && { echo "staging 就绪: $STAGE"; exit 0; }

echo "== [4/4] Vivado 批处理(综合→布线→bitstream,pool 单算子约 15-40 分钟) =="
cd "$STAGE"
# .bat 必须经 cmd.exe 调(bash 直接执行会按 shell 解释);cmd 继承映射后的 C: 工作目录
VIVADO_WIN=$(wslpath -w "$VIVADO")
# 引号:按 argv 传,cmd.exe 自己拼,别自己再包一层引号。写成 cmd.exe /c "\"$VIVADO_WIN\" ..." 时
#   WSL 的 interop 把整串当**一个** argv 交给 cmd.exe,那对转义引号就成了字面量,于是 cmd 报
#     '"C:\AMDDesignTools\...\vivado.bat"' is not recognized as an internal or
#     external command
#   而且是在**导出/编程序/摆 staging 三步都成功之后**才报。
#   ⚠ 若你的 Vivado 装在带空格的路径下,改用 `cmd.exe /c call "<短路径>"`
#     或先 `subst` 映射一个盘符 —— 别回去加转义引号。
/mnt/c/Windows/System32/cmd.exe /c "$VIVADO_WIN" -mode batch -source build_stage1.tcl -log vivado.log -journal vivado.jou
echo "== 完成:$STAGE/zcu102_top.bit"
grep -E 'WNS|CRITICAL' "$STAGE/vivado.log" | tail -5 || true
