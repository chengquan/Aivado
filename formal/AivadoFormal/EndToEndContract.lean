import AivadoFormal.Premises
import AivadoFormal.PremiseSound
import AivadoFormal.DseBnb
import AivadoFormal.RegionBnb
import AivadoFormal.DseMxCost
import AivadoFormal.RuntimeGuardBridge

/-!
# EndToEndContract — Top-Level Conditional End-to-End Composition Theorem for Aivado

This module formally composes all verified layers of the Aivado accelerator generator inside
Lean 4.36.0 and cleanly partitions EVERY hypothesis of the end-to-end guarantee into three
explicitly typed buckets:

1. **`ProvedEvidence` (`ProvedHypotheses`)**: kernel-checked Lean 4 proofs and verified
   certificates:
   - (i) `Aivado.Premise.registry_sound` (all 41 guarded operator theorems via `RegistryOK`)
     together with Lean's authoritative static checker `Premise.admissibleB = true`;
   - (ii) analytical DSE certificate acceptance: either single-engine `DseBnb.check = true`
     (plus optional warm reuse `DseBnb.checkW = true`) or multi-engine region B&B
     `RegionBnb.verifyRegion = true` (plus optional warm reuse `RegionBnb.verifyRegionWarm = true`);
   - (iii) Level-A MX cost/area recomputation (`DseMxCost.checkLevelA = true`, zero trusted MX
     cost or area tables);
   - (iv) verbatim Yosys 0.71+243 BTOR2 and C `BitVec 32` runtime-guard bridges
     (`mx_fsm` 256b/512b, `gemm_shell` 2-stage, `yacc_mmap`, `convAcc32`, `dwLineStride` from
     `AivadoFormal.RuntimeGuardBridge`);
   - (v) the 77 finite formal RTL proof witnesses (`45` SymbiYosys + Bitwuzla k-induction proofs
     of `axi_width_resizer.v` + `24` BTOR2→Lean proofs of `axi_4k_splitter` + `8` BTOR2→Lean
     proofs of `common_core_mac_int8`) over their exact finite configuration sets.

2. **`TestedEvidence` (`TestedHypotheses`)**: empirically validated (explicitly NOT Lean-proved)
   assumptions:
   - (i) Python parameter-extraction equivalence (`extractedEnvs = rtlElabEnvs`), differentially
     checked across 21,950 evaluations (`check_extract_diff.py` + `premeval`, 0 mismatches);
   - (ii) multi-size Verilator co-simulation consistency for FP16, MXINT8, and auxiliary
     datapaths outside Layer 3's 77 formally proved RTL blocks (`498 / 498` passing jobs);
   - (iii) negative-control refusal suites and 25-monitor cycle-accurate co-simulation coverage
     for the remaining unbridged hand-written runtime guards.

3. **`TcbAssumptions` (`TcbHypotheses`)**: the minimal Trusted Computing Base:
   - (i) Lean 4.36.0 kernel soundness (and SMT/k-induction engine soundness for SBY+Bitwuzla);
   - (ii) Yosys 0.71+243 / BTOR2 netlist extraction faithfulness (Verilog → BTOR2 semantics);
   - (iii) Vivado / Design Compiler synthesis and place-and-route elaboration faithfulness;
   - (iv) calibrated board clock, DDR bandwidth, timing closure, and resource-area physics.

## Top-Level Compositional Theorems (Zero `sorry`, Standard Axioms Only)

- `aivado_single_engine_e2e_contract`: Composes `DseBnb.bnb_eq_exhaustive` (plus `warm_eq_exhaustive`
  and `warm_reset`), `Premise.registry_sound`, `Premise.admissibleB_sound`, `DseMxCost` Level-A
  soundness & tamper rejection, all 6 `RuntimeGuardBridge` end-to-end theorems, the 77 finite RTL
  proof witnesses, `TestedEvidence`, and `TcbAssumptions`.
- `aivado_region_e2e_contract`: Same end-to-end composition for large multi-engine Cartesian
  spaces using `RegionBnb.verifyRegion_eq_exhaustive`, `RegionBnb.verifyRegionWarm_eq_exhaustive`,
  and `RegionBnb.verifyRegionWarm_reset`.
- `aivado_fail_closed_authority`: Proves that when fail-closed strict-assurance (`dsecert` /
  `dsebnb` / `verifyRegion` / `checkLevelA`) and Lean-only premise gating (`premeval`) are enabled,
  ANY disagreement between an untrusted DSE search or Python evaluator and Lean's authoritative
  predicates/costs causes generation refusal (cannot silently propagate under
  `TestedEvidence.paramExtractionMatches`).
-/

namespace Aivado
namespace EndToEndContract

open Aivado.Dse Aivado.DseRd Aivado.Premise Aivado.RuntimeGuardBridge

/-! ## Section 1: Pure Type-Level Helpers and Exact 77-Config Formal RTL Inventory -/

/-- Pure type-level extraction of a kernel-checked theorem's `Prop` statement (definitionally equal
    to the theorem's type; introduces zero axioms and zero metaprogramming). -/
abbrev StatementOf {P : Prop} (_ : P) : Prop := P

/-- Configuration tuple for the 45 SymbiYosys + Bitwuzla k-induction proofs of `axi_width_resizer.v`. -/
structure SbyResizerCfg where
  sDw      : Nat
  mDw      : Nat
  rdPipe   : Nat
  upRdPipe : Nat
  deriving DecidableEq, Repr, Inhabited

/-- Exact finite set of all 45 formally proved parameterizations of `axi_width_resizer.v`:
    5 pass-through (`sDw = mDw`), 20 up-sizing (`sDw < mDw`, `upRdPipe ∈ {0, 1}`), and
    20 down-sizing (`sDw > mDw`, `rdPipe ∈ {0, 1}`) over `{32, 64, 128, 256, 512}`. -/
def sbyResizerConfigs : List SbyResizerCfg :=
  let widths := [32, 64, 128, 256, 512]
  widths.flatMap fun s =>
    widths.flatMap fun m =>
      if s == m then [⟨s, m, 0, 0⟩]
      else if s < m then [⟨s, m, 0, 0⟩, ⟨s, m, 0, 1⟩]
      else [⟨s, m, 0, 0⟩, ⟨s, m, 1, 0⟩]

/-- Variant of the 4-KB AXI read-burst splitter proved via Yosys BTOR2→Lean refinement. -/
inductive Split4kVariant where
  | single    -- `Split4kS_DW*`
  | multi     -- `Split4kM_DW*`
  | multiOut  -- `Split4kMo_DW*`
  deriving DecidableEq, Repr, Inhabited

/-- Configuration tuple for the 24 Yosys BTOR2→Lean proofs of `axi_4k_splitter`. -/
structure BtorSplit4kCfg where
  variant : Split4kVariant
  dw      : Nat
  deriving DecidableEq, Repr, Inhabited

/-- Exact finite set of all 24 BTOR2→Lean `axi_4k_splitter` proofs (`3 variants × 8 widths`). -/
def btorSplit4kConfigs : List BtorSplit4kCfg :=
  [Split4kVariant.single, .multi, .multiOut].flatMap fun v =>
    [8, 16, 32, 64, 128, 256, 512, 1024].map fun dw => ⟨v, dw⟩

/-- Configuration tuple for the 8 Yosys BTOR2→Lean proofs of `common_core_mac_int8`. -/
structure BtorMac8Cfg where
  tin  : Nat
  wtDw : Nat
  deriving DecidableEq, Repr, Inhabited

/-- Exact finite set of all 8 BTOR2→Lean `common_core_mac_int8` proofs (`4 TIN × 2 WT_DW`). -/
def btorMac8Configs : List BtorMac8Cfg :=
  [8, 16, 32, 64].flatMap fun tin =>
    [4, 8].map fun wt => ⟨tin, wt⟩

theorem sbyResizerConfigs_len : sbyResizerConfigs.length = 45 := rfl
theorem btorSplit4kConfigs_len : btorSplit4kConfigs.length = 24 := rfl
theorem btorMac8Configs_len : btorMac8Configs.length = 8 := rfl

/-- Exact inventory count of Layer 3 finite formal RTL proofs: `45 + 24 + 8 = 77`. -/
theorem finite_rtl_proof_inventory_count :
    sbyResizerConfigs.length + btorSplit4kConfigs.length + btorMac8Configs.length = 77 := rfl

/-- Explicit proof witnesses over the exact 77 finite formal RTL proof configurations
    (`45` SymbiYosys resizer + `24` BTOR2→Lean splitter + `8` BTOR2→Lean MAC). -/
structure FiniteRtlProofWitnesses
    (resizerSpec : SbyResizerCfg → Prop)
    (split4kSpec : BtorSplit4kCfg → Prop)
    (mac8Spec    : BtorMac8Cfg → Prop) : Prop where
  resizer45 : ∀ cfg ∈ sbyResizerConfigs, resizerSpec cfg
  split4k24 : ∀ cfg ∈ btorSplit4kConfigs, split4kSpec cfg
  mac8_8    : ∀ cfg ∈ btorMac8Configs, mac8Spec cfg


/-! ## Section 2: Level-A MX Cost, Runtime-Guard Bridges, and DSE Certificate Modes -/

/-- Certified Level-A MX cost recomputation bundle (`AivadoFormal.DseMxCost`). -/
structure LevelAMxCertificate where
  spec   : DseMxCost.MxModelSpec
  claims : List DseMxCost.MxCertClaim
  wIdx   : Nat
  aAll   : Option Nat
  deriving Repr, Inhabited

/-- End-to-end Level-A MX certification guarantee discharged from `DseMxCost.checkLevelA = true`:
    (1) exact 2-stage optimality wrt Lean's recomputed `mxNetCost` / `mxSocRes`, and
    (2) guaranteed tamper rejection if any candidate's cost, `luteq4`, or `budgetOk` is altered. -/
structure LevelAMxGuarantee (mc : LevelAMxCertificate) : Prop where
  selectionOptimal :
    let fitTouts := (Dse.tiers (fun t => Dse.fits mc.spec.board mc.spec.prec mc.spec.dw t t none)).1
    let der := mc.claims.map (fun c => DseMxCost.deriveMxRec mc.spec fitTouts c.trec)
    ∃ r ∈ der, r.idx = mc.wIdx ∧ DseRd.tLegal mc.spec.mi false r = true ∧
      (∀ z ∈ der, DseRd.tLegal mc.spec.mi false z = true →
        r.value * DseRd.mgDen ≤ z.value * (DseRd.mgDen + DseRd.mgNum)) ∧
      (∀ z ∈ der, DseRd.tLegal mc.spec.mi false z = true → z.rd.bits < r.rd.bits →
        ∃ y ∈ der, DseRd.tLegal mc.spec.mi false y = true ∧
          y.value * (DseRd.mgDen + DseRd.mgNum) < z.value * DseRd.mgDen) ∧
      (∀ z ∈ der, DseRd.tLegal mc.spec.mi false z = true → z.rd.bits = r.rd.bits →
        Dse.keyLt (z.value, z.luteq4) (r.value, r.luteq4) = false)
  tamperRejected :
    ∀ (claims' : List DseMxCost.MxCertClaim) (aBest' aAll' : Option Nat) (c : DseMxCost.MxCertClaim),
      c ∈ claims' →
      (let fitTouts := (Dse.tiers (fun t => Dse.fits mc.spec.board mc.spec.prec mc.spec.dw t t none)).1
       let d := DseMxCost.deriveMxRec mc.spec fitTouts c.trec
       c.trec.value ≠ d.value ∨ c.trec.luteq4 ≠ d.luteq4 ∨ c.trec.budgetOk ≠ d.budgetOk) →
      DseMxCost.checkLevelA mc.spec claims' aBest' aAll' = false

/-- Concrete bit-vector register inputs for all 6 formally bridged Aivado runtime guards
    (`AivadoFormal.RuntimeGuardBridge`). -/
structure RuntimeGuardInputs where
  -- 1A. `mx_fsm.v` (`RD_DW = 512, KMAX_LOG2 = 13`, verbatim Yosys 0.71+243 BTOR2 extract)
  mx512K     : BitVec 32
  mx512N     : BitVec 32
  mx512Addr  : MxAddrRegs
  mx512Fmt   : BitVec 1
  mx512ErrQ  : BitVec 1
  mx512GoSrQ : BitVec 2
  -- 1B. `mx_fsm.v` (`RD_DW = 256, KMAX_LOG2 = 13`, verbatim Yosys 0.71+243 BTOR2 extract)
  mx256K     : BitVec 32
  mx256N     : BitVec 32
  mx256Addr  : MxAddrRegs
  mx256ErrQ  : BitVec 1
  mx256GoSrQ : BitVec 2
  -- 2. `gemm_shell.v` + `gemm_csr.v` (2-stage pipelined Yosys 0.71+243 BTOR2 extract)
  gemmHeads  : BitVec 8
  gemmApwM1  : BitVec 8
  gemmM      : BitVec 16
  gemmK      : BitVec 16
  gemmN      : BitVec 16
  gemmBiasEn : BitVec 1
  -- 3A. Linux kernel driver `aivado_operator.c:61` (`yacc_mmap`)
  mmapLen    : BitVec 32
  -- 3B-1. `conv.acc32` pure-`uint32_t` factored runtime guard
  convTin    : BitVec 32
  convCin    : BitVec 32
  convKy     : BitVec 32
  convKx     : BitVec 32
  convLayer  : Dse.Layer
  -- 3B-2. `dw.line_stride` baremetal firmware + `dw_engine.v` guard
  dwWin      : BitVec 32
  dwDwb      : BitVec 32

/-- Concrete bit-vector acceptance hypotheses for all 6 bridged runtime guards. -/
structure BridgedRuntimeGuardsAccepted (rt : RuntimeGuardInputs) : Prop where
  mx512Accepted :
    BitVec.extractLsb' 0 1
      (mxFsmYosysStep512
        rt.mx512K rt.mx512N rt.mx512Addr.act_base rt.mx512Addr.wt_base rt.mx512Addr.out_base
        rt.mx512Addr.act_gstride rt.mx512Addr.act_tstride rt.mx512Addr.out_gstride rt.mx512Addr.out_tstride
        rt.mx512Fmt 1#1 1#1 0#1 rt.mx512ErrQ 0#1 rt.mx512GoSrQ).go_sr_next = 1#1
  mx256Accepted :
    BitVec.extractLsb' 0 1
      (mxFsmYosysStep256
        rt.mx256K rt.mx256N rt.mx256Addr.act_base rt.mx256Addr.wt_base rt.mx256Addr.out_base
        rt.mx256Addr.act_gstride rt.mx256Addr.act_tstride rt.mx256Addr.out_gstride rt.mx256Addr.out_tstride
        1#1 1#1 0#1 rt.mx256ErrQ 0#1 rt.mx256GoSrQ).go_sr_next = 1#1
  gemmAccepted :
    gemmYosysSettledStartOk
      rt.gemmHeads rt.gemmApwM1 rt.gemmM rt.gemmK rt.gemmN rt.gemmBiasEn = 1#1
  yaccMmapAccepted :
    yaccMmapDmaGuard rt.mmapLen = true
  convKindOk :
    (rt.convLayer.dep.kind == .conv || rt.convLayer.dep.kind == .convres || rt.convLayer.dep.kind == .fc) = true
  convCinMatch : rt.convLayer.dep.cin = rt.convCin.toNat
  convKyMatch  : rt.convLayer.dep.kyE = rt.convKy.toNat
  convKxMatch  : rt.convLayer.dep.kxE = rt.convKx.toNat
  convAcc32Accepted :
    convAcc32GuardSafe rt.convTin rt.convCin rt.convKy rt.convKx = true
  dwWinBound : rt.dwWin.toNat ≤ 128
  dwDwbValid : rt.dwDwb.toNat = 16 ∨ rt.dwDwb.toNat = 32

/-- End-to-end semantic guarantees deduced from `BridgedRuntimeGuardsAccepted` via
    `AivadoFormal.RuntimeGuardBridge`. -/
structure BridgedRuntimeGuardsSound (rt : RuntimeGuardInputs) : Prop where
  mx512Sound :
    let env := mxEnvOfRegs 13 true rt.mx512K rt.mx512N rt.mx512Addr
    pMxShape.eval env = true ∧
    pMxAlign.eval env = true ∧
    (3 ≤ 1 + rt.mx512K.toNat / 32) ∧
    (∀ f i r, ∀ p ∈ MxRd.bursts true 0 f (rt.mx512Addr.act_base.toNat + i * rt.mx512Addr.act_tstride.toNat) r,
      MxRd.samePage p) ∧
    (∀ j len, len + 1 ≤ 64 - (rt.mx512Addr.wt_base.toNat + 64 * j) % 4096 / 64 →
      (rt.mx512Addr.wt_base.toNat + 64 * j) % 4096 + 64 * (len + 1) ≤ 4096)
  mx256Sound :
    let env := mxEnvOfRegs 13 false rt.mx256K rt.mx256N rt.mx256Addr
    pMxShape.eval env = true ∧
    pMxAlign.eval env = true ∧
    (3 ≤ 1 + rt.mx256K.toNat / 32) ∧
    (∀ f i r, ∀ p ∈ MxRd.bursts true 0 f (rt.mx256Addr.wt_base.toNat + i * rt.mx256Addr.act_tstride.toNat) r,
      MxRd.samePage p)
  gemmSound :
    let c : GemmSched.Cfg :=
      ⟨16, (rt.gemmApwM1.toNat + 1) * rt.gemmM.toNat, Dse.ceilDiv rt.gemmK.toNat 16, Dse.ceilDiv rt.gemmN.toNat 16⟩
    c.Ok ∧
    (∀ s, GemmSched.WInv c s → s.addr % 512 = s.addr ∧ s.addr < 512) ∧
    (∀ s, GemmSched.DInv c s → GemmSched.datAddr c s < 4096)
  yaccMmapSound :
    let dmaPhys : BitVec 32 := BitVec.ofNat 32 0x84000000
    let dmaEnd  : BitVec 32 := BitVec.ofNat 32 0x84400000
    dmaPhys.toNat + rt.mmapLen.toNat ≤ dmaEnd.toNat ∧
    (dmaPhys + rt.mmapLen).toNat = dmaPhys.toNat + rt.mmapLen.toNat
  convAcc32PremOk : Dse.premOk rt.convLayer rt.convTin.toNat = true
  dwLineStrideSound :
    pDwStride.eval (dwEnvOfU32 rt.dwWin rt.dwDwb) = true ∧
    ∀ base r k,
      DwFetch.mergedAddr base (rt.dwWin * rt.dwDwb).toNat rt.dwDwb.toNat r k =
        DwFetch.pixAddr base (rt.dwWin * rt.dwDwb).toNat rt.dwDwb.toNat rt.dwWin.toNat r k

/-- Single-engine B&B certificate mode (`DseBnb.check` cold or `DseBnb.checkW` warm). -/
inductive SingleCertSpec (I : DseBnb.Inst) (rank : List Nat) (T : DseBnb.Tree) (ri mi : Nat) where
  | cold
  | warm (allow : Bool) (I0 : DseBnb.Inst) (rank0 : List Nat) (T0 : DseBnb.Tree) (ri0 mi0 : Nat)

def SingleCertSpec.verified {I : DseBnb.Inst} {rank : List Nat} {T : DseBnb.Tree} {ri mi : Nat} :
    SingleCertSpec I rank T ri mi → Prop
  | .cold =>
      DseBnb.check I rank T ri mi = true
  | .warm allow I0 rank0 T0 ri0 mi0 =>
      DseBnb.check I0 rank0 T0 ri0 mi0 = true ∧
      DseBnb.SameCost I0 I ∧
      DseBnb.checkW allow I0 T0 I rank T ri mi = true

/-- Multi-engine region B&B certificate mode (`RegionBnb.verifyRegion` cold or
    `RegionBnb.verifyRegionWarm` warm). -/
inductive RegionCertSpec (I : RegionBnb.SocInst) (ranks : List (List Nat))
    (T : RegionBnb.RTree) (rPt mPt : RegionBnb.IdxPt) where
  | cold
  | warm (allow : Bool) (I0 : RegionBnb.SocInst) (ranks0 : List (List Nat))
      (T0 : RegionBnb.RTree) (rPt0 mPt0 : RegionBnb.IdxPt)

def RegionCertSpec.verified {I : RegionBnb.SocInst} {ranks : List (List Nat)}
    {T : RegionBnb.RTree} {rPt mPt : RegionBnb.IdxPt} :
    RegionCertSpec I ranks T rPt mPt → Prop
  | .cold =>
      RegionBnb.verifyRegion I ranks T rPt mPt = true
  | .warm allow I0 ranks0 T0 rPt0 mPt0 =>
      RegionBnb.verifyRegion I0 ranks0 T0 rPt0 mPt0 = true ∧
      RegionBnb.SameCost I0 I ∧
      RegionBnb.verifyRegionWarm allow I0 T0 I ranks T rPt mPt = true

/-- Unified DSE certificate layer selector (single-engine `DseBnb` or multi-engine `RegionBnb`). -/
inductive DseLayerSpec where
  | single (I : DseBnb.Inst) (rank : List Nat) (T : DseBnb.Tree) (ri mi : Nat)
      (mode : SingleCertSpec I rank T ri mi)
  | region (I : RegionBnb.SocInst) (ranks : List (List Nat)) (T : RegionBnb.RTree)
      (rPt mPt : RegionBnb.IdxPt)
      (mode : RegionCertSpec I ranks T rPt mPt)

def DseLayerSpec.verified : DseLayerSpec → Prop
  | .single _ _ _ _ _ mode => mode.verified
  | .region _ _ _ _ _ mode => mode.verified


/-! ## Section 3: Explicit Three-Bucket Assumption Partition (Proved / Tested / TCB) -/

/-- Empirical audit metadata constants matching the Aivado TCAD verification logs. -/
def paramDiffCheckCount : Nat := 21950
def cosimJobsPassed     : Nat := 498
def cosimJobsTotal      : Nat := 498
def cosimMonitorCount   : Nat := 25

/-- **Bucket 1 (`ProvedEvidence` / `ProvedHypotheses`)**:
    Holds exclusively Lean-proved theorems and kernel-checked certificate acceptances:
    (i) `Aivado.Premise.registry_sound` (all 41 guarded operator theorems via `RegistryOK`) +
        Lean `premeval` acceptance (`Premise.admissibleB = true`),
    (ii) `DseBnb.check = true` / `checkW = true` or `RegionBnb.verifyRegion = true` /
         `verifyRegionWarm = true`,
    (iii) Level-A MX cost recomputation (`DseMxCost.checkLevelA = true`),
    (iv) Yosys-extracted & C `BitVec 32` runtime-guard acceptances (`RuntimeGuardBridge`), and
    (v) the 77 finite formal RTL proof witnesses (`45` SymbiYosys resizer + `32` BTOR2→Lean). -/
structure ProvedEvidence
    (dse : DseLayerSpec)
    (extractedEnvs : List (String × Premise.Env))
    (mxCert : Option LevelAMxCertificate)
    (rt : RuntimeGuardInputs)
    (resizerSpec : SbyResizerCfg → Prop)
    (split4kSpec : BtorSplit4kCfg → Prop)
    (mac8Spec    : BtorMac8Cfg → Prop) : Prop where
  registrySound         : StatementOf Aivado.Premise.registry_sound := Aivado.Premise.registry_sound
  staticEnvsAdmissible  : Premise.admissibleB extractedEnvs = true
  dseVerified           : dse.verified
  mxLevelAChecked       : ∀ mc, mxCert = some mc →
    DseMxCost.checkLevelA mc.spec mc.claims (some mc.wIdx) mc.aAll = true
  runtimeGuardsAccepted : BridgedRuntimeGuardsAccepted rt
  rtlProofs77           : FiniteRtlProofWitnesses resizerSpec split4kSpec mac8Spec

/-- **Bucket 2 (`TestedEvidence` / `TestedHypotheses`)**:
    Explicitly records the empirically validated (NOT Lean-proved) assumptions:
    (i) Python parameter-extraction equivalence (`extractedEnvs = rtlElabEnvs`, differentially
        checked across 21,950 evaluations with 0 mismatches),
    (ii) multi-size Verilator co-simulation consistency for FP16, MXINT8, and auxiliary datapaths
         outside Layer 3's 77 formally proved RTL blocks (`498 / 498` passing jobs), and
    (iii) negative-control refusal suites and 25-monitor cycle-accurate co-simulation coverage
          for the remaining unbridged hand-written runtime guards. -/
structure TestedEvidence
    (extractedEnvs rtlElabEnvs : List (String × Premise.Env))
    (unbridgedDatapathConsistent : Prop)
    (unbridgedGuardsHold : Prop) : Prop where
  paramExtractionMatches        : extractedEnvs = rtlElabEnvs
  cosimDatapathConsistent       : unbridgedDatapathConsistent
  unbridgedRuntimeGuardsCovered : unbridgedGuardsHold

/-- Physical-system semantic predicates isolated inside the Trusted Computing Base. -/
structure PhysicalSystemPreds where
  leanKernelSound        : Prop
  yosysBtorFaithful      : Prop
  synthesisPnrFaithful   : Prop
  boardPhysicsCalibrated : Prop

/-- **Bucket 3 (`TcbAssumptions` / `TcbHypotheses`)**:
    Explicitly isolates the Trusted Computing Base outside both Lean proof and empirical testing:
    (i) Lean 4.36.0 kernel soundness (and SMT/k-induction solver soundness for SBY+Bitwuzla),
    (ii) Yosys 0.71+243 / BTOR2 netlist extraction faithfulness,
    (iii) Vivado / Design Compiler synthesis & place-and-route elaboration faithfulness, and
    (iv) calibrated board clock, DDR bandwidth, timing closure, and area physics. -/
structure TcbAssumptions (sys : PhysicalSystemPreds) : Prop where
  leanKernelSound        : sys.leanKernelSound
  yosysBtorFaithful      : sys.yosysBtorFaithful
  synthesisPnrFaithful   : sys.synthesisPnrFaithful
  boardPhysicsCalibrated : sys.boardPhysicsCalibrated

/-- Explicit naming aliases matching the three-bucket partition terminology. -/
abbrev ProvedHypotheses := ProvedEvidence
abbrev TestedHypotheses := TestedEvidence
abbrev TcbHypotheses    := TcbAssumptions


/-! ## Section 4: Layer Composition Lemmas (Invoking Real Imported Theorems) -/

/-- Composes all 6 formally bridged runtime guards from `AivadoFormal.RuntimeGuardBridge`. -/
theorem bridgedRuntimeGuards_sound (rt : RuntimeGuardInputs)
    (h : BridgedRuntimeGuardsAccepted rt) :
    BridgedRuntimeGuardsSound rt :=
  { mx512Sound :=
      mxFsm_yosys512_end_to_end rt.mx512K rt.mx512N rt.mx512Addr rt.mx512Fmt
        rt.mx512ErrQ rt.mx512GoSrQ h.mx512Accepted
    mx256Sound :=
      mxFsm_yosys256_end_to_end rt.mx256K rt.mx256N rt.mx256Addr
        rt.mx256ErrQ rt.mx256GoSrQ h.mx256Accepted
    gemmSound :=
      gemmYosys_end_to_end_buf_safety rt.gemmHeads rt.gemmApwM1 rt.gemmM rt.gemmK
        rt.gemmN rt.gemmBiasEn h.gemmAccepted
    yaccMmapSound :=
      (yaccMmap_dma_sound rt.mmapLen).1 h.yaccMmapAccepted
    convAcc32PremOk :=
      convAcc32GuardSafe_end_to_end_premOk rt.convTin rt.convCin rt.convKy rt.convKx
        rt.convLayer h.convKindOk h.convCinMatch h.convKyMatch h.convKxMatch h.convAcc32Accepted
    dwLineStrideSound :=
      dwLineStride_u32_sound rt.dwWin rt.dwDwb h.dwWinBound h.dwDwbValid }

/-- Constructive non-vacuity witness: all 6 formally bridged runtime guards
    (`mx_fsm` 512b & 256b, `gemm_shell` 2-stage, `yacc_mmap`, `convAcc32`, `dwLineStride`)
    are simultaneously satisfiable on concrete legal hardware register values, proving that
    `BridgedRuntimeGuardsAccepted` is non-vacuous. -/
theorem bridgedRuntimeGuards_nonvacuous :
    ∃ rt : RuntimeGuardInputs,
      BridgedRuntimeGuardsAccepted rt ∧ BridgedRuntimeGuardsSound rt := by
  let addr64 : MxAddrRegs := ⟨0#32, 0#32, 0#32, 32#32, 64#32, 32#32, 32#32⟩
  let convL : Dse.Layer :=
    { kind := .conv, cin := 3, cout := 16, h := 32, w := 32, ky := 3, kx := 3, stride := 1 }
  let rt : RuntimeGuardInputs :=
    { mx512K     := BitVec.ofNat 32 64
      mx512N     := BitVec.ofNat 32 16
      mx512Addr  := addr64
      mx512Fmt   := 1#1
      mx512ErrQ  := 0#1
      mx512GoSrQ := 0#2
      mx256K     := BitVec.ofNat 32 64
      mx256N     := BitVec.ofNat 32 16
      mx256Addr  := addr64
      mx256ErrQ  := 0#1
      mx256GoSrQ := 0#2
      gemmHeads  := BitVec.ofNat 8 1
      gemmApwM1  := BitVec.ofNat 8 0
      gemmM      := BitVec.ofNat 16 1
      gemmK      := BitVec.ofNat 16 16
      gemmN      := BitVec.ofNat 16 16
      gemmBiasEn := 0#1
      mmapLen    := BitVec.ofNat 32 4096
      convTin    := BitVec.ofNat 32 16
      convCin    := BitVec.ofNat 32 3
      convKy     := BitVec.ofNat 32 3
      convKx     := BitVec.ofNat 32 3
      convLayer  := convL
      dwWin      := BitVec.ofNat 32 32
      dwDwb      := BitVec.ofNat 32 16 }
  have hAcc : BridgedRuntimeGuardsAccepted rt :=
    { mx512Accepted     := by decide
      mx256Accepted     := by decide
      gemmAccepted      := by decide
      yaccMmapAccepted  := by decide
      convKindOk        := by decide
      convCinMatch      := rfl
      convKyMatch       := rfl
      convKxMatch       := rfl
      convAcc32Accepted := by decide
      dwWinBound        := by decide
      dwDwbValid        := Or.inl rfl }
  exact ⟨rt, hAcc, bridgedRuntimeGuards_sound rt hAcc⟩

/-- Composes Level-A MX optimality (`DseMxCost.levelA_selection_sound`) and tamper rejection
    (`DseMxCost.levelA_catches_tamper`). -/
theorem levelAMx_sound (mc : LevelAMxCertificate)
    (h : DseMxCost.checkLevelA mc.spec mc.claims (some mc.wIdx) mc.aAll = true) :
    LevelAMxGuarantee mc :=
  { selectionOptimal :=
      DseMxCost.levelA_selection_sound mc.spec mc.claims mc.wIdx mc.aAll h
    tamperRejected := fun claims' aBest' aAll' c hc htamper =>
      DseMxCost.levelA_catches_tamper mc.spec claims' aBest' aAll' c hc htamper }

/-- Single-engine DSE soundness composing cold (`DseBnb.bnb_eq_exhaustive`, `DseBnb.check_sound`,
    `DseBnb.check_root`), warm reuse (`DseBnb.warm_eq_exhaustive`, `DseBnb.warm_sound`),
    warm reset (`DseBnb.warm_reset`), and plain `tableSelect` equivalence (`DseBnb.bnb_eq_tableSelect`). -/
theorem singleDse_sound (I : DseBnb.Inst) (rank : List Nat) (T : DseBnb.Tree) (ri mi : Nat)
    (mode : SingleCertSpec I rank T ri mi) (hv : mode.verified) :
    (∃ rk, I.dom[ri]? = some rk ∧
      DseBnb.sel I.legal I.recs = some (I.recAt ri rk (I.value rk)) ∧
      DseBnb.Opt I.legal I.recs (I.recAt ri rk (I.value rk)) ∧
      (I.rules = [] → I.cuts = [] →
        DseRd.tableSelect I.mi I.all I.recs = some (I.recAt ri rk (I.value rk)))) ∧
    (mode = .cold → ∀ k ∈ I.dom, DseBnb.inBox T.box (DseBnb.coords k) = true) ∧
    (∀ I0 T0, DseBnb.checkW false I0 T0 I rank T ri mi = DseBnb.check I rank T ri mi) := by
  refine ⟨?_, ?_, fun I0 T0 => DseBnb.warm_reset I0 T0 I rank T ri mi⟩
  · cases mode with
    | cold =>
      obtain ⟨rk, hrk, hsel⟩ := DseBnb.bnb_eq_exhaustive I rank T ri mi hv
      obtain ⟨rk', hrk', hopt⟩ := DseBnb.check_sound I rank T ri mi hv
      have hrkeq : rk' = rk := Option.some.inj (hrk'.symm.trans hrk)
      rw [hrkeq] at hopt
      refine ⟨rk, hrk, hsel, hopt, fun hr hc => ?_⟩
      obtain ⟨rk2, hrk2, hts⟩ := DseBnb.bnb_eq_tableSelect I hr hc rank T ri mi hv
      have h2 : rk2 = rk := Option.some.inj (hrk2.symm.trans hrk)
      rw [← h2]; exact hts
    | warm allow I0 rank0 T0 ri0 mi0 =>
      obtain ⟨h0, hsc, hw⟩ := hv
      cases allow with
      | false =>
        rw [DseBnb.warm_reset] at hw
        obtain ⟨rk, hrk, hsel⟩ := DseBnb.bnb_eq_exhaustive I rank T ri mi hw
        obtain ⟨rk', hrk', hopt⟩ := DseBnb.check_sound I rank T ri mi hw
        have hrkeq : rk' = rk := Option.some.inj (hrk'.symm.trans hrk)
        rw [hrkeq] at hopt
        refine ⟨rk, hrk, hsel, hopt, fun hr hc => ?_⟩
        obtain ⟨rk2, hrk2, hts⟩ := DseBnb.bnb_eq_tableSelect I hr hc rank T ri mi hw
        have h2 : rk2 = rk := Option.some.inj (hrk2.symm.trans hrk)
        rw [← h2]; exact hts
      | true =>
        obtain ⟨rk, hrk, hsel⟩ := DseBnb.warm_eq_exhaustive I0 rank0 T0 ri0 mi0 h0 I hsc rank T ri mi hw
        obtain ⟨rk', hrk', hopt⟩ := DseBnb.warm_sound I0 rank0 T0 ri0 mi0 h0 I hsc rank T ri mi hw
        have hrkeq : rk' = rk := Option.some.inj (hrk'.symm.trans hrk)
        rw [hrkeq] at hopt
        refine ⟨rk, hrk, hsel, hopt, fun hr hc => ?_⟩
        rw [DseBnb.legal_plain I hr hc, DseBnb.sel_tLegal] at hsel
        exact hsel
  · intro hcold
    subst hcold
    exact DseBnb.check_root I rank T ri mi hv

/-- Multi-engine region DSE soundness composing cold (`RegionBnb.verifyRegion_eq_exhaustive`,
    `RegionBnb.verifyRegion_sound`), warm reuse (`RegionBnb.verifyRegionWarm_eq_exhaustive`,
    `RegionBnb.verifyRegionWarm_sound`), and warm reset (`RegionBnb.verifyRegionWarm_reset`). -/
theorem regionDse_sound (I : RegionBnb.SocInst) (ranks : List (List Nat)) (T : RegionBnb.RTree)
    (rPt mPt : RegionBnb.IdxPt) (mode : RegionCertSpec I ranks T rPt mPt) (hv : mode.verified) :
    RegionBnb.exhaustivePick I = some (I.evalRec rPt) ∧
    RegionBnb.SocOpt I (I.evalRec rPt) ∧
    (∀ I0 T0, RegionBnb.verifyRegionWarm false I0 T0 I ranks T rPt mPt =
      RegionBnb.verifyRegion I ranks T rPt mPt) := by
  refine ⟨?_, ?_, fun I0 T0 => RegionBnb.verifyRegionWarm_reset I0 T0 I ranks T rPt mPt⟩
  · cases mode with
    | cold => exact RegionBnb.verifyRegion_eq_exhaustive I ranks T rPt mPt hv
    | warm allow I0 ranks0 T0 rPt0 mPt0 =>
      exact RegionBnb.verifyRegionWarm_eq_exhaustive allow I0 ranks0 T0 rPt0 mPt0 I ranks T rPt mPt
        hv.1 hv.2.1 hv.2.2
  · cases mode with
    | cold => exact RegionBnb.verifyRegion_sound I ranks T rPt mPt hv
    | warm allow I0 ranks0 T0 rPt0 mPt0 =>
      exact RegionBnb.verifyRegionWarm_sound allow I0 ranks0 T0 rPt0 mPt0 I ranks T rPt mPt
        hv.1 hv.2.1 hv.2.2

/-- Transfers Lean's kernel-checked `Premise.admissibleB_sound` guarantee from Python-extracted
    environments onto RTL-elaborated environments using `TestedEvidence.paramExtractionMatches`. -/
theorem rtlElab_admissible_of_tested
    {extractedEnvs rtlElabEnvs : List (String × Premise.Env)}
    {unbridgedDatapathConsistent unbridgedGuardsHold : Prop}
    (hadm : Premise.admissibleB extractedEnvs = true)
    (tested : TestedEvidence extractedEnvs rtlElabEnvs unbridgedDatapathConsistent unbridgedGuardsHold) :
    Premise.Admissible extractedEnvs ∧ Premise.Admissible rtlElabEnvs := by
  have hExt : Premise.Admissible extractedEnvs := Premise.admissibleB_sound extractedEnvs hadm
  refine ⟨hExt, ?_⟩
  rw [← tested.paramExtractionMatches]
  exact hExt

/-- Constructive necessity witness proving that `TestedEvidence.paramExtractionMatches` is
    genuinely load-bearing (non-redundant): if Python extracts a mismatched `op:conv` environment
    (`tout = 16, tin = 16`) while the RTL actually elaborates `tout = 16, tin = 64` (violating
    `conv.tin_range` and `conv.tin_ratio`), then `Premise.admissibleB extractedEnvs = true` holds
    yet `Premise.Admissible rtlElabEnvs` is FALSE. -/
theorem paramExtraction_necessity_witness :
    ∃ (extractedEnvs rtlElabEnvs : List (String × Premise.Env)),
      Premise.admissibleB extractedEnvs = true ∧ ¬ Premise.Admissible rtlElabEnvs := by
  let envGood : Premise.Env := fun s => if s = "tout" then 16 else if s = "tin" then 16 else 0
  let envBad  : Premise.Env := fun s => if s = "tout" then 16 else if s = "tin" then 64 else 0
  refine ⟨[("op:conv", envGood)], [("op:conv", envBad)], ?_, ?_⟩
  · decide
  · intro hadm
    have hreg : Premise.RegistryOK ["op:conv"] envBad := hadm ("op:conv", envBad) (List.mem_cons_self ..)
    have hp : Premise.pTinRange.eval envBad = true :=
      hreg (Premise.allEntries[0]'(by decide)) (List.getElem_mem _) (List.mem_cons_self ..) Premise.pTinRange rfl
    have hf : Premise.pTinRange.eval envBad = false := by decide
    rw [hf] at hp
    exact Bool.noConfusion hp


/-! ## Section 5: Top-Level Conditional End-to-End Composition Theorems -/

/-- Structured joint end-to-end guarantee for single-engine Aivado designs (`DseBnb`),
    preserving exact separation between Proved, Tested, and TCB components. -/
structure SingleEngineEndToEndResult
    (I : DseBnb.Inst) (rank : List Nat) (T : DseBnb.Tree) (ri mi : Nat)
    (mode : SingleCertSpec I rank T ri mi)
    (extractedEnvs rtlElabEnvs : List (String × Premise.Env))
    (mxCert : Option LevelAMxCertificate)
    (rt : RuntimeGuardInputs)
    (resizerSpec : SbyResizerCfg → Prop)
    (split4kSpec : BtorSplit4kCfg → Prop)
    (mac8Spec    : BtorMac8Cfg → Prop)
    (unbridgedDatapathConsistent : Prop)
    (unbridgedGuardsHold : Prop)
    (sys : PhysicalSystemPreds) : Prop where
  /-- [PROVED] Exact analytical optimality over the full enumerated space `I.recs`, equal to
      exhaustive `DseBnb.sel` (and `DseRd.tableSelect` when rules/cuts are empty), root-box
      coverage on cold certificates (`DseBnb.check_root`), and zero-reuse warm-reset. -/
  dseOptimal :
    (∃ rk, I.dom[ri]? = some rk ∧
      DseBnb.sel I.legal I.recs = some (I.recAt ri rk (I.value rk)) ∧
      DseBnb.Opt I.legal I.recs (I.recAt ri rk (I.value rk)) ∧
      (I.rules = [] → I.cuts = [] →
        DseRd.tableSelect I.mi I.all I.recs = some (I.recAt ri rk (I.value rk)))) ∧
    (mode = .cold → ∀ k ∈ I.dom, DseBnb.inBox T.box (DseBnb.coords k) = true) ∧
    (∀ I0 T0, DseBnb.checkW false I0 T0 I rank T ri mi = DseBnb.check I rank T ri mi)
  /-- [PROVED] Level-A MX cost/area optimality and tamper rejection whenever MX tiers are active. -/
  mxLevelAGuarantee : ∀ mc, mxCert = some mc → LevelAMxGuarantee mc
  /-- [PROVED] Kernel-checked soundness of all 41 guarded operator theorems via `RegistryOK`. -/
  registrySound41 : StatementOf Aivado.Premise.registry_sound
  /-- [PROVED] Authoritative Lean static premise admissibility on `extractedEnvs`. -/
  extractedStaticAdmissible : Premise.Admissible extractedEnvs
  /-- [PROVED + TESTED(paramExtractionMatches)] Static premise admissibility on `rtlElabEnvs`. -/
  rtlElabStaticAdmissible : Premise.Admissible rtlElabEnvs
  /-- [PROVED] All 6 Yosys-extracted RTL and C `BitVec 32` runtime-guard end-to-end theorems. -/
  bridgedRuntimeGuardsSound : BridgedRuntimeGuardsSound rt
  /-- [PROVED] All 77 finite formal RTL proof witnesses (`45` SBY resizer + `24` Split4k + `8` Mac8). -/
  finiteRtlProofs77 : FiniteRtlProofWitnesses resizerSpec split4kSpec mac8Spec
  /-- [TESTED — EXPLICITLY ISOLATED] Residual empirical obligations outside formal proofs
      (498/498 Verilator co-sim for FP16/MXINT8/auxiliary datapaths; negative controls + 25 monitors
      for remaining unbridged guards). -/
  residualTestedObligations : unbridgedDatapathConsistent ∧ unbridgedGuardsHold
  /-- [TCB — EXPLICITLY ISOLATED] Trusted Computing Base obligations (Lean kernel, Yosys/BTOR2,
      Vivado/DC synthesis & P&R, calibrated board clock/DDR/timing/area physics). -/
  tcbObligations :
    sys.leanKernelSound ∧ sys.yosysBtorFaithful ∧
    sys.synthesisPnrFaithful ∧ sys.boardPhysicsCalibrated

/-- **Top-Level Theorem 1 (`aivado_single_engine_e2e_contract`)**:
    Conditional end-to-end composition theorem for single-engine Aivado designs, composing
    `DseBnb.bnb_eq_exhaustive` (plus `warm_eq_exhaustive` / `warm_reset`), `Premise.registry_sound`,
    `Premise.admissibleB_sound`, `DseMxCost.levelA_selection_sound` / `levelA_catches_tamper`,
    `RuntimeGuardBridge` (`mxFsm_yosys512_end_to_end`, `mxFsm_yosys256_end_to_end`,
    `gemmYosys_end_to_end_buf_safety`, `yaccMmap_dma_sound`, `convAcc32GuardSafe_end_to_end_premOk`,
    `dwLineStride_u32_sound`), and the 77 finite RTL proof witnesses under explicit
    `TestedEvidence` and `TcbAssumptions`. -/
theorem aivado_single_engine_e2e_contract
    (I : DseBnb.Inst) (rank : List Nat) (T : DseBnb.Tree) (ri mi : Nat)
    (mode : SingleCertSpec I rank T ri mi)
    (extractedEnvs rtlElabEnvs : List (String × Premise.Env))
    (mxCert : Option LevelAMxCertificate)
    (rt : RuntimeGuardInputs)
    (resizerSpec : SbyResizerCfg → Prop)
    (split4kSpec : BtorSplit4kCfg → Prop)
    (mac8Spec    : BtorMac8Cfg → Prop)
    (unbridgedDatapathConsistent unbridgedGuardsHold : Prop)
    (sys : PhysicalSystemPreds)
    (proved : ProvedEvidence (.single I rank T ri mi mode) extractedEnvs mxCert rt
      resizerSpec split4kSpec mac8Spec)
    (tested : TestedEvidence extractedEnvs rtlElabEnvs unbridgedDatapathConsistent unbridgedGuardsHold)
    (tcb    : TcbAssumptions sys) :
    SingleEngineEndToEndResult I rank T ri mi mode extractedEnvs rtlElabEnvs mxCert rt
      resizerSpec split4kSpec mac8Spec unbridgedDatapathConsistent unbridgedGuardsHold sys :=
  let hAdm := rtlElab_admissible_of_tested proved.staticEnvsAdmissible tested
  { dseOptimal := singleDse_sound I rank T ri mi mode proved.dseVerified
    mxLevelAGuarantee := fun mc hmc => levelAMx_sound mc (proved.mxLevelAChecked mc hmc)
    registrySound41 := Aivado.Premise.registry_sound
    extractedStaticAdmissible := hAdm.1
    rtlElabStaticAdmissible := hAdm.2
    bridgedRuntimeGuardsSound := bridgedRuntimeGuards_sound rt proved.runtimeGuardsAccepted
    finiteRtlProofs77 := proved.rtlProofs77
    residualTestedObligations := ⟨tested.cosimDatapathConsistent, tested.unbridgedRuntimeGuardsCovered⟩
    tcbObligations := ⟨tcb.leanKernelSound, tcb.yosysBtorFaithful,
                       tcb.synthesisPnrFaithful, tcb.boardPhysicsCalibrated⟩ }

/-- Structured joint end-to-end guarantee for large multi-engine Cartesian SoC designs (`RegionBnb`),
    preserving exact separation between Proved, Tested, and TCB components. -/
structure RegionEndToEndResult
    (I : RegionBnb.SocInst) (ranks : List (List Nat)) (T : RegionBnb.RTree)
    (rPt mPt : RegionBnb.IdxPt)
    (extractedEnvs rtlElabEnvs : List (String × Premise.Env))
    (mxCert : Option LevelAMxCertificate)
    (rt : RuntimeGuardInputs)
    (resizerSpec : SbyResizerCfg → Prop)
    (split4kSpec : BtorSplit4kCfg → Prop)
    (mac8Spec    : BtorMac8Cfg → Prop)
    (unbridgedDatapathConsistent : Prop)
    (unbridgedGuardsHold : Prop)
    (sys : PhysicalSystemPreds) : Prop where
  /-- [PROVED] Exact analytical optimality over the entire multi-engine Cartesian grid, equal to
      `RegionBnb.exhaustivePick I`, with `RegionBnb.SocOpt` and zero-reuse warm reset safety. -/
  regionDseOptimal :
    RegionBnb.exhaustivePick I = some (I.evalRec rPt) ∧
    RegionBnb.SocOpt I (I.evalRec rPt) ∧
    (∀ I0 T0, RegionBnb.verifyRegionWarm false I0 T0 I ranks T rPt mPt =
      RegionBnb.verifyRegion I ranks T rPt mPt)
  /-- [PROVED] Level-A MX cost/area optimality and tamper rejection whenever MX tiers are active. -/
  mxLevelAGuarantee : ∀ mc, mxCert = some mc → LevelAMxGuarantee mc
  /-- [PROVED] Kernel-checked soundness of all 41 guarded operator theorems via `RegistryOK`. -/
  registrySound41 : StatementOf Aivado.Premise.registry_sound
  /-- [PROVED] Authoritative Lean static premise admissibility on `extractedEnvs`. -/
  extractedStaticAdmissible : Premise.Admissible extractedEnvs
  /-- [PROVED + TESTED(paramExtractionMatches)] Static premise admissibility on `rtlElabEnvs`. -/
  rtlElabStaticAdmissible : Premise.Admissible rtlElabEnvs
  /-- [PROVED] All 6 Yosys-extracted RTL and C `BitVec 32` runtime-guard end-to-end theorems. -/
  bridgedRuntimeGuardsSound : BridgedRuntimeGuardsSound rt
  /-- [PROVED] All 77 finite formal RTL proof witnesses (`45` SBY resizer + `24` Split4k + `8` Mac8). -/
  finiteRtlProofs77 : FiniteRtlProofWitnesses resizerSpec split4kSpec mac8Spec
  /-- [TESTED — EXPLICITLY ISOLATED] Residual empirical obligations outside formal proofs. -/
  residualTestedObligations : unbridgedDatapathConsistent ∧ unbridgedGuardsHold
  /-- [TCB — EXPLICITLY ISOLATED] Trusted Computing Base obligations. -/
  tcbObligations :
    sys.leanKernelSound ∧ sys.yosysBtorFaithful ∧
    sys.synthesisPnrFaithful ∧ sys.boardPhysicsCalibrated

/-- **Top-Level Theorem 2 (`aivado_region_e2e_contract`)**:
    Conditional end-to-end composition theorem for large multi-engine Cartesian SoC spaces,
    composing `RegionBnb.verifyRegion_eq_exhaustive`, `RegionBnb.verifyRegionWarm_eq_exhaustive`,
    and `RegionBnb.verifyRegionWarm_reset` with `Premise.registry_sound`, `Premise.admissibleB_sound`,
    `DseMxCost`, all 6 `RuntimeGuardBridge` end-to-end theorems, the 77 finite RTL proof witnesses,
    `TestedEvidence`, and `TcbAssumptions`. -/
theorem aivado_region_e2e_contract
    (I : RegionBnb.SocInst) (ranks : List (List Nat)) (T : RegionBnb.RTree)
    (rPt mPt : RegionBnb.IdxPt)
    (mode : RegionCertSpec I ranks T rPt mPt)
    (extractedEnvs rtlElabEnvs : List (String × Premise.Env))
    (mxCert : Option LevelAMxCertificate)
    (rt : RuntimeGuardInputs)
    (resizerSpec : SbyResizerCfg → Prop)
    (split4kSpec : BtorSplit4kCfg → Prop)
    (mac8Spec    : BtorMac8Cfg → Prop)
    (unbridgedDatapathConsistent unbridgedGuardsHold : Prop)
    (sys : PhysicalSystemPreds)
    (proved : ProvedEvidence (.region I ranks T rPt mPt mode) extractedEnvs mxCert rt
      resizerSpec split4kSpec mac8Spec)
    (tested : TestedEvidence extractedEnvs rtlElabEnvs unbridgedDatapathConsistent unbridgedGuardsHold)
    (tcb    : TcbAssumptions sys) :
    RegionEndToEndResult I ranks T rPt mPt extractedEnvs rtlElabEnvs mxCert rt
      resizerSpec split4kSpec mac8Spec unbridgedDatapathConsistent unbridgedGuardsHold sys :=
  let hAdm := rtlElab_admissible_of_tested proved.staticEnvsAdmissible tested
  { regionDseOptimal := regionDse_sound I ranks T rPt mPt mode proved.dseVerified
    mxLevelAGuarantee := fun mc hmc => levelAMx_sound mc (proved.mxLevelAChecked mc hmc)
    registrySound41 := Aivado.Premise.registry_sound
    extractedStaticAdmissible := hAdm.1
    rtlElabStaticAdmissible := hAdm.2
    bridgedRuntimeGuardsSound := bridgedRuntimeGuards_sound rt proved.runtimeGuardsAccepted
    finiteRtlProofs77 := proved.rtlProofs77
    residualTestedObligations := ⟨tested.cosimDatapathConsistent, tested.unbridgedRuntimeGuardsCovered⟩
    tcbObligations := ⟨tcb.leanKernelSound, tcb.yosysBtorFaithful,
                       tcb.synthesisPnrFaithful, tcb.boardPhysicsCalibrated⟩ }

/-- Independence theorem: the entire formally proved core (exact analytical DSE optimality,
    41-theorem `registry_sound`, `Premise.Admissible extractedEnvs`, Level-A MX soundness, all 6
    bridged runtime-guard theorems, and the 77 finite RTL proof witnesses) holds unconditionally
    from `ProvedEvidence` ALONE — requiring ZERO `TestedEvidence` and ZERO `TcbAssumptions`. -/
theorem proved_core_independent_of_tested_and_tcb
    (I : RegionBnb.SocInst) (ranks : List (List Nat)) (T : RegionBnb.RTree)
    (rPt mPt : RegionBnb.IdxPt)
    (mode : RegionCertSpec I ranks T rPt mPt)
    (extractedEnvs : List (String × Premise.Env))
    (mxCert : Option LevelAMxCertificate)
    (rt : RuntimeGuardInputs)
    (resizerSpec : SbyResizerCfg → Prop)
    (split4kSpec : BtorSplit4kCfg → Prop)
    (mac8Spec    : BtorMac8Cfg → Prop)
    (proved : ProvedEvidence (.region I ranks T rPt mPt mode) extractedEnvs mxCert rt
      resizerSpec split4kSpec mac8Spec) :
    RegionBnb.exhaustivePick I = some (I.evalRec rPt) ∧
    RegionBnb.SocOpt I (I.evalRec rPt) ∧
    StatementOf Aivado.Premise.registry_sound ∧
    Premise.Admissible extractedEnvs ∧
    (∀ mc, mxCert = some mc → LevelAMxGuarantee mc) ∧
    BridgedRuntimeGuardsSound rt ∧
    FiniteRtlProofWitnesses resizerSpec split4kSpec mac8Spec := by
  have hReg := regionDse_sound I ranks T rPt mPt mode proved.dseVerified
  exact ⟨hReg.1, hReg.2.1, Aivado.Premise.registry_sound,
         Premise.admissibleB_sound extractedEnvs proved.staticEnvsAdmissible,
         fun mc hmc => levelAMx_sound mc (proved.mxLevelAChecked mc hmc),
         bridgedRuntimeGuards_sound rt proved.runtimeGuardsAccepted,
         proved.rtlProofs77⟩


/-! ## Section 6: Fail-Closed Strict-Assurance Authority Theorem -/

/-- Exact Boolean equality for unmodified `DseRd.TRec` (without editing `DseRd.lean`). -/
def trecEqB (a b : DseRd.TRec) : Bool :=
  (a.idx == b.idx) && (a.tout == b.tout) && (a.tin == b.tin) && (a.buf == b.buf) &&
  (a.cand == b.cand) && (a.tier == b.tier) && (a.usesMx == b.usesMx) && (a.mxRd == b.mxRd) &&
  (a.rd.bits == b.rd.bits) && (a.rd.gw == b.rd.gw) && (a.rd.cw == b.rd.cw) &&
  (a.value == b.value) && (a.luteq4 == b.luteq4) && (a.budgetOk == b.budgetOk) &&
  (a.overTier == b.overTier) && (a.calibrated == b.calibrated) && (a.fmtOk == b.fmtOk)

theorem trecEqB_iff (a b : DseRd.TRec) : trecEqB a b = true ↔ a = b := by
  rcases a with ⟨i1, t1, ti1, bu1, ca1, tr1, um1, mr1, ⟨rb1, rg1, rc1⟩, v1, l1, bo1, ov1, cal1, fm1⟩
  rcases b with ⟨i2, t2, ti2, bu2, ca2, tr2, um2, mr2, ⟨rb2, rg2, rc2⟩, v2, l2, bo2, ov2, cal2, fm2⟩
  simp [trecEqB, and_assoc]

/-- Authoritative single-engine B&B gate: Lean's `DseBnb.check` passes AND the claimed record
    matches Lean's certified selection `I.recAt ri rk (I.value rk)`. -/
def singleGateOk (I : DseBnb.Inst) (rank : List Nat) (T : DseBnb.Tree) (ri mi : Nat)
    (claimed : DseRd.TRec) : Bool :=
  DseBnb.check I rank T ri mi &&
  match I.dom[ri]? with
  | some rk => trecEqB claimed (I.recAt ri rk (I.value rk))
  | none    => false

/-- Authoritative multi-engine region B&B gate: Lean's `RegionBnb.verifyRegion` passes AND the
    claimed record matches Lean's certified selection `I.evalRec rPt`. -/
def regionGateOk (I : RegionBnb.SocInst) (ranks : List (List Nat)) (T : RegionBnb.RTree)
    (rPt mPt : RegionBnb.IdxPt) (claimed : RegionBnb.SocRec) : Bool :=
  RegionBnb.verifyRegion I ranks T rPt mPt &&
  decide (claimed = I.evalRec rPt)

/-- Exhaustive `dsecert` (`AivadoFormal.DseCert`) check input: board, precision, layers,
    candidates, and untrusted DSE's claimed optimal record. -/
structure DseCertCheckInput where
  board    : Dse.Board
  prec     : Dse.Prec
  dw       : Bool
  tun      : Bool
  withOver : Bool
  mi       : DseRd.MInfo
  nc       : Nat
  fit      : List Nat
  ls       : List Dse.AnyLayer
  cs       : List DseCert.CandInfo
  all      : Bool
  claimed  : DseRd.TRec

/-- Authoritative `dsecert` gate: Lean derives every candidate record in `DseCert.domain` from
    scratch and requires the claimed winner to match `DseRd.tableSelect` identically. -/
def dseCertGateOk (dc : DseCertCheckInput) : Bool :=
  let dom := DseCert.domain dc.board dc.prec dc.dw dc.tun dc.withOver dc.mi dc.nc dc.ls dc.cs
  let der := DseCert.derived dc.board dc.prec dc.dw dc.fit dc.ls dc.cs dom
  match DseRd.tableSelect dc.mi dc.all der with
  | some r => trecEqB dc.claimed r
  | none   => false

/-- Complete fail-closed strict-assurance generation query (`aivado generate --strict-assurance`). -/
structure StrictAssuranceQuery where
  extractedEnvs : List (String × Premise.Env)
  dseCertCheck  : Option DseCertCheckInput
  singleCheck   : Option (DseBnb.Inst × List Nat × DseBnb.Tree × Nat × Nat × DseRd.TRec)
  regionCheck   : Option (RegionBnb.SocInst × List (List Nat) × RegionBnb.RTree ×
                          RegionBnb.IdxPt × RegionBnb.IdxPt × RegionBnb.SocRec)
  mxLevelACheck : Option LevelAMxCertificate

/-- Authoritative fail-closed generation gate combining Lean-only premise gating (`premeval` =
    `Premise.admissibleB`), `DseCert` (`dsecert`), `DseBnb.check`, `RegionBnb.verifyRegion`,
    and `DseMxCost.checkLevelA`. Untrusted Python verdicts (`pyVerdict : Bool`) are ignored. -/
def strictAssuranceAccept (q : StrictAssuranceQuery) : Bool :=
  Premise.admissibleB q.extractedEnvs &&
  (match q.dseCertCheck with
   | some dc => dseCertGateOk dc
   | none => true) &&
  (match q.singleCheck with
   | some (I, rank, T, ri, mi, claimed) => singleGateOk I rank T ri mi claimed
   | none => true) &&
  (match q.regionCheck with
   | some (I, ranks, T, rPt, mPt, claimed) => regionGateOk I ranks T rPt mPt claimed
   | none => true) &&
  (match q.mxLevelACheck with
   | some mc => DseMxCost.checkLevelA mc.spec mc.claims (some mc.wIdx) mc.aAll
   | none => true)

/-- **Top-Level Theorem 3 (`aivado_fail_closed_authority`)**:
    When fail-closed strict-assurance (`dsecert`/`dsebnb`/`verifyRegion`/`checkLevelA`) and
    Lean-only premise gating (`premeval` = `Premise.admissibleB`) are enabled, under
    `TestedEvidence.paramExtractionMatches`, ANY disagreement between an untrusted Python
    evaluator or heuristic DSE search (`pyVerdict` arbitrary) and Lean's authoritative predicates,
    exhaustive DSE selections, or Level-A MX costs forces generation refusal
    (`strictAssuranceAccept q = false`). Conversely, acceptance entails full authoritative
    admissibility and exact model optimality across all enabled gates. -/
theorem aivado_fail_closed_authority
    (q : StrictAssuranceQuery)
    (rtlElabEnvs : List (String × Premise.Env))
    (unbridgedDatapathConsistent unbridgedGuardsHold : Prop)
    (tested : TestedEvidence q.extractedEnvs rtlElabEnvs unbridgedDatapathConsistent unbridgedGuardsHold)
    (_pyVerdict : Bool) :
    -- (1) Any violated static premise on `rtlElabEnvs` refuses generation (even if `_pyVerdict = true`).
    ((∃ se ∈ rtlElabEnvs, ∃ e ∈ Premise.allEntries, e.scope = se.1 ∧
        ∃ p, e.pred = some p ∧ Premise.P.eval se.2 p = false) →
      strictAssuranceAccept q = false) ∧
    -- (2) Any `dsecert` claimed selection disagreeing with Lean's `DseCert.derived` `tableSelect` refuses generation.
    ((∀ dc,
        q.dseCertCheck = some dc →
        DseRd.tableSelect dc.mi dc.all
          (DseCert.derived dc.board dc.prec dc.dw dc.fit dc.ls dc.cs
            (DseCert.domain dc.board dc.prec dc.dw dc.tun dc.withOver dc.mi dc.nc dc.ls dc.cs)) ≠
          some dc.claimed →
        strictAssuranceAccept q = false)) ∧
    -- (3) Any single-engine B&B selection disagreeing with exhaustive `DseBnb.sel` refuses generation.
    ((∀ I rank T ri mi claimed,
        q.singleCheck = some (I, rank, T, ri, mi, claimed) →
        DseBnb.sel I.legal I.recs ≠ some claimed →
        strictAssuranceAccept q = false)) ∧
    -- (4) Any multi-engine region B&B selection disagreeing with `RegionBnb.exhaustivePick` refuses generation.
    ((∀ I ranks T rPt mPt claimed,
        q.regionCheck = some (I, ranks, T, rPt, mPt, claimed) →
        RegionBnb.exhaustivePick I ≠ some claimed →
        strictAssuranceAccept q = false)) ∧
    -- (5) Any Level-A MX cost, `luteq4`, or `budgetOk` tamper refuses generation.
    ((∀ mc c,
        q.mxLevelACheck = some mc →
        c ∈ mc.claims →
        (let fitTouts := (Dse.tiers (fun t => Dse.fits mc.spec.board mc.spec.prec mc.spec.dw t t none)).1
         let d := DseMxCost.deriveMxRec mc.spec fitTouts c.trec
         c.trec.value ≠ d.value ∨ c.trec.luteq4 ≠ d.luteq4 ∨ c.trec.budgetOk ≠ d.budgetOk) →
        strictAssuranceAccept q = false)) ∧
    -- (6) Conversely, acceptance implies authoritative RTL-elaborated admissibility + exact optimality.
    (strictAssuranceAccept q = true →
      Premise.Admissible rtlElabEnvs ∧
      (∀ dc, q.dseCertCheck = some dc →
        let dom := DseCert.domain dc.board dc.prec dc.dw dc.tun dc.withOver dc.mi dc.nc dc.ls dc.cs
        DseRd.tableSelect dc.mi dc.all (DseCert.derived dc.board dc.prec dc.dw dc.fit dc.ls dc.cs dom) =
          some dc.claimed ∧
        ∀ k ∈ dom,
          DseRd.tLegal dc.mi dc.all (DseCert.derive dc.board dc.prec dc.dw dc.fit dc.ls dc.cs dom k) = true →
          dc.claimed.value * DseRd.mgDen ≤
            (DseCert.derive dc.board dc.prec dc.dw dc.fit dc.ls dc.cs dom k).value *
              (DseRd.mgDen + DseRd.mgNum)) ∧
      (∀ I rank T ri mi claimed,
        q.singleCheck = some (I, rank, T, ri, mi, claimed) →
        DseBnb.sel I.legal I.recs = some claimed) ∧
      (∀ I ranks T rPt mPt claimed,
        q.regionCheck = some (I, ranks, T, rPt, mPt, claimed) →
        RegionBnb.exhaustivePick I = some claimed) ∧
      (∀ mc, q.mxLevelACheck = some mc → LevelAMxGuarantee mc)) := by
  have hAccept : strictAssuranceAccept q = true →
      Premise.Admissible rtlElabEnvs ∧
      (∀ dc, q.dseCertCheck = some dc →
        let dom := DseCert.domain dc.board dc.prec dc.dw dc.tun dc.withOver dc.mi dc.nc dc.ls dc.cs
        DseRd.tableSelect dc.mi dc.all (DseCert.derived dc.board dc.prec dc.dw dc.fit dc.ls dc.cs dom) =
          some dc.claimed ∧
        ∀ k ∈ dom,
          DseRd.tLegal dc.mi dc.all (DseCert.derive dc.board dc.prec dc.dw dc.fit dc.ls dc.cs dom k) = true →
          dc.claimed.value * DseRd.mgDen ≤
            (DseCert.derive dc.board dc.prec dc.dw dc.fit dc.ls dc.cs dom k).value *
              (DseRd.mgDen + DseRd.mgNum)) ∧
      (∀ I rank T ri mi claimed,
        q.singleCheck = some (I, rank, T, ri, mi, claimed) →
        DseBnb.sel I.legal I.recs = some claimed) ∧
      (∀ I ranks T rPt mPt claimed,
        q.regionCheck = some (I, ranks, T, rPt, mPt, claimed) →
        RegionBnb.exhaustivePick I = some claimed) ∧
      (∀ mc, q.mxLevelACheck = some mc → LevelAMxGuarantee mc) := by
    intro hacc
    unfold strictAssuranceAccept at hacc
    simp only [Bool.and_eq_true] at hacc
    obtain ⟨⟨⟨⟨hadm, hdc⟩, hsing⟩, hreg⟩, hmx⟩ := hacc
    refine ⟨(rtlElab_admissible_of_tested hadm tested).2, ?_, ?_, ?_, ?_⟩
    · intro dc hq
      rw [hq] at hdc
      unfold dseCertGateOk at hdc
      dsimp only at hdc
      cases hts : DseRd.tableSelect dc.mi dc.all
          (DseCert.derived dc.board dc.prec dc.dw dc.fit dc.ls dc.cs
            (DseCert.domain dc.board dc.prec dc.dw dc.tun dc.withOver dc.mi dc.nc dc.ls dc.cs)) with
      | none => rw [hts] at hdc; cases hdc
      | some r =>
        rw [hts] at hdc
        have hcl : dc.claimed = r := (trecEqB_iff _ _).1 hdc
        rw [hcl]
        refine ⟨hts, fun k hk hl => ?_⟩
        exact DseCert.cert_within dc.board dc.prec dc.dw dc.fit dc.ls dc.cs _ dc.mi dc.all r hts k hk hl
    · intro I rank T ri mi claimed hq
      rw [hq] at hsing
      unfold singleGateOk at hsing
      simp only [Bool.and_eq_true] at hsing
      obtain ⟨hchk, hmatch⟩ := hsing
      cases hdom : I.dom[ri]? with
      | none => rw [hdom] at hmatch; cases hmatch
      | some rk =>
        rw [hdom] at hmatch
        have hcl : claimed = I.recAt ri rk (I.value rk) := (trecEqB_iff _ _).1 hmatch
        obtain ⟨rk', hrk', hsel⟩ := DseBnb.bnb_eq_exhaustive I rank T ri mi hchk
        have hrkeq : rk' = rk := Option.some.inj (hrk'.symm.trans hdom)
        rw [hrkeq] at hsel
        rw [hcl]; exact hsel
    · intro I ranks T rPt mPt claimed hq
      rw [hq] at hreg
      unfold regionGateOk at hreg
      simp only [Bool.and_eq_true, decide_eq_true_eq] at hreg
      obtain ⟨hver, hcl⟩ := hreg
      rw [hcl]
      exact RegionBnb.verifyRegion_eq_exhaustive I ranks T rPt mPt hver
    · intro mc hq
      rw [hq] at hmx
      exact levelAMx_sound mc hmx
  refine ⟨?_, ?_, ?_, ?_, ?_, hAccept⟩
  · rintro ⟨se, hse, e, he, hsc, p, hp, hfalse⟩
    cases hacc : strictAssuranceAccept q with
    | false => rfl
    | true =>
      have hadm := (hAccept hacc).1
      have htrue : Premise.P.eval se.2 p = true :=
        hadm se hse e he (by simp [hsc]) p hp
      rw [hfalse] at htrue
      exact Bool.noConfusion htrue
  · intro dc hq hne
    cases hacc : strictAssuranceAccept q with
    | false => rfl
    | true => exact absurd ((hAccept hacc).2.1 dc hq).1 hne
  · intro I rank T ri mi claimed hq hne
    cases hacc : strictAssuranceAccept q with
    | false => rfl
    | true => exact absurd ((hAccept hacc).2.2.1 I rank T ri mi claimed hq) hne
  · intro I ranks T rPt mPt claimed hq hne
    cases hacc : strictAssuranceAccept q with
    | false => rfl
    | true => exact absurd ((hAccept hacc).2.2.2.1 I ranks T rPt mPt claimed hq) hne
  · intro mc c hq hc htamper
    have hfail := DseMxCost.levelA_catches_tamper mc.spec mc.claims (some mc.wIdx) mc.aAll c hc htamper
    simp only [strictAssuranceAccept, hq, hfail, Bool.and_false]

end EndToEndContract
end Aivado
