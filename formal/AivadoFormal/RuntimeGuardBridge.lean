import AivadoFormal.Premises
import AivadoFormal.PremiseCover

/-!
# RuntimeGuardBridge — Formal Bit-Vector-to-Nat Bridges for Real Aivado Runtime Guards

This file formally bridges **real, unmodified Aivado runtime guards** from their concrete
bit-vector enforcement semantics (`BitVec`) to Aivado's unbounded-`Nat` Lean 4 premise predicates
(`AivadoFormal.Premises` and `AivadoFormal.PremiseCover`) and downstream operator correctness
theorems, together with **negative wraparound / truncation counterexamples** showing how naive
bounded-width checks fail silently.

## Verified Real Unmodified Aivado Guards

1. **RTL Hardware Start-Check #1 (`src/operator/ops/mx/mx_fsm.v`, lines 148–169, 202–222)** —
   *Direct Yosys 0.71+243 BTOR2 extraction* for both delivered parameterizations (`RD_DW = 256` and
   `RD_DW = 512`, `KMAX_LOG2 = 13`), plus parameterized `BitVec 32` proof for all
   `KMAX_LOG2 ∈ {11, 12, 13, 14, 15}` and `RD_DW ∈ {256, 512}`:
   - Exact equivalence between the verbatim Yosys-extracted sequential start-gating cone
     (`cfg_bad`, `cfg_bad_dw`, `cfg_bad_al`, `err_next`, `go_sr_next`, `busy_next`) and
     `mxFsmAccept`.
   - Soundness bridge to unmodified `Aivado.Premise.pMxShape` (`mx.shape`) and
     `Aivado.Premise.pMxAlign` (`mx.align`), lossless latching of `cfg_k` / `cfg_n`, and
     end-to-end composition with `Aivado.mxF8_row_beats`, `MxRd.bursts_no_cross`, and
     `Rd2Path.mx_no_cross`.
   - Negative counterexamples: truncated 16-bit `K` check (`K = 0x00010040`) and missing
     alignment check (`wt_base = 0x00000FE0` triggering 4-KB page crossing).

2. **RTL Hardware Start-Check #2 (`src/operator/ops/gemm/gemm_shell.v`, lines 123–144 +
   `gemm_csr.v`, line 156)** — *Direct Yosys 0.71+243 BTOR2 extraction* (`TOUT = 16`,
   `S_WT_BUF_LOG2BITS = 17` → `WT_BUF_ROWS = 512`, `S_DAT_BUF_LOG2BITS = 20` → `DAT_BUF_ROWS = 4096`):
   - Exact zero-overflow proofs for the verbatim Yosys-extracted 2-stage pipelined bit-vector
     multipliers (`wt_rows_need : BitVec 30`, `m_rows_s : BitVec 25`, `dat_rows_need : BitVec 38`).
   - Soundness bridge from `start_ok = 1#1` to ALL THREE unmodified GEMM predicates:
     `Aivado.Premise.pGemmShape` (`gemm.shape_nonzero`), `Aivado.Premise.pGemmWt`
     (`gemm.wt_capacity`), and `Aivado.Premise.pGemmAct` (`gemm.act_capacity`), composed end-to-end
     with `Aivado.GemmSched.wt_addr_lt_depth`, `Aivado.Premise.gemmAct_sound`, and
     `Aivado.Premise.gemmShape_ok`.
   - Negative counterexamples: naive 16-bit `wt_rows_need` wrap (`k = 4096, n = 4096`) and naive
     32-bit `uint32_t` `dat_rows_need` wrap (`k = 32768, apw_m1 = 127, m = 16384` → `2^32 ≡ 0`).

3. **C Driver & Baremetal Firmware `uint32_t` Runtime Guards**:
   - **3A. Linux Kernel Driver (`build-os/kernel-patches/aivado_operator.c`, lines 24–25, 51–63)
     and Userspace DMA Pool Guard (`sdk/linux/examples/acc_demo.c`, lines 24–28, 57–64, 84–88)**:
     Exact iff-soundness of `yacc_mmap` (`len ≤ 0x00400000`) and general overflow-safe
     `dmaRangeGuardSafe`, counterexample for naive `base + size ≤ limit` wraparound, PLUS an
     honest audit of unmodified `acc_demo.c:87` proving soundness under bounded dimensions,
     a concrete real-code `uint32_t` wraparound counterexample (`CHIN = 524288, WIN = 4096`),
     and a verified pure-`uint32_t` overflow-safe replacement.
   - **3B. `conv.acc32` (`Aivado.Premise.pConvAcc`) and `dw.line_stride`
     (`sdk/baremetal/examples/acc_ops_depthwise.h`, line 22 + `src/operator/ops/dw/dw_engine.v`,
     lines 495–502)**:
     Pure-`uint32_t` overflow-safe factored guard iff `pConvAcc` (composed with `convAcc_premOk`),
     naive `uint32_t` wraparound counterexample, unsigned CSR-width no-wrap theorem
     (`65535 * 255 * 255 < 2^32`) contrasted with signed `int32_t` overflow, AND `dw.line_stride`
     bridge to `Aivado.Premise.pDwStride` and `DwFetch.merged_read_rows`.

Zero `sorry`, zero `bv_decide`/`native_decide`; standard Lean 4 axioms only.
-/

namespace Aivado
namespace RuntimeGuardBridge

open Aivado.Premise

/-! ## Section 0: Reusable Bit-Vector Helper Lemmas (Standard Axioms Only) -/

private theorem bv1_cases (x : BitVec 1) : x = 0#1 ∨ x = 1#1 := by
  have hx := x.isLt
  have h : x.toNat = 0 ∨ x.toNat = 1 := by omega
  rcases h with h0 | h1
  · left; apply BitVec.eq_of_toNat_eq; exact h0
  · right; apply BitVec.eq_of_toNat_eq; exact h1

private theorem bv1_and_eq_one {a b : BitVec 1} :
    (a &&& b) = 1#1 ↔ a = 1#1 ∧ b = 1#1 := by
  rcases bv1_cases a with rfl | rfl <;> rcases bv1_cases b with rfl | rfl <;> decide

private theorem bv1_ite_eq_one {c : Bool} :
    (if c then (1#1) else (0#1)) = 1#1 ↔ c = true := by
  cases c <;> decide

private theorem bv_zeroExtend_toNat {w v : Nat} (x : BitVec w) :
    (BitVec.zeroExtend v x).toNat = x.toNat % 2 ^ v := by
  simp [BitVec.zeroExtend, BitVec.toNat_setWidth]

private theorem bv_append_toNat {w v : Nat} (a : BitVec w) (b : BitVec v) :
    (BitVec.append a b).toNat = a.toNat <<< v ||| b.toNat := by
  exact BitVec.toNat_append a b

private theorem bv_bne_zero_iff {w : Nat} (x : BitVec w) :
    (x != BitVec.ofNat w 0) = true ↔ x.toNat ≠ 0 := by
  constructor
  · intro h h0
    have hxeq : x = BitVec.ofNat w 0 := BitVec.eq_of_toNat_eq (by simp [h0])
    simp [hxeq] at h
  · intro hne
    by_cases heq : x == BitVec.ofNat w 0
    · exfalso
      have : x = BitVec.ofNat w 0 := eq_of_beq heq
      have h0 := congrArg BitVec.toNat this
      simp at h0
      exact hne h0
    · simp [bne, heq]

private theorem bv_bne_zero_false_iff {w : Nat} (x : BitVec w) :
    (x != BitVec.ofNat w 0) = false ↔ x.toNat = 0 := by
  cases hb : (x != BitVec.ofNat w 0)
  · simp only [true_iff]
    cases h0 : x.toNat with
    | zero => rfl
    | succ k =>
      have hne : x.toNat ≠ 0 := by omega
      have ht := (bv_bne_zero_iff x).2 hne
      rw [hb] at ht
      exact Bool.noConfusion ht
  · simp only [Bool.true_eq_false, false_iff]
    exact (bv_bne_zero_iff x).1 hb

private theorem extractLsb'_zero_toNat {w k : Nat} (x : BitVec w) :
    (BitVec.extractLsb' 0 k x).toNat = x.toNat % 2 ^ k := by
  simp [BitVec.extractLsb'_toNat]

private theorem extractLsb'_zero_eq_zero_iff {w k : Nat} (x : BitVec w) :
    (BitVec.extractLsb' 0 k x != BitVec.ofNat k 0) = false ↔ x.toNat % 2 ^ k = 0 := by
  rw [bv_bne_zero_false_iff, extractLsb'_zero_toNat]

private theorem extractLsb'_bit5_eq_zero_iff (x : BitVec 32) (h32 : x.toNat % 32 = 0) :
    BitVec.extractLsb' 5 1 x = 0#1 ↔ x.toNat % 64 = 0 := by
  have hnat : (BitVec.extractLsb' 5 1 x).toNat = (x.toNat / 32) % 2 := by
    simp [BitVec.extractLsb'_toNat, Nat.shiftRight_eq_div_pow]
  constructor
  · intro h
    have h0 : (x.toNat / 32) % 2 = 0 := by
      rw [← hnat, h]; rfl
    omega
  · intro h64
    apply BitVec.eq_of_toNat_eq
    rw [hnat]
    change (x.toNat / 32) % 2 = 0
    omega

private theorem nat_or_mod32_zero {x y : Nat} (hx : x % 32 = 0) (hy : y % 32 = 0) :
    (x ||| y) % 32 = 0 := by
  apply Nat.eq_of_testBit_eq
  intro i
  have h32 : (32 : Nat) = 2 ^ 5 := rfl
  rw [h32, Nat.testBit_mod_two_pow, Nat.zero_testBit]
  by_cases hi : i < 5
  · have ex := congrArg (Nat.testBit · i) hx
    have ey := congrArg (Nat.testBit · i) hy
    simp only [h32, Nat.testBit_mod_two_pow, Nat.zero_testBit, hi, decide_true, Bool.true_and] at ex ey
    simp [hi, Nat.testBit_or, ex, ey]
  · simp [hi]

private theorem or_mod32_zero {a b : BitVec 32} (ha : a.toNat % 32 = 0) (hb : b.toNat % 32 = 0) :
    (a ||| b).toNat % 32 = 0 := by
  rw [BitVec.toNat_or]
  exact nat_or_mod32_zero ha hb

private theorem bv_or_absorb_left (a b : BitVec 32) :
    a.toNat ||| (a ||| b).toNat = (a ||| b).toNat := by
  rw [BitVec.toNat_or]
  apply Nat.eq_of_testBit_eq
  intro i
  simp only [Nat.testBit_or]
  cases a.toNat.testBit i <;> cases b.toNat.testBit i <;> rfl

private theorem bv_or_absorb_right (a b : BitVec 32) :
    b.toNat ||| (a ||| b).toNat = (a ||| b).toNat := by
  rw [BitVec.toNat_or]
  apply Nat.eq_of_testBit_eq
  intro i
  simp only [Nat.testBit_or]
  cases a.toNat.testBit i <;> cases b.toNat.testBit i <;> rfl

private theorem nat_or_absorb_trans {a b c : Nat} (h1 : a ||| b = b) (h2 : b ||| c = c) :
    a ||| c = c := by
  apply Nat.eq_of_testBit_eq
  intro i
  have e1 := congrArg (Nat.testBit · i) h1
  have e2 := congrArg (Nat.testBit · i) h2
  simp only [Nat.testBit_or] at e1 e2 ⊢
  cases ha : a.testBit i <;> cases hb : b.testBit i <;> cases hc : c.testBit i <;> simp_all

/-! ## Section 1: Verbatim Yosys 0.71+243 BTOR2 Extracts from Unmodified Aivado RTL

Generated directly (read-only) by Yosys 0.71+243 from:
- `src/operator/ops/mx/mx_fsm.v` (`RD_DW = 256` & `RD_DW = 512`, `KMAX_LOG2 = 13`)
- `src/operator/ops/gemm/gemm_shell.v` + `gemm_csr.v` (`TOUT = 16`, `WT_BUF_ROWS = 512`, `DAT_BUF_ROWS = 4096`)
-/

-- AUTO-GENERATED BY extract_yosys_btor.py FROM YOSYS 0.71+243 BTOR2
structure MxYosysOut where
  cfg_bad : BitVec 1
  cfg_bad_dw : BitVec 1
  cfg_bad_al : BitVec 1
  err_next : BitVec 1
  go_sr_next : BitVec 2
  busy_next : BitVec 1

def mxFsmYosysStep256 (K N act_base wt_base out_base act_gstride act_tstride out_gstride out_tstride : BitVec 32) (rst_n start busy_q err_q done_q : BitVec 1) (go_sr_q : BitVec 2) : MxYosysOut :=
  let n47 : BitVec 1 := (if K != BitVec.ofNat 32 0 then (1#1) else (0#1))
  let n48 : BitVec 1 := ~~~n47
  let n50 : BitVec 6 := BitVec.extractLsb' 0 6 K
  let n51 : BitVec 1 := (if n50 != BitVec.ofNat 6 0 then (1#1) else (0#1))
  let n52 : BitVec 1 := (n48 ||| n51)
  let n53 : BitVec 32 := BitVec.ofNat 32 8192
  let n54 : BitVec 1 := (if BitVec.ult n53 K then (1#1) else (0#1))
  let n55 : BitVec 1 := (n52 ||| n54)
  let n56 : BitVec 1 := (if N != BitVec.ofNat 32 0 then (1#1) else (0#1))
  let n57 : BitVec 1 := ~~~n56
  let n58 : BitVec 1 := (n55 ||| n57)
  let n60 : BitVec 4 := BitVec.extractLsb' 0 4 N
  let n61 : BitVec 1 := (if n60 != BitVec.ofNat 4 0 then (1#1) else (0#1))
  let n62 : BitVec 1 := (n58 ||| n61)
  let n63 : BitVec 32 := BitVec.ofNat 32 1048560
  let n64 : BitVec 1 := (if BitVec.ult n63 N then (1#1) else (0#1))
  let n65 : BitVec 1 := (n62 ||| n64)
  let n45 : BitVec 1 := BitVec.ofNat 1 0
  let n24 : BitVec 5 := BitVec.extractLsb' 0 5 act_base
  let n25 : BitVec 1 := (if n24 != BitVec.ofNat 5 0 then (1#1) else (0#1))
  let n26 : BitVec 5 := BitVec.extractLsb' 0 5 wt_base
  let n27 : BitVec 1 := (if n26 != BitVec.ofNat 5 0 then (1#1) else (0#1))
  let n28 : BitVec 1 := (n25 ||| n27)
  let n29 : BitVec 5 := BitVec.extractLsb' 0 5 out_base
  let n30 : BitVec 1 := (if n29 != BitVec.ofNat 5 0 then (1#1) else (0#1))
  let n31 : BitVec 1 := (n28 ||| n30)
  let n32 : BitVec 5 := BitVec.extractLsb' 0 5 act_gstride
  let n33 : BitVec 1 := (if n32 != BitVec.ofNat 5 0 then (1#1) else (0#1))
  let n34 : BitVec 1 := (n31 ||| n33)
  let n35 : BitVec 5 := BitVec.extractLsb' 0 5 act_tstride
  let n36 : BitVec 1 := (if n35 != BitVec.ofNat 5 0 then (1#1) else (0#1))
  let n37 : BitVec 1 := (n34 ||| n36)
  let n38 : BitVec 5 := BitVec.extractLsb' 0 5 out_gstride
  let n39 : BitVec 1 := (if n38 != BitVec.ofNat 5 0 then (1#1) else (0#1))
  let n40 : BitVec 1 := (n37 ||| n39)
  let n41 : BitVec 5 := BitVec.extractLsb' 0 5 out_tstride
  let n42 : BitVec 1 := (if n41 != BitVec.ofNat 5 0 then (1#1) else (0#1))
  let n43 : BitVec 1 := (n40 ||| n42)
  let n228 : BitVec 1 := (if rst_n == (1#1) then busy_q else n45)
  let n252 : BitVec 1 := ~~~n228
  let n253 : BitVec 1 := (start &&& n252)
  let n250 : BitVec 1 := (n65 ||| n43)
  let n95 : BitVec 1 := BitVec.ofNat 1 1
  let n349 : BitVec 1 := (if n250 == (1#1) then n95 else n45)
  let n197 : BitVec 1 := (if rst_n == (1#1) then err_q else n45)
  let n350 : BitVec 1 := (if n253 == (1#1) then n349 else n197)
  let n351 : BitVec 1 := (if rst_n == (1#1) then n350 else n45)
  let n147 : BitVec 2 := BitVec.ofNat 2 0
  let n190 : BitVec 2 := (if rst_n == (1#1) then go_sr_q else n147)
  let n340 : BitVec 1 := BitVec.extractLsb' 0 1 n190
  let n338 : BitVec 1 := (if n250 == (1#1) then n45 else n95)
  let n339 : BitVec 1 := (if n253 == (1#1) then n338 else n45)
  let n341 : BitVec 2 := BitVec.append n340 n339
  let n342 : BitVec 2 := (if rst_n == (1#1) then n341 else n147)
  let n200 : BitVec 1 := (if rst_n == (1#1) then done_q else n45)
  let n356 : BitVec 1 := (if n250 == (1#1) then n228 else n95)
  let n357 : BitVec 1 := (if n253 == (1#1) then n356 else n228)
  let n358 : BitVec 1 := (if n200 == (1#1) then n45 else n357)
  let n359 : BitVec 1 := (if rst_n == (1#1) then n358 else n45)
  { cfg_bad := n65, cfg_bad_dw := n45, cfg_bad_al := n43, err_next := n351, go_sr_next := n342, busy_next := n359 }

def mxFsmYosysStep512 (K N act_base wt_base out_base act_gstride act_tstride out_gstride out_tstride : BitVec 32) (fmt rst_n start busy_q err_q done_q : BitVec 1) (go_sr_q : BitVec 2) : MxYosysOut :=
  let n51 : BitVec 1 := (if K != BitVec.ofNat 32 0 then (1#1) else (0#1))
  let n52 : BitVec 1 := ~~~n51
  let n54 : BitVec 6 := BitVec.extractLsb' 0 6 K
  let n55 : BitVec 1 := (if n54 != BitVec.ofNat 6 0 then (1#1) else (0#1))
  let n56 : BitVec 1 := (n52 ||| n55)
  let n57 : BitVec 32 := BitVec.ofNat 32 8192
  let n58 : BitVec 1 := (if BitVec.ult n57 K then (1#1) else (0#1))
  let n59 : BitVec 1 := (n56 ||| n58)
  let n60 : BitVec 1 := (if N != BitVec.ofNat 32 0 then (1#1) else (0#1))
  let n61 : BitVec 1 := ~~~n60
  let n62 : BitVec 1 := (n59 ||| n61)
  let n64 : BitVec 4 := BitVec.extractLsb' 0 4 N
  let n65 : BitVec 1 := (if n64 != BitVec.ofNat 4 0 then (1#1) else (0#1))
  let n66 : BitVec 1 := (n62 ||| n65)
  let n67 : BitVec 32 := BitVec.ofNat 32 1048560
  let n68 : BitVec 1 := (if BitVec.ult n67 N then (1#1) else (0#1))
  let n69 : BitVec 1 := (n66 ||| n68)
  let n47 : BitVec 1 := ~~~fmt
  let n48 : BitVec 1 := BitVec.extractLsb' 6 1 K
  let n49 : BitVec 1 := (n47 &&& n48)
  let n24 : BitVec 5 := BitVec.extractLsb' 0 5 act_base
  let n25 : BitVec 1 := (if n24 != BitVec.ofNat 5 0 then (1#1) else (0#1))
  let n26 : BitVec 5 := BitVec.extractLsb' 0 5 wt_base
  let n27 : BitVec 1 := (if n26 != BitVec.ofNat 5 0 then (1#1) else (0#1))
  let n28 : BitVec 1 := (n25 ||| n27)
  let n29 : BitVec 5 := BitVec.extractLsb' 0 5 out_base
  let n30 : BitVec 1 := (if n29 != BitVec.ofNat 5 0 then (1#1) else (0#1))
  let n31 : BitVec 1 := (n28 ||| n30)
  let n32 : BitVec 5 := BitVec.extractLsb' 0 5 act_gstride
  let n33 : BitVec 1 := (if n32 != BitVec.ofNat 5 0 then (1#1) else (0#1))
  let n34 : BitVec 1 := (n31 ||| n33)
  let n35 : BitVec 5 := BitVec.extractLsb' 0 5 act_tstride
  let n36 : BitVec 1 := (if n35 != BitVec.ofNat 5 0 then (1#1) else (0#1))
  let n37 : BitVec 1 := (n34 ||| n36)
  let n38 : BitVec 5 := BitVec.extractLsb' 0 5 out_gstride
  let n39 : BitVec 1 := (if n38 != BitVec.ofNat 5 0 then (1#1) else (0#1))
  let n40 : BitVec 1 := (n37 ||| n39)
  let n41 : BitVec 5 := BitVec.extractLsb' 0 5 out_tstride
  let n42 : BitVec 1 := (if n41 != BitVec.ofNat 5 0 then (1#1) else (0#1))
  let n43 : BitVec 1 := (n40 ||| n42)
  let n44 : BitVec 1 := BitVec.extractLsb' 5 1 wt_base
  let n45 : BitVec 1 := (n43 ||| n44)
  let n91 : BitVec 1 := BitVec.ofNat 1 0
  let n235 : BitVec 1 := (if rst_n == (1#1) then busy_q else n91)
  let n260 : BitVec 1 := ~~~n235
  let n261 : BitVec 1 := (start &&& n260)
  let n257 : BitVec 1 := (n69 ||| n49)
  let n258 : BitVec 1 := (n257 ||| n45)
  let n102 : BitVec 1 := BitVec.ofNat 1 1
  let n357 : BitVec 1 := (if n258 == (1#1) then n102 else n91)
  let n204 : BitVec 1 := (if rst_n == (1#1) then err_q else n91)
  let n358 : BitVec 1 := (if n261 == (1#1) then n357 else n204)
  let n359 : BitVec 1 := (if rst_n == (1#1) then n358 else n91)
  let n154 : BitVec 2 := BitVec.ofNat 2 0
  let n197 : BitVec 2 := (if rst_n == (1#1) then go_sr_q else n154)
  let n348 : BitVec 1 := BitVec.extractLsb' 0 1 n197
  let n346 : BitVec 1 := (if n258 == (1#1) then n91 else n102)
  let n347 : BitVec 1 := (if n261 == (1#1) then n346 else n91)
  let n349 : BitVec 2 := BitVec.append n348 n347
  let n350 : BitVec 2 := (if rst_n == (1#1) then n349 else n154)
  let n207 : BitVec 1 := (if rst_n == (1#1) then done_q else n91)
  let n364 : BitVec 1 := (if n258 == (1#1) then n235 else n102)
  let n365 : BitVec 1 := (if n261 == (1#1) then n364 else n235)
  let n366 : BitVec 1 := (if n207 == (1#1) then n91 else n365)
  let n367 : BitVec 1 := (if rst_n == (1#1) then n366 else n91)
  { cfg_bad := n69, cfg_bad_dw := n49, cfg_bad_al := n45, err_next := n359, go_sr_next := n350, busy_next := n367 }

def gemmYosysStage1 (apw_m1 : BitVec 8) (m k n : BitVec 16) : BitVec 30 × BitVec 25 :=
  let n50 : BitVec 16 := BitVec.ofNat 16 0
  let n100 : BitVec 32 := BitVec.append n50 n
  let n95 : BitVec 32 := BitVec.ofNat 32 15
  let n101 : BitVec 32 := (n100 + n95)
  let n102 : BitVec 13 := BitVec.extractLsb' 4 13 n101
  let n423 : BitVec 26 := BitVec.zeroExtend 26 n102
  let n94 : BitVec 32 := BitVec.append n50 k
  let n105 : BitVec 32 := (n94 + n95)
  let n424 : BitVec 13 := BitVec.extractLsb' 4 13 n105
  let n425 : BitVec 26 := BitVec.zeroExtend 26 n424
  let n426 : BitVec 26 := (n423 * n425)
  let n104 : BitVec 4 := BitVec.ofNat 4 0
  let n427 : BitVec 30 := BitVec.append n426 n104
  let n433 : BitVec 17 := BitVec.ofNat 17 0
  let n434 : BitVec 25 := BitVec.append n433 apw_m1
  let n435 : BitVec 9 := BitVec.ofNat 9 1
  let n436 : BitVec 25 := BitVec.zeroExtend 25 n435
  let n437 : BitVec 25 := (n434 + n436)
  let n438 : BitVec 25 := BitVec.zeroExtend 25 m
  let n439 : BitVec 25 := (n437 * n438)
  (n427, n439)

def gemmYosysStage2 (k : BitVec 16) (m_rows_s : BitVec 25) : BitVec 38 :=
  let n50 : BitVec 16 := BitVec.ofNat 16 0
  let n94 : BitVec 32 := BitVec.append n50 k
  let n95 : BitVec 32 := BitVec.ofNat 32 15
  let n96 : BitVec 32 := (n94 + n95)
  let n97 : BitVec 13 := BitVec.extractLsb' 4 13 n96
  let n429 : BitVec 38 := BitVec.zeroExtend 38 n97
  let n430 : BitVec 38 := BitVec.zeroExtend 38 m_rows_s
  let n431 : BitVec 38 := (n429 * n430)
  n431

def gemmYosysStartOk (heads : BitVec 8) (m k n : BitVec 16) (bias_en : BitVec 1) (wt_rows_need : BitVec 30) (dat_rows_need : BitVec 38) : BitVec 1 :=
  let n48 : BitVec 1 := (if heads != BitVec.ofNat 8 0 then (1#1) else (0#1))
  let n53 : BitVec 1 := (if m != BitVec.ofNat 16 0 then (1#1) else (0#1))
  let n54 : BitVec 1 := (n48 &&& n53)
  let n57 : BitVec 1 := (if k != BitVec.ofNat 16 0 then (1#1) else (0#1))
  let n58 : BitVec 1 := (n54 &&& n57)
  let n59 : BitVec 16 := BitVec.ofNat 16 65520
  let n60 : BitVec 1 := (if BitVec.ule k n59 then (1#1) else (0#1))
  let n61 : BitVec 1 := (n58 &&& n60)
  let n64 : BitVec 1 := (if n != BitVec.ofNat 16 0 then (1#1) else (0#1))
  let n65 : BitVec 1 := (n61 &&& n64)
  let n66 : BitVec 1 := (if BitVec.ule n n59 then (1#1) else (0#1))
  let n67 : BitVec 1 := (n65 &&& n66)
  let n71 : BitVec 1 := ~~~bias_en
  let n72 : BitVec 32 := BitVec.zeroExtend 32 n
  let n73 : BitVec 32 := BitVec.ofNat 32 16
  let n74 : BitVec 1 := (if BitVec.ule n72 n73 then (1#1) else (0#1))
  let n75 : BitVec 1 := (n71 ||| n74)
  let n76 : BitVec 1 := (n67 &&& n75)
  let n79 : BitVec 32 := BitVec.zeroExtend 32 wt_rows_need
  let n80 : BitVec 32 := BitVec.ofNat 32 512
  let n81 : BitVec 1 := (if BitVec.ule n79 n80 then (1#1) else (0#1))
  let n82 : BitVec 1 := (n76 &&& n81)
  let n85 : BitVec 32 := BitVec.ofNat 32 4096
  let n86 : BitVec 38 := BitVec.zeroExtend 38 n85
  let n87 : BitVec 1 := (if BitVec.ule dat_rows_need n86 then (1#1) else (0#1))
  let n88 : BitVec 1 := (n82 &&& n87)
  n88

/-! ## Section 2: Bridge 1 — Real Unmodified RTL Guard `src/operator/ops/mx/mx_fsm.v`

Exact RTL provenance (`src/operator/ops/mx/mx_fsm.v`, lines 148–169, 202–222):
- `cfg_bad    = (K == 0) | (K[5:0] != 0) | (K > (1 << KMAX_LOG2)) | (N == 0) | (N[3:0] != 0) | (N > 32'h000FFFF0)`
- `cfg_bad_dw = (RD_DW == 512) & ~fmt_b8 & K[6]`
- `cfg_bad_al = (|act_base[4:0]) | ... | (|out_tstride[4:0]) | ((RD_DW == 512) & wt_base[5])`
- On `start & ~busy`: if `cfg_bad | cfg_bad_dw | cfg_bad_al`, set `err <= 1` and do NOT launch;
  otherwise clear `err <= 0`, set `busy <= 1`, `go_sr[0] <= 1`, and latch `cfg_k <= K[KW-1:0]`, `cfg_n <= N[19:0]`.
-/

/-- All 7 32-bit address and stride CSR registers of `mx_fsm`. -/
structure MxAddrRegs where
  act_base : BitVec 32
  wt_base : BitVec 32
  out_base : BitVec 32
  act_gstride : BitVec 32
  act_tstride : BitVec 32
  out_gstride : BitVec 32
  out_tstride : BitVec 32

/-- Bitwise OR of all 7 address and stride registers (`addr_or` in `Premises.lean`). -/
def MxAddrRegs.addrOr (a : MxAddrRegs) : BitVec 32 :=
  a.act_base ||| a.wt_base ||| a.out_base ||| a.act_gstride |||
  a.act_tstride ||| a.out_gstride ||| a.out_tstride

/-- Parameterized bit-vector model of `mx_fsm.v` start acceptance (`~(cfg_bad | cfg_bad_dw | cfg_bad_al)`). -/
def mxFsmAccept (kmaxLog2 : Nat) (rd512 : Bool) (K N : BitVec 32) (a : MxAddrRegs) (fmtB8 : BitVec 1) : Bool :=
  let kmaxBv : BitVec 32 := BitVec.ofNat 32 (2 ^ kmaxLog2)
  let cfgBad :=
    (K == 0#32) || (BitVec.extractLsb' 0 6 K != 0#6) || BitVec.ult kmaxBv K ||
    (N == 0#32) || (BitVec.extractLsb' 0 4 N != 0#4) || BitVec.ult (BitVec.ofNat 32 0x000FFFF0) N
  let cfgBadDw := rd512 && (fmtB8 == 0#1) && (BitVec.extractLsb' 6 1 K == 1#1)
  let cfgBadAl :=
    (BitVec.extractLsb' 0 5 a.act_base != 0#5) ||
    (BitVec.extractLsb' 0 5 a.wt_base != 0#5) ||
    (BitVec.extractLsb' 0 5 a.out_base != 0#5) ||
    (BitVec.extractLsb' 0 5 a.act_gstride != 0#5) ||
    (BitVec.extractLsb' 0 5 a.act_tstride != 0#5) ||
    (BitVec.extractLsb' 0 5 a.out_gstride != 0#5) ||
    (BitVec.extractLsb' 0 5 a.out_tstride != 0#5) ||
    (rd512 && (BitVec.extractLsb' 5 1 a.wt_base == 1#1))
  !(cfgBad || cfgBadDw || cfgBadAl)

/-- Unbounded-`Nat` premise environment induced by `mx_fsm` CSR values (`Premises.lean` `Env`). -/
def mxEnvOfRegs (kmaxLog2 : Nat) (rd512 : Bool) (K N : BitVec 32) (a : MxAddrRegs) : Env :=
  fun s =>
    if s = "k" then K.toNat
    else if s = "n" then N.toNat
    else if s = "kmax" then 2 ^ kmaxLog2
    else if s = "addr_or" then a.addrOr.toNat
    else if s = "wt_base" then a.wt_base.toNat
    else if s = "rd512" then if rd512 then 1 else 0
    else 0

/-- Exact equivalence between the verbatim Yosys 0.71+243 BTOR2 extraction of unmodified `mx_fsm.v`
    (`RD_DW = 256, KMAX_LOG2 = 13`) and `mxFsmAccept 13 false`. -/
theorem mxFsm_yosys256_start_iff
    (K N : BitVec 32) (a : MxAddrRegs) (err_q : BitVec 1) (go_sr_q : BitVec 2) :
    let out := mxFsmYosysStep256 K N a.act_base a.wt_base a.out_base
      a.act_gstride a.act_tstride a.out_gstride a.out_tstride 1#1 1#1 0#1 err_q 0#1 go_sr_q
    (BitVec.extractLsb' 0 1 out.go_sr_next = 1#1 ↔ mxFsmAccept 13 false K N a 0#1 = true) ∧
    (BitVec.extractLsb' 0 1 out.go_sr_next = 1#1 → out.err_next = 0#1 ∧ out.busy_next = 1#1) ∧
    (BitVec.extractLsb' 0 1 out.go_sr_next = 0#1 → out.err_next = 1#1 ∧ out.busy_next = 0#1) := by
  dsimp only [mxFsmYosysStep256, mxFsmAccept]
  simp only [beq_self_eq_true, ↓reduceIte,
    show (~~~(0#1)) = 1#1 from rfl, show ((1#1) &&& (1#1)) = 1#1 from rfl,
    Bool.false_and, Bool.or_false]
  have hlo : ∀ (hi lo : BitVec 1), BitVec.extractLsb' 0 1 (BitVec.append hi lo) = lo := by
    intro hi lo; rcases bv1_cases hi with rfl | rfl <;> rcases bv1_cases lo with rfl | rfl <;> decide
  rw [hlo]
  have hneq0 : ∀ (x : BitVec 32), (x == 0#32) = !(x != 0#32) := by
    intro x; simp [bne]
  rw [hneq0 K, hneq0 N]
  generalize (K != 0#32) = bK0
  generalize (BitVec.extractLsb' 0 6 K != 0#6) = bK6
  generalize (BitVec.ult (BitVec.ofNat 32 8192) K) = bKmax
  generalize (N != 0#32) = bN0
  generalize (BitVec.extractLsb' 0 4 N != 0#4) = bN4
  generalize (BitVec.ult (BitVec.ofNat 32 1048560) N) = bNmax
  generalize (BitVec.extractLsb' 0 5 a.act_base != 0#5) = ba0
  generalize (BitVec.extractLsb' 0 5 a.wt_base != 0#5) = ba1
  generalize (BitVec.extractLsb' 0 5 a.out_base != 0#5) = ba2
  generalize (BitVec.extractLsb' 0 5 a.act_gstride != 0#5) = ba3
  generalize (BitVec.extractLsb' 0 5 a.act_tstride != 0#5) = ba4
  generalize (BitVec.extractLsb' 0 5 a.out_gstride != 0#5) = ba5
  generalize (BitVec.extractLsb' 0 5 a.out_tstride != 0#5) = ba6
  have hbad :
      ((((((~~~(if bK0 then 1#1 else 0#1)) ||| (if bK6 then 1#1 else 0#1)) |||
          (if bKmax then 1#1 else 0#1)) ||| (~~~(if bN0 then 1#1 else 0#1))) |||
        (if bN4 then 1#1 else 0#1)) ||| (if bNmax then 1#1 else 0#1)) =
      if (!bK0 || bK6 || bKmax || !bN0 || bN4 || bNmax) then 1#1 else 0#1 := by
    cases bK0 <;> cases bK6 <;> cases bKmax <;> cases bN0 <;> cases bN4 <;> cases bNmax <;> decide
  have hal :
      (((((((if ba0 then 1#1 else 0#1) ||| (if ba1 then 1#1 else 0#1)) |||
           (if ba2 then 1#1 else 0#1)) ||| (if ba3 then 1#1 else 0#1)) |||
         (if ba4 then 1#1 else 0#1)) ||| (if ba5 then 1#1 else 0#1)) |||
       (if ba6 then 1#1 else 0#1)) =
      if (ba0 || ba1 || ba2 || ba3 || ba4 || ba5 || ba6) then 1#1 else 0#1 := by
    cases ba0 <;> cases ba1 <;> cases ba2 <;> cases ba3 <;> cases ba4 <;> cases ba5 <;> cases ba6 <;> decide
  rw [hbad, hal]
  generalize (!bK0 || bK6 || bKmax || !bN0 || bN4 || bNmax) = B1
  generalize (ba0 || ba1 || ba2 || ba3 || ba4 || ba5 || ba6) = B2
  cases B1 <;> cases B2 <;> decide

/-- Exact equivalence between the verbatim Yosys 0.71+243 BTOR2 extraction of unmodified `mx_fsm.v`
    (`RD_DW = 512, KMAX_LOG2 = 13`) and `mxFsmAccept 13 true`. -/
theorem mxFsm_yosys512_start_iff
    (K N : BitVec 32) (a : MxAddrRegs) (fmt err_q : BitVec 1) (go_sr_q : BitVec 2) :
    let out := mxFsmYosysStep512 K N a.act_base a.wt_base a.out_base
      a.act_gstride a.act_tstride a.out_gstride a.out_tstride fmt 1#1 1#1 0#1 err_q 0#1 go_sr_q
    (BitVec.extractLsb' 0 1 out.go_sr_next = 1#1 ↔ mxFsmAccept 13 true K N a fmt = true) ∧
    (BitVec.extractLsb' 0 1 out.go_sr_next = 1#1 → out.err_next = 0#1 ∧ out.busy_next = 1#1) ∧
    (BitVec.extractLsb' 0 1 out.go_sr_next = 0#1 → out.err_next = 1#1 ∧ out.busy_next = 0#1) := by
  dsimp only [mxFsmYosysStep512, mxFsmAccept]
  simp only [beq_self_eq_true, ↓reduceIte,
    show (~~~(0#1)) = 1#1 from rfl, show ((1#1) &&& (1#1)) = 1#1 from rfl,
    Bool.true_and]
  have hlo : ∀ (hi lo : BitVec 1), BitVec.extractLsb' 0 1 (BitVec.append hi lo) = lo := by
    intro hi lo; rcases bv1_cases hi with rfl | rfl <;> rcases bv1_cases lo with rfl | rfl <;> decide
  rw [hlo]
  have hneq0 : ∀ (x : BitVec 32), (x == 0#32) = !(x != 0#32) := by
    intro x; simp [bne]
  rw [hneq0 K, hneq0 N]
  have hdw : ((~~~fmt) &&& BitVec.extractLsb' 6 1 K) =
      if ((fmt == 0#1) && (BitVec.extractLsb' 6 1 K == 1#1)) then 1#1 else 0#1 := by
    rcases bv1_cases fmt with rfl | rfl <;>
    rcases bv1_cases (BitVec.extractLsb' 6 1 K) with h6 | h6 <;>
    simp [h6] <;> decide
  have hw5 : BitVec.extractLsb' 5 1 a.wt_base =
      if (BitVec.extractLsb' 5 1 a.wt_base == 1#1) then 1#1 else 0#1 := by
    rcases bv1_cases (BitVec.extractLsb' 5 1 a.wt_base) with h5 | h5 <;> simp [h5]
  rw [hdw, hw5]
  generalize (K != 0#32) = bK0
  generalize (BitVec.extractLsb' 0 6 K != 0#6) = bK6
  generalize (BitVec.ult (BitVec.ofNat 32 8192) K) = bKmax
  generalize (N != 0#32) = bN0
  generalize (BitVec.extractLsb' 0 4 N != 0#4) = bN4
  generalize (BitVec.ult (BitVec.ofNat 32 1048560) N) = bNmax
  generalize ((fmt == 0#1) && (BitVec.extractLsb' 6 1 K == 1#1)) = bDw
  generalize (BitVec.extractLsb' 0 5 a.act_base != 0#5) = ba0
  generalize (BitVec.extractLsb' 0 5 a.wt_base != 0#5) = ba1
  generalize (BitVec.extractLsb' 0 5 a.out_base != 0#5) = ba2
  generalize (BitVec.extractLsb' 0 5 a.act_gstride != 0#5) = ba3
  generalize (BitVec.extractLsb' 0 5 a.act_tstride != 0#5) = ba4
  generalize (BitVec.extractLsb' 0 5 a.out_gstride != 0#5) = ba5
  generalize (BitVec.extractLsb' 0 5 a.out_tstride != 0#5) = ba6
  generalize (BitVec.extractLsb' 5 1 a.wt_base == 1#1) = bw5
  have hbad :
      ((((((~~~(if bK0 then 1#1 else 0#1)) ||| (if bK6 then 1#1 else 0#1)) |||
          (if bKmax then 1#1 else 0#1)) ||| (~~~(if bN0 then 1#1 else 0#1))) |||
        (if bN4 then 1#1 else 0#1)) ||| (if bNmax then 1#1 else 0#1)) =
      if (!bK0 || bK6 || bKmax || !bN0 || bN4 || bNmax) then 1#1 else 0#1 := by
    cases bK0 <;> cases bK6 <;> cases bKmax <;> cases bN0 <;> cases bN4 <;> cases bNmax <;> decide
  have hal7 :
      (((((((if ba0 then 1#1 else 0#1) ||| (if ba1 then 1#1 else 0#1)) |||
           (if ba2 then 1#1 else 0#1)) ||| (if ba3 then 1#1 else 0#1)) |||
         (if ba4 then 1#1 else 0#1)) ||| (if ba5 then 1#1 else 0#1)) |||
       (if ba6 then 1#1 else 0#1)) =
      if (ba0 || ba1 || ba2 || ba3 || ba4 || ba5 || ba6) then 1#1 else 0#1 := by
    cases ba0 <;> cases ba1 <;> cases ba2 <;> cases ba3 <;> cases ba4 <;> cases ba5 <;> cases ba6 <;> decide
  rw [hbad, hal7]
  generalize (!bK0 || bK6 || bKmax || !bN0 || bN4 || bNmax) = B1
  generalize (ba0 || ba1 || ba2 || ba3 || ba4 || ba5 || ba6) = B2
  cases B1 <;> cases bDw <;> cases B2 <;> cases bw5 <;> decide

/-- Soundness Bridge 1A: If `mx_fsm.v` accepts a start (for ANY legal `kmaxLog2 ≤ 31` and `rd512`),
    then Aivado's unbounded-`Nat` predicate `pMxShape` (`mx.shape`) holds unconditionally. -/
theorem mxFsm_accept_implies_pMxShape
    (kmaxLog2 : Nat) (hkl : kmaxLog2 ≤ 31) (rd512 : Bool)
    (K N : BitVec 32) (a : MxAddrRegs) (fmtB8 : BitVec 1)
    (hacc : mxFsmAccept kmaxLog2 rd512 K N a fmtB8 = true) :
    pMxShape.eval (mxEnvOfRegs kmaxLog2 rd512 K N a) = true := by
  simp only [mxFsmAccept, Bool.not_eq_true', Bool.or_eq_false_iff] at hacc
  obtain ⟨⟨⟨⟨⟨⟨⟨hK0, hK6⟩, hKmax⟩, hN0⟩, hN4⟩, hNmax⟩, _⟩, _⟩ := hacc
  have hKpos : 0 < K.toNat := by
    cases h0 : K.toNat with
    | zero =>
      have hkeq : K = 0#32 := BitVec.eq_of_toNat_eq (by simpa using h0)
      simp [hkeq] at hK0
    | succ _ => omega
  have hKmod : K.toNat % 64 = 0 := by
    have := (extractLsb'_zero_eq_zero_iff (k := 6) K).1 hK6
    simpa using this
  have hKbound : 2 ^ kmaxLog2 < 2 ^ 32 := Nat.pow_lt_pow_right (by decide) (by omega)
  have hKle : K.toNat ≤ 2 ^ kmaxLog2 := by
    simp only [BitVec.ult, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hKbound, decide_eq_false_iff_not] at hKmax
    omega
  have hNpos : 0 < N.toNat := by
    cases h0 : N.toNat with
    | zero =>
      have hneq : N = 0#32 := BitVec.eq_of_toNat_eq (by simpa using h0)
      simp [hneq] at hN0
    | succ _ => omega
  have hNmod : N.toNat % 16 = 0 := by
    have := (extractLsb'_zero_eq_zero_iff (k := 4) N).1 hN4
    simpa using this
  have hNle : N.toNat ≤ 1048560 := by
    simp only [BitVec.ult, BitVec.toNat_ofNat, decide_eq_false_iff_not] at hNmax
    omega
  simp [pMxShape, ands, P.eval, E.eval, v, Premise.n, mxEnvOfRegs, Nat.ble_eq, Nat.beq_eq]
  exact ⟨hKpos, hKmod, hKle, hNpos, hNmod, hNle⟩

/-- Soundness Bridge 1B: If `mx_fsm.v` accepts a start, then Aivado's unbounded-`Nat` predicate
    `pMxAlign` (`mx.align`) holds unconditionally, and every one of the 7 registers is absorbed by `addr_or`. -/
theorem mxFsm_accept_implies_pMxAlign
    (kmaxLog2 : Nat) (rd512 : Bool)
    (K N : BitVec 32) (a : MxAddrRegs) (fmtB8 : BitVec 1)
    (hacc : mxFsmAccept kmaxLog2 rd512 K N a fmtB8 = true) :
    pMxAlign.eval (mxEnvOfRegs kmaxLog2 rd512 K N a) = true := by
  simp only [mxFsmAccept, Bool.not_eq_true', Bool.or_eq_false_iff] at hacc
  obtain ⟨_, ⟨⟨⟨⟨⟨⟨⟨ha0, ha1⟩, ha2⟩, ha3⟩, ha4⟩, ha5⟩, ha6⟩, hw5⟩⟩ := hacc
  have m0 : a.act_base.toNat % 32 = 0 := (extractLsb'_zero_eq_zero_iff (k := 5) a.act_base).1 ha0
  have m1 : a.wt_base.toNat % 32 = 0 := (extractLsb'_zero_eq_zero_iff (k := 5) a.wt_base).1 ha1
  have m2 : a.out_base.toNat % 32 = 0 := (extractLsb'_zero_eq_zero_iff (k := 5) a.out_base).1 ha2
  have m3 : a.act_gstride.toNat % 32 = 0 := (extractLsb'_zero_eq_zero_iff (k := 5) a.act_gstride).1 ha3
  have m4 : a.act_tstride.toNat % 32 = 0 := (extractLsb'_zero_eq_zero_iff (k := 5) a.act_tstride).1 ha4
  have m5 : a.out_gstride.toNat % 32 = 0 := (extractLsb'_zero_eq_zero_iff (k := 5) a.out_gstride).1 ha5
  have m6 : a.out_tstride.toNat % 32 = 0 := (extractLsb'_zero_eq_zero_iff (k := 5) a.out_tstride).1 ha6
  have mor : a.addrOr.toNat % 32 = 0 := by
    unfold MxAddrRegs.addrOr
    exact or_mod32_zero (or_mod32_zero (or_mod32_zero (or_mod32_zero
      (or_mod32_zero (or_mod32_zero m0 m1) m2) m3) m4) m5) m6
  simp [pMxAlign, P.eval, E.eval, v, Premise.n, mxEnvOfRegs, Nat.beq_eq]
  refine ⟨mor, ?_⟩
  cases rd512
  · left; decide
  · right
    simp only [Bool.true_and, beq_eq_false_iff_ne, ne_eq] at hw5
    have hbit0 : BitVec.extractLsb' 5 1 a.wt_base = 0#1 := by
      rcases bv1_cases (BitVec.extractLsb' 5 1 a.wt_base) with h0 | h1
      · exact h0
      · exact absurd h1 hw5
    exact (extractLsb'_bit5_eq_zero_iff a.wt_base m1).1 hbit0

/-- Soundness Bridge 1C: `mx_fsm.v` lines 218–219 latch `cfg_k <= K[KW-1:0]` and `cfg_n <= N[19:0]`
    with ZERO silent truncation whenever the start check accepts. -/
theorem mxFsm_latch_no_truncation
    (kmaxLog2 : Nat) (hkl : kmaxLog2 ≤ 31) (rd512 : Bool)
    (K N : BitVec 32) (a : MxAddrRegs) (fmtB8 : BitVec 1)
    (hacc : mxFsmAccept kmaxLog2 rd512 K N a fmtB8 = true) :
    K.toNat < 2 ^ (kmaxLog2 + 1) ∧ N.toNat < 2 ^ 20 := by
  have hs := mxFsm_accept_implies_pMxShape kmaxLog2 hkl rd512 K N a fmtB8 hacc
  simp [pMxShape, ands, P.eval, E.eval, v, Premise.n, mxEnvOfRegs, Nat.ble_eq, Nat.beq_eq] at hs
  obtain ⟨_, _, hKle, _, _, hNle⟩ := hs
  have hpow : 2 ^ kmaxLog2 < 2 ^ (kmaxLog2 + 1) := Nat.pow_lt_pow_right (by decide) (by omega)
  exact ⟨by omega, by omega⟩

/-- Absorption lemmas connecting each of the 7 CSR fields of `MxAddrRegs` into `PremiseCover.mxAlign_addr`. -/
theorem mxAddrRegs_or_absorbs (a : MxAddrRegs) :
    a.act_base.toNat ||| a.addrOr.toNat = a.addrOr.toNat ∧
    a.wt_base.toNat ||| a.addrOr.toNat = a.addrOr.toNat ∧
    a.out_base.toNat ||| a.addrOr.toNat = a.addrOr.toNat ∧
    a.act_gstride.toNat ||| a.addrOr.toNat = a.addrOr.toNat ∧
    a.act_tstride.toNat ||| a.addrOr.toNat = a.addrOr.toNat ∧
    a.out_gstride.toNat ||| a.addrOr.toNat = a.addrOr.toNat ∧
    a.out_tstride.toNat ||| a.addrOr.toNat = a.addrOr.toNat := by
  unfold MxAddrRegs.addrOr
  let x1 := a.act_base ||| a.wt_base
  let x2 := x1 ||| a.out_base
  let x3 := x2 ||| a.act_gstride
  let x4 := x3 ||| a.act_tstride
  let x5 := x4 ||| a.out_gstride
  let x6 := x5 ||| a.out_tstride
  have h56 : x5.toNat ||| x6.toNat = x6.toNat := bv_or_absorb_left x5 a.out_tstride
  have h45 : x4.toNat ||| x5.toNat = x5.toNat := bv_or_absorb_left x4 a.out_gstride
  have h34 : x3.toNat ||| x4.toNat = x4.toNat := bv_or_absorb_left x3 a.act_tstride
  have h23 : x2.toNat ||| x3.toNat = x3.toNat := bv_or_absorb_left x2 a.act_gstride
  have h12 : x1.toNat ||| x2.toNat = x2.toNat := bv_or_absorb_left x1 a.out_base
  have h46 := nat_or_absorb_trans h45 h56
  have h36 := nat_or_absorb_trans h34 h46
  have h26 := nat_or_absorb_trans h23 h36
  have h16 := nat_or_absorb_trans h12 h26
  refine ⟨
    nat_or_absorb_trans (bv_or_absorb_left a.act_base a.wt_base) h16,
    nat_or_absorb_trans (bv_or_absorb_right a.act_base a.wt_base) h16,
    nat_or_absorb_trans (bv_or_absorb_right x1 a.out_base) h26,
    nat_or_absorb_trans (bv_or_absorb_right x2 a.act_gstride) h36,
    nat_or_absorb_trans (bv_or_absorb_right x3 a.act_tstride) h46,
    nat_or_absorb_trans (bv_or_absorb_right x4 a.out_gstride) h56,
    bv_or_absorb_right x5 a.out_tstride
  ⟩

/-- End-to-End RTL-to-Theorem Composition (Bridge 1, `RD_DW = 512`):
    Whenever the verbatim Yosys-extracted unmodified `mx_fsm.v` accepts a start pulse (`go_sr_next[0] = 1#1`),
    (1) `pMxShape` and `pMxAlign` hold,
    (2) `Aivado.mxF8_row_beats` holds (`3 ≤ 1 + K / 32`),
    (3) every 256-bit contiguous activation burst stays inside a single 4-KB page (`MxRd.bursts_no_cross`), and
    (4) every 512-bit weight burst stays inside a single 4-KB page (`Rd2Path.mx_no_cross`). -/
theorem mxFsm_yosys512_end_to_end
    (K N : BitVec 32) (a : MxAddrRegs) (fmt err_q : BitVec 1) (go_sr_q : BitVec 2)
    (hgo : BitVec.extractLsb' 0 1
      (mxFsmYosysStep512 K N a.act_base a.wt_base a.out_base
        a.act_gstride a.act_tstride a.out_gstride a.out_tstride fmt 1#1 1#1 0#1 err_q 0#1 go_sr_q).go_sr_next = 1#1) :
    let env := mxEnvOfRegs 13 true K N a
    pMxShape.eval env = true ∧
    pMxAlign.eval env = true ∧
    (3 ≤ 1 + K.toNat / 32) ∧
    (∀ f i r, ∀ p ∈ MxRd.bursts true 0 f (a.act_base.toNat + i * a.act_tstride.toNat) r, MxRd.samePage p) ∧
    (∀ j len, len + 1 ≤ 64 - (a.wt_base.toNat + 64 * j) % 4096 / 64 →
      (a.wt_base.toNat + 64 * j) % 4096 + 64 * (len + 1) ≤ 4096) := by
  have hacc : mxFsmAccept 13 true K N a fmt = true :=
    (mxFsm_yosys512_start_iff K N a fmt err_q go_sr_q).1.mp hgo
  have hsh := mxFsm_accept_implies_pMxShape 13 (by omega) true K N a fmt hacc
  have hal := mxFsm_accept_implies_pMxAlign 13 true K N a fmt hacc
  obtain ⟨hK64, hKmod, _⟩ := mxShape_sound (mxEnvOfRegs 13 true K N a) hsh
  have hbeats := Aivado.mxF8_row_beats K.toNat hK64 hKmod
  have habs := mxAddrRegs_or_absorbs a
  refine ⟨hsh, hal, hbeats, ?_, ?_⟩
  · intro f i r p hp
    have ha32 : (a.act_base.toNat + i * a.act_tstride.toNat) % 32 = 0 :=
      mxAlign_addr (mxEnvOfRegs 13 true K N a) hal a.act_base.toNat a.act_tstride.toNat i habs.1 habs.2.2.2.2.1
    exact MxRd.bursts_no_cross f (a.act_base.toNat + i * a.act_tstride.toNat) r ha32 p hp
  · intro j len hlen
    have hw64 : (a.wt_base.toNat + 64 * j) % 64 = 0 :=
      mxAlign_wt512 (mxEnvOfRegs 13 true K N a) hal rfl j
    exact Rd2Path.mx_no_cross (a.wt_base.toNat + 64 * j) len hw64 hlen

/-- End-to-End RTL-to-Theorem Composition (Bridge 1, `RD_DW = 256`). -/
theorem mxFsm_yosys256_end_to_end
    (K N : BitVec 32) (a : MxAddrRegs) (err_q : BitVec 1) (go_sr_q : BitVec 2)
    (hgo : BitVec.extractLsb' 0 1
      (mxFsmYosysStep256 K N a.act_base a.wt_base a.out_base
        a.act_gstride a.act_tstride a.out_gstride a.out_tstride 1#1 1#1 0#1 err_q 0#1 go_sr_q).go_sr_next = 1#1) :
    let env := mxEnvOfRegs 13 false K N a
    pMxShape.eval env = true ∧
    pMxAlign.eval env = true ∧
    (3 ≤ 1 + K.toNat / 32) ∧
    (∀ f i r, ∀ p ∈ MxRd.bursts true 0 f (a.wt_base.toNat + i * a.act_tstride.toNat) r, MxRd.samePage p) := by
  have hacc : mxFsmAccept 13 false K N a 0#1 = true :=
    (mxFsm_yosys256_start_iff K N a err_q go_sr_q).1.mp hgo
  have hsh := mxFsm_accept_implies_pMxShape 13 (by omega) false K N a 0#1 hacc
  have hal := mxFsm_accept_implies_pMxAlign 13 false K N a 0#1 hacc
  obtain ⟨hK64, hKmod, _⟩ := mxShape_sound (mxEnvOfRegs 13 false K N a) hsh
  have habs := mxAddrRegs_or_absorbs a
  refine ⟨hsh, hal, Aivado.mxF8_row_beats K.toNat hK64 hKmod, ?_⟩
  intro f i r p hp
  have hw32 : (a.wt_base.toNat + i * a.act_tstride.toNat) % 32 = 0 :=
    mxAlign_addr (mxEnvOfRegs 13 false K N a) hal a.wt_base.toNat a.act_tstride.toNat i habs.2.1 habs.2.2.2.2.1
  exact MxRd.bursts_no_cross f (a.wt_base.toNat + i * a.act_tstride.toNat) r hw32 p hp

/-- Negative Counterexample 1A: A naive 16-bit truncated `K[15:0]` start-check accepts
    `K = 0x00010040` (`65600 > 8192 = KMAX`), silently violating `pMxShape`, whereas the
    verbatim Yosys-extracted `mx_fsm.v` rejects it (`cfg_bad = 1#1, err_next = 1#1, go_sr_next[0] = 0#1`). -/
def mxFsmNaive16BitKGuard (K N : BitVec 32) : Bool :=
  let k16 : BitVec 16 := BitVec.extractLsb' 0 16 K
  (k16 != 0#16) && (BitVec.extractLsb' 0 6 k16 == 0#6) && BitVec.ule k16 (BitVec.ofNat 16 8192) &&
  (N != 0#32) && (BitVec.extractLsb' 0 4 N == 0#4) && BitVec.ule N (BitVec.ofNat 32 0x000FFFF0)

theorem mxFsm_naive_16bit_K_wraps :
    let K : BitVec 32 := BitVec.ofNat 32 0x00010040
    let N : BitVec 32 := BitVec.ofNat 32 16
    let a : MxAddrRegs := ⟨0#32, 0#32, 0#32, 32#32, 64#32, 32#32, 32#32⟩
    let out := mxFsmYosysStep512 K N a.act_base a.wt_base a.out_base
      a.act_gstride a.act_tstride a.out_gstride a.out_tstride 1#1 1#1 1#1 0#1 0#1 0#1 0#2
    mxFsmNaive16BitKGuard K N = true ∧
    pMxShape.eval (mxEnvOfRegs 13 true K N a) = false ∧
    out.cfg_bad = 1#1 ∧ out.err_next = 1#1 ∧ BitVec.extractLsb' 0 1 out.go_sr_next = 0#1 := by
  decide

/-- Negative Counterexample 1B: A naive RTL guard omitting `cfg_bad_al` accepts `wt_base = 0x00000FE0`
    on `RD_DW = 512`, violating `pMxAlign` and causing a 4-KB AXI page crossing (`Rd2Path.unaligned_cross`),
    whereas the verbatim Yosys-extracted `mx_fsm.v` rejects it (`cfg_bad_al = 1#1, err_next = 1#1`). -/
theorem mxFsm_naive_no_align_crosses_4kb :
    let K : BitVec 32 := BitVec.ofNat 32 64
    let N : BitVec 32 := BitVec.ofNat 32 16
    let a : MxAddrRegs := ⟨0#32, BitVec.ofNat 32 0x00000FE0, 0#32, 32#32, 128#32, 32#32, 32#32⟩
    let out := mxFsmYosysStep512 K N a.act_base a.wt_base a.out_base
      a.act_gstride a.act_tstride a.out_gstride a.out_tstride 1#1 1#1 1#1 0#1 0#1 0#1 0#2
    out.cfg_bad = 0#1 ∧ out.cfg_bad_dw = 0#1 ∧ out.cfg_bad_al = 1#1 ∧
    out.err_next = 1#1 ∧ BitVec.extractLsb' 0 1 out.go_sr_next = 0#1 ∧
    pMxAlign.eval (mxEnvOfRegs 13 true K N a) = false ∧
    (0 + 1 ≤ 64 - a.wt_base.toNat % 4096 / 64 ∧ a.wt_base.toNat % 4096 + 32 * (Rd2Path.arlenOut 0 + 1) > 4096) := by
  decide


/-! ## Section 3: Bridge 2 — Real Unmodified RTL Guard `src/operator/ops/gemm/gemm_shell.v`

Exact RTL provenance (`src/operator/ops/gemm/gemm_shell.v`, lines 123–144; `gemm_csr.v`, line 156):
- `k_pad_s[16:0]    = ({1'b0, k} + 15) >> 4 << 4`
- `n_groups_s[12:0] = ({1'b0, n} + 15) >> 4`
- `wt_rows_need[29:0]  <= n_groups_s * k_pad_s`   (Stage 1)
- `m_rows_s[24:0]      <= ({1'b0, act_per_wt_minus1} + 9'd1) * m`   (Stage 1)
- `dat_rows_need[37:0] <= k_groups_s * m_rows_s`   (Stage 2)
- `start_ok = (heads != 0) & (m != 0) & (k != 0) & (k <= 65520) & (n != 0) & (n <= 65520)`
            `& (~bias_en | (n <= 16)) & (wt_rows_need <= 512) & (dat_rows_need <= 4096)`
-/

/-- Settled 2-cycle composition of the verbatim Yosys 0.71+243 BTOR2 extraction of `gemm_shell.v`. -/
def gemmYosysSettledStartOk (heads apw_m1 : BitVec 8) (m k n : BitVec 16) (bias_en : BitVec 1) : BitVec 1 :=
  let (wt_rows_need, m_rows_s) := gemmYosysStage1 apw_m1 m k n
  let dat_rows_need := gemmYosysStage2 k m_rows_s
  gemmYosysStartOk heads m k n bias_en wt_rows_need dat_rows_need

/-- Unbounded-`Nat` premise environment induced by `gemm_shell` CSR registers (`TOUT = 16`,
    `WT_BUF_ROWS = 512`, `DAT_BUF_ROWS = 4096`). -/
def gemmEnvOfRegs (apw_m1 : BitVec 8) (m k n : BitVec 16) : Env :=
  fun s =>
    if s = "t" then 16
    else if s = "m" then m.toNat
    else if s = "k" then k.toNat
    else if s = "n" then n.toNat
    else if s = "apw" then apw_m1.toNat + 1
    else if s = "wt_rows" then 512
    else if s = "act_rows" then 4096
    else 0

private theorem bv16_ceil16_slice_toNat (x : BitVec 16) :
    (BitVec.extractLsb' 4 13 (BitVec.append (BitVec.ofNat 16 0) x + BitVec.ofNat 32 15)).toNat =
      Dse.ceilDiv x.toNat 16 := by
  have hx : x.toNat < 65536 := x.isLt
  have hcat : (BitVec.append (BitVec.ofNat 16 0) x).toNat = x.toNat := by
    rw [bv_append_toNat]; simp
  have hadd : (BitVec.append (BitVec.ofNat 16 0) x + BitVec.ofNat 32 15).toNat = x.toNat + 15 := by
    rw [BitVec.toNat_add, hcat]
    change (x.toNat + 15) % 4294967296 = x.toNat + 15
    omega
  rw [BitVec.extractLsb'_toNat, hadd, Nat.shiftRight_eq_div_pow]
  unfold Dse.ceilDiv
  have hpow4 : (2 : Nat) ^ 4 = 16 := rfl
  have hpow13 : (2 : Nat) ^ 13 = 8192 := rfl
  rw [hpow4, hpow13]
  omega

/-- Zero-overflow arithmetic lemma for Yosys-extracted `gemm_shell.v` Stage 1 (`wt_rows_need : BitVec 30`
    and `m_rows_s : BitVec 25`): exact equality with unbounded `Nat` for ALL 16-bit `m, k, n` and 8-bit `apw_m1`. -/
theorem gemmYosys_stage1_toNat (apw_m1 : BitVec 8) (m k n : BitVec 16) :
    (gemmYosysStage1 apw_m1 m k n).1.toNat =
      Dse.ceilDiv n.toNat 16 * (Dse.ceilDiv k.toNat 16 * 16) ∧
    (gemmYosysStage1 apw_m1 m k n).2.toNat = (apw_m1.toNat + 1) * m.toNat := by
  have hm : m.toNat < 65536 := m.isLt
  have hk : k.toNat < 65536 := k.isLt
  have hn : n.toNat < 65536 := n.isLt
  have ha : apw_m1.toNat < 256 := apw_m1.isLt
  unfold gemmYosysStage1
  dsimp only
  constructor
  · have hng := bv16_ceil16_slice_toNat n
    have hkg := bv16_ceil16_slice_toNat k
    have hng_le : Dse.ceilDiv n.toNat 16 ≤ 4096 := by unfold Dse.ceilDiv; omega
    have hkg_le : Dse.ceilDiv k.toNat 16 ≤ 4096 := by unfold Dse.ceilDiv; omega
    have hmul_lt : Dse.ceilDiv n.toNat 16 * Dse.ceilDiv k.toNat 16 < 2 ^ 26 := by
      have : Dse.ceilDiv n.toNat 16 * Dse.ceilDiv k.toNat 16 ≤ 4096 * 4096 :=
        Nat.mul_le_mul hng_le hkg_le
      omega
    rw [bv_append_toNat, BitVec.toNat_mul, bv_zeroExtend_toNat, bv_zeroExtend_toNat, hng, hkg]
    have hmod1 : Dse.ceilDiv n.toNat 16 % 2 ^ 26 = Dse.ceilDiv n.toNat 16 :=
      Nat.mod_eq_of_lt (by omega)
    have hmod2 : Dse.ceilDiv k.toNat 16 % 2 ^ 26 = Dse.ceilDiv k.toNat 16 :=
      Nat.mod_eq_of_lt (by omega)
    rw [hmod1, hmod2, Nat.mod_eq_of_lt hmul_lt]
    change (Dse.ceilDiv n.toNat 16 * Dse.ceilDiv k.toNat 16) <<< 4 ||| 0 =
      Dse.ceilDiv n.toNat 16 * (Dse.ceilDiv k.toNat 16 * 16)
    rw [Nat.or_zero, Nat.shiftLeft_eq]
    rw [Nat.mul_assoc]
  · have hcat : (BitVec.append (BitVec.ofNat 17 0) apw_m1).toNat = apw_m1.toNat := by
      rw [bv_append_toNat]; simp
    have hadd : (BitVec.append (BitVec.ofNat 17 0) apw_m1 + BitVec.zeroExtend 25 (BitVec.ofNat 9 1)).toNat =
        apw_m1.toNat + 1 := by
      rw [BitVec.toNat_add, hcat, bv_zeroExtend_toNat]
      change (apw_m1.toNat + 1) % 33554432 = apw_m1.toNat + 1
      omega
    have hm_ext : (BitVec.zeroExtend 25 m).toNat = m.toNat := by
      rw [bv_zeroExtend_toNat]
      exact Nat.mod_eq_of_lt (by omega)
    have hprod_lt : (apw_m1.toNat + 1) * m.toNat < 2 ^ 25 := by
      have : (apw_m1.toNat + 1) * m.toNat ≤ 256 * 65535 := Nat.mul_le_mul (by omega) (by omega)
      omega
    rw [BitVec.toNat_mul, hadd, hm_ext]
    exact Nat.mod_eq_of_lt hprod_lt

/-- Zero-overflow arithmetic lemma for Yosys-extracted `gemm_shell.v` Stage 2 (`dat_rows_need : BitVec 38`):
    exact equality with unbounded `Nat` `⌈k/16⌉ * ((apw_m1 + 1) * m)` for ALL CSR inputs! -/
theorem gemmYosys_stage2_toNat (apw_m1 : BitVec 8) (m k n : BitVec 16) :
    (gemmYosysStage2 k (gemmYosysStage1 apw_m1 m k n).2).toNat =
      Dse.ceilDiv k.toNat 16 * ((apw_m1.toNat + 1) * m.toNat) := by
  have hm : m.toNat < 65536 := m.isLt
  have hk : k.toNat < 65536 := k.isLt
  have ha : apw_m1.toNat < 256 := apw_m1.isLt
  have hmrows := (gemmYosys_stage1_toNat apw_m1 m k n).2
  unfold gemmYosysStage2
  dsimp only
  have hkg := bv16_ceil16_slice_toNat k
  have hkg_le : Dse.ceilDiv k.toNat 16 ≤ 4096 := by unfold Dse.ceilDiv; omega
  have hmr_le : (apw_m1.toNat + 1) * m.toNat ≤ 256 * 65535 := Nat.mul_le_mul (by omega) (by omega)
  have hprod_lt : Dse.ceilDiv k.toNat 16 * ((apw_m1.toNat + 1) * m.toNat) < 2 ^ 38 := by
    have : Dse.ceilDiv k.toNat 16 * ((apw_m1.toNat + 1) * m.toNat) ≤ 4096 * (256 * 65535) :=
      Nat.mul_le_mul hkg_le hmr_le
    omega
  rw [BitVec.toNat_mul, bv_zeroExtend_toNat, bv_zeroExtend_toNat, hkg, hmrows]
  rw [Nat.mod_eq_of_lt (by omega : Dse.ceilDiv k.toNat 16 < 2 ^ 38),
      Nat.mod_eq_of_lt (by omega : (apw_m1.toNat + 1) * m.toNat < 2 ^ 38)]
  exact Nat.mod_eq_of_lt hprod_lt

/-- Soundness Bridge 2: Whenever the verbatim Yosys-extracted `gemm_shell.v` `start_ok` equals `1#1`,
    ALL THREE unmodified Aivado GEMM predicates (`pGemmShape`, `pGemmWt`, `pGemmAct`) hold! -/
theorem gemmYosys_startOk_implies_premises
    (heads apw_m1 : BitVec 8) (m k n : BitVec 16) (bias_en : BitVec 1)
    (hok : gemmYosysSettledStartOk heads apw_m1 m k n bias_en = 1#1) :
    let env := gemmEnvOfRegs apw_m1 m k n
    pGemmShape.eval env = true ∧
    pGemmWt.eval env = true ∧
    pGemmAct.eval env = true := by
  have hwt_nat := (gemmYosys_stage1_toNat apw_m1 m k n).1
  have hdat_nat := gemmYosys_stage2_toNat apw_m1 m k n
  unfold gemmYosysSettledStartOk gemmYosysStartOk at hok
  dsimp only at hok
  rw [bv1_and_eq_one] at hok; obtain ⟨hok, hdat_le⟩ := hok
  rw [bv1_and_eq_one] at hok; obtain ⟨hok, hwt_le⟩ := hok
  rw [bv1_and_eq_one] at hok; obtain ⟨hok, _hbias⟩ := hok
  rw [bv1_and_eq_one] at hok; obtain ⟨hok, _hn_max⟩ := hok
  rw [bv1_and_eq_one] at hok; obtain ⟨hok, hn0⟩ := hok
  rw [bv1_and_eq_one] at hok; obtain ⟨hok, _hk_max⟩ := hok
  rw [bv1_and_eq_one] at hok; obtain ⟨hok, hk0⟩ := hok
  rw [bv1_and_eq_one] at hok; obtain ⟨_hh0, hm0⟩ := hok
  have hm_pos : 0 < m.toNat := by
    have := (bv_bne_zero_iff m).1 (bv1_ite_eq_one.1 hm0); omega
  have hk_pos : 0 < k.toNat := by
    have := (bv_bne_zero_iff k).1 (bv1_ite_eq_one.1 hk0); omega
  have hn_pos : 0 < n.toNat := by
    have := (bv_bne_zero_iff n).1 (bv1_ite_eq_one.1 hn0); omega
  have hwt_bound : Dse.ceilDiv n.toNat 16 * (Dse.ceilDiv k.toNat 16 * 16) ≤ 512 := by
    have hule := bv1_ite_eq_one.1 hwt_le
    simp only [BitVec.ule, bv_zeroExtend_toNat, BitVec.toNat_ofNat, decide_eq_true_eq] at hule
    have hlt30 : (gemmYosysStage1 apw_m1 m k n).1.toNat < 2 ^ 30 := (gemmYosysStage1 apw_m1 m k n).1.isLt
    rw [Nat.mod_eq_of_lt (by omega : (gemmYosysStage1 apw_m1 m k n).1.toNat < 2 ^ 32)] at hule
    omega
  have hdat_bound : Dse.ceilDiv k.toNat 16 * (apw_m1.toNat + 1) * m.toNat ≤ 4096 := by
    have hule := bv1_ite_eq_one.1 hdat_le
    simp only [BitVec.ule, bv_zeroExtend_toNat, decide_eq_true_eq] at hule
    rw [hdat_nat] at hule
    have h4096 : (BitVec.ofNat 32 4096).toNat % 2 ^ 38 = 4096 := by decide
    rw [h4096] at hule
    rw [Nat.mul_assoc]
    exact hule
  refine ⟨?_, ?_, ?_⟩
  · simp [pGemmShape, ands, P.eval, E.eval, v, Premise.n, gemmEnvOfRegs, Nat.ble_eq]
    exact ⟨hm_pos, hk_pos, hn_pos⟩
  · simp [pGemmWt, P.eval, E.eval, v, gemmEnvOfRegs, Nat.ble_eq]
    exact hwt_bound
  · simp [pGemmAct, P.eval, E.eval, v, gemmEnvOfRegs, Nat.ble_eq]
    exact hdat_bound

/-- End-to-End RTL-to-Theorem Composition (Bridge 2):
    Whenever the verbatim Yosys-extracted `gemm_shell.v` `start_ok` equals `1#1`,
    EVERY reachable state of BOTH `gemm_fsm_wt` and `gemm_fsm_dat` stays strictly inside the
    512-row WT_BUF (`GemmSched.wt_addr_lt_depth`, no wraparound) and 4096-row DAT_BUF (`gemmAct_sound`)! -/
theorem gemmYosys_end_to_end_buf_safety
    (heads apw_m1 : BitVec 8) (m k n : BitVec 16) (bias_en : BitVec 1)
    (hok : gemmYosysSettledStartOk heads apw_m1 m k n bias_en = 1#1) :
    let c : GemmSched.Cfg :=
      ⟨16, (apw_m1.toNat + 1) * m.toNat, Dse.ceilDiv k.toNat 16, Dse.ceilDiv n.toNat 16⟩
    c.Ok ∧
    (∀ s, GemmSched.WInv c s → s.addr % 512 = s.addr ∧ s.addr < 512) ∧
    (∀ s, GemmSched.DInv c s → GemmSched.datAddr c s < 4096) := by
  obtain ⟨hsh, hwt, hact⟩ := gemmYosys_startOk_implies_premises heads apw_m1 m k n bias_en hok
  let c : GemmSched.Cfg :=
    ⟨16, (apw_m1.toNat + 1) * m.toNat, Dse.ceilDiv k.toNat 16, Dse.ceilDiv n.toNat 16⟩
  have hcok : c.Ok := gemmShape_ok (gemmEnvOfRegs apw_m1 m k n) hsh c rfl rfl rfl rfl
  have hD : c.N * (c.K * c.T) ≤ 512 := gemmWt_sound (gemmEnvOfRegs apw_m1 m k n) hwt c rfl rfl rfl
  refine ⟨hcok, ?_, ?_⟩
  · intro s hwi
    exact ⟨GemmSched.wt_addr_lt_depth c s hwi 512 hD,
           Nat.lt_of_lt_of_le (GemmSched.wt_addr_lt c s hwi) hD⟩
  · intro s hdi
    exact gemmAct_sound (gemmEnvOfRegs apw_m1 m k n) hact c hcok rfl rfl s hdi

/-- Negative Counterexample 2A: A naive 16-bit `wt_rows_need` multiplier wraps modulo 2^16 at
    `k = 4096, n = 4096` (`n_groups = 256, k_pad = 4096 → 256 * 4096 ≡ 0 ≤ 512`), accepting an
    overflowing tile (`pGemmWt = false`), while Yosys-extracted 30-bit `gemm_shell.v` rejects it! -/
def gemmNaive16BitWtGuard (k n : BitVec 16) : Bool :=
  let ng16 : BitVec 16 := BitVec.ofNat 16 (Dse.ceilDiv n.toNat 16)
  let kp16 : BitVec 16 := BitVec.ofNat 16 (Dse.ceilDiv k.toNat 16 * 16)
  BitVec.ule (ng16 * kp16) (BitVec.ofNat 16 512)

theorem gemmShell_naive_16bit_wtRows_wraps :
    let k : BitVec 16 := BitVec.ofNat 16 4096
    let n : BitVec 16 := BitVec.ofNat 16 4096
    let m : BitVec 16 := BitVec.ofNat 16 1
    gemmNaive16BitWtGuard k n = true ∧
    pGemmWt.eval (gemmEnvOfRegs 0#8 m k n) = false ∧
    gemmYosysSettledStartOk 1#8 0#8 m k n 0#1 = 0#1 := by
  decide

/-- Negative Counterexample 2B: A naive 32-bit `uint32_t` `dat_rows_need` guard wraps modulo 2^32
    on valid CSR register values `k = 32768, apw_m1 = 127 (apw = 128), m = 16384`:
    `k_groups * apw * m = 2048 * 128 * 16384 = 2^32 ≡ 0 (mod 2^32) ≤ 4096`!
    The naive 32-bit guard silently accepts a 4-billion-row activation buffer overflow, whereas
    Yosys-extracted 38-bit `gemm_shell.v` rejects it (`start_ok = 0#1`). -/
def gemmNaive32BitDatGuard (apw_m1 : BitVec 8) (m k : BitVec 16) : Bool :=
  let kg32 : BitVec 32 := BitVec.ofNat 32 (Dse.ceilDiv k.toNat 16)
  let apw32 : BitVec 32 := BitVec.zeroExtend 32 apw_m1 + 1#32
  let m32 : BitVec 32 := BitVec.zeroExtend 32 m
  BitVec.ule (kg32 * apw32 * m32) (BitVec.ofNat 32 4096)

theorem gemmShell_naive_32bit_datRows_wraps :
    let k : BitVec 16 := BitVec.ofNat 16 32768
    let apw_m1 : BitVec 8 := BitVec.ofNat 8 127
    let m : BitVec 16 := BitVec.ofNat 16 16384
    let n : BitVec 16 := BitVec.ofNat 16 16
    gemmNaive32BitDatGuard apw_m1 m k = true ∧
    pGemmAct.eval (gemmEnvOfRegs apw_m1 m k n) = false ∧
    gemmYosysSettledStartOk 1#8 apw_m1 m k n 0#1 = 0#1 := by
  decide


/-! ## Section 4: Bridge 3A — Real C Driver `uint32_t` DMA Boundary & Capacity Guards

Real unmodified C driver provenance:
1. `build-os/kernel-patches/aivado_operator.c` (lines 24–25, 51–63):
   `#define YACC_DMA_PHYS 0x84000000UL`
   `#define YACC_DMA_SIZE 0x00400000UL`
   `case OFF_DMA: phys = YACC_DMA_PHYS; if (len > YACC_DMA_SIZE) return -EINVAL; break;`
2. `sdk/linux/examples/acc_demo.c` (lines 24–28, 57–64, 84–88):
   `#define REGION_SZ 0x100000u`
   `static int dma_fit(unsigned need, ...) { if (need > REGION_SZ) return 1; return 0; }`
   `unsigned bytes = (unsigned)CHIN_DT * SURF; if (dma_fit(bytes, ...)) return 1;`
-/

/-- Overflow-safe `uint32_t` DMA address-range guard: `base <= limit && size <= limit - base`. -/
def dmaRangeGuardSafe (base size limit : BitVec 32) : Bool :=
  BitVec.ule base limit && BitVec.ule size (limit - base)

/-- Naive `uint32_t` DMA address-range guard (vulnerable to `base + size` wraparound mod 2^32). -/
def dmaRangeGuardNaive (base size limit : BitVec 32) : Bool :=
  BitVec.ule (base + size) limit

/-- Exact soundness & completeness: `dmaRangeGuardSafe` in `BitVec 32` is equivalent to the
    unbounded-`Nat` range predicate `base + size ≤ limit` (and implies zero 32-bit wraparound). -/
theorem dmaRangeGuardSafe_iff_nat (base size limit : BitVec 32) :
    dmaRangeGuardSafe base size limit = true ↔
      base.toNat + size.toNat ≤ limit.toNat := by
  have hb := base.isLt
  have hs := size.isLt
  have hl := limit.isLt
  simp only [dmaRangeGuardSafe, Bool.and_eq_true, BitVec.ule, decide_eq_true_eq, BitVec.toNat_sub]
  constructor
  · rintro ⟨h1, h2⟩
    have hsub : (4294967296 - base.toNat + limit.toNat) % 4294967296 = limit.toNat - base.toNat := by
      omega
    rw [hsub] at h2
    omega
  · intro h
    have hsub : (4294967296 - base.toNat + limit.toNat) % 4294967296 = limit.toNat - base.toNat := by
      omega
    rw [hsub]
    omega

/-- Specialization to unmodified `build-os/kernel-patches/aivado_operator.c` line 61 (`yacc_mmap`):
    on 32-bit RV32 (`unsigned long = uint32_t`), `len ≤ YACC_DMA_SIZE` (`0x00400000`) guarantees
    unbounded physical range containment `[0x84000000, 0x84000000 + len] ⊆ [0x84000000, 0x84400000]`
    with zero 32-bit physical-address wraparound. -/
def yaccMmapDmaGuard (len : BitVec 32) : Bool :=
  BitVec.ule len (BitVec.ofNat 32 0x00400000)

theorem yaccMmap_dma_sound (len : BitVec 32) :
    let dmaPhys : BitVec 32 := BitVec.ofNat 32 0x84000000
    let dmaEnd  : BitVec 32 := BitVec.ofNat 32 0x84400000
    yaccMmapDmaGuard len = true ↔
      (dmaPhys.toNat + len.toNat ≤ dmaEnd.toNat ∧
       (dmaPhys + len).toNat = dmaPhys.toNat + len.toNat) := by
  have hlen := len.isLt
  simp only [yaccMmapDmaGuard, BitVec.ule, BitVec.toNat_ofNat, BitVec.toNat_add, decide_eq_true_eq]
  constructor
  · intro h; refine ⟨by omega, by omega⟩
  · rintro ⟨h1, _⟩; omega

/-- Negative Counterexample 3A: Naive `uint32_t` check `base + size ≤ limit` wraps around modulo 2^32
    at `base = 0x84000000, size = 0x7C000000, limit = 0x84400000` (`base + size = 0x00000000 ≤ limit`),
    silently accepting a 2 GiB out-of-bounds DMA transfer that `dmaRangeGuardSafe` rejects. -/
theorem dmaRangeGuardNaive_u32_wraps :
    let base  : BitVec 32 := BitVec.ofNat 32 0x84000000
    let size  : BitVec 32 := BitVec.ofNat 32 0x7C000000
    let limit : BitVec 32 := BitVec.ofNat 32 0x84400000
    dmaRangeGuardNaive base size limit = true ∧
    dmaRangeGuardSafe base size limit = false ∧
    base.toNat + size.toNat > limit.toNat := by
  decide

/-- Unmodified `sdk/linux/examples/acc_demo.c` lines 57–64 & 84–88 (`cmd_elementwise` `dma_fit`):
    `unsigned bytes = (unsigned)CHIN_DT * (WIN * 16); dma_fit(bytes)` in `BitVec 32`. -/
def accDemoElemDmaFitU32 (chin_dt win : BitVec 32) : Bool :=
  let surf : BitVec 32 := win * 16#32
  let bytes : BitVec 32 := chin_dt * surf
  BitVec.ule bytes (BitVec.ofNat 32 0x100000)

/-- Honest Audit of `acc_demo.c:84-88` (Part 1 — Conditional Soundness):
    Under explicit dimension bounds (`chin_dt < 65536` and `win < 4096`), `acc_demo.c`'s 32-bit
    product cannot wrap modulo 2^32, so `dma_fit` enforces the exact unbounded-`Nat` 1 MiB cap. -/
theorem accDemo_elemDmaFit_sound_under_precond (chin_dt win : BitVec 32)
    (hc : chin_dt.toNat < 65536) (hw : win.toNat < 4096)
    (hfit : accDemoElemDmaFitU32 chin_dt win = true) :
    chin_dt.toNat * (win.toNat * 16) ≤ 1048576 := by
  simp only [accDemoElemDmaFitU32, BitVec.ule, BitVec.toNat_mul, BitVec.toNat_ofNat,
    decide_eq_true_eq] at hfit
  have hsurf_lt : win.toNat * 16 < 2 ^ 32 := by omega
  have hprod_lt : chin_dt.toNat * (win.toNat * 16) < 2 ^ 32 := by
    have : chin_dt.toNat * (win.toNat * 16) ≤ 65535 * (4095 * 16) :=
      Nat.mul_le_mul (by omega) (by omega)
    omega
  rw [Nat.mod_eq_of_lt hsurf_lt, Nat.mod_eq_of_lt hprod_lt] at hfit
  omega

/-- Honest Audit of `acc_demo.c:84-88` (Part 2 — Real-Code Wraparound Bug Counterexample!):
    Without an upstream bound on CLI arguments `--chin 524288 --win 4096` (`chin_dt = 65536`,
    `surf = 65536`), `acc_demo.c`'s unmodified 32-bit multiplication wraps `65536 * 65536 = 2^32 ≡ 0`,
    so `dma_fit(0)` silently ACCEPTS a 4 GiB DMA pool overrun! -/
theorem accDemo_elemDmaFit_u32_wraps :
    let chin_dt : BitVec 32 := BitVec.ofNat 32 65536
    let win     : BitVec 32 := BitVec.ofNat 32 4096
    accDemoElemDmaFitU32 chin_dt win = true ∧
    chin_dt.toNat * (win.toNat * 16) > 1048576 := by
  decide

/-- Verified Overflow-Safe Pure-`uint32_t` Replacement for `acc_demo.c:87`:
    factored division (`chin_dt = 0 ∨ win = 0 ∨ (win ≤ 65536 ∧ chin_dt ≤ 65536 / win)`) with ZERO
    64-bit arithmetic, proved iff-equivalent to unbounded `chin_dt * (win * 16) ≤ 1048576` for ALL
    `BitVec 32` inputs! -/
def elemDmaFitSafeU32 (chin_dt win : BitVec 32) : Bool :=
  (chin_dt == 0#32) || (win == 0#32) ||
  (BitVec.ule win (BitVec.ofNat 32 65536) && BitVec.ule chin_dt ((BitVec.ofNat 32 65536) / win))

theorem elemDmaFitSafe_iff_nat (chin_dt win : BitVec 32) :
    elemDmaFitSafeU32 chin_dt win = true ↔
      chin_dt.toNat * (win.toNat * 16) ≤ 1048576 := by
  have hc := chin_dt.isLt
  have hw := win.isLt
  unfold elemDmaFitSafeU32
  by_cases hc0 : chin_dt.toNat = 0
  · have hceq : chin_dt = 0#32 := BitVec.eq_of_toNat_eq (by simpa using hc0)
    simp [hceq]
  · by_cases hw0 : win.toNat = 0
    · have hweq : win = 0#32 := BitVec.eq_of_toNat_eq (by simpa using hw0)
      simp [hweq]
    · have hcne : (chin_dt == 0#32) = false := by
        simp only [beq_eq_false_iff_ne, ne_eq]
        intro h; exact hc0 (by simpa using congrArg BitVec.toNat h)
      have hwne : (win == 0#32) = false := by
        simp only [beq_eq_false_iff_ne, ne_eq]
        intro h; exact hw0 (by simpa using congrArg BitVec.toNat h)
      rw [hcne, hwne, Bool.false_or, Bool.false_or]
      simp only [Bool.and_eq_true, BitVec.ule, BitVec.toNat_udiv, BitVec.toNat_ofNat, decide_eq_true_eq]
      have hwpos : 0 < win.toNat := by omega
      constructor
      · rintro ⟨_, h2⟩
        have hmul := Nat.mul_le_mul_right win.toNat h2
        have hdiv := Nat.div_mul_le_self 65536 win.toNat
        have hle : chin_dt.toNat * win.toNat ≤ 65536 := Nat.le_trans hmul hdiv
        rw [← Nat.mul_assoc]
        omega
      · intro h
        have hle : chin_dt.toNat * win.toNat ≤ 65536 := by
          rw [← Nat.mul_assoc] at h; omega
        refine ⟨?_, ?_⟩
        · have : 1 * win.toNat ≤ chin_dt.toNat * win.toNat := Nat.mul_le_mul_right _ (by omega)
          omega
        · exact (Nat.le_div_iff_mul_le hwpos).2 hle


/-! ## Section 5: Bridge 3B — `conv.acc32` (`pConvAcc`) & `dw.line_stride` (`pDwStride`) `uint32_t` Guards

Real unmodified firmware & RTL provenance:
- `AivadoFormal.Premises.pConvAcc` (`conv.acc32`): `0 < tin ∧ 0 < cin ∧ 0 < ky ∧ 0 < kx ∧ cin·ky·kx ≤ 131071`
- `AivadoFormal.PremiseCover.convAcc_premOk` → `Aivado.Dse.dse_layer_correct_pc`
- `sdk/baremetal/examples/acc_ops_convint8.h` (lines 7–23), `scripts/csr/specs/convi8.json` (lines 50, 68–69)
- `sdk/baremetal/examples/acc_ops_depthwise.h` (lines 8, 22: `DW_WR(IN_LINE_STRIDE, Win * DWB)`) +
  `src/operator/ops/dw/dw_engine.v` (lines 495–502: `Win ≤ MAX_W = 128`)
-/

/-- Unbounded-`Nat` premise environment for `conv.acc32` (`Premises.lean` `pConvAcc`). -/
def convAccEnvOfU32 (tin cin ky kx : BitVec 32) : Env :=
  fun s =>
    if s = "tin" then tin.toNat
    else if s = "cin" then cin.toNat
    else if s = "ky" then ky.toNat
    else if s = "kx" then kx.toNat
    else 0

/-- Overflow-safe pure-`uint32_t` factored runtime guard for `conv.acc32` (no 64-bit arithmetic needed on RV32). -/
def convAcc32GuardSafe (tin cin ky kx : BitVec 32) : Bool :=
  (tin != 0#32) && (cin != 0#32) && (ky != 0#32) && (kx != 0#32) &&
  BitVec.ule ky (BitVec.ofNat 32 131071) &&
  BitVec.ule kx ((BitVec.ofNat 32 131071) / ky) &&
  BitVec.ule cin ((BitVec.ofNat 32 131071) / (ky * kx))

/-- Naive `uint32_t` guard for `conv.acc32` (multiplies `cin * ky * kx` directly in 32-bit unsigned arithmetic). -/
def convAcc32GuardNaive (tin cin ky kx : BitVec 32) : Bool :=
  (tin != 0#32) && (cin != 0#32) && (ky != 0#32) && (kx != 0#32) &&
  BitVec.ule (cin * ky * kx) (BitVec.ofNat 32 131071)

/-- Soundness & Completeness Bridge 3B-1:
    For ALL `tin, cin, ky, kx : BitVec 32`, `convAcc32GuardSafe` is **iff-equivalent** to
    Aivado's unmodified unbounded-`Nat` predicate `Aivado.Premise.pConvAcc.eval`. -/
theorem convAcc32GuardSafe_iff_pConvAcc (tin cin ky kx : BitVec 32) :
    convAcc32GuardSafe tin cin ky kx = true ↔
      pConvAcc.eval (convAccEnvOfU32 tin cin ky kx) = true := by
  have hp_iff :
      pConvAcc.eval (convAccEnvOfU32 tin cin ky kx) = true ↔
        0 < tin.toNat ∧ 0 < cin.toNat ∧ 0 < ky.toNat ∧ 0 < kx.toNat ∧
        cin.toNat * ky.toNat * kx.toNat ≤ 131071 := by
    simp [pConvAcc, ands, P.eval, E.eval, v, Premise.n, convAccEnvOfU32, Nat.ble_eq]
    omega
  rw [hp_iff]
  simp only [convAcc32GuardSafe, Bool.and_eq_true, BitVec.ule, BitVec.toNat_udiv, BitVec.toNat_mul,
    BitVec.toNat_ofNat, decide_eq_true_eq]
  rw [bv_bne_zero_iff tin, bv_bne_zero_iff cin, bv_bne_zero_iff ky, bv_bne_zero_iff kx]
  have h131 : 131071 % 2 ^ 32 = 131071 := by decide
  rw [h131]
  constructor
  · rintro ⟨⟨⟨⟨⟨⟨ht, hc⟩, hy⟩, hx⟩, hy_le⟩, hx_le⟩, hc_le⟩
    have hypos : 0 < ky.toNat := by omega
    have hxpos : 0 < kx.toNat := by omega
    have hkyx_le : ky.toNat * kx.toNat ≤ 131071 := by
      have h1 := Nat.mul_le_mul_right ky.toNat hx_le
      have h2 := Nat.div_mul_le_self 131071 ky.toNat
      rw [Nat.mul_comm]
      exact Nat.le_trans h1 h2
    have hkyx_pos : 0 < ky.toNat * kx.toNat := Nat.mul_pos hypos hxpos
    rw [Nat.mod_eq_of_lt (by omega : ky.toNat * kx.toNat < 2 ^ 32)] at hc_le
    have hprod_le : cin.toNat * (ky.toNat * kx.toNat) ≤ 131071 := by
      have h1 := Nat.mul_le_mul_right (ky.toNat * kx.toNat) hc_le
      have h2 := Nat.div_mul_le_self 131071 (ky.toNat * kx.toNat)
      exact Nat.le_trans h1 h2
    refine ⟨by omega, by omega, hypos, hxpos, ?_⟩
    rw [Nat.mul_assoc]; exact hprod_le
  · rintro ⟨ht, hc, hy, hx, hprod⟩
    have hkyx_le : ky.toNat * kx.toNat ≤ 131071 := by
      have : 1 * (ky.toNat * kx.toNat) ≤ cin.toNat * (ky.toNat * kx.toNat) :=
        Nat.mul_le_mul_right _ hc
      rw [Nat.one_mul, ← Nat.mul_assoc] at this
      exact Nat.le_trans this hprod
    have hy_le : ky.toNat ≤ 131071 := by
      have : ky.toNat * 1 ≤ ky.toNat * kx.toNat := Nat.mul_le_mul_left _ hx
      omega
    have hx_le : kx.toNat ≤ 131071 / ky.toNat := by
      rw [Nat.le_div_iff_mul_le hy, Nat.mul_comm]
      exact hkyx_le
    have hkyx_pos : 0 < ky.toNat * kx.toNat := Nat.mul_pos hy hx
    have hc_le : cin.toNat ≤ 131071 / ((ky.toNat * kx.toNat) % 2 ^ 32) := by
      rw [Nat.mod_eq_of_lt (by omega : ky.toNat * kx.toNat < 2 ^ 32)]
      rw [Nat.le_div_iff_mul_le hkyx_pos, ← Nat.mul_assoc]
      exact hprod
    exact ⟨⟨⟨⟨⟨⟨by omega, by omega⟩, by omega⟩, by omega⟩, hy_le⟩, hx_le⟩, hc_le⟩

/-- End-to-End Composition with unmodified `Aivado.Premise.convAcc_premOk` (`Dse.premOk`):
    if the concrete `uint32_t` guard `convAcc32GuardSafe` accepts, then `Dse.premOk l tin.toNat = true`
    (discharging the accumulator-overflow premise of `Aivado.Dse.dse_layer_correct_pc`). -/
theorem convAcc32GuardSafe_end_to_end_premOk
    (tin cin ky kx : BitVec 32) (l : Dse.Layer)
    (hkind : (l.dep.kind == .conv || l.dep.kind == .convres || l.dep.kind == .fc) = true)
    (hcin : l.dep.cin = cin.toNat) (hky : l.dep.kyE = ky.toNat) (hkx : l.dep.kxE = kx.toNat)
    (hguard : convAcc32GuardSafe tin cin ky kx = true) :
    Dse.premOk l tin.toNat = true := by
  have hp := (convAcc32GuardSafe_iff_pConvAcc tin cin ky kx).1 hguard
  exact convAcc_premOk (convAccEnvOfU32 tin cin ky kx) hp l hkind hcin hky hkx

/-- Negative Counterexample 3B-1: Naive `uint32_t` product `cin * ky * kx ≤ 131071` wraps modulo 2^32
    at `cin = 16777216, ky = 16, kx = 16` (`16777216 * 16 * 16 = 2^32 ≡ 0 ≤ 131071`), silently
    accepting an overflowing 4-billion-tap convolution that `convAcc32GuardSafe` and `pConvAcc` reject! -/
theorem convAcc32GuardNaive_u32_wraps :
    let tin : BitVec 32 := BitVec.ofNat 32 16
    let cin : BitVec 32 := BitVec.ofNat 32 16777216
    let ky  : BitVec 32 := BitVec.ofNat 32 16
    let kx  : BitVec 32 := BitVec.ofNat 32 16
    convAcc32GuardNaive tin cin ky kx = true ∧
    convAcc32GuardSafe tin cin ky kx = false ∧
    pConvAcc.eval (convAccEnvOfU32 tin cin ky kx) = false := by
  decide

/-- Exact Width-Boundary Theorem for `convi8.json` Hardware CSR Field Widths:
    When inputs already fit the CSR register widths (`cin ≤ 65535` [16-bit], `ky ≤ 255` [8-bit],
    `kx ≤ 255` [8-bit]), the maximum product `65535 * 255 * 255 = 4,261,412,865 < 2^32`, so unsigned
    `uint32_t` multiplication CANNOT wrap! -/
theorem convAcc32GuardNaive_sound_csrWidths (tin cin ky kx : BitVec 32)
    (hcin : cin.toNat ≤ 65535) (hky : ky.toNat ≤ 255) (hkx : kx.toNat ≤ 255)
    (hnaive : convAcc32GuardNaive tin cin ky kx = true) :
    pConvAcc.eval (convAccEnvOfU32 tin cin ky kx) = true := by
  simp only [convAcc32GuardNaive, Bool.and_eq_true, BitVec.ule, BitVec.toNat_mul,
    BitVec.toNat_ofNat, decide_eq_true_eq] at hnaive
  rw [bv_bne_zero_iff tin, bv_bne_zero_iff cin, bv_bne_zero_iff ky, bv_bne_zero_iff kx] at hnaive
  obtain ⟨⟨⟨⟨ht, hc⟩, hy⟩, hx⟩, hprod⟩ := hnaive
  have h1 : cin.toNat * ky.toNat < 2 ^ 32 := by
    have : cin.toNat * ky.toNat ≤ 65535 * 255 := Nat.mul_le_mul hcin hky
    omega
  have h2 : cin.toNat * ky.toNat * kx.toNat < 2 ^ 32 := by
    have : cin.toNat * ky.toNat * kx.toNat ≤ 65535 * 255 * 255 :=
      Nat.mul_le_mul (Nat.mul_le_mul hcin hky) hkx
    omega
  rw [Nat.mod_eq_of_lt h1, Nat.mod_eq_of_lt h2] at hprod
  simp [pConvAcc, ands, P.eval, E.eval, v, Premise.n, convAccEnvOfU32, Nat.ble_eq]
  exact ⟨by omega, by omega, by omega, by omega, by omega⟩

/-- Negative Counterexample 3B-2 (Signed `int32_t` Overflow inside CSR Widths!):
    Even WITHIN the hardware CSR field widths (`cin = 65535, ky = 255, kx = 255`), signed 32-bit
    `int` arithmetic (as used in `acc_ops_convint8.h:9`) overflows `INT32_MAX = 2^31 - 1` and wraps
    to a NEGATIVE 32-bit integer `-33,554,431 ≤ 131071`, silently passing a signed `<= 131071` check! -/
theorem convAcc32_signed32_wraps_within_csrWidths :
    let cin : BitVec 32 := BitVec.ofNat 32 65535
    let ky  : BitVec 32 := BitVec.ofNat 32 255
    let kx  : BitVec 32 := BitVec.ofNat 32 255
    BitVec.sle (cin * ky * kx) (BitVec.ofNat 32 131071) = true ∧
    (cin * ky * kx).toInt < 0 ∧
    pConvAcc.eval (convAccEnvOfU32 16#32 cin ky kx) = false := by
  decide

/-- Real Unmodified Firmware + RTL Bridge 3B-2 (`sdk/baremetal/examples/acc_ops_depthwise.h:8,22`
    + `src/operator/ops/dw/dw_engine.v:495`):
    The firmware writes `IN_LINE_STRIDE = Win * DWB` in 32-bit unsigned arithmetic, while
    `dw_engine.v` enforces `1 ≤ Win ≤ MAX_W` (`128`) and `DWB ∈ {16, 32}`. Together, 32-bit
    multiplication cannot wrap, `Aivado.Premise.pDwStride` holds, and `DwFetch.merged_read_rows`
    guarantees exact merged-read row addressing. -/
def dwEnvOfU32 (win dwb : BitVec 32) : Env :=
  fun s =>
    if s = "win" then win.toNat
    else if s = "lane_bytes" then dwb.toNat
    else if s = "line_stride" then (win * dwb).toNat
    else 0

theorem dwLineStride_u32_sound (win dwb : BitVec 32)
    (hwin : win.toNat ≤ 128) (hdwb : dwb.toNat = 16 ∨ dwb.toNat = 32) :
    pDwStride.eval (dwEnvOfU32 win dwb) = true ∧
    ∀ base r k,
      DwFetch.mergedAddr base (win * dwb).toNat dwb.toNat r k =
        DwFetch.pixAddr base (win * dwb).toNat dwb.toNat win.toNat r k := by
  have hlt : win.toNat * dwb.toNat < 2 ^ 32 := by
    rcases hdwb with h | h <;> rw [h] <;> omega
  have hp : pDwStride.eval (dwEnvOfU32 win dwb) = true := by
    simp [pDwStride, P.eval, E.eval, v, dwEnvOfU32, Nat.beq_eq, BitVec.toNat_mul]
    exact hlt
  refine ⟨hp, ?_⟩
  intro base r k
  exact dwStride_sound (dwEnvOfU32 win dwb) hp base r k

/-- Negative Counterexample 3B-3: Without `dw_engine.v`'s `Win ≤ 128` bound, naive 32-bit
    `Win * 32` wraps at `Win = 0x08000000` (`134,217,728`) to `IN_LINE_STRIDE = 0`, violating `pDwStride`. -/
theorem dwLineStride_naive_u32_wraps :
    let win : BitVec 32 := BitVec.ofNat 32 0x08000000
    let dwb : BitVec 32 := BitVec.ofNat 32 32
    (win * dwb) = 0#32 ∧
    pDwStride.eval (dwEnvOfU32 win dwb) = false := by
  decide

end RuntimeGuardBridge
end Aivado
