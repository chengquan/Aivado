import AivadoFormal.Dse
import AivadoFormal.DseRd
import AivadoFormal.DseMxCost

/-!
`lake exe dsemx` — Compiled Level-A MX Cost/Area Cross-Checker, Timing Harness,
and Level-A vs. Level-B Silent-Tamper Benchmark.

Modes:
  dsemx layers <layers_cases.txt>
  dsemx model  <model_dump.txt> [reps]
-/

open Aivado Aivado.Dse Aivado.DseRd Aivado.DseMxCost

private def parseInt (s : String) : Option Int :=
  if s.startsWith "-" then (s.drop 1).toNat?.map (fun n => -(n : Int))
  else s.toNat?.map (fun n => (n : Int))

private def optNat (i : Int) : Option Nat :=
  if i < 0 then none else some i.toNat

private def parseObjKind (s : String) : ObjKind :=
  match s with
  | "decode"  => .decode
  | "request" => .request
  | _         => .table

private def parseCpuModel (s : String) : CpuModel :=
  match s with
  | "gpt2_small" => cpuGpt2Small
  | "qwen05b"    => cpuQwen05b
  | _            => cpuVitSmall

private def parseOptMxFmt (s : String) : Option MxFmt :=
  if s == "-" || s == "fp16" || s == "none" || s == "" then none
  else parseMxFmt? s

private def parseMxFmtList (s : String) : List MxFmt :=
  if s == "-" || s == "" then []
  else (s.splitOn ",").filterMap parseMxFmt?

private def parseLayerRow (ws : List String) : Option MxLayer :=
  -- Format: L <kind> <onlyMx> <fields...>
  -- kind: 5=proj(cin cout tok redMax), 6=mvm(tok wi wo f2w heads hd qRows cph),
  --       7=softmax(tok heads qRows), 8=ln(tok chin), 10=elem(cin h w op name)
  let onlyMx := (ws.getD 2 "0") == "1"
  let num (i : Nat) : Nat := (ws.getD i "0").toNat?.getD 0
  let str (i : Nat) : String := let x := ws.getD i "-"; if x == "-" then "" else x
  match num 1 with
  | 5  => some { layer := .tf (.proj (num 3) (num 4) (num 5) (num 6)), onlyMx := onlyMx }
  | 6  => some { layer := .tf (.mvm (num 3) (num 4) (num 5) (num 6 == 1) (num 7) (num 8) (num 9) (num 10)), onlyMx := onlyMx }
  | 7  => some { layer := .tf (.softmax (num 3) (num 4) (num 5)), onlyMx := onlyMx }
  | 8  => some { layer := .tf (.ln (num 3) (num 4)), onlyMx := onlyMx }
  | 10 => some { layer := .tf (.elem (num 3) (num 4) (num 5) (str 6) (str 7)), onlyMx := onlyMx }
  | 11 => some { layer := .tf .skip, onlyMx := onlyMx }
  | _  => none

/-! ### Mode 1: Per-layer `mxRowBeats` + `mxProjCycles` Cross-Check -/

private def runLayersCheck (path : String) : IO UInt32 := do
  let content ← IO.FS.readFile path
  let mut total : Nat := 0
  let mut beatMiss : Nat := 0
  let mut cycMiss : Nat := 0
  let mut samples : Array String := #[]
  for line in content.splitOn "\n" do
    let ws := (line.splitOn " ").filter (· ≠ "")
    if ws.head? == some "P" then
      -- P <K> <N> <T> <fmt> <tout> <rows> <lanes> <rdDw> <nb> <wr> <dl> <expDataB> <expRowB> <expCyc>
      let K      := (ws.getD 1 "0").toNat?.getD 0
      let N      := (ws.getD 2 "0").toNat?.getD 0
      let T      := (ws.getD 3 "0").toNat?.getD 0
      let fmtStr := ws.getD 4 ""
      let tout   := (ws.getD 5 "16").toNat?.getD 16
      let rows   := (ws.getD 6 "1").toNat?.getD 1
      let lanes  := (ws.getD 7 "1").toNat?.getD 1
      let rdDw   := (ws.getD 8 "256").toNat?.getD 256
      let nb     := (ws.getD 9 "1").toNat?.getD 1
      let wr     := (ws.getD 10 "0") == "1"
      let dl     := optNat ((parseInt (ws.getD 11 "-1")).getD (-1))
      let expDB  := (ws.getD 12 "0").toNat?.getD 0
      let expRB  := (ws.getD 13 "0").toNat?.getD 0
      let expCyc := (ws.getD 14 "0").toNat?.getD 0
      match parseMxFmt? fmtStr with
      | none =>
        cycMiss := cycMiss + 1
        if samples.size < 10 then samples := samples.push s!"unknown fmt {fmtStr}"
      | some fmt =>
        let tier : MxTier := {
          tout := tout, rows := rows, lanes := lanes, rdDw := rdDw, busNarrow := nb,
          weightReuse := wr, datLog2 := dl, wtLog2 := none, rtl := !wr, calibrated := true
        }
        let (db, rb) := mxRowBeats K fmt
        let cyc := mxProjCycles K N T fmt tier
        total := total + 1
        if db != expDB || rb != expRB then
          beatMiss := beatMiss + 1
          if samples.size < 10 then
            samples := samples.push s!"BEAT_MISMATCH K={K} fmt={fmtStr}: py=({expDB},{expRB}) lean=({db},{rb})"
        if cyc != expCyc then
          cycMiss := cycMiss + 1
          if samples.size < 10 then
            samples := samples.push s!"CYC_MISMATCH K={K} N={N} T={T} fmt={fmtStr} rows={rows} lanes={lanes} rdDw={rdDw} nb={nb} wr={wr} dl={dl}: py={expCyc} lean={cyc}"
  for s in samples do IO.println s
  IO.println s!"LAYERS_CHECK total={total} beat_mismatches={beatMiss} cycle_mismatches={cycMiss}"
  return if beatMiss == 0 && cycMiss == 0 then 0 else 1

/-! ### Mode 2: Full-Model Level-A Cross-Check, Timing, and 10-Attack Tamper Suite -/

private structure FullClaim where
  claim      : MxCertClaim
  tableAcc   : Nat
  tableCpu   : Nat
  decodeAcc  : Nat
  decodeCpu  : Nat
  prefillAcc : Nat
  prefillCpu : Nat
  request    : Nat

private structure TierExpect where
  tout       : Nat
  pos        : Nat
  rtl        : Bool
  rows       : Nat
  lanes      : Nat
  rdDw       : Nat
  nb         : Nat
  wr         : Bool
  dl         : Option Nat
  wl         : Option Nat
  cal        : Bool
  area       : Option MxArea

private def medianNat (xs : Array Nat) : Nat :=
  let s := xs.qsort (· < ·)
  if s.size == 0 then 0 else s[s.size / 2]!

private def minNat (xs : Array Nat) : Nat :=
  xs.foldl (fun acc x => if x < acc then x else acc) (xs.getD 0 0)

private def maxNat (xs : Array Nat) : Nat :=
  xs.foldl (fun acc x => if x > acc then x else acc) 0

/-- Helper: recompute `sel`/`selAll` on a modified claims list using `tLegal` directly on each claim's `trec`,
    and compute consistent `(aBest, aAll)` via `tableSelect`. This models an adversary who tampers
    with the Python cost/area table BEFORE selection so selection over the tampered table is 100% consistent! -/
private def consistentReselect (mi : MInfo) (cs : List MxCertClaim) :
    List MxCertClaim × Option Nat × Option Nat :=
  let cs' := cs.map (fun c =>
    { c with sel := tLegal mi false c.trec, selAll := tLegal mi true c.trec })
  let recs := cs'.map (·.trec)
  let b := (tableSelect mi false recs).map (·.idx)
  let a := (tableSelect mi true recs).map (·.idx)
  (cs', b, a)

/-- Run 10 controlled tamper-injection attacks for one model, comparing Level-B vs. upgraded Level-A. -/
private def runTamperSuite (modelName : String) (spec : MxModelSpec) (claims : List MxCertClaim)
    (aBest aAll : Option Nat) : IO Unit := do
  let cleanB := checkLevelB spec claims aBest aAll
  let cleanA := checkLevelA spec claims aBest aAll
  IO.println s!"TAMPER_CLEAN model={modelName} levelB_pass={cleanB} levelA_pass={cleanA}"
  let bestIdx := aBest.getD 0
  let bestRec := (claims.find? (fun c => c.trec.idx == bestIdx)).map (·.trec) |>.getD default
  let bestVal := bestRec.value
  -- Pick a suboptimal legal MX candidate (e.g., 256-bit MX tier at tout=16)
  let subMxOpt := claims.find? (fun c =>
    c.sel && c.trec.tier.isSome && c.trec.idx != bestIdx && c.trec.rd.bits == 256 && c.trec.tout == 16)
  let subMxIdx := (subMxOpt.map (·.trec.idx)).getD (if bestIdx > 0 then bestIdx - 1 else 0)
  -- Pick a legal 256-bit MX candidate with smallest true value (for the 3% threshold nudge)
  let legal256Mx := claims.filter (fun c => c.sel && c.trec.tier.isSome && c.trec.rd.bits == 256)
  let best256Mx := legal256Mx.foldl (fun acc c =>
    match acc with
    | none => some c
    | some b => if c.trec.value < b.trec.value then some c else some b) none
  let best256Idx := (best256Mx.map (·.trec.idx)).getD subMxIdx
  -- Pick a legal non-MX FP16 candidate
  let fp16Opt := claims.find? (fun c => c.sel && c.trec.tier.isNone)
  let fp16Idx := (fp16Opt.map (·.trec.idx)).getD 0
  -- Helper to run and report one attack
  let reportAttack (aid desc : String) (sp : MxModelSpec) (cs : List MxCertClaim)
      (b a : Option Nat) (flipped : Bool) : IO (Nat × Nat) := do
    let passB := checkLevelB sp cs b a
    let passA := checkLevelA sp cs b a
    let caughtB := !passB
    let caughtA := !passA
    IO.println s!"TAMPER model={modelName} attack={aid} winner_flipped={flipped} levelB_caught={caughtB} levelA_caught={caughtA} desc={desc}"
    return (if caughtB then 1 else 0, if caughtA then 1 else 0)

  let mut totB : Nat := 0
  let mut totA : Nat := 0

  -- Attack 1: Flip winner by cutting a suboptimal MX candidate's cost below bestVal (consistent reselect)
  let cs1Raw := claims.map (fun c =>
    if c.trec.idx == subMxIdx then
      { c with trec := { c.trec with value := bestVal / 2 } }
    else c)
  let (cs1, b1, a1) := consistentReselect spec.mi cs1Raw
  let (cB, cA) ← reportAttack "T1_mx_winner_flip_cut" "cut_suboptimal_mx_cost_to_flip_winner" spec cs1 b1 a1 (b1 != aBest)
  totB := totB + cB; totA := totA + cA

  -- Attack 2: Flip winner by inflating the true MX winner's cost by +100% (2x, consistent reselect)
  let cs2Raw := claims.map (fun c =>
    if c.trec.idx == bestIdx then
      { c with trec := { c.trec with value := 2 * bestVal } }
    else c)
  let (cs2, b2, a2) := consistentReselect spec.mi cs2Raw
  let (cB, cA) ← reportAttack "T2_mx_winner_flip_inflate" "inflate_true_mx_winner_2x" spec cs2 b2 a2 (b2 != aBest)
  totB := totB + cB; totA := totA + cA

  -- Attack 3: Uniformly scale ALL MX candidates' costs by 3x vs FP16 (consistent reselect, flips winner to FP16 or slower)
  let cs3Raw := claims.map (fun c =>
    if c.trec.tier.isSome then
      { c with trec := { c.trec with value := 3 * c.trec.value } }
    else c)
  let (cs3, b3, a3) := consistentReselect spec.mi cs3Raw
  let (cB, cA) ← reportAttack "T3_uniform_mx_vs_fp16_3x" "scale_all_mx_costs_3x_vs_fp16" spec cs3 b3 a3 (b3 != aBest)
  totB := totB + cB; totA := totA + cA

  -- Attack 4: Uniformly scale ALL candidates (MX + FP16) by 2x (preserves winner; Theorem levelB_blind_to_uniform_mx_scale)
  let cs4 := scaleClaims 2 claims
  let (cB, cA) ← reportAttack "T4_uniform_all_2x" "uniformly_scale_all_costs_2x" spec cs4 aBest aAll false
  totB := totB + cB; totA := totA + cA

  -- Attack 5: Sneak an over-budget MX 512b tier past a tighter board DSP budget (DSP=1200: 8-row 256b=1055 fits, 8-row 512b=1569 overflows!)
  let tightSpec : MxModelSpec := { spec with board := { spec.board with dsp := 1200 } }
  let tightFit := (tiers (fun t => fits tightSpec.board tightSpec.prec tightSpec.dw t t none)).1
  -- Start from the TRUE clean table under tightSpec
  let tightClean : List MxCertClaim := claims.map (fun c =>
    let d := deriveMxRec tightSpec tightFit c.trec
    { trec := d, sel := tLegal tightSpec.mi false d, selAll := tLegal tightSpec.mi true d })
  let (_, bTightTrue, _) := consistentReselect tightSpec.mi tightClean
  -- Now adversary under-reports MX DSP area of bestIdx (8-row 512b, DSP=1569 > 1200) -> flips budgetOk false->true!
  let cs5Raw := tightClean.map (fun c =>
    if c.trec.idx == bestIdx then
      { c with trec := { c.trec with budgetOk := true } }
    else c)
  let (cs5, b5, a5) := consistentReselect tightSpec.mi cs5Raw
  let (cB, cA) ← reportAttack "T5_mx_area_budget_bypass" "underreport_mx_dsp_to_bypass_1200dsp_budget" tightSpec cs5 b5 a5 (b5 != bTightTrue)
  totB := totB + cB; totA := totA + cA

  -- Attack 6: Under-report MX winner's C_LUTeq (luteq4) by -400000 (-100k LUTeq)
  let cs6Raw := claims.map (fun c =>
    if c.trec.idx == bestIdx then
      { c with trec := { c.trec with luteq4 := c.trec.luteq4.map (fun q => q - 400000) } }
    else c)
  let (cs6, b6, a6) := consistentReselect spec.mi cs6Raw
  let (cB, cA) ← reportAttack "T6_mx_luteq4_underreport" "underreport_mx_luteq_by_100k" spec cs6 b6 a6 (b6 != aBest)
  totB := totB + cB; totA := totA + cA

  -- Attack 7: Minimum 1-cycle silent perturbation on the winning MX candidate
  let cs7Raw := claims.map (fun c =>
    if c.trec.idx == bestIdx then
      { c with trec := { c.trec with value := c.trec.value - 1 } }
    else c)
  let (cs7, b7, a7) := consistentReselect spec.mi cs7Raw
  let (cB, cA) ← reportAttack "T7_mx_1cycle_perturbation" "subtract_1_cycle_from_mx_winner" spec cs7 b7 a7 (b7 != aBest)
  totB := totB + cB; totA := totA + cA

  -- Attack 8: Nudge best 256-bit MX candidate down to 1.02x of bestVal (crossing the 3% min_gain threshold to flip 512b -> 256b!)
  let target256 := bestVal + (bestVal * 2) / 100
  let cs8Raw := claims.map (fun c =>
    if c.trec.idx == best256Idx then
      { c with trec := { c.trec with value := target256 } }
    else c)
  let (cs8, b8, a8) := consistentReselect spec.mi cs8Raw
  let (cB, cA) ← reportAttack "T8_mx_3pct_threshold_nudge" "nudge_256b_mx_within_3pct_to_flip_rd_width" spec cs8 b8 a8 (b8 != aBest)
  totB := totB + cB; totA := totA + cA

  -- Attack 9: Control — claim wrong winner (runner-up) WITHOUT modifying any table entry (both Level-B & Level-A must catch!)
  let (cB, cA) ← reportAttack "T9_wrong_winner_control" "claim_wrong_winner_on_untampered_table" spec claims (some subMxIdx) aAll true
  totB := totB + cB; totA := totA + cA

  -- Attack 10: Cut non-MX FP16 candidate cost by 90% and reselect (Level-B catches on table models, misses on Qwen request!)
  let cs10Raw := claims.map (fun c =>
    if c.trec.idx == fp16Idx then
      { c with trec := { c.trec with value := bestVal / 10 } }
    else c)
  let (cs10, b10, a10) := consistentReselect spec.mi cs10Raw
  let (cB, cA) ← reportAttack "T10_fp16_cost_tamper" "cut_fp16_candidate_cost_below_mx_winner" spec cs10 b10 a10 (b10 != aBest)
  totB := totB + cB; totA := totA + cA

  IO.println s!"TAMPER_SUMMARY model={modelName} total=10 levelB_caught={totB} levelA_caught={totA}"

private def runModelCheck (path : String) (reps : Nat) : IO UInt32 := do
  let content ← IO.FS.readFile path
  let mut board : Board := zcu102
  let mut modelName := ""
  let mut prec : Prec := .fp16
  let mut dw := false
  let mut mi : MInfo := { prec := .fp16, dw := false, gemm := true, conv := false }
  let mut tableToken : Nat := 0
  let mut objKind : ObjKind := .table
  let mut promptLen : Nat := 0
  let mut genLen : Nat := 0
  let mut cpu : CpuModel := {}
  let mut layers : Array MxLayer := #[]
  let mut cands : Array MxCandSpec := #[]
  let mut tierExpects : Array TierExpect := #[]
  let mut wTiers : Array MxTier := #[]
  let mut fullClaims : Array FullClaim := #[]
  let mut aBest : Option Nat := none
  let mut aAll : Option Nat := none

  for line in content.splitOn "\n" do
    let ws := (line.splitOn " ").filter (· ≠ "")
    let n (i : Nat) : Nat := (ws.getD i "0").toNat?.getD 0
    let oi (i : Nat) : Option Nat := optNat ((parseInt (ws.getD i "-1")).getD (-1))
    match ws.head? with
    | some "B" => board := ⟨n 1, n 2, n 3⟩
    | some "M" =>
      modelName := ws.getD 1 ""
      prec := if n 2 == 1 then .fp16 else .int8
      dw := n 3 == 1
      tableToken := n 5
      objKind := parseObjKind (ws.getD 6 "table")
      promptLen := n 7
      genLen := n 8
      cpu := parseCpuModel (ws.getD 9 "")
      mi := { mi with prec := prec, dw := dw }
    | some "I" => mi := { mi with gemm := n 1 == 1, conv := n 2 == 1 }
    | some "L" =>
      match parseLayerRow ws with
      | some ml => layers := layers.push ml
      | none    => IO.eprintln s!"unparsed layer: {line}"; return 2
    | some "K" =>
      -- K <idx> <usesMx> <fmtOk> <mxFmtsCsv> <layerFmtsCsv>
      let usesMx := n 2 == 1
      let fmtOk := n 3 == 1
      let mxFmts := parseMxFmtList (ws.getD 4 "-")
      let lStr := ws.getD 5 "-"
      let lFmts := if lStr == "-" then [] else (lStr.splitOn ",").map parseOptMxFmt
      cands := cands.push { usesMx := usesMx, fmtOk := fmtOk, mxFmts := mxFmts, layerFmts := lFmts }
    | some "T" =>
      -- T <globalTout> <pos> <rtl> <rows> <lanes> <rdDw> <nb> <wr> <dl> <wl> <cal> <hasArea> <lut> <ff> <dsp> <bram>
      let hasArea := n 12 == 1
      let areaOpt : Option MxArea := if hasArea then some ⟨n 13, n 14, n 15, n 16, false⟩ else none
      tierExpects := tierExpects.push {
        tout := n 1, pos := n 2, rtl := n 3 == 1, rows := n 4, lanes := n 5,
        rdDw := n 6, nb := n 7, wr := n 8 == 1, dl := oi 9, wl := oi 10, cal := n 11 == 1, area := areaOpt
      }
      -- Lean's own tier at (tout, pos) from mxTiers!
      let leanT := (mxTiers (n 1)).getD (n 2) default
      wTiers := wTiers.push leanT
    | some "X" =>
      -- X <idx> <tout> <tin> <buf> <cand> <tierIdx> <usesMx> <mxRd> <rdBits> <rdGw> <rdCw>
      --   <val> <luteq4> <budgetOk> <overTier> <cal> <fmtOk> <sel> <selAll>
      --   <tableAcc> <tableCpu> <decAcc> <decCpu> <pfAcc> <pfCpu> <req>
      let tr : TRec := {
        idx := n 1, tout := n 2, tin := n 3, buf := n 4, cand := n 5, tier := oi 6,
        usesMx := n 7 == 1, mxRd := n 8, rd := ⟨n 9, n 10, n 11⟩,
        value := n 12, luteq4 := oi 13, budgetOk := n 14 == 1, overTier := n 15 == 1,
        calibrated := n 16 == 1, fmtOk := n 17 == 1
      }
      fullClaims := fullClaims.push {
        claim := { trec := tr, sel := n 18 == 1, selAll := n 19 == 1 },
        tableAcc := n 20, tableCpu := n 21, decodeAcc := n 22, decodeCpu := n 23,
        prefillAcc := n 24, prefillCpu := n 25, request := n 26
      }
    | some "A" =>
      aBest := oi 1
      aAll := oi 2
    | _ => pure ()

  -- 1. Cross-check Lean's mxTiers against Python's dse.mx_tiers
  let mut tierMiss : Nat := 0
  for te in tierExpects do
    let lt := (mxTiers te.tout).getD te.pos default
    let areaOk := lt.area == te.area
    if lt.rtl != te.rtl || lt.rows != te.rows || lt.lanes != te.lanes || lt.rdDw != te.rdDw ||
       lt.busNarrow != te.nb || lt.weightReuse != te.wr || lt.datLog2 != te.dl || lt.wtLog2 != te.wl ||
       lt.calibrated != te.cal || !areaOk then
      tierMiss := tierMiss + 1
      if tierMiss ≤ 5 then
        IO.println s!"TIER_MISMATCH tout={te.tout} pos={te.pos} py_cal={te.cal} lean_cal={lt.calibrated} areaOk={areaOk}"

  let spec : MxModelSpec := {
    board := board, prec := prec, dw := dw, mi := mi, layers := layers.toList,
    tableToken := tableToken, objKind := objKind, promptLen := promptLen, genLen := genLen,
    cpu := cpu, cands := cands.toList, tiers := wTiers.toList
  }
  let fitTouts := (tiers (fun t => fits board prec dw t t none)).1

  -- 2. Cross-check every single candidate record on EVERY cost & area field
  let mut valMiss : Nat := 0
  let mut tblMiss : Nat := 0
  let mut decMiss : Nat := 0
  let mut pfMiss  : Nat := 0
  let mut reqMiss : Nat := 0
  let mut lutMiss : Nat := 0
  let mut budMiss : Nat := 0
  let mut selMiss : Nat := 0
  let mut mxCount : Nat := 0
  let mut nonMxCount : Nat := 0
  let mut sampleErrs : Array String := #[]

  for fc in fullClaims do
    let r := fc.claim.trec
    if r.tier.isSome then mxCount := mxCount + 1 else nonMxCount := nonMxCount + 1
    let cs := spec.cands.getD r.cand default
    let tierPricedOpt : Option MxTier :=
      r.tier.map (fun tid => mxTierPriced (spec.tiers.getD tid default) cs.mxFmts)
    let paired := spec.layers.zip (cs.layerFmts ++ List.replicate (spec.layers.length - cs.layerFmts.length) none)
    let obj := mxNetCost paired spec.tableToken spec.objKind spec.promptLen spec.genLen
                 spec.cpu cs.usesMx r.tout r.tin r.buf tierPricedOpt r.rd false
    let res := mxSocRes spec.board spec.prec spec.dw r.tout r.tin (bufArg spec.prec r.buf) tierPricedOpt r.rd
    let d := deriveMxRec spec fitTouts r
    if obj.value != r.value then
      valMiss := valMiss + 1
      if sampleErrs.size < 10 then
        sampleErrs := sampleErrs.push s!"VAL_MISMATCH idx={r.idx} tout={r.tout} cand={r.cand} tier={r.tier} rd={r.rd.bits}/{r.rd.gw}: py={r.value} lean={obj.value}"
    if obj.tableAcc != fc.tableAcc || obj.tableCpu != fc.tableCpu then
      tblMiss := tblMiss + 1
      if sampleErrs.size < 10 then
        sampleErrs := sampleErrs.push s!"TBL_MISMATCH idx={r.idx}: py=({fc.tableAcc},{fc.tableCpu}) lean=({obj.tableAcc},{obj.tableCpu})"
    if obj.decodeAcc != fc.decodeAcc || obj.decodeCpu != fc.decodeCpu then
      decMiss := decMiss + 1
      if sampleErrs.size < 10 then
        sampleErrs := sampleErrs.push s!"DEC_MISMATCH idx={r.idx}: py=({fc.decodeAcc},{fc.decodeCpu}) lean=({obj.decodeAcc},{obj.decodeCpu})"
    if obj.prefillAcc != fc.prefillAcc || obj.prefillCpu != fc.prefillCpu then
      pfMiss := pfMiss + 1
      if sampleErrs.size < 10 then
        sampleErrs := sampleErrs.push s!"PF_MISMATCH idx={r.idx}: py=({fc.prefillAcc},{fc.prefillCpu}) lean=({obj.prefillAcc},{obj.prefillCpu})"
    if obj.request != fc.request then
      reqMiss := reqMiss + 1
      if sampleErrs.size < 10 then
        sampleErrs := sampleErrs.push s!"REQ_MISMATCH idx={r.idx}: py={fc.request} lean={obj.request}"
    if res.luteq4 != r.luteq4 then
      lutMiss := lutMiss + 1
      if sampleErrs.size < 10 then
        sampleErrs := sampleErrs.push s!"LUTEQ4_MISMATCH idx={r.idx} tout={r.tout} tier={r.tier} rd={r.rd.bits}/{r.rd.gw}: py={r.luteq4} lean={res.luteq4}"
    if res.budgetOk != r.budgetOk then
      budMiss := budMiss + 1
      if sampleErrs.size < 10 then
        sampleErrs := sampleErrs.push s!"BUDGET_MISMATCH idx={r.idx} tout={r.tout} tier={r.tier}: py={r.budgetOk} lean={res.budgetOk}"
    if tLegal spec.mi false d != fc.claim.sel || tLegal spec.mi true d != fc.claim.selAll then
      selMiss := selMiss + 1
      if sampleErrs.size < 10 then
        sampleErrs := sampleErrs.push s!"LEGAL_MISMATCH idx={r.idx}: py=({fc.claim.sel},{fc.claim.selAll}) lean=({tLegal spec.mi false d},{tLegal spec.mi true d})"

  for e in sampleErrs do IO.println e

  let claims := fullClaims.toList.map (·.claim)
  let okA := checkLevelA spec claims aBest aAll
  let okB := checkLevelB spec claims aBest aAll

  IO.println s!"MODEL_CHECK model={modelName} total={fullClaims.size} mx={mxCount} non_mx={nonMxCount} tier_mismatches={tierMiss} val_mismatches={valMiss} tbl_mismatches={tblMiss} dec_mismatches={decMiss} pf_mismatches={pfMiss} req_mismatches={reqMiss} luteq4_mismatches={lutMiss} budget_mismatches={budMiss} legal_mismatches={selMiss} checkLevelA={okA} checkLevelB={okB} aBest={aBest} aAll={aAll}"

  -- 3. Time compiled Level-A MX verification (runtime-opaque salt prevents loop hoisting / CSE)
  let mut timesUs : Array Nat := #[]
  let mut passCnt : Nat := 0
  for _ in [0:reps] do
    let t0 ← IO.monoNanosNow
    let salt : Nat := if t0 == 0 then 1 else 0
    let spRun : MxModelSpec := { spec with board := { spec.board with lut := spec.board.lut + salt } }
    let ok := checkLevelA spRun claims aBest aAll
    if ok then passCnt := passCnt + 1
    let t1 ← IO.monoNanosNow
    timesUs := timesUs.push ((t1 - t0) / 1000)
  IO.println s!"TIMING model={modelName} reps={reps} ok={passCnt == reps} median_us={medianNat timesUs} min_us={minNat timesUs} max_us={maxNat timesUs}"

  -- 4. Controlled Level-A vs Level-B tamper-injection suite (10 attacks)
  runTamperSuite modelName spec claims aBest aAll

  let totalMiss := tierMiss + valMiss + tblMiss + decMiss + pfMiss + reqMiss + lutMiss + budMiss + selMiss
  return if totalMiss == 0 && okA then 0 else 1

def main (args : List String) : IO UInt32 := do
  match args with
  | ["layers", path] => runLayersCheck path
  | ["model", path] => runModelCheck path 7
  | ["model", path, rStr] => runModelCheck path (rStr.toNat?.getD 7)
  | _ =>
    IO.eprintln "usage: dsemx layers <cases.txt> | dsemx model <dump.txt> [reps]"
    return 2
