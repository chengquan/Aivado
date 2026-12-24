#!/bin/bash
# TS+ISA28 正典 staging(2026-08-25)——完全从仓库自举,复现 62ms/token 广播姿势 bit。
#   ① headless 导出(修复后生成器:MX_/EL_ 宽度链全带 TOUT_T* 全局兜底,勿用旧快照!)
#   ② 组装 staging(acc RTL + 板级胶水 + 正典 tcl[单旗 TOUT_T16 广播] + loader ROM)
#   ③ MIG ip_repo:复用现有或首次用 gen_ips.tcl 生成
# 用法:  ./stage_ts_isa28.sh            (staging 默认 /mnt/c/qsoc_fpga/stage_ts_isa28,ST= 可改)
# 然后:  Windows Vivado:  vivado -mode batch -source <ST>\build_ts_isa28.tcl
# 载荷:  Linux 镜像/磁盘/权重由 build_ts_linux_isa28.sh 生成;上板 board_ts_isa28.py。
# ★历史教训(勿回退):旧版本脚本从 C 盘 proj_ts2 快照拼 staging——快照里的 flat top 是
#   老版宽度链(无 TOUT_T* 兜底),广播档下 matrix/elem 壳 128/核 256 截断死锁
#   (Synth 8-689 指纹)。staging 必须由本脚本从仓库现导。
set -e
HERE=$(cd "$(dirname "$0")" && pwd)          # fpga/genesys2/scripts/isa28
FPGA=$(cd "$HERE/../.." && pwd)              # fpga/genesys2
ROOT=$(cd "$FPGA/../.." && pwd)              # 仓库根
ST="${ST:-/mnt/c/qsoc_fpga/stage_ts_isa28}"
EXP="${EXP:-$ST.export.tmp}"
#   ★2026-09-25:工具链用 sdk/baremetal/riscv_env.sh 定位(两套三元组都认)。
#     原先写死 riscv64-unknown-elf-gcc,只装 xPack 的机器上一律「缺 riscv 工具链」退出。
. "$ROOT/sdk/baremetal/riscv_env.sh" || exit 1
CC="${RV}gcc"

echo "== [1/4] headless 导出(正典配方:matrix,elem / 广播 tout-tier 16 / DRAM 256)=="
rm -rf "$EXP"
python3 "$ROOT/gui/export_project.py" --keys matrix,elem -m aivado_acc_flat \
    --tout-tier 16 --dram-dw 256 --dest "$EXP" | tail -2

echo "== [2/4] 组装 staging → $ST =="
rm -rf "$ST"; mkdir -p "$ST/fpga_rtl"
cp -r "$EXP/rtl" "$ST/rtl"
grep -v "cpu_soc/tcm" "$EXP/rtl.f" > "$ST/rtl.f"     # tcm 变体不参与本 bit(与板验版一致)
cp "$FPGA/rtl/axi4_bram.v" "$FPGA/rtl/axi_router2.v" "$FPGA/rtl/genesys2_top_ddr.v" "$ST/fpga_rtl/"
cp "$FPGA/constrs/genesys2_stage2.xdc" "$ST/"
cp "$HERE/build_ts_isa28.tcl" "$ST/"                 # 正典 tcl:单旗 TOUT_T16,50MHz,ISA28 窗口

echo "== [3/4] loader ROM hex(装载器,与 run_stage2.sh 同配方)=="
$CC -march=rv32ima_zicsr_zifencei -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
    -Wall -T "$FPGA/sw/link_rom.ld" "$ROOT/sdk/baremetal/crt0.S" "$FPGA/sw/loader.c" \
    -o "$ST/loader.elf" -lgcc
python3 "$ROOT/scripts/make_hex.py" "$ST/loader.elf" "$ST/loader32.hex" 0x8F000000 >/dev/null
python3 "$FPGA/scripts/hex32to256.py" "$ST/loader32.hex" "$ST/loader_init.hex"

echo "== [4/4] MIG ip_repo =="
if [ -d "$ST/ip_repo/mig_ddr3" ]; then
    echo "ip_repo 已就绪"
elif [ -d "${IPSRC:-/mnt/c/qsoc_fpga/stage2}/ip_repo/mig_ddr3" ]; then
    cp -r "${IPSRC:-/mnt/c/qsoc_fpga/stage2}/ip_repo" "$ST/ip_repo"
    echo "ip_repo 复用自 ${IPSRC:-/mnt/c/qsoc_fpga/stage2}"
else
    mkdir -p "$ST/ip"; cp "$FPGA/ip/gen_ips.tcl" "$FPGA/ip/mig_qsoc.prj" "$ST/ip/"
    echo "★首次:Windows Vivado 里 cd $ST && vivado -mode batch -source ip/gen_ips.tcl 生成 ip_repo"
fi
rm -rf "$EXP"
echo ""
echo "staging 完成 → $ST"
echo "下一步: Windows Vivado 批处理  build_ts_isa28.tcl  → genesys2_ts_isa28.bit"
echo "预期:  post-route WNS>=0;综合日志无 Elem/Matrix 的 Synth 8-689 宽度告警"
echo "板级:  烧写后 board_ts_isa28.py → 黄金故事,稳态 ~62ms/token"
