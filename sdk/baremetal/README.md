# sdk/baremetal/ —— Bare-metal programs

> _Part of **Aivado** — an open-source framework for rapid AI SoC generation & deployment. Repo ↔ paper map (sections, terms, numbers): a document that is not in this release._

Run directly on the biRISC-V core, **with no operating system**, driving UART/GPIO/SPI via direct physical MMIO writes.
Fast to boot (up and running in a few thousand cycles) and controllable — well suited to validating peripheral RTL / timing.

```bash
cd sdk/baremetal
./build_run.sh examples/hello_uart.c     # build + run on tb_soc
./build_run.sh examples/gpio.c
./build_run.sh examples/spi.c
TRACE=1 ./build_run.sh examples/gpio.c    # record a waveform (view the gpio_out / spi pins)
```
In the GUI, selecting "Mode = Bare-metal" and picking an example also works — compiled and run on the fly.

## Files
| File | Purpose |
|---|---|
| `crt0.S` | Startup: set sp, clear bss, call main, end with wfi |
| `link.ld` | Linker script: ORIGIN `0x80000000`, stack at the top of DRAM |
| `bm.h` | Peripheral operations: `uart_putc/puts/getc_nb/puthex`, `gpio_*`, `spi_*` |
| `../soc.h` | Register address definitions (UART/SPI/GPIO/…, shared by bare-metal and Linux) |
| `build_run.sh` | Compile (`riscv64-unknown-elf-gcc -march=rv32ima_zicsr`) → hex → run tb_soc |
| `examples/` | `hello_uart.c` (print + echo) / `gpio.c` (toggle) / `spi.c` (send bytes); plus the Aivado accelerator operators (see below) |

## Aivado accelerator operator programs

Most operators come with two kinds of program (convint8/pool have driver_hs only):
- `acc_<op>_verify.c` —— **pure bare-metal self-check**: it generates its own inputs + computes the golden + configures registers + compares,
  and prints PASS/FAIL over the real UART. Runs standalone (`./build_run.sh examples/acc_<op>_verify.c`),
  but full-scale element-by-element printing is slow (real UART).
- `acc_<op>_driver_hs.c` —— **handshake driver for co-verification**: used together with `tb/tb_soc_<op>/`. It handshakes only through the DRAM
  mailbox (INPUT_READY @0x80FFFF00 / DONE @0x80FFFF04): wait for the tb to fill in the input → configure registers to run
  hardware → write DONE. The golden + comparison + printing all happen on the tb side ($display, not over UART, fast).
  **This is the recommended one**: `cd tb/tb_soc_<op> && ./build_run_<op>.sh`.

Operators: softmax / layernorm / elementwise / chpool / filter / mvm (F2W) / mvmtrp (TRP) /
convres (conv with `-DCONV_RES_MODE=0`) / convint8 / pool. (The CFG-version basic was removed along with the hardware.) For register configuration see
the per-operator docs under [`../../docs`](../../docs).

> These operators have also been brought up in **Linux user space** via the unified app `acc_demo` (`acc_demo all` → all 9 available items PASS, cfg removed; convint8/pool go through the bare-metal tb),
> accessing the accelerator through the misc driver `/dev/aivado_operator` — see [../linux/README.md](../linux/README.md) /
> [../../docs/accelerator-on-linux.md](../../docs/accelerator-on-linux.md).

> Note: accelerator data lives in shared DRAM (0x80000000+, write-back cache), so before and after configuring registers you must
> `dcache_flush()` / `dcache_invalidate()` (`bm.h`, CSR 0x3a0/0x3a2), otherwise you read stale 0s.
> When running operators, set `model_sw` to 0: `REG32(ACC_CSR_BASE, ACC_MODEL_SW)=0`.
>
> Compared with the Linux side: `csrw 0x3a0` is an M-mode CSR, and executing it under Linux (S/U-mode) triggers illegal-instruction,
> so Linux does no software flush — instead it places the DMA pool in a region that is "non-cacheable for the CPU" (the cache upper bound
> `MEM_CACHE_ADDR_MAX=0x83ffffff`, and the DMA pool 0x84000000 falls outside it). See
> [../../docs/accelerator-on-linux.md](../../docs/accelerator-on-linux.md) for details.

## Two VGG headers with similar names: `acc_vgg_family.h` and `acc_ops_vgg.h`

They are different files from different sources, and one includes the other:

| File | Where it comes from | What is in it | Who includes it |
|---|---|---|---|
| `examples/acc_ops_vgg.h` | **generated** by `python models/gen_ops.py models/ops/vgg.json -o sdk/baremetal/examples/acc_ops_vgg.h`; do not hand-edit | the operator drivers from the CSR contract: `run_ci8_pc_r` (per-channel INT8 conv) + `run_pool` | only `acc_vgg_family.h` |
| `examples/acc_vgg_family.h` | **extracted once by hand** from `acc_vgg16_pc_t32.c` (model-family glue, not regenerated) | the VGG blob header `vgp_hdr`, buffer addresses, `C8_TOUT/C8_TIN`, the `run_conv_pc` tiling wrapper; it `#include`s `acc_ops_vgg.h` | `acc_gen_vgg16.c` and the `models/templates/cnn_vgg.c.tmpl` template |

Rule of thumb: `acc_ops_<x>.h` = generated operator library (all 7 come from `models/ops/<x>.json`); `acc_<model>_ops.h` = per-model glue.
After changing `models/gen_ops.py` or a spec, regenerate the `acc_ops_*.h` files and check that `python scripts/check_firmware_md5.py` still passes.
See also [../../docs/firmware-codegen.md](../../docs/firmware-codegen.md).

## Writing your own program
Drop a `.c` into `examples/`:
```c
#include "../bm.h"
int main(void){ uart_puts("hi\n"); return 0; }
```
`./build_run.sh examples/your_file.c`. The toolchain uses the system package
`sudo apt install -y gcc-riscv64-unknown-elf` (note you must pass `-march=rv32ima_zicsr`,
since beyond the core lacking the A extension, zicsr is also needed to use `csrw` and the like).
