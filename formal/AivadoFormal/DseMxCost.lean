import AivadoFormal.Dse
import AivadoFormal.DseRd

/-!
# DseMxCost — Level-A Formal Cost, Area, and Certification Model for MXINT8 / Microscaling DSE

Migrates Aivado's microscaling (`mx_row_beats`, `mx_proj_cycles`, `_mx_layer_cost`,
MX area/budget/C_LUTeq, `seq_view`, `cpu_per_token`, `cpu_prefill`, and `table`/`decode`/`request`
objectives) from Python (`models/dse.py` + `models/precision_formats.json`) into Lean 4.36.0,
upgrading MX-capable Transformers & LLMs (ViT-Small, GPT-2, Qwen2.5-0.5B) from Level-B
(`trusted-cost`) to Level-A (`cost-checked`).

All theorems in this file are proved with zero `sorry` and only standard Lean 4 axioms.
-/

namespace Aivado
namespace DseMxCost

open Aivado.Dse Aivado.DseRd

/-! ## 1. Calibrated MX Constants, Formats, and `mxRowBeats` -/

/-- MX operator bus width (`engines.mx.bus_bits` = 256 bits). -/
def mxBusBits : Nat := 256

/-- Weight stream efficiency (`CAL_MX_EFF` = 1.0 beat/cycle). -/
def calMxEff : Nat := 1

/-- Per-call MX fixed overhead (`CAL_MX_CALL` = 310 cycles). -/
def calMxCall : Nat := 310

/-- Activation quantizer lanes (`MX_ACT_LANES` = 16 elements/cycle). -/
def mxActLanes : Nat := 16

/-- Scale layout of a microscaling / low-bit format (`precision_formats.json`). -/
inductive ScaleSpec where
  | block (blockSize : Nat) (scaleBits : Nat)
  | row
  | none
  deriving DecidableEq, Repr, Inhabited

/-- MX-family weight formats supported by `dse.py` (`precision_formats.json`). -/
inductive MxFmt where
  | mxint8
  | mxfp4_e2m1    -- JSON key "mxfp4" (FP4 E2M1, block 32, E8M0 scale)
  | nvfp4_e2m1    -- JSON key "nvfp4" (FP4 E2M1, block 16, FP8 E4M3 scale, extra_call = 5)
  | mxfp6_e2m3
  | mxfp8_e4m3
  | mxfp8_e5m2
  | mxfp6_e3m2
  | fp8_e4m3_ch
  | fp8_e5m2_ch
  deriving DecidableEq, Repr, Inhabited

def MxFmt.elemBits : MxFmt → Nat
  | .mxint8      => 8
  | .mxfp4_e2m1  => 4
  | .nvfp4_e2m1  => 4
  | .mxfp6_e2m3  => 6
  | .mxfp8_e4m3  => 8
  | .mxfp8_e5m2  => 8
  | .mxfp6_e3m2  => 6
  | .fp8_e4m3_ch => 8
  | .fp8_e5m2_ch => 8

def MxFmt.scaleSpec : MxFmt → ScaleSpec
  | .mxint8      => .block 32 8
  | .mxfp4_e2m1  => .block 32 8
  | .nvfp4_e2m1  => .block 16 8
  | .mxfp6_e2m3  => .block 32 8
  | .mxfp8_e4m3  => .block 32 8
  | .mxfp8_e5m2  => .block 32 8
  | .mxfp6_e3m2  => .block 32 8
  | .fp8_e4m3_ch => .row
  | .fp8_e5m2_ch => .row

def MxFmt.extraCall : MxFmt → Nat
  | .nvfp4_e2m1 => 5
  | _           => 0

def MxFmt.key : MxFmt → String
  | .mxint8      => "mxint8"
  | .mxfp4_e2m1  => "mxfp4"
  | .nvfp4_e2m1  => "nvfp4"
  | .mxfp6_e2m3  => "mxfp6_e2m3"
  | .mxfp8_e4m3  => "mxfp8_e4m3"
  | .mxfp8_e5m2  => "mxfp8_e5m2"
  | .mxfp6_e3m2  => "mxfp6_e3m2"
  | .fp8_e4m3_ch => "fp8_e4m3_ch"
  | .fp8_e5m2_ch => "fp8_e5m2_ch"

def parseMxFmt? : String → Option MxFmt
  | "mxint8"      => some .mxint8
  | "mxfp4"       => some .mxfp4_e2m1
  | "mxfp4_e2m1"  => some .mxfp4_e2m1
  | "nvfp4"       => some .nvfp4_e2m1
  | "nvfp4_e2m1"  => some .nvfp4_e2m1
  | "mxfp6_e2m3"  => some .mxfp6_e2m3
  | "mxfp8_e4m3"  => some .mxfp8_e4m3
  | "mxfp8_e5m2"  => some .mxfp8_e5m2
  | "mxfp6_e3m2"  => some .mxfp6_e3m2
  | "fp8_e4m3_ch" => some .fp8_e4m3_ch
  | "fp8_e5m2_ch" => some .fp8_e5m2_ch
  | _             => none

/-- `dse.mx_row_beats(K, fmt, bus)`: returns `(data_beats, data_beats + scale_beats)`. -/
def mxRowBeats (K : Nat) (fmt : MxFmt) (bus : Nat := mxBusBits) : Nat × Nat :=
  let data := ceilDiv (K * fmt.elemBits) bus
  let scale := match fmt.scaleSpec with
    | .block blk sbits => ceilDiv (ceilDiv K blk * sbits) bus
    | .row => 1
    | .none => 0
  (data, data + scale)

theorem mxRowBeats_data_le_row (K : Nat) (fmt : MxFmt) (bus : Nat) :
    (mxRowBeats K fmt bus).1 ≤ (mxRowBeats K fmt bus).2 := by
  unfold mxRowBeats
  exact Nat.le_add_right _ _

/-- Effective `(data_beats, row_beats)` after accounting for 256-bit vs 512-bit MX read port.
    At 512-bit read port: data beats halve (or `3 * ceilDiv K 256` for `mxfp6_e2m3`), while
    scale beats are unchanged. -/
def mxEffBeats (K : Nat) (fmt : MxFmt) (rdDw : Nat) : Nat × Nat :=
  let (dataB, rowB) := mxRowBeats K fmt mxBusBits
  let scaleB := rowB - dataB
  if rdDw == 512 then
    let half := if fmt == .mxfp6_e2m3 then 3 * ceilDiv K 256 else ceilDiv dataB 2
    (half, scaleB + half)
  else
    (dataB, rowB)

theorem mxEffBeats_data_le_row (K : Nat) (fmt : MxFmt) (rdDw : Nat) :
    (mxEffBeats K fmt rdDw).1 ≤ (mxEffBeats K fmt rdDw).2 := by
  unfold mxEffBeats
  dsimp only
  split
  · exact Nat.le_add_left _ _
  · exact mxRowBeats_data_le_row K fmt mxBusBits

/-! ## 2. MX Area, MX Tier Configuration, `mxProjCycles`, and Formal Theorems -/

/-- Hardware resource area of an MX operator tier (`lut`, `ff`, `dsp`, `bram36` integer tiles). -/
structure MxArea where
  lut      : Nat
  ff       : Nat
  dsp      : Nat
  bram36   : Nat
  estimate : Bool := false
  deriving DecidableEq, Repr, Inhabited

/-- Configuration of an MX operator tier (`dse.mx_tiers` entry). -/
structure MxTier where
  tout        : Nat
  rows        : Nat := 1
  lanes       : Nat := 1
  rdDw        : Nat := 256
  busNarrow   : Nat := 1
  weightReuse : Bool := false
  datLog2     : Option Nat := none
  wtLog2      : Option Nat := none
  rtl         : Bool := true
  calibrated  : Bool := true
  fmts        : Option (List MxFmt) := none
  area        : Option MxArea := none
  deriving DecidableEq, Repr, Inhabited

/-- `dse.mx_bus_narrow(tout)`: beats on the unified `16*tout`-bit bus per 256-bit MX beat. -/
def mxBusNarrow (tout : Nat) : Nat :=
  max 1 (ceilDiv mxBusBits (16 * tout))

/-- Number of tokens sharing one weight pass (`tfit` in `dse.mx_proj_cycles`). -/
def mxTfit (K T : Nat) (tier : MxTier) : Nat :=
  match tier.weightReuse, tier.datLog2 with
  | true, some dl =>
    let capBytes := 1 <<< (dl - 3)
    let actPerTok := K + ceilDiv K 32
    max 1 (min T (capBytes / actPerTok))
  | _, _ => max 1 tier.rows

theorem mxTfit_pos (K T : Nat) (tier : MxTier) : 0 < mxTfit K T tier := by
  unfold mxTfit
  cases tier.weightReuse <;> cases tier.datLog2 <;> simp [Nat.lt_of_lt_of_le (Nat.zero_lt_one) (Nat.le_max_left _ _)]

/-- Core roofline components parameterized directly by `(dataB, rowB, tfit, lanes, nb, extraCall)`. -/
def mxPassesCore (T tfit : Nat) : Nat := ceilDiv T (max 1 tfit)
def mxTrafficCore (N rowB passes nb : Nat) : Nat := passes * N * rowB * max 1 nb
def mxComputeCore (N T dataB lanes : Nat) : Nat := (T * N * dataB) / max 1 lanes
def mxOverheadCore (K T passes nb extraCall : Nat) : Nat :=
  passes * (calMxCall + extraCall) + T * ceilDiv K mxActLanes * max 1 nb

def mxProjCyclesCore (K N T dataB rowB tfit lanes nb extraCall : Nat) : Nat :=
  let passes := mxPassesCore T tfit
  max (mxTrafficCore N rowB passes nb) (mxComputeCore N T dataB lanes) +
    mxOverheadCore K T passes nb extraCall

/-- Traffic term of `mxProjCycles`. -/
def mxTraffic (K N T : Nat) (fmt : MxFmt) (tier : MxTier) : Nat :=
  let (_, rowB) := mxEffBeats K fmt tier.rdDw
  mxTrafficCore N rowB (mxPassesCore T (mxTfit K T tier)) tier.busNarrow

/-- Compute term of `mxProjCycles`. -/
def mxCompute (K N T : Nat) (fmt : MxFmt) (tier : MxTier) : Nat :=
  let (dataB, _) := mxEffBeats K fmt tier.rdDw
  mxComputeCore N T dataB tier.lanes

/-- Exact Lean 4 model of `dse.mx_proj_cycles(K, N, T, fmt, tier)`.
    Note: since `CAL_MX_EFF = 1.0`, `traffic` and `overhead` are exact integers, and for any
    integer `a` and non-negative real `b / L`, `⌊max(a, b/L) + C⌋ = max(a, ⌊b/L⌋) + C`. -/
def mxProjCycles (K N T : Nat) (fmt : MxFmt) (tier : MxTier) : Nat :=
  let (dataB, rowB) := mxEffBeats K fmt tier.rdDw
  mxProjCyclesCore K N T dataB rowB (mxTfit K T tier) tier.lanes tier.busNarrow fmt.extraCall

/-! ### Arithmetic Helper Lemmas -/

private theorem nat_div_anti {n a b : Nat} (ha : 0 < a) (hab : a ≤ b) : n / b ≤ n / a := by
  rw [Nat.le_div_iff_mul_le ha]
  have h1 : n / b * b ≤ n := Nat.div_mul_le_self n b
  have h2 : n / b * a ≤ n / b * b := Nat.mul_le_mul_left _ hab
  omega

private theorem ceilDiv_eq_succ (T d : Nat) (hT : 0 < T) (hd : 0 < d) :
    ceilDiv T d = (T - 1) / d + 1 := by
  unfold ceilDiv
  have h : T + d - 1 = (T - 1) + d := by omega
  rw [h, Nat.add_div_right _ hd]

theorem ceilDiv_anti_right {T a b : Nat} (ha : 0 < a) (hab : a ≤ b) :
    ceilDiv T b ≤ ceilDiv T a := by
  have hb : 0 < b := Nat.lt_of_lt_of_le ha hab
  cases Nat.eq_zero_or_pos T with
  | inl h0 =>
    subst h0
    unfold ceilDiv
    have h1 : (0 + b - 1) / b = 0 := Nat.div_eq_of_lt (by omega)
    have h2 : (0 + a - 1) / a = 0 := Nat.div_eq_of_lt (by omega)
    omega
  | inr hpos =>
    rw [ceilDiv_eq_succ T b hpos hb, ceilDiv_eq_succ T a hpos ha]
    have h := nat_div_anti (n := T - 1) ha hab
    omega

/-! ### Formal Properties of `mxProjCycles` (Zero `sorry`) -/

/-- **Sound roofline lower bound (traffic)**: `mxProjCycles` is always at least the memory traffic term. -/
theorem mxProjCycles_ge_traffic (K N T : Nat) (fmt : MxFmt) (tier : MxTier) :
    mxTraffic K N T fmt tier ≤ mxProjCycles K N T fmt tier := by
  unfold mxTraffic mxProjCycles mxProjCyclesCore
  exact Nat.le_trans (Nat.le_max_left _ _) (Nat.le_add_right _ _)

/-- **Sound roofline lower bound (compute)**: `mxProjCycles` is always at least the compute term. -/
theorem mxProjCycles_ge_compute (K N T : Nat) (fmt : MxFmt) (tier : MxTier) :
    mxCompute K N T fmt tier ≤ mxProjCycles K N T fmt tier := by
  unfold mxCompute mxProjCycles mxProjCyclesCore
  exact Nat.le_trans (Nat.le_max_right _ _) (Nat.le_add_right _ _)

/-- **Monotonicity in bus narrowing (`nb`)**: narrowing the bus (`nb₁ ≤ nb₂`) never reduces cycles. -/
theorem mxProjCycles_mono_nb (K N T : Nat) (fmt : MxFmt) (tier : MxTier) {nb₁ nb₂ : Nat}
    (h : nb₁ ≤ nb₂) :
    mxProjCycles K N T fmt { tier with busNarrow := nb₁ } ≤
    mxProjCycles K N T fmt { tier with busNarrow := nb₂ } := by
  unfold mxProjCycles mxProjCyclesCore mxTrafficCore mxOverheadCore mxTfit
  dsimp only
  have hnb : max 1 nb₁ ≤ max 1 nb₂ := by omega
  have htr : mxPassesCore T (match tier.weightReuse, tier.datLog2 with
      | true, some dl => max 1 (min T ((1 <<< (dl - 3)) / (K + ceilDiv K 32)))
      | _, _ => max 1 tier.rows) * N * (mxEffBeats K fmt tier.rdDw).2 * max 1 nb₁ ≤
    mxPassesCore T (match tier.weightReuse, tier.datLog2 with
      | true, some dl => max 1 (min T ((1 <<< (dl - 3)) / (K + ceilDiv K 32)))
      | _, _ => max 1 tier.rows) * N * (mxEffBeats K fmt tier.rdDw).2 * max 1 nb₂ :=
    Nat.mul_le_mul_left _ hnb
  have haq : T * ceilDiv K mxActLanes * max 1 nb₁ ≤ T * ceilDiv K mxActLanes * max 1 nb₂ :=
    Nat.mul_le_mul_left _ hnb
  omega

/-- **Antitonicity in compute lanes (`lanes`)**: adding compute lanes (`l₁ ≤ l₂`) never increases cycles. -/
theorem mxProjCycles_anti_lanes (K N T : Nat) (fmt : MxFmt) (tier : MxTier) {l₁ l₂ : Nat}
    (h : l₁ ≤ l₂) :
    mxProjCycles K N T fmt { tier with lanes := l₂ } ≤
    mxProjCycles K N T fmt { tier with lanes := l₁ } := by
  unfold mxProjCycles mxProjCyclesCore mxComputeCore mxTfit
  dsimp only
  have hl : max 1 l₁ ≤ max 1 l₂ := by omega
  have hpos : 0 < max 1 l₁ := by omega
  have hcmp : (T * N * (mxEffBeats K fmt tier.rdDw).1) / max 1 l₂ ≤
              (T * N * (mxEffBeats K fmt tier.rdDw).1) / max 1 l₁ :=
    nat_div_anti hpos hl
  omega

/-- **Antitonicity in weight reuse (`tfit`)**: more tokens sharing a weight pass (`tf₁ ≤ tf₂`)
    never increases cycles. -/
theorem mxProjCycles_anti_tfit (K N T dataB rowB : Nat) {tf₁ tf₂ : Nat} (lanes nb extra : Nat)
    (h : tf₁ ≤ tf₂) :
    mxProjCyclesCore K N T dataB rowB tf₂ lanes nb extra ≤
    mxProjCyclesCore K N T dataB rowB tf₁ lanes nb extra := by
  unfold mxProjCyclesCore mxPassesCore mxTrafficCore mxOverheadCore
  dsimp only
  have htf : max 1 tf₁ ≤ max 1 tf₂ := by omega
  have hpos : 0 < max 1 tf₁ := by omega
  have hp : ceilDiv T (max 1 tf₂) ≤ ceilDiv T (max 1 tf₁) := ceilDiv_anti_right hpos htf
  have htr : ceilDiv T (max 1 tf₂) * N * rowB * max 1 nb ≤
             ceilDiv T (max 1 tf₁) * N * rowB * max 1 nb :=
    Nat.mul_le_mul_right _ (Nat.mul_le_mul_right _ (Nat.mul_le_mul_right _ hp))
  have hov : ceilDiv T (max 1 tf₂) * (calMxCall + extra) ≤
             ceilDiv T (max 1 tf₁) * (calMxCall + extra) :=
    Nat.mul_le_mul_right _ hp
  omega

/-- Corollary: for RTL multi-row tiers (`weightReuse = false`), more MX rows never increases cycles. -/
theorem mxProjCycles_anti_rows (K N T : Nat) (fmt : MxFmt) (tier : MxTier)
    (hwr : tier.weightReuse = false) {r₁ r₂ : Nat} (h : r₁ ≤ r₂) :
    mxProjCycles K N T fmt { tier with rows := r₂ } ≤
    mxProjCycles K N T fmt { tier with rows := r₁ } := by
  unfold mxProjCycles mxTfit
  simp only [hwr]
  exact mxProjCycles_anti_tfit K N T _ _ tier.lanes tier.busNarrow fmt.extraCall (by omega)

/-- Corollary: for matrix-style weight-reuse tiers (`weightReuse = true`), larger `datLog2` never increases cycles. -/
theorem mxProjCycles_anti_datLog2 (K N T : Nat) (fmt : MxFmt) (tier : MxTier)
    (hwr : tier.weightReuse = true) {dl₁ dl₂ : Nat} (h : dl₁ ≤ dl₂) :
    mxProjCycles K N T fmt { tier with datLog2 := some dl₂ } ≤
    mxProjCycles K N T fmt { tier with datLog2 := some dl₁ } := by
  unfold mxProjCycles mxTfit
  simp only [hwr]
  have hpow : 1 <<< (dl₁ - 3) ≤ 1 <<< (dl₂ - 3) := by
    simp only [Nat.shiftLeft_eq]
    have hsub : dl₁ - 3 ≤ dl₂ - 3 := by omega
    exact Nat.mul_le_mul_left 1 (Nat.pow_le_pow_right (by decide) hsub)
  have hdiv : (1 <<< (dl₁ - 3)) / (K + ceilDiv K 32) ≤ (1 <<< (dl₂ - 3)) / (K + ceilDiv K 32) :=
    Nat.div_le_div_right hpow
  exact mxProjCycles_anti_tfit K N T _ _ tier.lanes tier.busNarrow fmt.extraCall (by omega)

/-! ## 3. Exact MX Tier Table, Format-Library Pricing, and `mxSocRes` (LUT/FF/DSP/BRAM/C_LUTeq) -/

/-- `engines.mx.rows.per_row` (`precision_formats.json`). -/
def mxPerRowArea : MxArea := ⟨2753, 1648, 64, 8, false⟩

/-- `engines.mx.rd_dw.extra_area["512"]` (`precision_formats.json`). -/
def mxRd512ExtraArea : MxArea := ⟨14724, 10455, 514, 64, false⟩

/-- `engines.mx.fmt_lib.non_array` (`precision_formats.json`). -/
def mxLibNonArray : MxArea := ⟨6370, 3654, 1, 8, true⟩

structure FmtLibPoint where
  name : String
  tout : Nat
  lut  : Nat
  ff   : Nat
  dsp  : Nat
  fmts : List MxFmt
  deriving Repr, Inhabited

/-- All 14 measured OOC points in `precision_formats.json` (`engines.mx.fmt_lib.points`). -/
def fmtLibPoints : List FmtLibPoint := [
  ⟨"mxint8_t16",  16,  20915, 12241,  512, [.mxint8]⟩,
  ⟨"mxfp4_t16",   16,  22451, 12241,  512, [.mxfp4_e2m1]⟩,
  ⟨"legacy_t16",  16,  26835, 12241,  512, [.mxint8, .mxfp4_e2m1]⟩,
  ⟨"legacy_t32",  32,  54206, 24465, 1024, [.mxint8, .mxfp4_e2m1]⟩,
  ⟨"mxfp6_t16",   16,  37188, 12241,  512, [.mxfp6_e3m2, .mxfp6_e2m3]⟩,
  ⟨"nvfp4_t16",   16,  38355, 17748,  544, [.nvfp4_e2m1]⟩,
  ⟨"fp4pair_t16", 16,  40614, 21209,  544, [.mxfp4_e2m1, .nvfp4_e2m1]⟩,
  ⟨"mxfp8_t16",   16,  67669, 46945,  512, [.mxfp8_e4m3, .mxfp8_e5m2]⟩,
  ⟨"nofp8_t16",   16,  68499, 21220,  544, [.mxint8, .mxfp6_e3m2, .mxfp6_e2m3, .mxfp4_e2m1, .nvfp4_e2m1]⟩,
  ⟨"fp8pc_t16",   16,  73349, 49901,  544, [.fp8_e4m3_ch, .fp8_e5m2_ch]⟩,
  ⟨"ocpmx_t16",   16,  98181, 46945,  512, [.mxint8, .mxfp8_e4m3, .mxfp8_e5m2, .mxfp6_e3m2, .mxfp6_e2m3, .mxfp4_e2m1]⟩,
  ⟨"all_t8",       8,  58575, 27596,  272, [.mxint8, .mxfp8_e4m3, .mxfp8_e5m2, .mxfp6_e3m2, .mxfp6_e2m3, .mxfp4_e2m1, .nvfp4_e2m1, .fp8_e4m3_ch, .fp8_e5m2_ch]⟩,
  ⟨"all_t16",     16, 117141, 55140,  544, [.mxint8, .mxfp8_e4m3, .mxfp8_e5m2, .mxfp6_e3m2, .mxfp6_e2m3, .mxfp4_e2m1, .nvfp4_e2m1, .fp8_e4m3_ch, .fp8_e5m2_ch]⟩,
  ⟨"all_t32",     32, 234272, 110228, 1088, [.mxint8, .mxfp8_e4m3, .mxfp8_e5m2, .mxfp6_e3m2, .mxfp6_e2m3, .mxfp4_e2m1, .nvfp4_e2m1, .fp8_e4m3_ch, .fp8_e5m2_ch]⟩
]

private def fmtSubset (a b : List MxFmt) : Bool :=
  a.all (fun x => b.contains x)

private def fmtSetEq (a b : List MxFmt) : Bool :=
  fmtSubset a b && fmtSubset b a

/-- Exact Lean 4 model of `dse.mx_lib_area(formats, tout, dat_log2, wt_log2)`. -/
def mxLibArea (fmts : List MxFmt) (tout : Nat) (datLog2 wtLog2 : Option Nat := none) : Option MxArea :=
  let cands : List (Nat × Nat × Nat) := fmtLibPoints.filterMap (fun pt =>
    if !fmtSubset fmts pt.fmts then none
    else if pt.tout == tout then some (pt.lut, pt.ff, pt.dsp)
    else if pt.tout == 16 &&
        !(fmtLibPoints.any (fun q => q.name != pt.name && fmtSetEq q.fmts pt.fmts && q.tout == tout)) then
      some (roundHE (pt.lut * tout) 16, roundHE (pt.ff * tout) 16, roundHE (pt.dsp * tout) 16)
    else none)
  let best := cands.foldl (fun acc x =>
    match acc with
    | none => some x
    | some b => if x.1 < b.1 then some x else some b) none
  best.map (fun (alut, aff, adsp) =>
    let bufs := (match datLog2 with | some l => ceilDiv (1 <<< l) 32768 | none => 0) +
                (match wtLog2  with | some l => ceilDiv (1 <<< l) 32768 | none => 0)
    ⟨alut + mxLibNonArray.lut, aff + mxLibNonArray.ff, adsp + mxLibNonArray.dsp,
     mxLibNonArray.bram36 + bufs, true⟩)

/-- Exact Lean 4 model of `dse.mx_tier_priced(tier, formats)`. -/
def mxTierPriced (tier : MxTier) (fmts : List MxFmt) : MxTier :=
  if tier.calibrated || tier.area.isSome then tier
  else match mxLibArea fmts tier.tout tier.datLog2 tier.wtLog2 with
    | none => tier
    | some a => { tier with area := some a }

/-- Base RTL MX tier definitions from `precision_formats.json` (`engines.mx.tiers`). -/
private structure BaseRtlTier where
  fmts      : List MxFmt
  calMax    : Nat
  area      : Option MxArea

private def baseRtlTiers : List BaseRtlTier := [
  ⟨[.mxint8, .mxfp4_e2m1], 8, some ⟨7759, 4439, 65, 8, false⟩⟩,
  ⟨[.mxint8, .mxfp4_e2m1, .nvfp4_e2m1], 1, some ⟨10543, 5396, 67, 8, false⟩⟩,
  ⟨[.mxint8, .mxfp4_e2m1, .mxfp6_e2m3], 1, some ⟨9604, 4970, 65, 8, false⟩⟩,
  ⟨[.mxint8, .mxfp4_e2m1, .fp8_e4m3_ch], 1, none⟩,
  ⟨[.mxint8, .mxfp4_e2m1, .mxfp8_e4m3], 1, none⟩,
  ⟨[.mxint8, .mxfp4_e2m1, .mxfp8_e5m2], 1, none⟩
]

def mxRowChoices : List Nat := [1, 2, 4, 8, 16]
def mxBufLog2Choices : List Nat := [17, 19, 21, 23]

/-- Exact Lean 4 model of `dse.mx_tiers(tout)` (76 tiers per `tout ∈ {8, 16, 32}`, identical order). -/
def mxTiers (tout : Nat) : List MxTier :=
  let nb := mxBusNarrow tout
  let rtlList : List MxTier := baseRtlTiers.flatMap (fun bt =>
    mxRowChoices.flatMap (fun r =>
      let area256 : Option MxArea := bt.area.map (fun a =>
        ⟨a.lut + (r - 1) * mxPerRowArea.lut,
         a.ff + (r - 1) * mxPerRowArea.ff,
         a.dsp + (r - 1) * mxPerRowArea.dsp,
         a.bram36 + (r - 1) * mxPerRowArea.bram36, false⟩)
      let cal256 := area256.isSome && decide (r ≤ bt.calMax)
      let t256 : MxTier := {
        tout := 16, rows := r, lanes := r, rdDw := 256, busNarrow := nb,
        weightReuse := false, datLog2 := none, wtLog2 := none,
        rtl := true, calibrated := cal256, fmts := some bt.fmts, area := area256
      }
      let ok512 := area256.isSome && (r == 8) && decide (r ≤ bt.calMax)
      let area512 : Option MxArea :=
        if ok512 then area256.map (fun a =>
          ⟨a.lut + mxRd512ExtraArea.lut, a.ff + mxRd512ExtraArea.ff,
           a.dsp + mxRd512ExtraArea.dsp, a.bram36 + mxRd512ExtraArea.bram36, false⟩)
        else none
      let t512 : MxTier := {
        tout := 16, rows := r, lanes := r, rdDw := 512, busNarrow := nb,
        weightReuse := false, datLog2 := none, wtLog2 := none,
        rtl := true, calibrated := ok512, fmts := some bt.fmts, area := area512
      }
      [t256, t512]))
  let matList : List MxTier :=
    if tout == 8 || tout == 16 || tout == 32 then
      mxBufLog2Choices.flatMap (fun wl =>
        mxBufLog2Choices.map (fun dl => {
          tout := tout, rows := 1, lanes := tout, rdDw := 256, busNarrow := 1,
          weightReuse := true, datLog2 := some dl, wtLog2 := some wl,
          rtl := false, calibrated := false, fmts := none, area := none
        }))
    else []
  rtlList ++ matList

/-- Whole-chip SoC resource accounting including optional MX operator and read-path area. -/
structure MxSocRes where
  lut      : Int
  dsp      : Int
  bram4    : Option Int     -- in 1/4 BRAM36 tiles (exact integer)
  luteq4   : Option Nat     -- C_LUTeq * 4 (exact integer)
  budgetOk : Bool
  deriving DecidableEq, Repr, Inhabited

/-- `_mx_lut`: LUT contribution of an MX tier (0 if `none` or unpriced). -/
def mxLut (mx : Option MxTier) : Nat :=
  match mx.bind (·.area) with
  | some a => a.lut
  | none   => 0

/-- Exact Lean 4 model of SoC LUT / DSP / BRAM / C_LUTeq×4 / budget with MX tier + read path
    (mirrors `soc_lut_cost`, `soc_dsp_cost`, `soc_bram_cost`, `soc_luteq_cost`, `budget_check`,
    and `_ub_record` in `dse.py`). -/
def mxSocRes (b : Board) (p : Prec) (dw : Bool) (tout tin : Nat) (buf : Option Nat)
    (mx : Option MxTier) (r : Rd) : MxSocRes :=
  let mxAreaOpt : Option MxArea := mx.bind (·.area)
  let mxHasArea : Bool := mx.isNone || mxAreaOpt.isSome
  let aLut : Nat := match mxAreaOpt with | some a => a.lut | none => 0
  let aFf  : Nat := match mxAreaOpt with | some a => a.ff  | none => 0
  let aDsp : Nat := match mxAreaOpt with | some a => a.dsp | none => 0
  let aBr  : Nat := match mxAreaOpt with | some a => a.bram36 | none => 0
  let baseLut := socLut p dw tout tin + aLut
  let baseDsp := socDsp p tout tin + aDsp
  let baseBram4 : Option Nat :=
    if !mxHasArea then none
    else (socBram4 p dw tout tin buf).map (· + 4 * aBr)
  let baseBudgetOk : Bool :=
    decide (100 * baseLut ≤ 85 * b.lut) &&
    decide (baseDsp ≤ b.dsp) &&
    (match baseBram4 with | none => true | some q => decide (q ≤ 4 * b.bram)) &&
    mxHasArea
  let baseLuteq4 : Option Nat :=
    if !mxHasArea then none
    else (luteq4 p dw tout tin buf).map (fun q =>
      q + 4 * aLut + 2 * aFf + 2086 * aDsp + 2344 * aBr)
  let mx512 : Bool := match mx with | some t => t.rdDw == 512 | none => false
  let ra : Area := rdArea256 r tout mx512
  if ra.isZero then
    { lut := baseLut, dsp := baseDsp, bram4 := baseBram4.map (fun q => (q : Int)),
      luteq4 := baseLuteq4, budgetOk := baseBudgetOk }
  else
    let totLut256 : Int := 256 * (baseLut : Int) + ra.lut
    let totDsp256 : Int := 256 * (baseDsp : Int) + ra.dsp
    let totBram256 : Option Int := baseBram4.map (fun q => 64 * (q : Int) + ra.bram)
    let rdBudgetOk : Bool :=
      baseBudgetOk &&
      decide (100 * totLut256 ≤ 85 * 256 * (b.lut : Int)) &&
      decide (totDsp256 ≤ 256 * (b.dsp : Int)) &&
      (match totBram256 with | none => true | some q => decide (q ≤ 256 * (b.bram : Int)))
    let totLuteq4 : Option Nat :=
      baseLuteq4.map (fun q => ((q : Int) + luteqDelta4 ra).toNat)
    { lut := totLut256 / 256, dsp := totDsp256 / 256,
      bram4 := totBram256.map (fun q => q / 64),
      luteq4 := totLuteq4, budgetOk := rdBudgetOk }

theorem mxSocRes_noMx_eq (b : Board) (p : Prec) (dw : Bool) (c : Cand) (r : Rd) :
    let res := mxSocRes b p dw c.1 c.2.1 (bufArg p c.2.2) none r
    res.budgetOk = fitsRd b p dw c r ∧ res.luteq4 = luteqRd p dw c r := by
  dsimp only [mxSocRes, fitsRd, luteqRd, fits, lutOk, dspOk, bramOk]
  by_cases hz : (rdArea256 r c.1 false).isZero = true
  · simp only [hz, ↓reduceIte, Option.bind_none, Option.isNone_none, Option.isSome_none,
      Bool.true_or, Nat.add_zero, Nat.mul_zero, Bool.not_true, Bool.false_eq_true, Bool.and_true]
    have h0 : luteqDelta4 (rdArea256 r c.1 false) = 0 := by
      unfold Area.isZero at hz
      simp only [Bool.and_eq_true, beq_iff_eq] at hz
      rcases hz with ⟨⟨⟨h1, h2⟩, h3⟩, h4⟩
      simp [luteqDelta4, h1, h2, h3, h4]
    cases socBram4 p dw c.1 c.2.1 (bufArg p c.2.2) <;>
    cases luteq4 p dw c.1 c.2.1 (bufArg p c.2.2) <;>
    simp [h0, Int.add_zero, Int.toNat_natCast, Bool.and_assoc]
  · simp only [hz, Bool.false_eq_true, ↓reduceIte, Option.bind_none, Option.isNone_none,
      Option.isSome_none, Bool.true_or, Nat.add_zero, Nat.mul_zero, Bool.not_true,
      Bool.and_true, Bool.false_or]
    cases socBram4 p dw c.1 c.2.1 (bufArg p c.2.2) <;>
    cases luteq4 p dw c.1 c.2.1 (bufArg p c.2.2) <;>
    simp [Bool.and_assoc]

/-! ## 4. Full-Network MX Cost Model (`mxLayerCost`, `seqView`, `cpuPrefill`, `mxNetCost`) -/

/-- Objective kind (`dse.OBJECTIVES`). -/
inductive ObjKind where
  | table
  | decode
  | request
  deriving DecidableEq, Repr, Inhabited

/-- A layer in an MX-capable network spec, retaining `onlyMx` (e.g., Qwen MX bias-add layers). -/
structure MxLayer where
  layer  : AnyLayer
  onlyMx : Bool := false
  deriving Repr, Inhabited

/-- `dse._rd_eval(rd, tier, tout)`: when MX uses 512-bit read port (`ACC_MX_RD512`) and GEMM
    weight intake is native (`gw = 0`), non-MX FP16 layers stay on the 256-bit HP0/1 path. -/
def rdEval (r : Rd) (tier : Option MxTier) : Rd :=
  match tier with
  | some t => if t.rdDw == 512 && r.gw == 0 then { r with bits := 256 } else r
  | none   => r

/-- Exact Lean 4 model of `_Evaluator._lc` / `_mx_layer_cost` for a single layer.
    `wfmt = some mf` means this layer's class uses MX format `mf`; `none` means non-MX (FP16/INT8). -/
def mxLayerCost (ml : MxLayer) (tout tin buf : Nat) (wfmt : Option MxFmt)
    (tier : Option MxTier) (r : Rd) : Nat :=
  let rEff := rdEval r tier
  if ml.onlyMx then
    match wfmt with
    | some _ => layerBestRd ml.layer tout tin buf rEff
    | none   => 0
  else
    match ml.layer, wfmt, tier with
    | .tf (.proj cin cout tok _), some mf, some tr =>
      mxProjCycles cin cout tok mf tr
    | l, _, _ =>
      layerBestRd l tout tin buf rEff

/-- Exact Lean 4 model of `dse.seq_view(model, T, ctx)` given `tableToken = tt`. -/
def seqViewLayer (tt T ctx : Nat) (ml : MxLayer) : MxLayer :=
  let l' : AnyLayer := match ml.layer with
    | .tf (.proj cin cout tok rm) =>
      let tok' := if 1 < tt && tok == 1 then 1 else T
      .tf (.proj cin cout tok' rm)
    | .tf (.ln tok ch) =>
      let tok' := if 1 < tt && tok == 1 then 1 else T
      .tf (.ln tok' ch)
    | .tf (.mvm _ wi wo f2w heads hd _ cph) =>
      .tf (.mvm ctx wi wo f2w heads hd T cph)
    | .tf (.softmax _ heads _) =>
      .tf (.softmax ctx heads T)
    | .tf (.elem cin h w op name) =>
      let h' := if 0 < tt && h == tt then T else h
      .tf (.elem cin h' w op name)
    | other => other
  { ml with layer := l' }

def seqView (tt T ctx : Nat) (ls : List MxLayer) : List MxLayer :=
  ls.map (seqViewLayer tt T ctx)

/-- Per-token and per-call firmware CPU operation counts for `cpu_prefill` (`models/nets/*.json`).
    Unit costs in 1/10 cycles (`CAL_CPU_UNIT * 10`):
    hmove=830, word=659, sfadd=1950, bias_ch=5210, write=330, wb=6160, elem_call=720, elem_grp=300. -/
structure CpuPrefillSpec where
  perTokHmove    : Nat := 0
  perTokWord     : Nat := 0
  perTokSfadd    : Nat := 0
  perTokBiasCh   : Nat := 0
  perTokElemCall : Nat := 0
  perTokElemGrp  : Nat := 0
  perCallWb      : Nat := 0
  perCallHmove   : Nat := 0
  padHeads       : Nat := 0
  deriving DecidableEq, Repr, Inhabited

def cpuPrefillCycles (spec : Option CpuPrefillSpec) (T tout : Nat) : Nat :=
  match spec with
  | none => 0
  | some s =>
    if T < 2 then 0
    else
      let perTok10 := s.perTokHmove * 830 + s.perTokWord * 659 + s.perTokSfadd * 1950 +
                      s.perTokBiasCh * 5210 + s.perTokElemCall * 720 + s.perTokElemGrp * 300
      let perCall10 := s.perCallWb * 6160 + s.perCallHmove * 830
      let pad10 := s.padHeads * T * (ceilDiv T tout * tout - T) * 330
      roundHE (T * perTok10 + perCall10 + pad10) 10

/-- Calibrated CPU overhead parameters (FP16 firmware vs MX firmware) for a model. -/
structure CpuModel where
  decodeFp16  : Nat := 0
  decodeMx    : Nat := 0
  prefillFp16 : Option CpuPrefillSpec := none
  prefillMx   : Option CpuPrefillSpec := none
  deriving DecidableEq, Repr, Inhabited

/-- Calibrated `cpu_per_token` & `cpu_prefill` constants from `models/nets/{vit_small,gpt2_small,qwen05b}.json`. -/
def cpuVitSmall : CpuModel := {}

def cpuGpt2Small : CpuModel := {
  decodeFp16  := 2449096
  decodeMx    := 2452416
  prefillFp16 := some { perTokHmove := 27648, perTokSfadd := 768, perTokBiasCh := 48,
                        perCallWb := 892, perCallHmove := 768 }
  prefillMx   := some { perTokHmove := 27648, perTokSfadd := 768, perTokElemCall := 48, perTokElemGrp := 5184,
                        perCallWb := 940, perCallHmove := 768 }
}

def cpuQwen05b : CpuModel := {
  decodeFp16  := 2659500
  decodeMx    := 2697446
  prefillFp16 := some { perTokHmove := 31616, perTokWord := 13184, perTokBiasCh := 24,
                        perCallWb := 2092, perCallHmove := 896, padHeads := 336 }
  prefillMx   := some { perTokHmove := 31616, perTokWord := 13184, perTokElemCall := 72, perTokElemGrp := 1728,
                        perCallWb := 2236, perCallHmove := 896, padHeads := 336 }
}

/-- Sum of layer latencies for one view (paired with per-layer `Option MxFmt` assignment). -/
def mxViewCost (ls : List (MxLayer × Option MxFmt)) (tout tin buf : Nat)
    (tier : Option MxTier) (r : Rd) : Nat :=
  ls.foldl (fun acc (ml, wf) => acc + mxLayerCost ml tout tin buf wf tier r) 0

/-- Full network objective breakdown (`_Evaluator.objective` in `dse.py`). -/
structure MxNetObj where
  tableAcc   : Nat
  tableCpu   : Nat
  table      : Nat
  decodeAcc  : Nat
  decodeCpu  : Nat
  decode     : Nat
  prefillAcc : Nat
  prefillCpu : Nat
  prefill    : Nat
  request    : Nat
  value      : Nat   -- objective value used by `_rd_pick` (`CPU_PREFILL_IN_OBJECTIVE` aware)
  deriving DecidableEq, Repr, Inhabited

/-- Exact Lean 4 model of `_Evaluator.objective` covering `table`, `decode`, and `request`
    objectives, with `cpuPrefillInObj := false` matching `dse.CPU_PREFILL_IN_OBJECTIVE = False`. -/
def mxNetCost (ls : List (MxLayer × Option MxFmt)) (tt : Nat) (objKind : ObjKind)
    (promptLen genLen : Nat) (cpu : CpuModel) (usesMx : Bool)
    (tout tin buf : Nat) (tier : Option MxTier) (r : Rd)
    (cpuPrefillInObj : Bool := false) : MxNetObj :=
  let tableAcc := mxViewCost ls tout tin buf tier r
  let pfSpec := if usesMx then cpu.prefillMx else cpu.prefillFp16
  let tableCpu := if tt > 0 then cpuPrefillCycles pfSpec tt tout else 0
  let tableTot := tableAcc + tableCpu
  if tt == 0 then
    { tableAcc := tableAcc, tableCpu := tableCpu, table := tableTot,
      decodeAcc := 0, decodeCpu := 0, decode := 0,
      prefillAcc := 0, prefillCpu := 0, prefill := 0, request := 0,
      value := if cpuPrefillInObj then tableTot else tableAcc }
  else
    let decCtx := match objKind with
      | .request => promptLen + genLen / 2
      | _        => tt
    let decLayers := ls.map (fun (ml, wf) => (seqViewLayer tt 1 decCtx ml, wf))
    let pfLayers  := ls.map (fun (ml, wf) => (seqViewLayer tt promptLen promptLen ml, wf))
    let decAcc := mxViewCost decLayers tout tin buf tier r
    let decCpu := if usesMx then cpu.decodeMx else cpu.decodeFp16
    let decTot := decAcc + decCpu
    let pfAcc  := mxViewCost pfLayers tout tin buf tier r
    let pfCpu  := cpuPrefillCycles pfSpec promptLen tout
    let pfTot  := pfAcc + pfCpu
    let reqTot := pfTot + genLen * decTot
    let val := match objKind with
      | .table   => if cpuPrefillInObj then tableTot else tableAcc
      | .decode  => decTot
      | .request => if cpuPrefillInObj then reqTot else pfAcc + genLen * decTot
    { tableAcc := tableAcc, tableCpu := tableCpu, table := tableTot,
      decodeAcc := decAcc, decodeCpu := decCpu, decode := decTot,
      prefillAcc := pfAcc, prefillCpu := pfCpu, prefill := pfTot,
      request := reqTot, value := val }

/-! ## 5. Level-A vs. Level-B Certification & Formal Tamper-Detection Theorems -/

/-- Precision candidate metadata for Level-A MX verification. -/
structure MxCandSpec where
  usesMx    : Bool
  fmtOk     : Bool
  mxFmts    : List MxFmt
  layerFmts : List (Option MxFmt)   -- same length as model layers
  deriving Repr, Inhabited

/-- Complete trusted problem specification for Level-A MX verification. -/
structure MxModelSpec where
  board      : Board
  prec       : Prec
  dw         : Bool
  mi         : MInfo
  layers     : List MxLayer
  tableToken : Nat
  objKind    : ObjKind
  promptLen  : Nat
  genLen     : Nat
  cpu        : CpuModel
  cands      : List MxCandSpec
  tiers      : List MxTier          -- indexed by W-row `tierIdx` (unpriced base tiers from `mxTiers`)
  deriving Repr, Inhabited

/-- One claimed candidate record in a DSE certificate (matches `X` line in `selection_table.txt`). -/
structure MxCertClaim where
  trec   : TRec
  sel    : Bool
  selAll : Bool
  deriving Repr, Inhabited

/-- Lean's authoritative Level-A recomputation of a single candidate record (zero trusted MX cost/area!). -/
def deriveMxRec (spec : MxModelSpec) (fitTouts : List Nat) (r : TRec) : TRec :=
  let cs := spec.cands.getD r.cand default
  let tierPricedOpt : Option MxTier :=
    r.tier.map (fun tid => mxTierPriced (spec.tiers.getD tid default) cs.mxFmts)
  let paired := spec.layers.zip (cs.layerFmts ++ List.replicate (spec.layers.length - cs.layerFmts.length) none)
  let obj := mxNetCost paired spec.tableToken spec.objKind spec.promptLen spec.genLen
               spec.cpu cs.usesMx r.tout r.tin r.buf tierPricedOpt r.rd false
  let res := mxSocRes spec.board spec.prec spec.dw r.tout r.tin (bufArg spec.prec r.buf) tierPricedOpt r.rd
  { idx        := r.idx
    tout       := r.tout
    tin        := r.tin
    buf        := r.buf
    cand       := r.cand
    tier       := r.tier
    usesMx     := cs.usesMx
    mxRd       := (tierPricedOpt.map (·.rdDw)).getD 256
    rd         := r.rd
    value      := obj.value
    luteq4     := res.luteq4
    budgetOk   := res.budgetOk
    overTier   := !(fitTouts.contains r.tout)
    calibrated := (tierPricedOpt.map (·.calibrated)).getD true
    fmtOk      := cs.fmtOk }

/-- Exact field-by-field agreement between a claimed record and Lean's recomputed record. -/
def claimMatches (mi : MInfo) (c : MxCertClaim) (d : TRec) : Bool :=
  (c.trec.value == d.value) &&
  (c.trec.luteq4 == d.luteq4) &&
  (c.trec.budgetOk == d.budgetOk) &&
  (c.trec.overTier == d.overTier) &&
  (c.trec.calibrated == d.calibrated) &&
  (c.trec.fmtOk == d.fmtOk) &&
  (c.trec.usesMx == d.usesMx) &&
  (c.trec.mxRd == d.mxRd) &&
  (c.sel == tLegal mi false d) &&
  (c.selAll == tLegal mi true d)

/-- **Upgraded Level-A (`cost-checked`) MX certificate checker**:
    Re-derives EVERY candidate's `mxNetCost` (value), `mxSocRes` (`luteq4`, `budgetOk`), flags,
    and legality from `spec`, rejects any discrepancy, and verifies `aBest` / `aAll` against
    `tableSelect` on Lean's re-derived records. -/
def checkLevelA (spec : MxModelSpec) (claims : List MxCertClaim) (aBest aAll : Option Nat) : Bool :=
  let fitTouts := (tiers (fun t => fits spec.board spec.prec spec.dw t t none)).1
  let derived := claims.map (fun c => deriveMxRec spec fitTouts c.trec)
  let allMatch := (claims.zip derived).all (fun (c, d) => claimMatches spec.mi c d)
  let selBest := (tableSelect spec.mi false derived).map (·.idx)
  let selAll  := (tableSelect spec.mi true derived).map (·.idx)
  allMatch && (selBest == aBest) && (selAll == aAll)

/-- Legacy Level-B (`trusted-cost`) record derivation (matches `DseCert.ownRec`):
    Trusts claimed `value`, `luteq4`, and `budgetOk` on MX records, and trusts `value` on all records
    when `objKind ≠ .table`. -/
def deriveLevelBRec (spec : MxModelSpec) (fitTouts : List Nat) (r : TRec) : TRec :=
  let cs := spec.cands.getD r.cand default
  let tierOpt := r.tier.map (fun tid => spec.tiers.getD tid default)
  let mx := r.tier.isSome
  let valModeled := spec.objKind == .table
  let nonMxVal :=
    let paired := spec.layers.zip (List.replicate spec.layers.length (none : Option MxFmt))
    (mxNetCost paired spec.tableToken .table spec.promptLen spec.genLen
      spec.cpu false r.tout r.tin r.buf none r.rd false).value
  let nonMxRes := mxSocRes spec.board spec.prec spec.dw r.tout r.tin (bufArg spec.prec r.buf) none r.rd
  { r with
    usesMx     := cs.usesMx
    mxRd       := (tierOpt.map (·.rdDw)).getD 256
    calibrated := (tierOpt.map (·.calibrated)).getD true
    fmtOk      := cs.fmtOk
    overTier   := !(fitTouts.contains r.tout)
    budgetOk   := if mx then r.budgetOk else nonMxRes.budgetOk
    luteq4     := if mx then r.luteq4 else nonMxRes.luteq4
    value      := if valModeled && !mx then nonMxVal else r.value }

/-- **Legacy Level-B (`trusted-cost`) certificate checker**:
    Only recomputes non-MX costs (when `objKind == .table`) and checks `tableSelect` over the
    supplied/partially-trusted table. -/
def checkLevelB (spec : MxModelSpec) (claims : List MxCertClaim) (aBest aAll : Option Nat) : Bool :=
  let fitTouts := (tiers (fun t => fits spec.board spec.prec spec.dw t t none)).1
  let own := claims.map (fun c => deriveLevelBRec spec fitTouts c.trec)
  let allMatch := (claims.zip own).all (fun (c, d) => claimMatches spec.mi c d)
  let selBest := (tableSelect spec.mi false own).map (·.idx)
  let selAll  := (tableSelect spec.mi true own).map (·.idx)
  allMatch && (selBest == aBest) && (selAll == aAll)

private theorem mem_zip_map {α β : Type} (f : α → β) :
    ∀ (l : List α) (a : α), a ∈ l → (a, f a) ∈ l.zip (l.map f)
  | [], _, h => by simp at h
  | x :: xs, a, h => by
    simp only [List.map_cons, List.zip_cons_cons, List.mem_cons] at h ⊢
    rcases h with rfl | h
    · exact Or.inl rfl
    · exact Or.inr (mem_zip_map f xs a h)

/-- **Theorem (`levelA_catches_tamper`)**:
    Upgraded Level-A verification rejects ANY certificate in which ANY candidate record's claimed
    MX cost (`value`), equivalent area (`luteq4`), or feasibility (`budgetOk`) differs from Lean's
    recomputed `mxNetCost` / `mxSocRes`. -/
theorem levelA_catches_tamper (spec : MxModelSpec) (claims : List MxCertClaim)
    (aBest aAll : Option Nat) (c : MxCertClaim) (hc : c ∈ claims)
    (htamper :
      let fitTouts := (tiers (fun t => fits spec.board spec.prec spec.dw t t none)).1
      let d := deriveMxRec spec fitTouts c.trec
      c.trec.value ≠ d.value ∨ c.trec.luteq4 ≠ d.luteq4 ∨ c.trec.budgetOk ≠ d.budgetOk) :
    checkLevelA spec claims aBest aAll = false := by
  unfold checkLevelA
  dsimp only
  let fitTouts := (tiers (fun t => fits spec.board spec.prec spec.dw t t none)).1
  let f : MxCertClaim → TRec := fun x => deriveMxRec spec fitTouts x.trec
  have hmem : (c, f c) ∈ claims.zip (claims.map f) := mem_zip_map f claims c hc
  have hcm : claimMatches spec.mi c (f c) = false := by
    unfold claimMatches
    dsimp only [f, fitTouts]
    rcases htamper with h | h | h
    · simp [beq_eq_false_iff_ne.mpr h]
    · simp [beq_eq_false_iff_ne.mpr h]
    · simp [beq_eq_false_iff_ne.mpr h]
  have hall : (claims.zip (claims.map f)).all (fun (x, d) => claimMatches spec.mi x d) = false := by
    rw [List.all_eq_false]
    exact ⟨(c, f c), hmem, by simpa using hcm⟩
  change ((claims.zip (claims.map f)).all (fun (x, d) => claimMatches spec.mi x d) && _ && _) = false
  rw [hall]
  rfl

/-- **Theorem (`levelA_selection_sound`)**:
    If `checkLevelA` passes and claims winner `idx`, then the winning record satisfies Aivado's
    exact two-stage optimality guarantees (within 3% of global optimum, narrowest legal read width,
    and lexicographic `(value, luteq4)` minimum at its width) with respect to Lean's TRUE
    recomputed `mxNetCost` and `mxSocRes`. -/
theorem levelA_selection_sound (spec : MxModelSpec) (claims : List MxCertClaim)
    (wIdx : Nat) (aAll : Option Nat) (hpass : checkLevelA spec claims (some wIdx) aAll = true) :
    let fitTouts := (tiers (fun t => fits spec.board spec.prec spec.dw t t none)).1
    let der := claims.map (fun c => deriveMxRec spec fitTouts c.trec)
    ∃ r ∈ der, r.idx = wIdx ∧ tLegal spec.mi false r = true ∧
      (∀ z ∈ der, tLegal spec.mi false z = true → r.value * mgDen ≤ z.value * (mgDen + mgNum)) ∧
      (∀ z ∈ der, tLegal spec.mi false z = true → z.rd.bits < r.rd.bits →
        ∃ y ∈ der, tLegal spec.mi false y = true ∧ y.value * (mgDen + mgNum) < z.value * mgDen) ∧
      (∀ z ∈ der, tLegal spec.mi false z = true → z.rd.bits = r.rd.bits →
        keyLt (z.value, z.luteq4) (r.value, r.luteq4) = false) := by
  unfold checkLevelA at hpass
  simp only [Bool.and_eq_true, beq_iff_eq] at hpass
  obtain ⟨⟨_, hsel⟩, _⟩ := hpass
  dsimp only
  let fitTouts := (tiers (fun t => fits spec.board spec.prec spec.dw t t none)).1
  let der := claims.map (fun c => deriveMxRec spec fitTouts c.trec)
  cases hts : tableSelect spec.mi false der with
  | none =>
    simp only [der, fitTouts] at hts
    rw [hts] at hsel; cases hsel
  | some r =>
    have hsel' : (tableSelect spec.mi false der).map (·.idx) = some wIdx := hsel
    rw [hts] at hsel'
    simp only [Option.map_some, Option.some.injEq] at hsel'
    obtain ⟨hmem, hleg, _, hwithin, hnarrow, hfirst⟩ := tableSelect_spec spec.mi false der r hts
    exact ⟨r, hmem, hsel', hleg, hwithin, hnarrow, hfirst⟩

/-- Helper: scaling all candidate values by a positive factor `k > 0` preserves `within`, `minVal`,
    `argminFirst`, and `tableSelect` (so Level-B cannot detect uniform cost-table inflation). -/
private theorem within_mul_pos {dn dd v top k : Nat} (hk : 0 < k) :
    within dn dd (k * v) (k * top) = within dn dd v top := by
  unfold within
  by_cases h : v * dd ≤ top * (dd + dn)
  · have h' : k * v * dd ≤ k * top * (dd + dn) := by
      rw [Nat.mul_assoc, Nat.mul_assoc]
      exact Nat.mul_le_mul_left k h
    simp [h, h']
  · have h' : ¬ (k * v * dd ≤ k * top * (dd + dn)) := by
      intro hle
      rw [Nat.mul_assoc, Nat.mul_assoc] at hle
      exact h (Nat.le_of_mul_le_mul_left hle hk)
    simp [h, h']

private theorem keyLt_scale {a1 b1 k : Nat} {a2 b2 : Option Nat} (hk : 0 < k) :
    keyLt (k * a1, a2) (k * b1, b2) = keyLt (a1, a2) (b1, b2) := by
  unfold keyLt
  have hlt : decide (k * a1 < k * b1) = decide (a1 < b1) := by
    by_cases h : a1 < b1
    · simp [h, Nat.mul_lt_mul_of_pos_left h hk]
    · have hn : ¬ (k * a1 < k * b1) := by
        intro h1; exact h (Nat.lt_of_mul_lt_mul_left h1)
      simp [h, hn]
  have heq : decide (k * a1 = k * b1) = decide (a1 = b1) := by
    by_cases h : a1 = b1
    · simp [h]
    · have hn : ¬ (k * a1 = k * b1) := by
        intro h1; exact h (Nat.eq_of_mul_eq_mul_left hk h1)
      simp [h, hn]
  rw [hlt, heq]

private theorem minVal_mul_pos {α : Type} (val : α → Nat) (k : Nat) :
    ∀ l : List α, minVal (fun x => k * val x) l = (minVal val l).map (fun m => k * m)
  | [] => rfl
  | x :: xs => by
    simp only [minVal, minVal_mul_pos val k xs]
    cases minVal val xs with
    | none => rfl
    | some m =>
      simp only [Option.map_some, Option.some.injEq]
      by_cases h : val x ≤ m
      · have h' : k * val x ≤ k * m := Nat.mul_le_mul_left k h
        rw [Nat.min_eq_left h, Nat.min_eq_left h']
      · have h' : k * m ≤ k * val x := Nat.mul_le_mul_left k (Nat.le_of_not_ge h)
        rw [Nat.min_eq_right (Nat.le_of_not_ge h), Nat.min_eq_right h']

private theorem argminFirst_scale {α : Type} (val : α → Nat) (tb : α → Option Nat) {k : Nat} (hk : 0 < k) :
    ∀ l : List α, argminFirst (fun r => (k * val r, tb r)) l = argminFirst (fun r => (val r, tb r)) l
  | [] => rfl
  | x :: xs => by
    simp only [argminFirst, argminFirst_scale val tb hk xs]
    cases argminFirst (fun r => (val r, tb r)) xs with
    | none => rfl
    | some y => simp only [keyLt_scale hk]

private theorem pick_scale {α : Type} (dn dd : Nat) (ws : List Nat) (wid val : α → Nat)
    (tb : α → Option Nat) (rs : List α) {k : Nat} (hk : 0 < k) :
    pick dn dd ws wid (fun r => k * val r) tb rs = pick dn dd ws wid val tb rs := by
  have hbest : ∀ w, bestIn wid (fun r => k * val r) tb rs w = bestIn wid val tb rs w := by
    intro w; unfold bestIn; exact argminFirst_scale val tb hk _
  have hscan : ∀ top ws', scan dn dd wid (fun r => k * val r) tb rs (k * top) ws' =
      scan dn dd wid val tb rs top ws' := by
    intro top ws'
    induction ws' with
    | nil => rfl
    | cons w ws ih =>
      simp only [scan, hbest w]
      cases bestIn wid val tb rs w with
      | none => exact ih
      | some r => simp only [within_mul_pos hk, ih]
  unfold pick
  rw [minVal_mul_pos val k rs]
  cases minVal val rs with
  | none => rfl
  | some top => exact hscan top ws

/-- Uniformly scale every claimed cost value by `k` (tampered table). -/
def scaleClaims (k : Nat) (claims : List MxCertClaim) : List MxCertClaim :=
  claims.map (fun c => { c with trec := { c.trec with value := k * c.trec.value } })

/-- **Theorem (`levelB_blind_to_uniform_mx_scale`)**:
    On any request-objective model (like Qwen2.5-0.5B) — or any table where all records use MX —
    if a valid certificate passes `checkLevelB`, then uniformly inflating EVERY claimed cost by
    any factor `k > 1` STILL passes `checkLevelB` (`true`), whereas `checkLevelA` REJECTS it
    (`false`) whenever any record has positive recomputed cost! -/
theorem levelB_blind_to_uniform_mx_scale (spec : MxModelSpec) (claims : List MxCertClaim)
    (aBest aAll : Option Nat) (k : Nat) (hk : 1 < k)
    (hreq : spec.objKind ≠ .table)
    (hB : checkLevelB spec claims aBest aAll = true)
    (hA : checkLevelA spec claims aBest aAll = true)
    (c : MxCertClaim) (hc : c ∈ claims) (hpos : 0 < c.trec.value) :
    checkLevelB spec (scaleClaims k claims) aBest aAll = true ∧
    checkLevelA spec (scaleClaims k claims) aBest aAll = false := by
  have hk0 : 0 < k := by omega
  have hobj : (spec.objKind == .table) = false := beq_eq_false_iff_ne.mpr hreq
  constructor
  · -- Level-B still returns true on the k-scaled tampered table!
    unfold checkLevelB at hB ⊢
    simp only [Bool.and_eq_true, beq_iff_eq] at hB ⊢
    obtain ⟨⟨hall, hsb⟩, hsa⟩ := hB
    let fitTouts := (tiers (fun t => fits spec.board spec.prec spec.dw t t none)).1
    let scTrec : TRec → TRec := fun r => { r with value := k * r.value }
    have hcomm : ∀ r : TRec,
        deriveLevelBRec spec fitTouts (scTrec r) = scTrec (deriveLevelBRec spec fitTouts r) := by
      intro r
      simp only [deriveLevelBRec, scTrec, hobj, Bool.false_and, Bool.false_eq_true, ↓reduceIte]
    have hown : (scaleClaims k claims).map (fun x => deriveLevelBRec spec fitTouts x.trec) =
        (claims.map (fun x => deriveLevelBRec spec fitTouts x.trec)).map scTrec := by
      simp only [scaleClaims, List.map_map]
      apply List.map_congr_left
      intro x _
      exact hcomm x.trec
    have htleg : ∀ all (r : TRec), tLegal spec.mi all (scTrec r) = tLegal spec.mi all r := by
      intro all r; rfl
    have hsel_eq : ∀ all,
        (tableSelect spec.mi all ((claims.map (fun x => deriveLevelBRec spec fitTouts x.trec)).map scTrec)).map (·.idx) =
        (tableSelect spec.mi all (claims.map (fun x => deriveLevelBRec spec fitTouts x.trec))).map (·.idx) := by
      intro all
      unfold tableSelect
      rw [List.filter_map]
      have hf : (tLegal spec.mi all ∘ scTrec) = tLegal spec.mi all := by funext r; exact htleg all r
      rw [hf]
      rw [pick_map mgNum mgDen platWidths scTrec (fun r : TRec => r.rd.bits) (fun r : TRec => k * r.value)
            (fun r : TRec => r.luteq4) (fun r : TRec => r.rd.bits) (fun r : TRec => r.value) (fun r : TRec => r.luteq4)
            (fun _ => rfl) (fun _ => rfl) (fun _ => rfl)]
      rw [pick_scale mgNum mgDen platWidths (fun r : TRec => r.rd.bits) (fun r : TRec => r.value)
            (fun r : TRec => r.luteq4) _ hk0]
      cases pick mgNum mgDen platWidths (fun r : TRec => r.rd.bits) (fun r : TRec => r.value) (fun r : TRec => r.luteq4)
            ((claims.map (fun x => deriveLevelBRec spec fitTouts x.trec)).filter (tLegal spec.mi all)) <;> rfl
    have hzip : ∀ (l1 : List MxCertClaim) (l2 : List TRec),
        (l1.map (fun x => { x with trec := scTrec x.trec })).zip (l2.map scTrec) =
        (l1.zip l2).map (fun (x, d) => ({ x with trec := scTrec x.trec }, scTrec d)) := by
      intro l1
      induction l1 with
      | nil => intro l2; cases l2 <;> rfl
      | cons hd1 tl1 ih =>
        intro l2
        cases l2 with
        | nil => rfl
        | cons hd2 tl2 => simp only [List.map_cons, List.zip_cons_cons, ih]
    have hall' : ((scaleClaims k claims).zip ((scaleClaims k claims).map (fun x => deriveLevelBRec spec fitTouts x.trec))).all
        (fun (x, d) => claimMatches spec.mi x d) = true := by
      rw [List.all_eq_true] at hall ⊢
      intro p hp
      rw [hown] at hp
      have hsc : scaleClaims k claims = claims.map (fun x => { x with trec := scTrec x.trec }) := rfl
      rw [hsc, hzip, List.mem_map] at hp
      obtain ⟨⟨x, d⟩, hmem, rfl⟩ := hp
      have hx := hall (x, d) hmem
      unfold claimMatches at hx ⊢
      simp only [scTrec, htleg, Bool.and_eq_true, beq_iff_eq] at hx ⊢
      rcases hx with ⟨⟨⟨⟨⟨⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩, h6⟩, h7⟩, h8⟩, h9⟩, h10⟩
      refine ⟨⟨⟨⟨⟨⟨⟨⟨⟨?_, h2⟩, h3⟩, h4⟩, h5⟩, h6⟩, h7⟩, h8⟩, h9⟩, h10⟩
      rw [h1]
    refine ⟨⟨hall', ?_⟩, ?_⟩
    · change (tableSelect spec.mi false ((scaleClaims k claims).map (fun x => deriveLevelBRec spec fitTouts x.trec))).map (·.idx) = aBest
      rw [hown, hsel_eq false]; exact hsb
    · change (tableSelect spec.mi true ((scaleClaims k claims).map (fun x => deriveLevelBRec spec fitTouts x.trec))).map (·.idx) = aAll
      rw [hown, hsel_eq true]; exact hsa
  · -- Level-A catches the tamper!
    let fitTouts := (tiers (fun t => fits spec.board spec.prec spec.dw t t none)).1
    have hmatch : c.trec.value = (deriveMxRec spec fitTouts c.trec).value := by
      unfold checkLevelA at hA
      simp only [Bool.and_eq_true] at hA
      have hall := List.all_eq_true.mp hA.1.1 (c, deriveMxRec spec fitTouts c.trec)
        (mem_zip_map (fun x : MxCertClaim => deriveMxRec spec fitTouts x.trec) claims c hc)
      unfold claimMatches at hall
      simp only [Bool.and_eq_true, beq_iff_eq] at hall
      exact hall.1.1.1.1.1.1.1.1.1
    let c' : MxCertClaim := { c with trec := { c.trec with value := k * c.trec.value } }
    have hc' : c' ∈ scaleClaims k claims := List.mem_map_of_mem hc
    have hder : deriveMxRec spec fitTouts c'.trec = deriveMxRec spec fitTouts c.trec := rfl
    apply levelA_catches_tamper spec (scaleClaims k claims) aBest aAll c' hc'
    left
    dsimp only [c']
    change k * c.trec.value ≠ (deriveMxRec spec fitTouts c'.trec).value
    rw [hder, ← hmatch]
    have hlt : c.trec.value < k * c.trec.value := by
      have : 1 * c.trec.value < k * c.trec.value := Nat.mul_lt_mul_of_pos_right hk hpos
      omega
    omega

end DseMxCost
end Aivado
