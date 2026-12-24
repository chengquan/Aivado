#!/bin/bash
# build_qwen.sh -- compile examples/acc_qwen.c -> build/acc_qwen.bin using the xPack riscv-none-elf
#   toolchain (extracted to ~/opt): xPack GCC 14.2, supports -march=..._zicsr. The delivered
#   firmware md5s in models/deploy/*.json are reproduced with this toolchain.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
XROOT="$HOME/opt/xpack-riscv-none-elf-gcc-14.2.0-3"

# ---- toolchain check(复现:新机器需自装,见下)----
if [ ! -x "$XROOT/bin/riscv-none-elf-gcc" ]; then
    echo "缺 RISC-V 工具链。安装(一次性):"
    echo "  mkdir -p ~/opt && cd ~/opt"
    echo "  wget https://github.com/xpack-dev-tools/riscv-none-elf-gcc-xpack/releases/download/v14.2.0-3/xpack-riscv-none-elf-gcc-14.2.0-3-linux-x64.tar.gz"
    echo "  tar -xzf xpack-riscv-none-elf-gcc-14.2.0-3-linux-x64.tar.gz"
    exit 1
fi
CC="$XROOT/bin/riscv-none-elf-gcc"
OC="$XROOT/bin/riscv-none-elf-objcopy"
SZ="$XROOT/bin/riscv-none-elf-size"
echo "== toolchain: $($CC --version | head -1) =="
echo "== multilibs (need an rv32/ilp32-compatible one): =="
$CC -print-multi-lib | head -20

NAME=${1:-acc_qwen}
# 默认 defs 的含义(要别的组合就显式传第二参):
# -DHW_RMS -DKV_CACHE:不开 KV_CACHE 时 decode 是 O(T^2),慢 2x(28.6s vs 15.0s)。
# -DKT_CACHE:K 直接按 K^T 布局进 cache,每步不用 CPU arrange_kT,decode 不随上下文变慢;
#   -DNO_SETTLE:去 UART 垫拍。两者板上 golden 逐位验证;0.81→0.70s/token。
# -DHW_ARGMAX:lm_head argmax 走 softmax 引擎(CSR 读槽22)。0.70→0.63s/token。
#   ⚠需 zcu102_gpt2_rms128_r1.bit 及之后的 bit(更早的 bit reg22 恒 0 → token 全错);用那种 bit 时显式传参去掉。
# -DHW_SILU:SwiGLU 的 silu(gate)*up 在 ELEM 引擎一次 op(mode3,
#   64K LUT 烤入 bitstream,与 CPU 表逐位同源 → golden 不分叉)。0.55→0.46s/token = 2.16 tok/s。
#   ⚠需 zcu102_gpt2_rms128_r2b.bit 及之后的 bit(更早的 bit mode3 无 LUT → 结果错);用那种 bit 时显式传参去掉。
# -DROPE_TAB:rope 算术在硬件(3 elem op),开销在 CPU 胶水
#   (cos/sin 每层每 token 从 PS-DDR 逐元素重广播 + rotate_half 逐元素搬)。cos/sin 广播表开机
#   预铺 [TMAX,D]@0x88400000 + rot 字宽化 → elem 三路输入逐位不变 = golden 构造性保证。
#   纯固件、不依赖 bit 版本(任何 bit 可用)。0.46→0.40s/token = 2.49 tok/s;prefill 1.42→0.53s。
DEFS=${2:--DINVAL_FENCE -DBOARD -DMULTITILE -DHW_RMS -DKV_CACHE -DKT_CACHE -DNO_SETTLE -DHW_ARGMAX -DHW_SILU -DROPE_TAB}
# 可选第三个参数 = 产物名(build/<产物名>.bin),默认就是源文件名。
#   `aivado new qwen2` 用它把同一份 acc_qwen.c 按另一个模型的布局头编成 acc_qwen_<名字>.bin,不覆盖交付的 acc_qwen.bin。
BIN_NAME=${3:-$NAME}
# 可选第四个参数 = 产物目录(默认 build/)。scripts/check_firmware_md5.py 用它把固件编到临时目录去比 md5,
#   deploy 读的是 build/ 里的 .bin,自检不能原地改写它们。
OUT="${4:-$HERE/build}"; mkdir -p "$OUT"
ELF="$OUT/$BIN_NAME.elf"; BIN="$OUT/$BIN_NAME.bin"

# ISA28 固件要 .text 8B 对齐(取指字=2条指令)+ `_etext`,那是 link_isa28.ld;
#   其余固件一律用公用 link.ld —— 把那两行放进公用脚本会改变每个交付固件的链接布局,
#   md5 全体漂移、与部署清单对不上(踩坑总账 §9.28)。
LDS="$HERE/link.ld"
case "$NAME" in *isa28*) LDS="$HERE/link_isa28.ld";; esac
#   VGG 的 blob 装在 0x81000000 且有 21.7~28.3MB,会把公用脚本的
#     _stack_top(0x81FFFFF0)包进去 —— 栈与 blob 里的测试图像共用同一块 DRAM
#     (踩坑总账 §9.32)。给它单独一份把栈顶压到 0x80FFFFF0 的脚本;
#     只有 vgg16 系列换布局,其余固件的 md5 一个字节不动。
case "$NAME" in *vgg16*) LDS="$HERE/link_lowstack.ld";; esac
echo "== compiling examples/$NAME.c  (defs: $DEFS, lds: $(basename "$LDS")) =="
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
    -fno-strict-aliasing -Wall -Wno-int-to-pointer-cast $DEFS \
    -T "$LDS" "$HERE/crt0.S" "$HERE/examples/$NAME.c" -o "$ELF" -lgcc
$OC -O binary "$ELF" "$BIN"
$SZ "$ELF" 2>/dev/null || true
echo "== OK -> $BIN  ($(wc -c < "$BIN") bytes) =="
