#!/bin/bash
#-----------------------------------------------------------------
# run_qspi_all.sh —— QSPI / flash 子系统的三条路,一条命令在 **Verilator** 上跑完并打判据表。
#
#   bash tb/tb_soc/run_qspi_all.sh              三条都跑
#   ONLY="qspitest" bash tb/tb_soc/run_qspi_all.sh
#   MAX_CYCLES=... 覆盖周期上限(默认 12,000,000;两条启动各约 110 秒墙钟)
#
# 三条路:
#   ① QSPITEST —— 经 SBA 驱 `qspi_lite` 控制器:读 JEDEC ID、擦/写/读回一个 word
#   ② QSPIBOOT —— `qspi_boot` 硬件引导器把 flash 头 4KB 拷到 0x80000000 再放行 CPU
#   ③ XIPBOOT  —— `qspi_xip` 把取指请求实时翻成 flash 的 0xEB(Fast Read Quad I/O),
#                 CPU 在 0xA0000000 窗口**原地取指**(reset_vector=0xA0000000)
#
# 判据为什么硬:②③ 都传 `+IMAGE=__none__.hex` —— **DRAM 留空**(日志里会看到
#   `loaded __none__.hex`,即什么都没装)。程序还能打出那句话,就只能是从 flash 起来的。
#
# 此前 docs/QSPI-flash.md 写着"以下结果全部来自 iverilog + w25q_lite_model.v",
#   而仓库 已统一到 Verilator。本脚本就是把那三条路在 Verilator 上真跑一遍并固化
#   —— 免得"只在 iverilog 上验过"这件事随时间变成没人敢碰的传说。
#   ⚠ 仍然**只是仿真**:两块板的 `boot_mode_i` 恒 1'b1(flash 启动硬关),ZCU102 的 QSPI 挂在
#     PS MIO、PL 够不着、xdc 零引脚约束。所以"能从 flash 启动"到今天仍未上过板,
#     见 docs/QSPI-flash.md 的范围说明。
#
# 依赖:Verilator ≥5.0 + 裸机 RISC-V 工具链 + python3(make_hex.py)。
# Windows 上要在 WSL 里跑(Git Bash 看不见 Linux 的 Verilator)。
#-----------------------------------------------------------------
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
BM="$ROOT/sdk/baremetal"
MAX_CYCLES="${MAX_CYCLES:-12000000}"
LIST="${ONLY:-qspitest qspiboot xipboot}"

[ -x "$HERE/build_vl/tb_soc" ] || { echo "== 先编 tb_soc =="; ( cd "$HERE" && bash build.sh ) || exit 1; }

. "$BM/riscv_env.sh" || exit 1

#   把一个 example 编成 flash 镜像(word 寻址 hex)
mk() {   # $1=example  $2=链接脚本  $3=输出hex  $4=基址
    ( cd "$BM" && "${RV}gcc" -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 \
        -ffreestanding -nostdlib -Wall -T "$2" crt0.S "examples/$1.c" \
        -o "build/$1.elf" -lgcc ) || return 1
    python3 "$ROOT/scripts/make_hex.py" "$BM/build/$1.elf" "$HERE/$3" "$4" >/dev/null
}

pass=0; fail=0
printf "%-10s %-46s %8s  %s\n" "测试" "判据" "耗时" "说明"
printf "%s\n" "----------------------------------------------------------------------------------"
for t in $LIST; do
    t0=$(date +%s); note=""; ok=0
    case "$t" in
      qspitest)
        out=$( cd "$HERE" && ./build_vl/tb_soc +QSPITEST +MAX_CYCLES=3000000 2>&1 )
        #   两条都要对上:JEDEC ID 与写后回读
        printf '%s' "$out" | grep -qa "JEDEC ID = ef 40 18" && \
        printf '%s' "$out" | grep -qa "读回 = de ad be ef" && ok=1
        crit="JEDEC=ef4018 且 回读=deadbeef" ;;
      qspiboot)
        mk helloworld link.ld flash_helloworld.hex 0x80000000 || { note="编不出 helloworld"; crit="-"; }
        out=$( cd "$HERE" && ./build_vl/tb_soc +QSPIBOOT +FLASHIMG=flash_helloworld.hex \
               +IMAGE=__none__.hex +MAX_CYCLES=$MAX_CYCLES 2>&1 )
        printf '%s' "$out" | grep -qa "从 QSPI flash 拷到 RAM 后跑起来" && ok=1
        crit="DRAM 留空,仍打出「拷到 RAM 后跑起来」" ;;
      xipboot)
        mk xip_helloworld link_xip.ld flash_xip.hex 0xA0000000 || { note="编不出 xip_helloworld"; crit="-"; }
        out=$( cd "$HERE" && ./build_vl/tb_soc +XIPBOOT +FLASHIMG=flash_xip.hex \
               +IMAGE=__none__.hex +MAX_CYCLES=$MAX_CYCLES 2>&1 )
        printf '%s' "$out" | grep -qa "原地(XIP)跑起来" && ok=1
        crit="DRAM 留空,reset=0xA0000000,打出「原地(XIP)跑起来」" ;;
      *) echo "未知测试: $t"; continue ;;
    esac
    dt=$(( $(date +%s) - t0 ))
    if [ "$ok" = 1 ]; then pass=$((pass+1)); res="PASS"
    else fail=$((fail+1)); res="★FAIL"; [ -n "$note" ] || note="看 tb 输出"; fi
    printf "%-10s %-46s %7ss  %s %s\n" "$t" "$crit" "$dt" "$res" "$note"
done
printf "%s\n" "----------------------------------------------------------------------------------"
echo "通过 $pass / $((pass+fail))"
echo "⚠ 这三条都是**仿真**。flash 启动至今未上过板(两板 boot_mode_i 恒 1),见 docs/QSPI-flash.md。"
exit $([ "$fail" -eq 0 ] && echo 0 || echo 1)
