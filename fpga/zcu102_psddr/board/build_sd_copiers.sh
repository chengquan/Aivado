#!/bin/bash
# build_sd_copiers.sh -- rebuild the per-model SD copiers (sd_copier_<model>.elf) from main_qwen.c.
#   The .elf files are tracked, so this is only needed after changing main_qwen.c.
#
#   Needs:
#     aarch64-none-elf-gcc  ships with Vitis (<Vitis>/gnu/aarch64/nt/aarch64-none/bin); found automatically
#     BSP                   an A53 standalone BSP with xilffs, i.e. a Vitis platform built from this
#                           board's XSA; the directory that holds bspinclude/include and bsplib/lib
#
#   usage (Git Bash):  BSP=/c/<vitis-ws>/<platform>/export/<platform>/sw/<platform>/a53 bash build_sd_copiers.sh
set -eu
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${BSP:?set BSP to the A53 BSP directory (contains bspinclude/include and bsplib/lib)}"
if [ -z "${CC:-}" ]; then
  CC="$(command -v aarch64-none-elf-gcc || ls -d /c/AMDDesignTools/*/gnu/aarch64/nt/aarch64-none/bin/aarch64-none-elf-gcc.exe /c/Xilinx/Vitis/*/gnu/aarch64/nt/aarch64-none/bin/aarch64-none-elf-gcc.exe 2>/dev/null | tail -1)"
fi
[ -n "$CC" ] || { echo "aarch64-none-elf-gcc not found: put it on PATH or set CC=" >&2; exit 1; }
win() { cygpath -m "$1" 2>/dev/null || echo "$1"; }

cd "$HERE"
for m in qwen qwenmx qwenbase qwennv4 gpt2 gemma deit vit gpt2mx gemmamx deitmx vitmx qwenbasemx deitmx2 gpt2mx2; do
  "$CC" -Wall -O2 -mcpu=cortex-a53 -I"$(win "$BSP/bspinclude/include")" \
        "sd_copier_$m.c" -o "sd_copier_$m.elf" \
        -Wl,-T,sd_copier_lscript.ld -L"$(win "$BSP/bsplib/lib")" \
        -Wl,--start-group,-lxilffs,-lxil,-lgcc,-lc,--end-group
  echo "built sd_copier_$m.elf"
done
