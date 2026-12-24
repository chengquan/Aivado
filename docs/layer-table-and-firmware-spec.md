<!-- PRIMARY-HALF: zh -->

# Layer tables and firmware specs: the two model JSON formats

The repository has two kinds of file that are both called "model JSON". They live in two directories, are read by two
sets of programs, and their fields are not interchangeable. Using the wrong one is rejected (`dse` given a firmware
spec reports `[S2]` and says so). This page lists the fields of both. The field tables were checked against the code
that reads them (`models/check_config.py`, `models/dse.py`, `models/gen_firmware.py`, 2026-12-04).

| | Layer table | Firmware spec |
|---|---|---|
| Location | `models/nets/<name>.json` | `models/fw_specs/<name>.json` |
| Describes | the **shape** of every layer of the network (type, channels, size) | everything the firmware of this model needs **on one particular hardware**: array tier, buffer addresses, segment numbers in the weight blob, how the layers connect |
| Read by | `aivado dse`, `generate`, `build`, the GUI's DSE window, the shell's `read_model` | `python models/gen_model.py` (generates operator drivers and inference firmware), `aivado new cnn` |
| Written by | hand; `aivado import-hf` (transformers); `aivado import-torch` (CNNs) | each model's packing script (`models/pack_*.py`), together with the weight blob so that the segment numbers match; the first few were written by hand |
| Check | `python models/check_config.py models/nets/x.json` (the first step of `dse` / `generate`) | `python models/check_config.py models/fw_specs/x.json` (the first step of `gen_firmware.py`) |
| Relation to hardware | none. The same layer table can be estimated on different arrays | bound to one hardware (`hw.tin` / `hw.tout` / buffer sizes). Another array tier means repacking and a second spec (`resnet50.json` vs. `resnet50_t32.json`) |

The layer table comes first (it is used to choose the hardware); the firmware spec exists only after the hardware is
fixed and the weights are quantized and packed. There is no automatic conversion: the firmware spec holds information
the layer table does not have (segment numbers after quantization, buffers, how the first layer is unfolded), and the
layer table has notations the firmware spec does not care about (a fully connected layer written as `fc`). The whole
route is in [bring-your-own-model.md](bring-your-own-model.md).

---

## 1. Layer table (`models/nets/*.json`)

### 1.1 Top level

```json
{ "name": "MyNet-INT8", "layers": [ { … }, { … } ] }
```

| Field | Type | Required | Meaning |
|---|---|---|---|
| `layers` | array | yes, non-empty | the layers in execution order. Empty: `[S3]`; not an array: `[S2]` |
| `name` | string | no | printed in the report title. If it contains `resnet20` / `vgg16` / `resnet50` / `deit` / `vit` / `gpt2` / `qwen`, the report's conclusions add the board measurement of that shipped model |
| `objective` | string | no | what the DSE minimizes: `table` (one pass over the layer table, default), `decode` (time per decoded token) or `request` (prefill of `--prompt-len` tokens + `--gen-len` decode steps); `--objective` overrides it |
| `precision` | object | no | accuracy data for the precision search: `metric` (`ppl` or `top1`), `reference`, `classes` (`{name: {match: [name patterns of proj layers], label}}`), `measured` (`[{formats: {class: format}, value, recipe, needs, board}]`); formats are the keys of `models/precision_formats.json`; which formats a layer class may use is the union of what its operators can run (a recipe's act / wt / wt_scale / out all in the operator's `formats` in `gui/ops_builtin.json`), and `classes.<name>.types` optionally limits a class to some layer types. Without it the network keeps FP16 / INT8. Example: `models/nets/qwen05b.json`; details in the DSE calibration record (not in this release) |
| `cpu_per_token` | object | no | CPU work per decoded token measured on the board (RoPE, argmax, embedding, KV write-back, cache flushes), per firmware: `{mx: {cycles, what, what_en, source}, fp16: {...}}`. DSE's decode = accelerator estimate + this constant; absent → the report says it was not measured. Layer keys used with it: `only: "mx_decode"` (a layer that only exists in the MX firmware's decode, e.g. Qwen's q/k/v bias adds) with `bias_of` (the projection whose precision class it follows); `op: "silu_mul"` (one two-input silu·mul op); `calls_per_head` on `mvm` (how many calls the firmware issues per head when decoding); `token: 1` on `proj` / `ln` keeps a last-token-only layer (lm_head, ln_f) at one token. Details: the DSE calibration record (not in this release) |
| anything else (`source`, `__doc__`, …) | any | no | not read; for people |

Print a minimal sample: `python aivado.py dse --example`.

### 1.2 Fields common to every layer

| Field | Type | Required | Meaning |
|---|---|---|---|
| `type` | string | yes | the layer type, see 1.3. Missing or not a string: `[S4]` |
| `name` | string | no | used in the report; shown as `type+index` when absent |

Every size field must be a JSON **integer** (`"cin": "3"` in quotes is `[S5]`) and greater than 0 (0 or negative: `[L1]`).

### 1.3 Fields per type

"Required" is the `_NEED` table of `check_config.py`; a missing one is `[S6]`. "Default" is what the code uses when the field is absent.

**The INT8 convolution family** (as soon as `conv` / `convres` / `fc` appears in a layer table the whole network is
estimated as INT8 on the convolution array; otherwise as FP16 on the matrix array -- `dse.model_precision`)

| `type` | Required | Optional (default) | Meaning |
|---|---|---|---|
| `conv` | `cin` `cout` `h` `w` | `ky` `kx` (3), `stride` (1), `depthwise` (false), `groups` | `h` `w` are the **input** height and width; the output is `⌈h / stride⌉` (same padding). **Do write `ky` `kx`**: latency uses the default 3×3 while the weight-footprint lower bound uses 1×1, so the two defaults differ |
| `conv` + `"depthwise": true` | as above | `groups` | depthwise convolution, costed with the depthwise operator's formula. Write it as in `mobilenetv2.json`: `"cin": 1, "cout": C, "groups": C, "depthwise": true` |
| `convres` | as `conv` | as `conv` | a convolution whose output is added to a residual path (the add happens inside the convolution operator). Computed like `conv`, plus one more read stream as large as the output |
| `fc` | `cin` `cout` | -- | fully connected, treated as a 1×1 convolution on a 1×1 map |
| `pool` | `cin` `h` `w` | `cout`, `ky`, `kx`, `stride` | spatial pooling. **The cost formula is hard-wired to 2×2 with stride 2**; `ky` / `kx` / `stride` do not change the estimate (global average pooling is an extrapolation, see a document that is not in this release); write them so that people can read the table |

```json
{"name": "c1",   "type": "conv",    "cin": 3,  "cout": 64, "h": 224, "w": 224, "ky": 7, "kx": 7, "stride": 2}
{"name": "c2",   "type": "convres", "cin": 64, "cout": 64, "h": 56,  "w": 56,  "ky": 3, "kx": 3}
{"name": "dw",   "type": "conv",    "cin": 1,  "cout": 96, "h": 112, "w": 112, "ky": 3, "kx": 3, "groups": 96, "depthwise": true, "stride": 2}
{"name": "pool", "type": "pool",    "cin": 64, "cout": 64, "h": 112, "w": 112, "ky": 3, "kx": 3, "stride": 2}
{"name": "fc",   "type": "fc",      "cin": 2048, "cout": 1000}
```

**The FP16 matrix family** (transformers)

| `type` | Required | Optional (default) | Meaning |
|---|---|---|---|
| `proj` | `cin` `cout` `token` | -- | linear projection: `token` rows, each `cin` → `cout`. QKV, output projection, FFN and lm_head are all this |
| `mvm` | `token` `width_in` `width_out` | `variant` (`"trp"`), `heads`, `head_dim` (`max(width_in, width_out)`) | the matrix products of attention. `variant`: `"f2w"` is QKᵀ, `"trp"` is AV. **Only with `heads` is the attention cost formula used** (one token × token matrix per head); without it a single head is costed, which under-counts by tens of times |
| `softmax` | `token` | `heads` (1) | one token × token softmax per head |
| `ln` | `chin` `token` | -- | LayerNorm / RMSNorm: `token` rows, each normalized over `chin` channels |
| `elementwise` | `cin` | `h` (1), `w` (1), `streams`, `op` | element-wise operation. `streams`: 3 = two inputs and one output (residual add), 2 = one input and one output (GELU / SiLU). Without `streams` it is guessed as 2 if the name or `op` contains `gelu` / `silu` / `act` / `norm` / `relu` / `tanh` / `scale`, else 3 |
| `chpool` | `chin` `win` | -- | average over channels: `win` positions, `chin` channels each |
| `filter` | -- | `dat_num` (10000), `kx` (167) | 1-D FIR: `dat_num` samples, `kx` taps |

Aliases of `mvm`: `mvmtrp` / `mvm_trp` / `mvm_aftertrp` equal `"type": "mvm", "variant": "trp"`; `mvmf2w` / `mvm_f2w` / `mvm_afterf2w` equal `variant: "f2w"`.

```json
{"name": "b0_ln1", "type": "ln",      "token": 197, "chin": 384}
{"name": "b0_qkv", "type": "proj",    "token": 197, "cin": 384, "cout": 1152}
{"name": "b0_qk",  "type": "mvm",     "variant": "f2w", "token": 197, "width_in": 64, "width_out": 197, "heads": 6, "head_dim": 64}
{"name": "b0_sm",  "type": "softmax", "token": 197, "heads": 6}
{"name": "b0_av",  "type": "mvm",     "variant": "trp", "token": 197, "width_in": 197, "width_out": 64, "heads": 6, "head_dim": 64}
{"name": "b0_res", "type": "elementwise", "op": "add", "streams": 3, "cin": 384, "h": 197, "w": 1}
{"name": "b0_act", "type": "elementwise", "cin": 1536, "h": 197, "w": 1, "streams": 2}
```

**What `token` means and what the report measures.** `token` is how many tokens pass at once. With `token: 64` in the
layer table, the DSE's "one inference" is the time for a whole 64-token sequence to pass once (one inference of an
encoder, or the prefill of a language model), **not** the time per token of autoregressive decoding. The report's
conclusions carry a line that says so. The repository has no ready-made layer table for decoding one token; the ones
used for calibration are built in code in `models/verify_calib.py` (`qwen_decode_layers()`, `gpt2_decode_layers()`),
and you can write yours after them.

**Unknown types** (`lstm`, `convtranspose`, …): `dse` does not fail; it applies the generic convolution formula, prints
a number, and adds a "★★unmodeled layers" warning to the report -- neither those layers nor the totals can be trusted.
Such a type needs `cin` `cout`, otherwise `[S6]` with the list of types the operator library has. `generate` refuses a
layer table that contains such a layer.

### 1.4 Check rules

| Rule | When |
|---|---|
| `S1` | the top level is not an object |
| `S2` | there is no `layers` list (it says so when the file is a HuggingFace `config.json` or a firmware spec) |
| `S3` | `layers` is empty |
| `S4` | a layer is not an object, or has no `type` |
| `S5` | a size field is not an integer |
| `S6` | a field required for this type is missing |
| `L1` | a size is 0 or negative |

### 1.5 How to get a layer table

| Source | Command |
|---|---|
| A HuggingFace transformer (gpt2 / qwen2 / llama / mistral / gemma / vit / deit) | `python aivado.py import-hf <HF dir or config.json> -o work/x.json` (reads only `config.json`, no torch needed) |
| A PyTorch CNN (torchvision, torch.hub, or your own `nn.Module`) | `python aivado.py import-torch --tv resnet50 --input 3,224,224 -o work/x.json` (needs torch; on Windows run it in WSL: `wsl -d Ubuntu-22.04 -- python3 models/torch2net.py …`) |
| Neither | by hand. `python aivado.py dse --example > work/x.json` prints a sample to edit |

(`work/` is git-ignored. Put a table under `models/nets/` only when the model is meant to go into the repository.)

`import-torch` (`models/torch2net.py`) reads only the structure: one layer per convolution, pooling and fully connected
module; BN and ReLU produce no layer; a residual add produces no layer and marks the convolution on the main path as
`convres`. If the network contains modules it does not know (attention, transposed convolution, functional pooling) it
writes no file by default and lists them. Comparison with the hand-written tables of the repository on 2026-12-04
(names dropped, type and sizes compared layer by layer):

| Network | Result |
|---|---|
| torchvision `resnet50` vs. `nets/resnet50.json` | 56 layers identical, order included |
| hub `cifar100_vgg16_bn` (`--no-head`) vs. `nets/vgg16.json` | 18 layers identical |
| hub `cifar100_resnet20` (`--no-head`) vs. `nets/resnet20.json` | 21 layers identical; one ordering convention differs (downsample before the block or before the add). Before 2026-12-04 only 17 matched: the hand-written table gave four stride-2 convolutions by their output size without `stride` (`h: 16` instead of `h: 32, stride: 2`); it was corrected that day (whole-network DSE 92,489 → 94,530 cycles, 2.2%) |
| torchvision `mobilenet_v2` vs. `nets/mobilenetv2.json` | 54 layers with identical sizes; the importer marks 10 1×1 convolutions that carry a residual add as `convres`, the hand-written table says `conv` |

The hand-written `vgg16.json` and `resnet20.json` have no classifier head (global pooling and fully connected), hence `--no-head`.

---

## 2. Firmware spec (`models/fw_specs/*.json`)

`python models/gen_model.py models/fw_specs/<name>.json` reads it and generates `sdk/baremetal/examples/acc_ops_*.h`
(operator drivers) and `acc_gen_<name>.c` (inference firmware).

### 2.1 Common fields

| Field | Type | Required | Meaning |
|---|---|---|---|
| `family` | string | yes | the firmware family; selects the template and which group of fields below applies: `cnn_classifier` / `cnn_vgg` / `cnn_mobilenet` / `cnn_resnet` / `transformer` |
| `name` | string | yes | written into the header comment of the generated files |
| `banner` | string | no (default = `name`) | the line the firmware prints at boot (the sentence a deployment manifest's `until` waits for usually contains part of it) |
| `op_specs` | array of strings | no | register tables of the operator drivers (`models/ops/*.json`), from which `acc_ops_*.h` is generated. Empty array = use the hand-written shared header |
| `build` | string | no | the macros this firmware is compiled with. `gen_model.py` prints them as the compile command; the manifest's `firmware_build` should agree |
| `blob_magic` | 4 ASCII characters | required for the CNN families | the magic word at the head of the weight blob, by which the firmware recognizes it (`R20B`, `VGP1`, `MBV2`, `R50B`) |
| `note` and anything starting with `__` | any | no | not read |

Addresses are hexadecimal **strings** (`"0x81000000"`), copied into the C code as they are.

### 2.2 `hw` (CNN families)

| Field | Families | Meaning |
|---|---|---|
| `tin`, `tout` | all CNN families | input / output parallelism of the array. Must match the bit that is programmed |
| `wt_dw` | all | weight width, 8 |
| `blob_base` | all | the DDR address the weight blob is loaded to; equal to the `addr` of that item in the manifest's `loads`. It must not cover the bare-metal stack (0x81FFFFF0) or 0x84000000 (`scripts/check_load_addrs.py` checks) |
| `buffers` | all | addresses of the feature-map buffers. `cnn_classifier`: `H0` `H1` `A` `SKIP`; `cnn_mobilenet` / `cnn_resnet`: `H0` `H1` `R` (three rotating) plus `POOL`, `LOGIT` |
| `win_ci8` | `cnn_classifier` | CSR window offset of the INT8 convolution operator |
| `wt_cache_bytes` | `cnn_resnet` | bytes of weight cache in the bit (256 KB = 262144, 1 MB = 1048576). The generator uses it to split a layer into several calls |
| `dat_buf_bytes` | `cnn_resnet` | bytes of the activation buffer usable by one call (131072; only half on a bit without the `I8_DAT_ADDR` fix). Layers whose input does not fit are run in strips of this size |

### 2.3 `cnn_classifier` (ResNet-20 style: stem → basic residual blocks → global pooling → fully connected)

| Field | Meaning |
|---|---|
| `input` | `h` `w`: input image size; `cin_pad`: what the input channels are padded to |
| `stem` | the first convolution: `cin` `cout` `k` `s` `p` `relu` |
| `blocks` | array; each block has `cin` `cout` `stride` `downsample` (boolean; whether there is a 1×1 shortcut convolution) `hin` (input height / width of the block). A block is two 3×3 convolutions |
| `head` | `gap`: `h` `w` `ch`; `fc`: `cin` `cout`; `ncls`: number of classes |

The segment numbers in the weight blob are assigned by the generator in the order "stem, each block's c1 / c2 / (dn), fc,
test images, …"; the spec does not state them. This is the family `aivado new cnn` accepts.

### 2.4 `cnn_vgg`

| Field | Meaning |
|---|---|
| `convs` | array of `[input channels (padded), output channels, input height / width]`. All 3×3, stride 1, padding 1, with ReLU |
| `pool_after`, `feature_dim` | **not read** (which layers are followed by pooling is written in the template); for people |

### 2.5 `cnn_mobilenet` and `cnn_resnet` (one flat layer table)

`input`: `h` `w`; `x0`: the DDR address of the input images; `cnn_resnet` also has `n_images` (images in the input blob, default 1).
`cin_pad` of `cnn_mobilenet` and `stem_im2col` of `cnn_resnet` (which kernel the first layer was unfolded with) are not
read when generating firmware; they are a record for people.

The `layers` array, per layer:

| Field | Family | Meaning |
|---|---|---|
| `n` | both | layer name (used in error messages) |
| `type` | `cnn_resnet` | `"conv"` or `"pool"` |
| `cin` `cout` `k` `s` `p` `hin` `hout` | both | channels, kernel, stride, padding, input / output height and width (square maps). `hout` must equal `(hin + 2p − k) / s + 1`, else `[C3]` |
| `relu` | both | whether a ReLU follows the convolution (0 / 1) |
| `dw` | `cnn_mobilenet` | 1 = depthwise convolution |
| `src` | `cnn_resnet` | which layer's output is the input (−1 = the input image) |
| `res` | both | which layer provides the other operand of the residual add (−1 = none). The add happens inside this layer's convolution operator |
| `res_relu` | `cnn_resnet` | whether a ReLU follows the add (default 0) |
| `wseg`, `pseg` | both | the segment numbers of this layer's weights and per-channel quantization parameters in the weight blob (−1 for pooling layers). **Written by the packing script**; editing by hand breaks the match with the blob |

`head`: `gap`: `k` (window of the global pooling = height / width of the last layer), `ch` (channels), `onediv`
(encoding of the average-pooling divisor, computed by the packing script); `fc`: `cin` `cout` `wseg` `pseg`; `ncls`.

How the buffers rotate, into how many calls a layer is split and which layers run in strips is computed by the
generator from the fields above; the spec does not state it.

### 2.6 `transformer`

| Field | Required | Meaning |
|---|---|---|
| `subfamily` | yes | which template: `encoder` (DeiT / ViT), `gpt2_decoder`, `qwen_decoder` (`models/templates/<subfamily>.c.tmpl`) |
| `layout_header` | yes | name of the weight-layout header (`deit_layout.h`, …), generated by `models/gen_*_layout.py`; **the actual dimensions of the model are in that header** |
| `prompt_ids` | no | prompt tokens built into a decoder firmware (default: the GPT-2 encoding of "The meaning of life is") |
| `dims` | no | `D` `NBLK` `NH` `HD` `FFN` `T` / `TMAX` `VOCAB` `NCLS` …. **Not read when generating firmware** (`layout_header` decides); `check_config.py` uses it for two rules: `T1` a dimension is 0 (with zero heads the matrix product never finishes), `T2` `NH × HD ≠ D` |
| `variants` | no | notes on normalization / activation / position encoding / decoding. Not read; for people |

### 2.7 Check rules

| Rule | When |
|---|---|
| `C1` | a convolution's channels, kernel, stride or input size is 0 or negative |
| `C2` | the kernel is larger than the padded map |
| `C3` | the `hout` in the spec differs from the formula |
| `T1`, `T2` | see `dims` in 2.6 |

The rules only catch entries that cannot possibly be right; a number that looks plausible but is not the one you
meant is found by the layer-by-layer comparison (Section 4 of [bring-your-own-model.md](bring-your-own-model.md)).

---

## 3. The third kind: deployment manifest (`models/deploy/*.json`)

`aivado deploy` / `prepare` read yet another JSON: which bit, which firmware, which files to load to which addresses,
which sentence to wait for on the UART, what the golden is. `prepare` and `deploy` refuse a file that is not a manifest
(a layer table or firmware spec is named as such) or lacks one of the required fields:

| Field | Meaning |
|---|---|
| `bit` | the bitstream the board must run (deploy does not program it) |
| `prog` | the firmware `.bin` |
| `go` | the address to jump to, hexadecimal string |
| `until` | the UART text that ends the capture |
| `port`, `baud` | serial port and baud rate |
| `loads` | list of `{tag, file, addr, skippable}`; may be empty. `skippable: true` marks large weights that stay in DDR |

The other fields (`bit_build`, `bit_program`, `firmware_build`, `firmware_md5`, `blob_build`, `first_time`, `golden`,
`verified`, …) are checked by `models/deploy/check_manifests.py` (part of `check_all`); adapt an existing manifest, or
let `aivado new` generate one.
