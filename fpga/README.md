# `fpga/` — Board Ports (the framework's FPGA-deployment layer)

> This is Aivado **capability #3 (automated project → deployment)** on real silicon. Positioning/terminology:
> a document that is not in this release. ZCU102 = the paper's FPGA target (all 6 DSE-selected
> models board-verified golden); the paper also targets **ASIC (GF22)**, not in this repo yet.

The same Aivado SoC (`src/`), the same software (`sdk/`, `image/`), put onto real silicon.
One subdirectory per board; each is a **thin board-facing layer** — memory controller, clocking,
pins, and vendor primitives — around unchanged SoC RTL.

> **Hierarchy boundary**: the board-level top `zcu102_top_psonly` (PS block port / MMCM / pins; in `zcu102_psddr/fpga_rtl_psonly/`) is that thin layer and lives **here, outside the GUI**; it instantiates `biriscv_soc`, which is the **GUI's second-level top** (CPU + accelerator + interconnect + on-chip peripherals — every instance ↔ one GUI node). DRAM reaches the board top via `biriscv_soc`'s `mem_*` AXI-master boundary port. Generated projects also carry a GUI-hierarchy-matching version of `biriscv_soc` under `gui_hier/` (pure Python, no yosys; synth-equivalent to the nested design) — see [`../gui/flatten/README.md`](../gui/flatten/README.md).

| Port | Device | DRAM | Status |
|---|---|---|---|
| [genesys2/](genesys2/) | Digilent Genesys2, XC7K325T-2FFG900C | MIG 7-series DDR3 in the PL, 1GB, 256-bit AXI | ✅ **measured on hardware** — Linux to a shell, 9 operators PASS, MNIST 16/20, JTAG debug, QSPI self-boot. Kept, no longer maintained |
| [zcu102_psddr/](zcu102_psddr/) | Xilinx ZCU102, XCZU9EG-2FFVB1156E | PS DDR4 (4 GB) through `S_AXI_HP0`; nothing in the PL | ✅ **the delivery line, CNN and transformer** — ResNet-20, VGG-16, ResNet-50, MobileNetV2, DeiT-S, ViT-S, GPT-2, Qwen2.5-0.5B, Gemma-3-270M (`python aivado.py deploy <model>`), plus TinyStories (simulation only on this platform so far); also the Linux bit `build_linux_pso.tcl` |
| [zcu102/](zcu102/) | same board | same pure-PS platform | the generic port: stage ① bring-up (on-chip BRAM, ✅ measured 2026-10-03) and the stage ② scripts exported projects carry (one exported VGG-16 project ran on the board). Linux on the pure-PS platform: simulation only (2026-12-09) |
| [ooc/](ooc/) | — | — | out-of-context synthesis scripts and reports (per-operator area / timing, DSE calibration); board-independent |

The PL DDR4 platforms (the old CNN delivery directory, the mixed PS/PL platform and the PL DDR4 stage ② of `zcu102/`) were
removed on 2026-12-09; see a document that is not in this release.
**TinyStories LLM** on ZCU102 runs on the delivered DeiT bit (`models/deploy/tinystories.json`,
a document that is not in this release); the Genesys2 TinyStories notes
are in [docs/REPRODUCE-TinyStories.md](../docs/REPRODUCE-TinyStories.md).

The delivery directory opens with a table of its current build / program scripts (which bit, which models);
scripts that are no longer used were deleted (git history) or sit in an `archive/` subdirectory with a README saying what replaced them.

Start from [zcu102/README.md](zcu102/README.md) if you want the complete Genesys2 → ZCU102 diff
in one table; it is also the template for porting to a third board.

## What is board-independent (shared, referenced not copied)

The ZCU102 port deliberately **references** these from `genesys2/` instead of duplicating them, so
the two ports cannot silently diverge (the Genesys2 bring-up log has a whole class of bugs that
came from one copy being fixed and another not):

| File | What it is |
|---|---|
| `genesys2/rtl/axi4_bram.v` | Synthesisable AXI4 slave on-chip memory (the `mem_*` subset of `biriscv_soc`), width-parameterised. Used as stage ① main memory and as the stage ② 8KB boot ROM |
| `genesys2/rtl/axi_router2.v` | 1-master/2-slave AXI4 address splitter (`0x8F` window → boot ROM, else → DRAM), width-parameterised. Used by Genesys2 and the ZCU102 stage ①; the ZCU102 stage ② uses `zcu102_psddr/fpga_rtl_psonly/axi_router_psonly.v` (adds the PS address translation) |
| `genesys2/sw/loader.c` + `link_rom.ld` / `link_bram.ld` | The boot-ROM UART loader and its linker scripts — pure SoC-side software, no board dependency |
| `genesys2/scripts/send_image.py` | Host side of the loader protocol (`R` write / `T` self-test / `G` jump) |
| `genesys2/scripts/elf2regions.py` | Slices the Linux ELF into per-PT_LOAD `.bin`s for `send_image.py` |

Board-specific by nature (one copy per port): the top-level RTL, the XDC, the IP generation
script, and the build/run scripts.

> If you ever move these shared files into a `fpga/common/`, update **both** ports' scripts in the
> same commit — a half-done move is exactly the failure mode this note exists to prevent.
