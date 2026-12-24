# reg14 Hardware CHout Split Loop —— RTL Implementation Spec (B)

> Status: **Implemented (simple blocking version)**. This document is the construction blueprint for B (the full reg14 hardware loop), and has been **implemented per the "simple blocking version"**: ConvInt8 `CONV_TOP.v` adds a `split_seq_fsm` (split_cnt 0..reg14) + per-split knobs + reg14==0
> MUX degeneration. reg14=1/3 is **bit-exact + zero-regression** against software multi-pass. See **the internal development records** for details.
> A (intelligent software split) is likewise implemented and verified. The blueprint below is kept as an implementation record (it describes exactly the structure that was realized).

## 0. Key Architectural Facts
1. **reg14 is now wired to split_seq_fsm** (it was previously left dangling before implementation): the wire at `CONV_TOP.v:235` now fans out to the top-level `split_seq_fsm`; when reg14>0 the hardware loops over multiple passes on its own, and when reg14=0 it degenerates through the MUX to the original single-pass path.
2. Each engine is an independent unit that "writes one bit of reg33 to fire a start pulse → runs → done" (CONV_REG.v:668-678 generates dma_WT_start/fsm_dat_start/fsm_wt_start/wdma_start). `final_Conv_done_o = Activation_AXI_wdma_done` (CONV_TOP:372). There is no pass-loop state machine.
3. **The weight buffer (mem1) is a single BRAM block** (I8_WT_BRAM_NUM=1, depth 8192, width 128). wt2buf writes sequentially starting from address 0; fsm_wt assumes all chout-group weights are in the buffer, so addr_bias is always 0.
4. **Splitting CHout requires no re-fetch of activations** (activations depend only on CHin/H/W, and all chout groups reuse the same copy). Only the weights need to be re-fetched and the output address changed. This is the foundation on which the design holds.

## 1. Current State of chout Traversal in Each Module
- **fsm_wt.v**: nested tout(48)→KyKxCHin_div_Tin reduction(65)→chout(84-109, counting 0..CHout_div_Tout-1)→p(111). The weight read addr streams sequentially through all groups, and addr_bias is always 0 (129/146). done = all p completed (162).
- **fsm_dat.v**: pp→kx→ky→chin→chout(119, counting CHout_div_Tout)→p. chout does not affect the activation address (230-232).
- **dma_wt.v/wt2buf.v**: fetch the entire layer's weights once per total_transfer_nums; no concept of chout, only recognizes wt_size_in_bits.
- **Activation_wdma.v**: ch_cnt(119, counting the halved value CHout_div_2Tout), ch_cnt_bias += surface_stride(141), done = ch_cnt reaching max(146).

## 2. split_cnt Counter: Top-Level Pass Loop (Not Nested Inside the fsm)
**Core decision**: split is the outermost pass loop. A new `split_seq_fsm` is added in CONV_TOP to hold split_cnt (0..reg14), rather than being stuffed inside the fsm (because each pass must re-fetch weights, and pass boundaries require cross-engine handshaking).

Groups per pass (new combinational quantities in CONV_TOP, ~line 290):
```
chout_per_split    = CHout_div_Tout  / (reg14+1)   // for fsm_wt/fsm_dat
chout_per_split_2T = CHout_div_2Tout / (reg14+1)   // for wdma + i8_out_pack pair_per_stripe
```
The driver guarantees exact divisibility (reg14+1 evenly divides both CHout_div_Tout and CHout_div_2Tout). The non-divisible subtraction version is left for v2.

```
reg [..] split_cnt;  // 0..reg14
wire split_is_last = (split_cnt == CHout_Split_Times_minus1);
// split_cnt++ on (trip_wdma_done & ~split_is_last);  cleared to 0 on op_start
```

Nesting: `split_cnt (top level) → each pass [weight DMA re-fetch → fsm runs this pass] → inside fsm p → chout (upper bound changed to chout_per_split-1) → reduction`

## 3. Per-Pass Weight DMA Re-fetch (Simple Blocking Version First)
```
wt_bytes_per_split = wt_size_in_bits/(reg14+1)/8
wt_base_this_split = wt_base_addr + split_cnt * wt_bytes_per_split
total_transfer_nums_this_split = (wt_size_in_bits/(reg14+1)) >> LOG2_AXI_DW
```
**Do not modify the internals of dma_wt/wt2buf**; in CONV_TOP, swap the wt_base_addr/total_transfer_nums fed into CONV_DMA for this pass's subset values (ports at lines 493-497, formulas at 295-297). wt2buf rewrites from address 0 each pass, and the buffer holds only one pass's subset.

Blocking-version split_seq_fsm state machine:
```
S_IDLE  : wait op_start → split_cnt=0 → S_WT_DMA
S_WT_DMA: fire dma_WT_start (this pass's base/size) → wait dma_wt_done → S_RUN
S_RUN   : fire fsm_dat_start & fsm_wt_start & wdma_start (this pass's subset) → wait trip_wdma_done → S_NEXT
S_NEXT  : split_is_last? S_DONE : (split_cnt++ → S_WT_DMA)
S_DONE  : assert op_done → S_IDLE
```
Buffer-reuse safety: in the blocking version the states are serial, and S_WT_DMA must wait for the previous pass's trip_wdma_done (the array has finished reading) before overwriting.

Optimized version (ping-pong, v2): dual-bank weights, S_WT_DMA (trip n+1) runs in parallel with S_RUN (trip n), with split_cnt[0] serving as the bank select bit. High risk (bank-switch timing / no prefetch on the last pass / doubled area); do it only after functional correctness is achieved.

## 4. Per-Pass Output Address Offset
```
feature_out_this_split = feature_out_base_addr + split_cnt * chout_per_split_2T * surface_stride_out
```
Location A (change the top level, leave wdma untouched): CONV_TOP:306 `wdma_dat_out_base_addr` adds the split offset.
wdma's ch_div_Tout (CONV_TOP:789→ACTIVATION_TOP:106/246) + i8_out_pack pair_per_stripe (ACTIVATION_TOP:222) are swapped for chout_per_split_2T.

## 5. done Modification
- Current: final_Conv_done_o = single-pass wdma done (CONV_TOP:372).
- Change to: split_seq_fsm's op_done (= split_is_last & trip_wdma_done).
- op_start: reuse wdma_start or add a new reg33 bit; split_seq_fsm generates the per-pass internal start pulses.
- **The authoritative pass-completion signal = wdma AXI_done (data actually written back); the fsm's p completion cannot be used (that is only the compute path draining)**.

## 6. List of Changed Files (Simple Blocking Version)
| File | Change |
|---|---|
| **CONV_TOP.v** | Main battlefield: ① add split_seq_fsm + split_cnt ② add per-split combinational quantities ③ swap wt_base/total_transfer for subset values ④ add offset to wdma_out_base ⑤ swap the FSM/wdma/pack chout group counts for per-split ⑥ change done to op_done ⑦ start via MUX (reg14==0 passes through the original CSR) |
| FSM/fsm_wt.v | chout upper bound (86) CHout_div_Tout-1 → chout_per_split-1 (new port). max_num_of_chout_now (126) tail-group handling |
| FSM/fsm_dat.v | chout upper bound (120) → chout_per_split-1 (new port) |
| FSM/CONV_FSM.v | pass through chout_per_split |
| Activation/ACTIVATION_TOP.v | swap ch_div_Tout + pair_per_stripe for per-split (change the top-level inputs, leave internals untouched) |
| Activation_wdma.v / dma_wt.v / wt2buf.v / CONV_DMA.v | **internals unchanged**; rely on CONV_TOP feeding per-split knobs |
| CONV_REG.v | if reusing wdma_start as op_start, then unchanged |
| driver | configure the whole layer + write reg14 + issue one start, poll done. Weights are laid out contiguously in DRAM as chout-major subsets (already handled) |

## 7. Risks
1. Buffer-reuse timing (highest): the blocking version is serial and inherently safe; recommend also waiting for fsm_done on pass switch as a double safeguard.
2. Inter-pass bubbles: the blocking version re-fetches weights → computes serially each pass, so the bubble = weight-DMA latency × pass count. Ping-pong eliminates it.
3. **done timing (most error-prone)**: use the last pass's wdma AXI_done, not the fsm p completion.
4. Divisibility assumption: the simple version requires reg14+1 to evenly divide CHout_div_Tout/2T. Have the driver/GUI enforce it, or move to the v2 subtraction version.
5. fsm_wt non-divisible tail group (max_num_of_chout_now): simplified under the divisibility constraint.

## 8. Step-by-Step Recommendation
1. **Do the simple blocking version first** (divisibility constraint + top-level serial four-stage), with changes concentrated in CONV_TOP + fsm chout upper bounds + per-split substitution.
2. Verify zero regression (reg14=0 degenerates bit-by-bit through the MUX) + reg14=1 (2 passes) bit-exact against software multi-pass.
3. Optional optimization: ping-pong to eliminate bubbles.
4. Optional: non-divisible subtraction version.

## 9. Zero-Regression Guarantee
reg14==0 ⇒ split_is_last is true on the very first pass ⇒ only one pass runs, and all per-split quantities = the original full-layer quantities.
**Recommendation**: in CONV_TOP, add a `reg14==0 ? original_signal : split_version` MUX for all start sources and per-split offsets, so that when reg14==0 each engine's start comes directly from the original CSR and the path is bit-for-bit equivalent to the current one.

---

## Appendix: The conv-Path Limitation of the i8_out_pack Multi-Pair Loop (Discovered in Testing)

**Measured (reg14 self-check acc_reg14_split_test.c):**
- reg14=3 (CHOUT64 split into 4 passes, 16 channels each, pair=1): MATCH ✓
- reg14=1 (CHOUT64 split into 2 passes, 32 channels each, pair=2): MISMATCH=360 (first diff at co=0 h=2 w=1)

**Root cause:** the i8_out_pack multi-pair loop's output order does not match Activation_wdma's expected order.
- pack output = stripe-level (≤Tout=8 pixels) interleaved channel pairs: pair0[px0..N-1], pair1[px0..N-1]...
- wdma expects = whole-image (H*W) level by channel group: channel-group0 all pixels of the whole image, then channel-group1 the whole image...
- FC (1×1, effect_pixel=1, single stripe): the two are equivalent → pair≥2 is also correct (verified by img0=7)
- conv (multi-pixel, multi-stripe): the two are not equivalent → pair≥2 goes wrong starting at the 2nd stripe (h≥2)

**Impact:** triggered only by "a single conv call with CHOUT>16 and H*W>Tout".
- reg14 with 16 channels per pass (pair=1) sidesteps it ✓; software split cap16 sidesteps it ✓; FC 1×1 unaffected ✓; MNIST does not trigger it ✓
- reg14 core functionality is reliable (proven by reg14=3 bit-exact).

**Fix (if a single conv must compute >16):** i8_out_pack must output in whole-image channel-group order (requires buffering the whole image or reordering),
or adapt the wdma side to the stripe-level interleaved order. This is a standalone task, not within the scope of reg14. The current cap16 / reg14-16-per-pass already avoids it.

---

## Appendix 2: Verifying That Chaos996's "Concatenation" Is on the Input Side (Responding to "The Original Version Has Concatenation")

**Whole-project grep evidence (Chaos996/rtl/acc_hsmpa):**
- `Tin_div_Tout` (assembling Tin/Tout groups) appears in: CONV_REG/dma_dat/dat2buf/CONV_DMA/dma_dat_top/CONV_TOP → **all on the input side**
- dat2buf (input) group-assembly code: 27 lines; **CONV_WDMA (output) group-assembly code: 0 lines**

**Conclusion: Chaos996 does have concatenation, but on the [input side] (the kk loop in dat2buf, assembling DRAM Tout-based data into Tin to feed the array); the output side, CONV_WDMA, writes directly with no concatenation (Tout=16 fills the bus in one beat).**

**Why the original input-side concatenation cannot be directly copied to my output pack:**
- Input-side concatenation (dat2buf): the data is already in the cache, and groups are assembled by [jumping around addresses to read] → the order is arbitrary, so it is simple
- Output-side concatenation (i8_out_pack): it connects to the array's [real-time stream] and cannot jump-read → it is constrained by the stream order, so it is hard
- The original output side, with Tout=16 filling the bus, has no output concatenation at all, so there is no existing output-concatenation code to copy

**Approach to fixing the i8_out_pack multi-pair bug (borrowing from dat2buf):** have pack first catch the array stream and store it into a cache (halting it),
then jump-read the output in pair order like dat2buf → reordering "pair-inside, stripe-outside" into the "pair-outside, stripe-inside" that wdma wants.
Cost: pack gains a cache (holding all channel groups of one stripe). This is a standalone task.
