#!/bin/bash
set -e
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BM="$ROOT/sdk/baremetal"
. "$BM/riscv_env.sh" || exit 1
XCC="${RV}gcc"
mkdir -p "$BM/build"
echo "=== compile driver (xPack) ==="
"$XCC" -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib -DTOUT=16 -Wall \
    -T "$BM/link.ld" "$BM/crt0.S" "$BM/examples/acc_mvmtrp_driver_hs.c" -o "$BM/build/mvmtrp_drv.elf" -lgcc
python3 "$ROOT/scripts/make_hex.py" "$BM/build/mvmtrp_drv.elf" "$BM/build/mvmtrp_drv.hex" 0x80000000 >/dev/null
echo "hex OK: $(ls -la $BM/build/mvmtrp_drv.hex | awk '{print $5}') bytes"
BIN="$HERE/build_vl_v16/tb_soc_mvmtrp"
if [ ! -x "$BIN" ]; then
  echo "=== build tb (verilator, ~10min) ==="
  cd "$HERE"
  TOUT_DW=16 bash build.sh
fi
echo "=== run sim ==="
cd "$HERE"
: > .in.txt
"$BIN" +IMAGE="$BM/build/mvmtrp_drv.hex" +INPUT=.in.txt +MVMTRP +MAX_CYCLES=3000000 > sim.log 2>&1 || true
echo "=== RESULT ==="
grep -nE "POST-TRP-WRITE|post-TRP reg2 rb|TRP done|driver done|MREG-WR\] addr=2|REG02_r\]" sim.log | tail -40
echo "=== (tail) ==="; tail -4 sim.log
