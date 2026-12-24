#!/bin/bash
#-----------------------------------------------------------------
# GUI 后端(tb_soc)。模式:
#   MODE=linux       (默认) 跑 Linux 镜像($ELF,hvc0/ttyUL0)
#   MODE=baremetal   编译并跑裸机程序($SEL = sdk/baremetal/examples/<SEL>.c)
#   MODE=qspiboot    从 QSPI flash 拷贝到 RAM 启动(裸机 $SEL 装进 flash,硬件引导器拷到 DRAM)
#   MODE=xipboot     从 QSPI flash Quad XIP 原地执行($SEL 链接在 0xA0000000,CPU 四线取指)
# 输入经 +INPUT 文件 → tb 串行发送器 → uart RX;UART 输出经 stdout 回 GUI。
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
#   工具链改用 sdk/baremetal/riscv_env.sh 定位(它两套三元组都认)。
#     原先三处 baremetal/qspiboot/xipboot 各写死 `CC=riscv64-unknown-elf-gcc`,
#     而这台机器的 WSL 只装了 xPack(`riscv-none-elf-*`)—— 三种模式全是
#     一句「缺裸机工具链」直接退出。同一个坑 tools/isa28/isa28.py 踩过。
#   ⚠ 只有 linux 模式不需要工具链(直接跑现成镜像),所以定位失败不在这里退出,
#     留给下面真要用 $CC 的分支去报 —— 否则会把好用的 linux 模式也一起挡掉。
. "$ROOT/sdk/baremetal/riscv_env.sh" 2>/dev/null || true
SOC="$ROOT/tb/tb_soc"
INPUT="${SOC_INPUT:-$SOC/.gui_input.txt}"
MODE="${MODE:-linux}"
: > "$INPUT"

BOOTARG=""   # QSPI 启动模式的 plusargs

# QSPI 控制器自测:不需要镜像,经 SBA 直驱控制器读 ID / 页编程 / 读回,几秒出结果即退。
if [ "$MODE" = "qspitest" ]; then
    cd "$SOC"
    [ -x "$SOC/build_vl/tb_soc" ] || ./build.sh
    echo "== QSPI 控制器自测(+QSPITEST):读 JEDEC ID + 写使能 + 页编程 + 读回 =="
    exec stdbuf -o0 ./build_vl/tb_soc +QSPITEST
fi

if [ "$MODE" = "baremetal" ]; then
    #------- 裸机:编译选中的程序 -> hex -------
    SEL="${SEL:-hello_uart}"
    SDK="$ROOT/sdk/baremetal"
    CC="${RV}gcc"
    mkdir -p "$SDK/build"
    ELF="$SDK/build/$SEL.elf"
    echo "== 裸机:编译 examples/$SEL.c =="
    $CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
        -Wall -T "$SDK/link.ld" "$SDK/crt0.S" "$SDK/examples/$SEL.c" -o "$ELF" -lgcc
    HEX="$SOC/bm_$SEL.hex"
    python3 "$ROOT/scripts/make_hex.py" "$ELF" "$HEX" 0x80000000 >/dev/null
elif [ "$MODE" = "qspiboot" ]; then
    #------- 从 QSPI flash 拷贝到 RAM 启动:裸机程序装进 flash(链接 0x80000000)-------
    SEL="${SEL:-hello_uart}"
    SDK="$ROOT/sdk/baremetal"
    CC="${RV}gcc"
    mkdir -p "$SDK/build"
    ELF="$SDK/build/$SEL.elf"
    echo "== QSPI 拷贝启动:编译 examples/$SEL.c(装进 flash,硬件引导器拷到 DRAM)=="
    $CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
        -Wall -T "$SDK/link.ld" "$SDK/crt0.S" "$SDK/examples/$SEL.c" -o "$ELF" -lgcc
    FHEX="$SOC/flash_$SEL.hex"
    python3 "$ROOT/scripts/make_hex.py" "$ELF" "$FHEX" 0x80000000 >/dev/null
    HEX="$SOC/__none__.hex"            # DRAM 留空,证明确实从 flash 引导
    BOOTARG="+QSPIBOOT +FLASHIMG=$FHEX +MAX_CYCLES=${MAXC_BOOT:-12000000}"
elif [ "$MODE" = "jtagflashboot" ]; then
    #------- JTAG 烧 flash -> ndmreset 软复位 -> 引导器从 flash 拷到 DRAM 启动 -------
    # flash/DRAM 初始都空,等 OpenOCD 经 JTAG 烧 flash + 发标准 ndmreset(dmcontrol.ndmreset)
    #   触发系统软复位,引导器(boot_mode=0)从【刚烧的】flash 拷到 DRAM 再跑。
    #   程序在 GUI 调试面板的「烧flash+ndmreset→拷到DRAM跑」按钮里烧;这里只把仿真起对。
    #   ndmreset 是真机 DM 标准能力,取代旧仿真门铃(写魔法地址);tb 仍带 +JTAGFLASHBOOT 设
    #   boot_mode=0(留空 flash 等 JTAG 烧),老门铃 always 块保留但不再触发。
    HEX="$SOC/__none__.hex"            # DRAM 留空
    BOOTARG="+JTAGFLASHBOOT +MAX_CYCLES=${MAXC_BOOT:-30000000}"
    echo "== JTAG 拷贝启动:flash/DRAM 初始空,等 OpenOCD 烧 flash + ndmreset,引导器再拷到 DRAM =="
elif [ "$MODE" = "xipboot" ]; then
    #------- 从 QSPI flash Quad XIP 启动:程序链接在 0xA0000000,栈在 DRAM -------
    SEL="${SEL:-xip_hello}"
    SDK="$ROOT/sdk/baremetal"
    CC="${RV}gcc"
    mkdir -p "$SDK/build"
    ELF="$SDK/build/$SEL.elf"
    echo "== QSPI XIP 启动:编译 examples/$SEL.c(链接 0xA0000000,CPU 四线原地取指)=="
    $CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
        -Wall -T "$SDK/link_xip.ld" "$SDK/crt0_xip.S" "$SDK/examples/$SEL.c" -o "$ELF" -lgcc
    FHEX="$SOC/flash_$SEL.hex"
    python3 "$ROOT/scripts/make_hex.py" "$ELF" "$FHEX" 0xA0000000 >/dev/null
    HEX="$SOC/__none__.hex"            # DRAM 留空,程序原地在 flash 跑
    BOOTARG="+XIPBOOT +FLASHIMG=$FHEX +MAX_CYCLES=${MAXC_BOOT:-30000000}"
else
    #------- Linux:镜像 -> hex -------
    ELF="${ELF:-$ROOT/image/biriscv-linux-5.4.elf}"
    HEX="$SOC/image.hex"
    if [ ! -f "$HEX" ] || ! head -1 "$HEX" 2>/dev/null | grep -qF "$(basename "$ELF")"; then
        echo "== 生成 image.hex（来自 $(basename "$ELF")）=="
        python3 "$ROOT/scripts/make_hex.py" "$ELF" "$HEX" 0x80000000
    fi
fi

cd "$SOC"

# 虚拟磁盘:Linux 模式下若勾选(USE_DISK=1)且 disk.hex 存在,加 +DISK。
# 磁盘里的程序由 sdk/linux/mkdisk.sh 编进,开机解到 /opt(无需重建内核)。
DISKARG=""
if [ "$MODE" = "linux" ] && [ "$USE_DISK" = "1" ] && [ -f "$SOC/disk.hex" ]; then
    DISKARG="+DISK=$SOC/disk.hex"
    echo "== 虚拟磁盘:挂载 disk.hex(程序将出现在 /opt)=="
fi

# JTAG 调试:GUI 勾「JTAG调试」时传 JTAG=端口,仿真带 +JTAG 开 remote_bitbang
JTAGARG=""
if [ -n "$JTAG" ]; then
    JTAGARG="+JTAG=$JTAG"
    echo "== JTAG 调试:remote_bitbang 监听 :$JTAG(OpenOCD 控制台可连接)=="
fi

if [ -n "$TRACE" ]; then
    TD="${TRACE_DEPTH:-1}"
    TBIN="$SOC/build_vl_trace_d$TD/tb_soc"
    [ -x "$TBIN" ] || TRACE_DEPTH="$TD" ./build.sh verilator-trace
    rm -f "$SOC/tb_soc.fst"
    MAXC="${TRACE_CYCLES:-1000000}"
    echo "== 录波形模式:深度 $TD,跑 $MAXC 周期 -> tb_soc.fst(结束后点「查看波形」)=="
    exec stdbuf -o0 "$TBIN" +IMAGE="$HEX" +INPUT="$INPUT" $DISKARG $JTAGARG $BOOTARG \
         +TRACE +VCD="$SOC/tb_soc.fst" +MAX_CYCLES="$MAXC"
else
    [ -x "$SOC/build_vl/tb_soc" ] || ./build.sh
    exec stdbuf -o0 ./build_vl/tb_soc +IMAGE="$HEX" +INPUT="$INPUT" $DISKARG $JTAGARG $BOOTARG
fi
