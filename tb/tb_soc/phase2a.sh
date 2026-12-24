#!/bin/bash
# ISA28 Linux 阶段二 2a':内核全转码 + 窗口扩到内核 _etext,四路对照仿真。
set -e
#   ROOT 从本文件位置推出来，工作目录用 ${SCRATCH:-/tmp/isa28-linux}（可覆盖），不写死任何机器上的路径。
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
#   工具链三元组走 sdk/baremetal/riscv_env.sh($RV 前缀,两套三元组都认):
#     `TOOLCHAIN_PREFIX="${RV}"` 和 `"${RV}nm"/readelf/objdump` 都用它,只装 xPack 的机器上也走得通。
. "$ROOT/sdk/baremetal/riscv_env.sh" || exit 1
BOOT=$ROOT/bootloader
SCRATCH="${SCRATCH:-/tmp/isa28-linux}"; mkdir -p "$SCRATCH"
KDIR=$HOME/rvlinux/linux-5.4
TB=$ROOT/tb/tb_soc
CYC=900000000

echo "== 0) 保护 vendored 旧内核血块 =="
[ -f $BOOT/vmlinux.bin.orig ] || cp $BOOT/vmlinux.bin $BOOT/vmlinux.bin.orig

echo "== 1) 基线 bootloader(内核#25 未转码,SBI 无 ISA28)=="
cd $BOOT && rm -rf obj vmlinux.bin
make TOOLCHAIN_PREFIX="${RV}" VMLINUX=$KDIR/vmlinux \
     DTS_FILE=config.dtb LINUX_DIR=. ELF_NAME=boot_p2_base.elf

echo "== 2) ISA28 bootloader(转码内核 payload + ISA28_SBI 解码)=="
rm -rf obj vmlinux.bin
make TOOLCHAIN_PREFIX="${RV}" VMLINUX=$SCRATCH/vmlinux_isa28 \
     DTS_FILE=config.dtb LINUX_DIR=. ELF_NAME=boot_p2_isa28pre.elf \
     ISA28_CFLAGS=-DISA28_SBI
python3 $ROOT/tools/isa28/isa28.py transcode boot_p2_isa28pre.elf boot_p2_isa28.elf

echo "== 3) 窗口 = [0x80000000, 内核 _etext 物理) =="
ETEXT=$("${RV}nm" $KDIR/vmlinux | awk '/ _etext$/{print $1}')
WEND=$(printf '%x' $(( 0x80400000 + 0x$ETEXT - 0xc0000000 )))
echo "   _etext=0x$ETEXT → 窗口终点 0x$WEND"

echo "== 4) DRAM 镜像 ×2 + 注错镜像 ×2 =="
cd $TB
python3 $ROOT/scripts/make_hex.py $BOOT/boot_p2_base.elf  image_p2_base.hex  0x80000000
python3 $ROOT/scripts/make_hex.py $BOOT/boot_p2_isa28.elf image_p2_isa28.hex 0x80000000
python3 - <<'EOF'
import re
# 注错点=内核第一条指令 j _start_kernel(物理 0x80400000,词序号 0x100000),翻 bit8。
# 基线:跳偏跑飞必死;ISA28:SECDED 取指纠正,应与无错版逐字节一致。
for src, dst in [("image_p2_base.hex", "image_p2_base_flip.hex"),
                 ("image_p2_isa28.hex", "image_p2_isa28_flip.hex")]:
    lines = open(src).read().splitlines()
    n = -1
    for i, ln in enumerate(lines):
        if re.fullmatch(r'[0-9a-fA-F]{8}', ln.strip()):
            n += 1
            if n == 0x100000:
                lines[i] = '%08x' % (int(ln, 16) ^ (1 << 8))
                print(f'{dst}: 注错 @0x80400000(内核入口 j) bit8')
                break
    open(dst, 'w').write('\n'.join(lines) + '\n')
EOF

echo "== 5) 窗口版 ISA28 SoC(窗到内核 _etext)=="
EXTRA_DEF="+define+UART_BIT_DIV=24 +define+ISA28 +define+ISA28_WIN_BASE=32'h80000000 +define+ISA28_WIN_END=32'h$WEND" ./build.sh
[ -x build_vl/tb_soc ] || EXTRA_DEF="+define+UART_BIT_DIV=24" ./build.sh

echo "== 6) 四路仿真并行,MAX_CYCLES=$CYC =="
./build_vl/tb_soc       +IMAGE=image_p2_base.hex       +MAX_CYCLES=$CYC > p2_base.log       2>&1 &
P1=$!
./build_vl_isa28/tb_soc +IMAGE=image_p2_isa28.hex      +MAX_CYCLES=$CYC > p2_isa28.log      2>&1 &
P2=$!
./build_vl_isa28/tb_soc +IMAGE=image_p2_isa28_flip.hex +MAX_CYCLES=$CYC > p2_isa28_flip.log 2>&1 &
P3=$!
./build_vl/tb_soc       +IMAGE=image_p2_base_flip.hex  +MAX_CYCLES=$CYC > p2_base_flip.log  2>&1 &
P4=$!
wait $P1 $P2 $P3 $P4

echo "== 7) 判定 =="
strip_hdr() { grep -a -v "axi4_ram_wide" "$1"; }
if diff <(strip_hdr p2_base.log) <(strip_hdr p2_isa28.log) >/dev/null; then
    echo "★① 基线 vs ISA28(内核全转码):启动输出逐字节一致 PASS"
else
    echo "① FAIL:基线 vs ISA28 有差异"
fi
if diff <(strip_hdr p2_isa28.log) <(strip_hdr p2_isa28_flip.log) >/dev/null; then
    echo "★② ISA28 内核入口注 1bit:输出与无错版逐字节一致(实时纠正) PASS"
else
    echo "② FAIL:ISA28 注错版输出有差异"
fi
if diff <(strip_hdr p2_base.log) <(strip_hdr p2_base_flip.log) >/dev/null; then
    echo "③ 反常:基线注错竟然无影响(注错点选得不好?)"
else
    echo "★③ 基线同位注错:行为改变/死机(对照成立) PASS"
fi
grep -a -m1 "initmem kept" p2_isa28.log && echo "★ free_initmem 保护生效"
echo "P2A-DONE"
