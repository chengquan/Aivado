#!/bin/bash
#-----------------------------------------------------------------
# flash-update-icache-test.sh ARM —— 严谨版 I-cache 失效验证。
#   A/B 两程序【只差一条指令里的立即数】(打 'A' vs 'B'),差异落在已被 cache 的代码
#   line 内(不是字符串数据,避免 D-side uncached 混淆)。
#     [1] 烧 A -> resume -> 打 "AAAAAAAA" + 自旋(I-cache 缓存含 'A' 的 main line)
#     [2] dbg_halt -> 更新 flash 成 B
#     ARM=noflush: 不清 cache resume        -> 旧'A'=cache命中旧指令; 新'B'=没命中/没缓存
#     ARM=fencei : fence.i 清 cache 再 resume -> 应 新'B'
#
#   用法: ./tools/openocd/flash-update-icache-test.sh {noflush|fencei}
#-----------------------------------------------------------------
set -e
#   ★2026-09-25:工具链用 sdk/baremetal/riscv_env.sh 定位 —— 原先写死主流三元组,
#     而装 xPack 的机器上一律跑不起来(同 tools/isa28/isa28.py 那个坑)。
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../sdk/baremetal/riscv_env.sh" || exit 1

ARM="$1"; [ -z "$ARM" ] && { echo "用法: $0 noflush|fencei"; exit 2; }
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd)
SOC="$ROOT/tb/tb_soc"; SDK="$ROOT/sdk/baremetal"; CFG="$ROOT/tools/openocd/aivado.cfg"
CC="${RV}gcc"; LOG=/tmp/ict_${ARM}.log

wait_for(){ local i; for i in $(seq 1 "$2"); do grep -aq "$1" "$LOG" && return 0; sleep 1; done; return 1; }
ocd(){ printf '%s\nshutdown\n' "$1" > /tmp/ict_${ARM}.tcl
       openocd -f "$CFG" -f /tmp/ict_${ARM}.tcl >> "$LOG" 2>&1 || true; }

echo "== [$ARM] 编译 A/B(只差一条指令立即数)=="
mkdir -p "$SDK/build"
for SEL in xip_instrA xip_instrB; do
  $CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib -Wall \
      -T "$SDK/link_xip.ld" "$SDK/crt0_xip.S" "$SDK/examples/$SEL.c" -o "$SDK/build/$SEL.elf" -lgcc
  "${RV}objcopy" -O binary "$SDK/build/$SEL.elf" "/tmp/$SEL.bin"
done

[ -x "$SOC/build_vl/tb_soc" ] || (cd "$SOC" && ./build.sh)
echo "== [$ARM] 起仿真 =="
rm -f "$LOG"
( cd "$SOC" && JTAG=9999 stdbuf -o0 ./build_vl/tb_soc +XIPRESUME +JTAG=9999 \
    +IMAGE=__none__.hex +MAX_CYCLES=2000000000 ) > "$LOG" 2>&1 &
SIM=$!; trap 'kill $SIM 2>/dev/null || true' EXIT
sleep 7

echo "== [1] 烧 A -> resume -> 等 'AAAA' =="
ocd 'dbg_halt
flash probe qspi0
flash write_bank qspi0 /tmp/xip_instrA.bin 0x0
dbg_csr_write 0x07b1 0xA0000000
dbg_resume'
wait_for "AAAA" 90 && echo "   ✓ 'AAAAAAAA' 打印,main line 已进 I-cache" || { echo "   ✗ 没等到 A"; exit 1; }

if [ "$ARM" = "qspilite" ]; then
  echo "== [2] dbg_halt + 用 qspi_lite 软件命令(WREN+SE擦+PP写)更新成 B =="
  BHEX=$(python3 -c "print(' '.join(f'{b:02x}' for b in open('/tmp/xip_instrB.bin','rb').read()))")
  ocd "dbg_halt
qflash_id
qflash_erase 0x0
echo {--- 读回确认已擦(应全 ff)---}
qflash_read 0x0 8
qflash_write 0x0 $BHEX
echo {--- 读回确认写入 B ---}
qflash_read 0x30 8"
else
  echo "== [2] dbg_halt + 更新 flash 成 B(jtagspi write_bank)=="
  ocd 'dbg_halt
flash write_bank qspi0 /tmp/xip_instrB.bin 0x0'
fi
# 记下更新点行号(之后只看这之后的输出)
MARK=$(wc -l < "$LOG")

case "$ARM" in
  noflush) echo "== [noflush] 不清 cache,直接 resume 0xA0000000 =="
           ocd 'dbg_csr_write 0x07b1 0xA0000000
dbg_resume' ;;
  fencei|qspilite)
           echo "== [$ARM] DRAM stub(fence.i; jr 0xA0000000)-> resume =="
           ocd 'dbg_halt
sba_write 0x80001000 0x0000100f
sba_write 0x80001004 0xa00002b7
sba_write 0x80001008 0x00028067
dbg_csr_write 0x07b1 0x80001000
dbg_resume' ;;
esac

echo "   等更新后输出(最多 100s)..."
# 等 B 或 第二次 A 出现
for i in $(seq 1 100); do
  tail -n +$((MARK+1)) "$LOG" | grep -aq "BBBB\|AAAA" && break; sleep 1
done
sleep 3
kill $SIM 2>/dev/null || true; sleep 1

echo ""
echo "================= [$ARM] 更新成 B 之后的串行输出 ================="
tail -n +$((MARK+1)) "$LOG" | grep -aoE "A{4,}|B{4,}" | sed 's/^/   /' | head
GOT_B=$(tail -n +$((MARK+1)) "$LOG" | grep -aoE "B{4,}" | head -1)
GOT_A=$(tail -n +$((MARK+1)) "$LOG" | grep -aoE "A{4,}" | head -1)
echo "==============================================================="
echo "判读(更新后段): 见到 B=[$GOT_B]  见到 A=[$GOT_A]"
if [ -n "$GOT_B" ]; then echo "  => 跑【新 B】"; elif [ -n "$GOT_A" ]; then echo "  => 跑【旧 A】(I-cache 命中旧指令!需 fence.i)"; else echo "  => 未捕获,需查 log"; fi
