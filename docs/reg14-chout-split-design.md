# reg14 Semi-Automatic Hardware CHout Split —— Design Document

> **[Completed, archived for reference]** —— The reg14 hardware split (simple blocking version) has been implemented and is bit-exact (reg14=1/3 + zero regression).
> See the internal development records and `reg14-chout-split-rtl-spec.md`. This design document is kept for reference;
> the optional follow-up = ping-pong optimization (eliminating the inter-pass bubble).

> Goal: Take today's **software CHout split** (the driver's `for(co0...)` loop + reconfiguring CSRs each batch + re-issuing weights)
> and consolidate it into a **semi-automatic hardware split** —— the driver writes just 1 register `reg14 = CHout_Split_Times_minus1`,
> and the hardware FSM runs the over-cache CHout across multiple passes by itself. Do **ConvInt8** first, then push to Conv (FP16).
>
> Status: **Implemented (simple blocking version)**. ConvInt8's `CONV_TOP.v` is now wired to `split_seq_fsm` (holds split_cnt
> 0..reg14 + per-split knobs); reg14=1/3 is **bit-exact + zero regression** vs. the software multi-pass path (reg14=0 degrades bit-for-bit
> to the original path through a MUX). See **the internal development records** for details. The original design content (analysis/plan) is preserved below.

---

## 1. Background: Why Split CHout

The ConvInt8 weight cache (WT_BUF) has limited capacity (128KB by default). The full weight of one conv layer =
`Ky·Kx·ceil(CHIN/Tin)·Tin · CHout`. When CHout is large (e.g. FC1's 120, or a large conv layer),
the weights exceed the cache → they don't fit in one shot → they must be batched by CHout, each batch loading only a subset of output-channel weights.

**Constraints (verified)**:
- The cache must at minimum hold **Tin conv kernels** (Tin=16, an integer multiple of Tout=8; dat2buf's Tout→Tin repack relies on this).
- Each CHout batch aligns to **2·Tout = 16** (i8_out_pack packs two paired groups).
  The driver aligns using `C8_POUT=(2*C8_TOUT)=16`.

### ★★ Measured Hard Constraint (2026-06, key — redefines the value of reg14)

Using `EXPERIMENT_NO_CAP + FORCE_CHOUT_BATCH=N`, the CHout ceiling of a single operator invocation was measured:

| Single batch | Result |
|---|---|
| 16 (=2·Tout=1 paired group) | ✅ Passes (done asserts normally) |
| 32 (2 paired groups) | ❌ **Hangs** (done never asserts → CPU poll waits forever) |
| 160 (10 paired groups) | ❌ Hangs |

**Conclusion: the hard ceiling for CHout in a single operator invocation is 16 (=2·Tout=1 paired group).** This is not a cache-capacity issue
(the batch=32 weights are nowhere near 128KB); it's that the hardware datapath cannot complete normally when CHout_div_2Tout>1 (done never asserts).

> i8_out_pack itself packs streamingly by effect_pixel (grp0/grp1 pairing), and appears to support multiple groups; but **the actual pipeline
> simply hangs when CHOUT>16** (the root cause could be Activation_wdma's surface_stride traversal, multi-group weight-BRAM addressing, or an
> unfixed bug in the systolic feedback under multiple paired groups). Wherever the root cause lies, the symptom is definitive: **>16 always hangs.**

**This redefines the goal of the reg14 hardware split**:
- The reg14 hardware split **must not make a single "pass" compute >16 channels** (that would hang the same way). Each pass is still limited to 16.
- So the value of reg14 ≠ "let the hardware compute more channels at once", but rather **"consolidate the driver's current multiple software calls (each configuring a bunch of CSRs + re-issuing weights) into an automatic hardware loop over passes, each pass still 16."**
- That is: the driver configures 1 layer + writes reg14=passes-1, and the hardware loops "feed weight subset → compute 16 channels → offset output" for (reg14+1) passes by itself.
  Each pass internally = the currently-working batch=16 path, **reusing the already-verified 16-channel pipeline pass by pass**, never triggering the >16 hang.
- **Bonus**: if along the way the true cause of the >16 hang is pinned down and fixed, reg14 could relax each pass to >16 (higher throughput). But that is
  an optional deep dive; the base reg14 version can first be implemented under the "16 per pass" premise (safe, reusing the verified path).

---

## 2. Current State: Software Split (verified bit-exact, to be replaced)

The driver `run_convint8` (sdk/baremetal/examples/acc_mnist_int8.c) does 3 things per batch:

```c
int batch = max_chout_batch(CHIN_PAD, ky, kx);   // max CHout per batch, computed from the cache capacity
batch -= batch % C8_POUT;                          // align to 2·Tout
for(int co0=0; co0<CHOUT; co0+=batch){             // ← software loop: the CPU splits the work into passes
    int cnt = min(batch, CHOUT-co0);
    run_convint8_batch(CHIN, CHOUT, co0, cnt, ...);// each batch configures the CSRs separately + runs the hardware once
}
```

`run_convint8_batch` per batch:
1. **Weight subset packing**: `_ci_wsrc[((gco*CHIN+chin)*ky+y)*kx+x]`, gco=co0+lchout,
   packs only this batch's co0..co0+cnt weights into A_WT.
2. **Output address offset**: `out_base = A_CONV_OUT + (co0/C8_POUT)*H*W*C8_POUT`,
   each batch writes its output to the corresponding channel-group.
3. **Set CHOUT for this batch**: `CWc(7, CHOUT_PAD=ceil(cnt..))`, reg7 carries this batch's channel count; `CWc(14, 0)` writes reg14 hard to 0 (no hardware split).

**Problem**: the CPU must loop N passes, reconfiguring a pile of CSRs and re-issuing weights each pass → slow, complex driver, and the user interface exposes multiple registers.

---

## 3. Goal: Semi-Automatic Hardware Split (reg14-driven)

The driver configures the **entire layer's** parameters in one shot (full CHout, all weights laid out contiguously in DRAM), writing just one extra register:

```
reg14 = CHout_Split_Times_minus1 = (passes - 1)
```

The hardware FSM loops `(reg14+1)` passes by itself, each pass:
- Weight DMA moves **this pass's subset** of weights from DRAM into the cache (base = wt_base + pass_index × weight-bytes-per-pass)
- The array finishes computing this pass's `CHout/(reg14+1)` output channel groups
- Output DMA writes to **this pass's corresponding channel-group offset** (out_base + pass_index × output-bytes-per-pass)

→ the driver configures 1 layer and writes reg14, with no more for loop.

### Meaning of "Semi-Automatic" (user/driver responsibility vs. hardware responsibility)
- **Driver (the "semi")**: compute the value of reg14 (based on cache capacity + the layer's weight size, = ceil(total-weight/cache)-1),
  and write it once. **No more looping, no more re-issuing weights**. The weights are laid out in DRAM "full-CHout contiguous".
- **Hardware (the "automatic")**: the FSM internally loops reg14+1 passes, automatically advancing the weight base, output base, and per-pass CHout count.

---

## 4. Key RTL Structure (verified, the points to change for implementation)

### 4.1 reg14 definition (CONV_TOP.v:235)
```verilog
wire [`log2_CH-1:0] CHout_Split_Times_minus1 = CONV_REG_14;   // already connected to split_seq_fsm (see the hand-over document)
```

### 4.2 chout traversal (FSM)
- `fsm_dat.v:120`  `chout_is_max_now = (chout == CHout_div_Tout-1)` — the output-channel-group counter reaches the top within a pass
- `fsm_wt.v:83`    comment: "weight read address: each p reads all chout groups' weights (0..total-1) sequentially once"
- `CHout_div_Tout` (CONV_TOP.v:290) `= (CHout+TOUT-1)>>LOG2_TOUT` — total output channel groups to compute in one pass

**Current state**: the FSM finishes `CHout_div_Tout` groups in one pass (assuming all weights are in cache).
**Change**: wrap **another "pass" counter** `split_cnt` (0..reg14) outside the chout loop,
and change `CHout_div_Tout` each pass to **the group count per pass** = `CHout_div_Tout / (reg14+1)` (must divide evenly, guaranteed by the driver).

### 4.3 Weight DMA (per-pass base advance)
- `CONV_DMA.v:46` `wt_base_addr` (=reg11), `dma_wt.v:16` `wt_size_in_bits` (=reg12) determine how much to move.
**Change**: per-pass weight base = `wt_base_addr + split_cnt × (weight-bytes-per-pass)`;
per-pass `wt_size_in_bits` = total-weight / (reg14+1). Re-trigger weight DMA on pass switch.

### 4.4 Output DMA (per-pass channel-group offset)
- `Activation_wdma.v:141` `ch_cnt_bias += feature_surface_stride` — address stepping between channel groups
- `ACTIVATION_TOP.v:107` `Activation_wdma_out_base_addr = conv_wdma_dat_out_base_addr` (=reg13)
**Change**: per-pass output base = `feature_out_base_addr + split_cnt × (output channel-groups-per-pass × surface_stride)`.

---

## 5. Implementation Plan (stepwise, ConvInt8 first)

### Step 1 — Expose reg14 at the top level, compute per-pass quantities
In CONV_TOP.v:
```verilog
wire [`log2_CH-1:0] split_times      = CHout_Split_Times_minus1 + 1'b1;   // number of passes
wire [...]          chout_per_split   = CHout_div_Tout / split_times;       // groups per pass (the driver guarantees exact division)
wire [31:0]         wt_bytes_per_split= wt_size_in_bits / split_times / 8;  // weight bytes per pass
wire [31:0]         out_groups_per_split = chout_per_split;                 // output groups per pass
```
> Note: implement the division via shift/lookup (is split_times constrained to a power of 2? or the driver only supplies evenly-dividing values).
> **Simplified tier**: constrain split_times ∈ {1,2,4,8} → use shifts, no general divider needed.

### Step 2 — Add a "pass" counter to the FSM
At the top of fsm_wt/fsm_dat (or CONV_FSM), add:
```verilog
reg [`log2_CH-1:0] split_cnt;          // current pass index 0..reg14
wire split_is_max = (split_cnt == CHout_Split_Times_minus1);
// within one pass the chout upper limit becomes chout_per_split-1 (was CHout_div_Tout-1)
// chout at its limit + all pixels of this pass computed → split_cnt++, triggers the next pass's weight DMA + output base address offset
```

### Step 3 — Weight DMA batched by pass
- On pass switch, the weight DMA base = `wt_base + split_cnt × wt_bytes_per_split`, length = weights-per-pass.
- The cache holds only one pass's weights (= the amount the software loads per batch today); the capacity constraint is unchanged.

### Step 4 — Output DMA offset by pass
- Per-pass output base = `feature_out_base + split_cnt × out_groups_per_split × surface_stride`.

### Step 5 — Driver simplification
```c
// hardware-split version: the driver configures only the whole layer + reg14, no for loop any more
int total_wt_bytes = ky*kx*CHIN_pad*CHOUT;          // weights of the whole layer
int splits = ceil(total_wt_bytes / WT_CACHE_BYTES);  // number of passes (rounded up to a power of 2)
CWc(14, splits-1);                                   // ★write only this one
CWc(7, CHOUT_PAD_full);  CWc(11, A_WT_full);  CWc(13, A_CONV_OUT);  // whole-layer parameters
run_once();                                          // the hardware runs the splits passes by itself
```

---

## 6. Verification Plan

1. **Zero regression**: with reg14=0 (splits=1), behavior == current state (no split). First confirm the reg14=0 path is bit-level unchanged.
2. **Hardware split vs. software split golden**: construct a layer whose CHout exceeds the cache (e.g. CHout=256),
   - the software-split version produces the golden output (already verified bit-exact)
   - the hardware-split version (reg14=splits-1, single configuration) produces its output → **byte-for-byte compare against golden**
3. **Full MNIST chain**: FC1 (over-cache) uses the hardware split, end-to-end img0=7 + bit-exact with host.
4. **tb**: build a reg14>0 case in tb_pool_native / acctop, compared against golden.

---

## 7. Risks and Simplifications

- **Division**: a general divider for `CHout_div_Tout / split_times` is expensive. **Simplify**: constrain split_times ∈ {1,2,4,8} (shifts),
  and have the driver round batch up to a power of 2. Covers actual needs (FC1, etc.) at low cost.
- **Even-division constraint**: CHout_div_Tout must be divisible by split_times. The driver is responsible (pad CHout to divide evenly).
- **FSM change regression**: the pass counter is nested outside the chout loop; when reg14=0, split_is_max is always true → degrades to the original single-pass path,
  guaranteeing zero regression. This is the most critical safety net.
- **Weight DRAM layout**: the hardware split requires the whole layer's weights to be contiguous in DRAM (in CHout order); the driver fills it once,
  no more re-issuing per batch → actually saves CPU vs. the software version.

---

## 8. Generalizing to Other Operators

- **Conv (FP16)**: same structure as ConvInt8 (same fsm_wt/fsm_dat + chout loop), reg14 in the same position, copy directly.
  Difference: FP16 is 16-bit per channel (loose), output packing differs (no i8_out_pack), aligns to Tout rather than 2·Tout.
- **Matrix/MVM**: already has a partial hardware split (Feature_Head 6×); evaluate whether it can be unified under reg14 semantics.
- **POOL**: per-channel operation, no weights; CHout split has different meaning (mainly spatial blocking, already implemented via split_w/split_h). reg14 does not apply.

---

## 9. Benefits After Completion

- Driver: `run_convint8`'s for loop + per-batch weight re-issue → deleted, leaving only a single configuration + writing reg14.
- User interface: the CHout split consolidates from "multiple software configurations" into "1 register", aligning with the GUI/IP-ification direction.
- Performance: eliminates the CPU overhead of reconfiguring CSRs + re-issuing weights each pass (the hardware DMA moves data pass-by-pass directly).
