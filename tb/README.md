# tb/ —— Testbench

> _Part of **Aivado** — an open-source framework for rapid AI SoC generation & deployment. Repo ↔ paper map (sections, terms, numbers): a document that is not in this release._

Testbenches for simulation verification. The design itself lives in [`../src/`](../src).

```
tb/
├── tb_soc/          Pure-Verilog testbench for biRISC-V + all RTL peripherals (system level, see tb_soc/README.md)
└── tb_soc_<op>/     Per-operator co-verification platforms for the Aivado accelerator (see "Operator Co-verification" below)
```

## Run all of them with one command

```bash
bash tb/regress_all.sh                    # all 11 operator benches, forced rebuild, ~20-60 min
KEEP_BUILD=1 bash tb/regress_all.sh       # reuse built binaries (~47 s) -- only if no RTL changed
ONLY="mvm pool" bash tb/regress_all.sh    # just these
```

It prints one verdict line per bench and a tally. Two things worth knowing before you run it:

- **On Windows, run it inside WSL, not Git Bash.** Verilator is a Linux binary and a Git Bash shell
  cannot see it, `/nix/store` included:
  `wsl -d Ubuntu-22.04 -- bash -c 'cd /mnt/c/<repo> && bash tb/regress_all.sh'`
- **It deletes `build_vl*` by default, on purpose.** These benches rebuild only when the binary is
  missing, so a stale binary plus changed RTL yields a green run that proves nothing.
- **Do not edit `regress_all.sh` while it is running** — bash reads scripts incrementally, so
  shifting its lines corrupts the run (observed: 11/11 verdicts correct, then a syntax error and no
  tally).

Latest full run (2026-09-23, Verilator 5.038): **11/11**, convint8 and pool bit-exact, the FP16
families within 1e-3.

## Everything else (tb/regress_more.sh)

```bash
bash tb/regress_more.sh                 # 13 benches, ~10 min (WSL on Windows)
ONLY="convdw dw_acc" bash tb/regress_more.sh
```

`regress_all.sh` only covers `tb/tb_soc_<op>/`. Eight more benches live elsewhere — including
**every criterion the two newest operators have** (`ops/dw`, `ops/convdw`, the latter with 11
configurations and a negative control that must TIMEOUT), plus `gelu`, the per-channel end-to-end,
the accelerator-level CSR-drop regression, and ISA28's SECDED encode/decode. Nothing ran them.
The tenth, `tb_cacheops` (2026-12-06), is a CPU-only bench for which cache line the D-cache
maintenance CSRs (0x3a0 / 0x3a1 / 0x3a2) really act on; it runs once more with a slave that may take
W before AW. The eleventh, `tb_axi_wfirst` (2026-12-07), drives `dcache_axi` and a second write master
through `axi4_arb` into a slave that takes W before AW (AXI allows it) and checks no write is lost or hangs.
The twelfth, `tb_periph_cut` (2026-12-07), builds the whole SoC with SPI / GPIO cut (`DISABLE_SPI` /
`DISABLE_GPIO`, a GUI export option) and checks the CPU can read and write the two cut ports without hanging.
The thirteenth, `tb_xbar_awonly` (2026-12-10), is the accelerator data crossbar `axi_xbar_Nto1` with one port
behind an `axi_width_resizer` (up-size, down-size and pass-through): those ports raise W only after their AW
handshake, so the crossbar must grant them on AW alone (`AW_ONLY_GRANT`, set by the flat tops for every port whose
width differs from the bus). Negative controls in its `run.sh` header: `MUT=m08` (grant ignores the bit) and
`AWO_RULE=lt` (the pre-2026-12-10 formula, width < bus) must hang. See the internal development records.

They cost 170 s in total, and the first run showed why that matters: **ISA28's bench was broken in
three independent ways** (hardcoded toolchain triple, hardcoded build-artifact ELFs that are not in
git, and a 4-state `X` sentinel that silently misbehaves under Verilator). All three fixed; see the
script header.

## QSPI / flash boot (tb_soc, three paths)

```bash
bash tb/tb_soc/run_qspi_all.sh          # 3/3, ~4 min (WSL on Windows)
ONLY="qspitest" bash tb/tb_soc/run_qspi_all.sh
```

Controller read/write, `qspi_boot` copy-to-RAM, and `qspi_xip` execute-in-place, all against the
behavioural `w25q_lite_model.v`. The two boot paths pass `+IMAGE=__none__.hex` so **DRAM is left
empty** — the program can only have come from flash. Re-verified on Verilator 5.038 (2026-09-24);
the doc used to credit iverilog, stale since the 2026-09-17 migration.

⚠ Simulation only. Flash boot is disabled on both boards (`boot_mode_i` tied to `1'b1`) and has
never run on silicon — see [docs/QSPI-flash.md](../docs/QSPI-flash.md).

## Operator Co-verification (tb_soc_<op>)

Each Aivado accelerator operator has its own standalone co-verification testbench. **The tb generates,
in SystemVerilog,** the inputs ($random) + weights, computes the software golden, reads the hardware output
back from DRAM and compares it element by element, and prints via `$display`
(v2 style, **fast because it does not go through a real serial port**). The bare-metal driver
`sdk/baremetal/examples/acc_<op>_driver_hs.c` configures registers and runs the hardware purely through
a DRAM mailbox handshake. All of them pass verification under Verilator (`result small error`).

| Folder | Operator | How to run |
|---|---|---|
| `tb_soc_softmax/`     | Softmax              | `./build_run_softmax.sh` |
| `tb_soc_layernorm/`   | LayerNorm            | `./build_run_layernorm.sh` |
| `tb_soc_elementwise/` | ElementWise          | `./build_run_elementwise.sh` |
| `tb_soc_chpool/`      | CHpool               | `./build_run_chpool.sh` |
| `tb_soc_filter/`      | Filter (conv1d)      | `./build_run_filter.sh` |
| `tb_soc_mvm/`         | MVM_afterF2W         | `./build_run_mvm.sh` |
| `tb_soc_mvmtrp/`      | MVM_afterTRP         | `./build_run_mvmtrp.sh` |
| `tb_soc_conv/`        | conv (FP16×INT4)     | `./build.sh` (driver -DCONV_RES_MODE=0) |
| `tb_soc_convres/`     | conv + residual      | `./build_run_convres.sh` |
| `tb_soc_convint8/`    | ConvInt8 (INT8×INT8) | `./build_run_convint8.sh` |
| `tb_soc_pool/`        | Pool (INT8 spatial pooling max/min/avg) | `./build_run_pool.sh` |

> For configuration/layout/register tables, see the per-operator docs under [`../docs`](../docs). These tbs reuse the tb_soc DUT +
> `axi4_ram.v`, only swapping the top-level testbench for each operator's co-verification logic (8-thread Verilator).

## What tb_soc is
- DUT = `biriscv_soc` (`src/soc/`): core + arb/tap + uart_lite/timer/gpio/spi/irq_ctrl.
- The testbench hooks up only two external things: a behavioral AXI4 DRAM (`axi4_ram.v`) + a UART serial receiver
  (deserializes the real serial line `uart_tx` per 8N1 into bytes and prints them). **The UART is real RTL, not a C++/behavioral model.**
- Compiled with Verilator (`--binary --timing`, recommended) or iverilog, pure RTL.

## How to run
```bash
cd tb/tb_soc
./build.sh          # compile (verilator)
./run.sh            # run (loads ../../image/biriscv-linux-5.4.elf by default)
```
Even easier via the GUI: `python3 ../../gui/biriscv_soc_console.py`.

> History: there used to be two generations of testbench, `tb_top` (SystemC+C++) and `tb_rtl` (pure RTL but with a behavioral UART model and no real peripherals);
> both have been superseded by `tb_soc` (all-real RTL peripherals + a real interrupt path) and deleted.
> The generic ELF→hex converter has been moved to [`../scripts/make_hex.py`](../scripts).
