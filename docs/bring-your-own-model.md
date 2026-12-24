<!-- PRIMARY-HALF: zh -->

# From your own model to the board

You have a model and want it to run in an Aivado SoC on the ZCU102, and to know whether the result is right.
This page covers only that: pick one of three routes, then follow the commands step by step, with what each step
produces and how to tell that it worked. Details live in other documents; links are given.

## 0. Check what this machine can do

```bash
python aivado.py doctor            # simulator / bare-metal toolchain / Vivado / serial ports / weights / GUI: what is there (seconds)
python aivado.py quickstart        # model -> DSE -> generated project -> RTL simulation (1-2 minutes; no board, no Vivado)
python aivado.py prepare --all     # for every shipped model: are the bit / firmware / weights on disk, and how to get what is missing
```

If `quickstart` passes, the half of the chain "layer table -> hardware -> project -> simulation" works on this machine.
The board additionally needs Vivado (to build and program the bit), the RISC-V bare-metal toolchain in WSL
(to build firmware) and the board's serial port.

## 1. Three routes: pick one

| What you have | Route | Automated up to | What you write yourself |
|---|---|---|---|
| The same kind of network with new weights (a Qwen2 / Qwen2.5 checkpoint; a ResNet-20-style CIFAR classifier) | A: `aivado new` | weight blob, firmware and deployment manifest are generated; a shipped bit is used | nothing (a CNN must first be quantized to an INT8 `.npz`) |
| A new network whose operators are all in the library (example: ResNet-50) | B: layer table -> DSE -> quantize -> pack -> generate firmware | the DSE picks the hardware; operator drivers and inference firmware are generated from a spec; pre-board checks | quantization script, integer reference, packing script, deployment manifest (adapt existing ones) |
| No existing bit fits (the DSE chose an array / buffer / operator set that was never built) | C: one more step on top of A or B, `aivado build` | DSE configuration -> the macros and environment variables the build script needs -> bit | nothing; about 1-2.5 h per bitstream (measured on the developers' machine: Vivado 2025.2, 28 cores), may take 4-8 h elsewhere |

Operators that are not in the library (new RTL) are out of scope here: a document that is not in this release explains how the
existing ones are built, is a complete example of
a new operator from design to board.

## 2. Route A: new weights

```bash
python aivado.py new qwen2 <HF checkpoint dir> --name mymodel --dry-run   # checks only: architecture, shapes vs. the firmware's buffers, weights vs. the 1 GiB window
python aivado.py new qwen2 <HF checkpoint dir> --name mymodel             # weight blob + layout header + firmware + models/deploy/mymodel.json
python aivado.py new cnn <firmware spec.json> --weights <weights.npz> --name mycnn    # CIFAR-style classifier (family = cnn_classifier)
python aivado.py prepare mymodel                                          # what is still missing, the command for each, how long
python aivado.py deploy mymodel --check                                   # verifies files + serial port, touches nothing
python aivado.py deploy mymodel                                           # run on the board (program the bit first, see prepare)
```

`new` does not touch the board; if a check fails it says why and refuses. It writes into the tracked tree on purpose:
`models/deploy/<name>.json`, `sdk/baremetal/examples/` and `sdk/baremetal/build/` (`--out` only moves the weight blob).
The generated manifest has `verified = false` and an empty golden: you confirm the first board output yourself
(Section 4) and then record it in the manifest.

## 3. Route B: a new network (ResNet-50 as the example)

The full record is this is the skeleton. The last column says how you know the step worked.

| Step | What | Command / file | Criterion |
|---|---|---|---|
| 1 | Write the layer table (type, channels, size, kernel, stride of every layer; format: [layer-table-and-firmware-spec.md](layer-table-and-firmware-spec.md)) | `models/nets/<name>.json` for a model that goes into the repo, `work/<name>.json` while trying; convert a HuggingFace transformer with `aivado import-hf`, a PyTorch CNN with `aivado import-torch` | `aivado dse` reports no "unmodeled layers" |
| 2 | DSE: pick the array, estimate latency, see which layers are slow | `python aivado.py dse <layer table>` | is the chosen array one that already has a bit (`prepare --all` shows which bit each model uses) |
| 3 | Quantize to INT8 and write an integer reference that **rounds exactly like the hardware** | adapt `models/resnet50_pc_ptq.py`, `models/resnet50_ref.py` | accuracy of the integer reference vs. FP32 (ResNet-50: 78.5% vs. 79.1% on 489 images) |
| 4 | Pack weights and input images, and write the firmware spec | adapt `models/pack_resnet50.py`, `pack_resnet50_x0.py`; self-check `verify_pack_resnet50.py` | rerunning the integer forward pass from the packed files alone gives the logits of step 3 |
| 5 | Generate operator drivers and inference firmware, compile | `python models/gen_model.py models/fw_specs/<name>.json`; `bash sdk/baremetal/build_qwen.sh acc_gen_<name> '<macros>'` (WSL) | it compiles; the pooling shapes in the spec pass the `PlCfg.ok` checks (the generator checks them) |
| 6 | Write the deployment manifest | adapt `models/deploy/resnet50.json`: bit, firmware, load items and addresses, golden | `python aivado.py prepare <name>` and `python scripts/check_all.py` pass |
| 7 | Program the bit, run on the board | the manifest's `bit_program` line; `python aivado.py deploy <name>` | Section 4 |

Things that are easy to get wrong:

- **Firmware family.** `gen_model.py` knows five: `cnn_classifier` (ResNet-20 style), `cnn_vgg`, `cnn_mobilenet`,
  `cnn_resnet` (bottlenecks, residual add inside the operator) and `transformer`. See first whether a new network fits
  one of them; only otherwise is a new template (`models/templates/`) needed.
- **Load addresses.** The weight blob must not cover the bare-metal stack (0x81FFFFF0) or `SIM_EXIT_ADDR` (0x84000000);
  `scripts/check_load_addrs.py` checks this, as part of `check_all`.
- **Large images run in strips.** When a layer's input does not fit the activation buffer (128 KB), the firmware calls
  the operator strip by strip. The generator arranges this. The DSE counts the strips from the activation buffer since
  2026-12-04; for ResNet-50 its convolution estimate is 11-15% below the board (it was 37% below before, see
  a document that is not in this release §1.10).
- **Does the bit carry the three per-channel fixes.** The firmware runs a self-test at boot (the same inputs computed in
  three calls and in one call must agree byte for byte); if it fails, the bit is wrong. Do not skip it and run anyway.

## 4. What counts as "correct on the board"

The criterion is not "the predicted class is right" but **every byte of every layer's output** equal to the integer reference:

```bash
python3 models/resnet50_ref.py --sum 0 > ref0.txt        # per-layer sum32 of the integer reference
#   rebuild the firmware with -DTRACE_LAYER -DDUMP_SUM, run it on the board, save the UART output
python  models/cmp_layer_sums.py <board output> ref0.txt # passes only if every line is identical
```

The first layer that differs is where the problem is (or in its input). If it differs only for one way of calling the
operator (strips, several output groups per call), suspect how the firmware splits the layer before suspecting the
hardware. Measure time with a firmware build **without** per-layer printing (printing is counted in the cycles).

After it passes, record the golden in the manifest (`golden`, `verified`) and keep the raw UART output under
the board logs (not in this release).

## 5. Route C: a new bitstream

There are two ways to get a bitstream, and they build different things:

| Command | Builds | Use it when |
|---|---|---|
| `python aivado.py build <model>` | the bit of a model in this repo, with the repo's build scripts (`fpga/zcu102_psddr/build_*_pso*.tcl`); this is the bit the deployment manifests expect | you want to run a shipped model, or your own weights / network on a shipped architecture |
| `bash fpga/zcu102/scripts/run_stage2.sh` inside an exported project | that exported project's own bit (the SoC you generated or tailored); on ZCU102 its board top is the pure-PS platform (every DRAM address goes to the PS DDR4 via HP0, the same top as the delivered bits; program it with `xsct fpga/zcu102/scripts/program_ps.tcl`) | you changed the SoC itself; there is no ready-made deployment manifest for it |

```bash
python aivado.py build <model> --dry-run       # DSE configuration -> which build script, which macros and environment variables; prints only
python aivado.py build <model> --for-deploy    # builds the bit the manifest expects (starts Vivado)
python aivado.py generate <layer table> work/<name>_soc    # or: export a self-contained SoC project (RTL / simulation / drivers / scripts)
```

Either way: about 1-2.5 h per bitstream (measured on the developers' machine: Vivado 2025.2, 28 cores); it may take 4-8 h elsewhere.

After the build look at two numbers: the post-route WNS (it converged only if ≥ 0) and the utilization report.
**The first time you use a new bit, run a model with a known result first** (the ResNet-20 golden takes two minutes),
then your own. The bit with the depthwise operator does not close timing with Vivado 2025.2 on the developers'
machine (about −0.4 ns), see a document that is not in this release.

## 6. What is not automatic yet

- Quantization, integer reference and packing: one script per model, adapted from an existing one; there is no general
  "any PyTorch model -> weight blob".
- `aivado new` takes only the `qwen2` and `cnn_classifier` families; the ResNet-50 family (`cnn_resnet`) goes through Section 3 by hand.
- The DSE latency model was calibrated on CIFAR-size CNNs and a few transformers; for an ImageNet-size CNN
  (ResNet-50) its convolution estimate is 11-15% low.
- ImageNet accuracy was not measured on the board (no validation set on the developers' machine); for ResNet-50, two
  images are layer-by-layer identical on the board.

## 7. What to read next

| You want to know | Read |
|---|---|
| Every field of the two model JSON files (layer table, firmware spec) | [layer-table-and-firmware-spec.md](layer-table-and-firmware-spec.md) |
| Commands, criteria and cycle counts of every shipped model | a document that is not in this release |
| How firmware is generated from a spec | [firmware-codegen.md](firmware-codegen.md) |
| How far the DSE numbers can be trusted | a document that is not in this release |
| Reproducing from scratch on another machine | [../REPRODUCE.md](../REPRODUCE.md) |
| Where to look first when something breaks | a document that is not in this release |
