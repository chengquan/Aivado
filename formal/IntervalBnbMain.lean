import AivadoFormal.IntervalRegretCert

open Aivado Dse DseRd RegionBnb IntervalRegretCert

namespace IntervalBnbApp

def parseNat (s : String) : Nat := s.toNat?.getD 0

def parseLayerRow (ws : List String) : Option AnyLayer :=
  match ws with
  | "L" :: kStr :: rest =>
    let k := parseNat kStr
    if k ≤ 4 then
      match rest with
      | [cin, cout, h, w, ky, kx, st, im2, pk, alt] =>
        let kind := match k with
          | 0 => LKind.conv
          | 1 => LKind.convres
          | 2 => LKind.fc
          | 3 => LKind.pool
          | _ => LKind.dw
        some (.cnn {
          kind := kind, cin := parseNat cin, cout := parseNat cout,
          h := parseNat h, w := parseNat w, ky := parseNat ky, kx := parseNat kx,
          stride := parseNat st, im2col := parseNat im2 != 0,
          pack := max 1 (parseNat pk), avoidLoneTail := parseNat alt != 0, wtBits := 8 })
      | _ => none
    else if k == 5 then
      match rest with
      | [cin, cout, tok, rm] => some (.tf (.proj (parseNat cin) (parseNat cout) (parseNat tok) (parseNat rm)))
      | _ => none
    else if k == 6 then
      match rest with
      | [tok, wi, wo, f2w, heads, hd, qr, cph] =>
        some (.tf (.mvm (parseNat tok) (parseNat wi) (parseNat wo) (parseNat f2w != 0)
          (parseNat heads) (parseNat hd) (parseNat qr) (parseNat cph)))
      | _ => none
    else if k == 7 then
      match rest with
      | [tok, heads, qr] => some (.tf (.softmax (parseNat tok) (parseNat heads) (parseNat qr)))
      | _ => none
    else if k == 8 then
      match rest with
      | [tok, ch] => some (.tf (.ln (parseNat tok) (parseNat ch)))
      | _ => none
    else if k == 10 then
      match rest with
      | [cin, h, w, op, name] =>
        some (.tf (.elem (parseNat cin) (parseNat h) (parseNat w) (if op == "-" then "" else op) (if name == "-" then "" else name)))
      | _ => none
    else if k == 11 then
      some (.tf .skip)
    else none
  | _ => none

def parsePair (s : String) : Nat × Nat :=
  match s.splitOn ":" with
  | [a, b] => (parseNat a, parseNat b)
  | _ => (0, 0)

def parseInst (txt : String) : SocInst := Id.run do
  let mut board : Board := zcu102
  let mut bitsAx : List Nat := [64, 128, 256, 512]
  let mut engAxes : Array (List Nat) := #[]
  let mut specs : Array EngSpec := #[]
  let mut rules : Array ForbidBox := #[]
  let mut cuts : Array ForbidBox := #[]
  let mut inEng := false
  let mut curPrec := Prec.int8
  let mut curDw := false
  let mut curTun := true
  let mut curGemm := false
  let mut curConv := true
  let mut curAxT : List Nat := [8, 16, 32]
  let mut curAxTin : List Nat := [16, 32, 64]
  let mut curAxBuf : List Nat := [262144]
  let mut curAxGm : List Nat := [0]
  let mut curAxCw : List Nat := [256]
  let mut curLayers : Array AnyLayer := #[]
  for rawLine in txt.splitOn "\n" do
    let line := (rawLine.replace "\r" "").replace "\t" " "
    let ws := (line.splitOn " ").filter (fun s => !s.isEmpty)
    if ws.isEmpty || (ws.headD "").startsWith "#" then continue
    match ws with
    | ["BOARD", l, d, b] => board := ⟨parseNat l, parseNat d, parseNat b⟩
    | "BITS" :: rest => bitsAx := rest.map parseNat
    | ["ENG", pStr, dwStr, tunStr, gStr, cStr] =>
      inEng := true
      curPrec := if parseNat pStr == 0 then Prec.int8 else Prec.fp16
      curDw := parseNat dwStr != 0
      curTun := parseNat tunStr != 0
      curGemm := parseNat gStr != 0
      curConv := parseNat cStr != 0
      curLayers := #[]
    | "AX_T" :: rest => curAxT := rest.map parseNat
    | "AX_TIN" :: rest => curAxTin := rest.map parseNat
    | "AX_BUF" :: rest => curAxBuf := rest.map parseNat
    | "AX_GM" :: rest => curAxGm := rest.map parseNat
    | "AX_CW" :: rest => curAxCw := rest.map parseNat
    | "L" :: _ =>
      if let some ly := parseLayerRow ws then
        curLayers := curLayers.push ly
    | ["END_ENG"] =>
      if inEng then
        engAxes := engAxes.push curAxT |>.push curAxTin |>.push curAxBuf |>.push curAxGm |>.push curAxCw
        let mi : MInfo := { prec := curPrec, dw := curDw, gemm := curGemm, conv := curConv }
        specs := specs.push { prec := curPrec, dw := curDw, tun := curTun, mi := mi, layers := curLayers.toList }
        inEng := false
    | "RULE" :: rest => rules := rules.push (rest.map parsePair)
    | "CUT" :: rest => cuts := cuts.push (rest.map parsePair)
    | _ => pure ()
  return { board := board, axes := bitsAx :: engAxes.toList, specs := specs.toList, rules := rules.toList, cuts := cuts.toList }

def totalLayers (I : SocInst) : Nat := I.specs.foldl (fun acc sp => acc + sp.layers.length) 0

def boxVol (box : IdxBox) : Nat := box.foldl (fun acc iv => acc * (iv.2 - iv.1 + 1)) 1

def computeRanks (I : SocInst) : List (List Nat) := Id.run do
  let ax0 := I.axes.getD 0 [256]
  let probeBits := if ax0.contains 256 then 256 else ax0.getD (ax0.length / 2) 256
  let mut ranks : Array (List Nat) := #[]
  let mut e := 0
  for sp in I.specs do
    let base := 1 + 5 * e
    let axT := I.axes.getD base [16]
    let axTin := I.axes.getD (base + 1) [16]
    let axBuf := I.axes.getD (base + 2) [262144]
    let t := axT.getD (axT.length / 2) 16
    let tin := axTin.getD (axTin.length / 2) 16
    let buf := axBuf.getD (axBuf.length / 2) 262144
    let r : Rd := ⟨probeBits, 0, 256⟩
    let mut scored : Array (Nat × Nat) := #[]
    let mut i := 0
    for l in sp.layers do
      let c := layerBestRd l t tin buf r
      scored := scored.push (i, c)
      i := i + 1
    let sorted := scored.qsort (fun a b => a.2 > b.2)
    let mut rkArr : Array Nat := Array.replicate sp.layers.length 0
    let mut pos := 0
    for (origIdx, _) in sorted do
      rkArr := rkArr.set! origIdx pos
      pos := pos + 1
    ranks := ranks.push rkArr.toList
    e := e + 1
  return ranks.toList

def orderedLayersOf (I : SocInst) (ranks : List (List Nat)) : Array (Array AnyLayer) := Id.run do
  let mut res : Array (Array AnyLayer) := #[]
  for (sp, rk) in I.specs.zip ranks do
    let n := sp.layers.length
    let mut arr : Array AnyLayer := Array.replicate n (.tf .skip)
    for (l, r) in sp.layers.zip rk do
      if r < n then
        arr := arr.set! r l
    res := res.push arr
  return res

def maxEngLayers (ord : Array (Array AnyLayer)) : Nat :=
  ord.foldl (fun m a => max m a.size) 0

def incPrefixLB (I : SocInst) (ord : Array (Array AnyLayer)) (box : IdxBox)
    (stopPred : Nat → Bool) : Nat × Nat × Nat := Id.run do
  let (bLo, bHi) := boxBitsRange I.axes box
  let nEng := I.specs.length
  let mut eboxes : Array EngBox := Array.mkEmpty nEng
  for e in [:nEng] do
    eboxes := eboxes.push (engBoxOf I.axes box e)
  let kMax := maxEngLayers ord
  let mut lb := 0
  let mut evals := 0
  for k in [:kMax] do
    for e in [:nEng] do
      let arr := ord[e]!
      if h : k < arr.size then
        lb := lb + boxLayerLB arr[k] eboxes[e]! bLo bHi
        evals := evals + 1
    if stopPred lb then
      return (lb, k + 1, evals)
  return (lb, kMax, evals)

def chooseSplit (I : SocInst) (box : IdxBox) : Option (Nat × Nat) := Id.run do
  let boxArr := box.toArray
  let axesArr := I.axes.toArray
  let (bLo, bHi) := boxBitsRange I.axes box
  let (bi0, bi1) := boxArr[0]!
  if bi0 < bi1 then
    if bLo < 256 && 256 ≤ bHi then
      let ax0 := axesArr[0]!
      let mut cut := bi0
      for i in [bi0:bi1] do
        if ax0.getD i 0 < 256 then cut := i
      return some (0, cut)
  let mut e := 0
  for sp in I.specs do
    let base := 1 + 5 * e
    let (gm0, gm1) := boxArr[base + 3]!
    if gm0 < gm1 then
      let tLo := axisVal I.axes base boxArr[base]!.1
      let tHi := axisVal I.axes base boxArr[base]!.2
      if !sp.mi.gemm || bHi < 512 || tHi < 16 || 16 < tLo then
        return some (base + 3, gm0)
    let (cw0, cw1) := boxArr[base + 4]!
    if cw0 < cw1 then
      let tLo := axisVal I.axes base boxArr[base]!.1
      let tHi := axisVal I.axes base boxArr[base]!.2
      if !sp.mi.conv || sp.mi.dw || bHi < 512 || tHi < 32 || 32 < tLo then
        return some (base + 4, cw0)
    e := e + 1
  let mut bestAx : Option Nat := none
  let mut bestSpan : Nat := 0
  for eng in [:I.specs.length] do
    let base := 1 + 5 * eng
    for off in [0, 1] do
      let ax := base + off
      let (lo, hi) := boxArr[ax]!
      if lo < hi && hi - lo > bestSpan then
        bestSpan := hi - lo
        bestAx := some ax
  if let some ax := bestAx then
    let (lo, hi) := boxArr[ax]!
    return some (ax, (lo + hi) / 2)
  if bi0 < bi1 then
    return some (0, (bi0 + bi1) / 2)
  for eng in [:I.specs.length] do
    let base := 1 + 5 * eng
    for off in [3, 4] do
      let ax := base + off
      let (lo, hi) := boxArr[ax]!
      if lo < hi then
        return some (ax, (lo + hi) / 2)
  for eng in [:I.specs.length] do
    let ax := 1 + 5 * eng + 2
    let (lo, hi) := boxArr[ax]!
    if lo < hi then
      return some (ax, (lo + hi) / 2)
  return none

partial def countLegalBox (I : SocInst) (box : IdxBox) : Nat :=
  if boxInfeasRule I box || boxInfeasBudget I box then 0
  else if isSingleton box then
    if socLegal I (boxLoPt box) then 1 else 0
  else
    match chooseSplit I box with
    | none => if socLegal I (boxLoPt box) then 1 else 0
    | some (ax, cut) =>
      countLegalBox I (splitLeft box ax cut) + countLegalBox I (splitRight box ax cut)

structure HeapItem where
  lb : Nat
  box : IdxBox
  deriving Inhabited

structure MinHeap where
  data : Array HeapItem := #[]

def MinHeap.push (h : MinHeap) (x : HeapItem) : MinHeap := Id.run do
  let mut a := h.data.push x
  let mut i := a.size - 1
  while i > 0 do
    let p := (i - 1) / 2
    if a[i]!.lb < a[p]!.lb then
      let tmp := a[p]!
      a := a.set! p a[i]!
      a := a.set! i tmp
      i := p
    else
      break
  return { data := a }

def MinHeap.pop? (h : MinHeap) : Option (HeapItem × MinHeap) := Id.run do
  if h.data.isEmpty then return none
  let top := h.data[0]!
  let last := h.data[h.data.size - 1]!
  let mut a := h.data.pop
  if a.isEmpty then return some (top, { data := a })
  a := a.set! 0 last
  let mut i := 0
  while true do
    let l := 2 * i + 1
    let r := 2 * i + 2
    let mut smallest := i
    if l < a.size && a[l]!.lb < a[smallest]!.lb then smallest := l
    if r < a.size && a[r]!.lb < a[smallest]!.lb then smallest := r
    if smallest == i then break
    let tmp := a[i]!
    a := a.set! i a[smallest]!
    a := a.set! smallest tmp
    i := smallest
  return some (top, { data := a })

/-- Best-first Region B&B to find exact analytical minimum `(bestPt, bestEst)`. -/
def findMinEst (I : SocInst) (ord : Array (Array AnyLayer)) : Option (IdxPt × Nat) := Id.run do
  let bitsAx := I.axes.getD 0 []
  let mut best : Option (IdxPt × Nat) := none
  let root := rootBox I.axes
  for bi in [:bitsAx.length] do
    let b0 := setAt root 0 (bi, bi)
    let mut stack : Array IdxBox := #[b0]
    let mut found := false
    let mut steps := 0
    while !stack.isEmpty && !found && steps < 400 do
      let cur := stack[stack.size - 1]!
      stack := stack.pop
      steps := steps + 1
      if boxInfeasRule I cur || boxInfeasBudget I cur then continue
      if isSingleton cur then
        let pt := boxLoPt cur
        if socLegal I pt then
          let v := socCost I pt
          found := true
          best := match best with
            | none => some (pt, v)
            | some (_, bv) => if v < bv then some (pt, v) else best
      else
        if let some (ax, cut) := chooseSplit I cur then
          stack := stack.push (splitLeft cur ax cut)
          stack := stack.push (splitRight cur ax cut)
  let mut heap : MinHeap := {}
  let (lb0, _, _) := incPrefixLB I ord root (fun _ => false)
  heap := heap.push { lb := lb0, box := root }
  while true do
    let some (item, heap') := heap.pop? | break
    heap := heap'
    let box := item.box
    if boxInfeasRule I box || boxInfeasBudget I box then continue
    if let some (_, bv) := best then
      if bv ≤ item.lb then continue
    if isSingleton box then
      let pt := boxLoPt box
      if socLegal I pt then
        let v := socCost I pt
        best := match best with
          | none => some (pt, v)
          | some (_, bv) => if v < bv then some (pt, v) else best
    else
      match chooseSplit I box with
      | none => continue
      | some (ax, cut) =>
        for child in [splitLeft box ax cut, splitRight box ax cut] do
          if boxInfeasRule I child || boxInfeasBudget I child then continue
          let stop := fun (lb : Nat) => match best with | some (_, bv) => bv ≤ lb | none => false
          let (clb, _, _) := incPrefixLB I ord child stop
          if !stop clb then
            heap := heap.push { lb := clb, box := child }
  return best

/-- Build minimal verified `ITree` certifying all points outside `.survivor` leaves are either
    infeasible or provably strictly slower than `bestPt` under `InPhysBand loNum hiNum den`. -/
partial def buildIntervalTree (I : SocInst) (ord : Array (Array AnyLayer))
    (loNum hiNum den bestEst : Nat) (box : IdxBox) : ITree × Nat :=
  if boxInfeasRule I box then (.leaf .infeasRule, 0)
  else if boxInfeasBudget I box then (.leaf .infeasBudget, 0)
  else if isSingleton box then
    let pt := boxLoPt box
    if !socLegal I pt then (.leaf .infeasSingleton, 0)
    else
      let v := socCost I pt
      if intervalPruned loNum hiNum den bestEst v then
        (.leaf (.prunedSingleton v), totalLayers I)
      else
        (.leaf .survivor, totalLayers I)
  else
    let (lb, kUsed, ev) := incPrefixLB I ord box (fun x => intervalPruned loNum hiNum den bestEst x)
    if intervalPruned loNum hiNum den bestEst lb then
      (.leaf (.intervalBnd lb kUsed), ev)
    else
      match chooseSplit I box with
      | none =>
        let pt := boxLoPt box
        if !socLegal I pt then (.leaf .infeasSingleton, ev)
        else
          let v := socCost I pt
          if intervalPruned loNum hiNum den bestEst v then
            (.leaf (.prunedSingleton v), ev + totalLayers I)
          else
            (.leaf .survivor, ev + totalLayers I)
      | some (ax, cut) =>
        let (tl, evL) := buildIntervalTree I ord loNum hiNum den bestEst (splitLeft box ax cut)
        let (tr, evR) := buildIntervalTree I ord loNum hiNum den bestEst (splitRight box ax cut)
        (.node ax cut tl tr, ev + evL + evR)

structure IStats where
  nodes : Nat := 0
  leafInfeasRule : Nat := 0
  leafInfeasBudget : Nat := 0
  leafInfeasSingleton : Nat := 0
  leafIntervalBnd : Nat := 0
  leafPrunedSingleton : Nat := 0
  leafSurvivor : Nat := 0
  volInfeasRule : Nat := 0
  volInfeasBudget : Nat := 0
  volIntervalBndTotal : Nat := 0
  volIntervalBndLegal : Nat := 0
  volPrunedSingleton : Nat := 0
  volSurvivor : Nat := 0
  verifyLayerEvals : Nat := 0
  deriving Repr, Inhabited

def addIStats (a b : IStats) : IStats :=
  { nodes := 1 + a.nodes + b.nodes,
    leafInfeasRule := a.leafInfeasRule + b.leafInfeasRule,
    leafInfeasBudget := a.leafInfeasBudget + b.leafInfeasBudget,
    leafInfeasSingleton := a.leafInfeasSingleton + b.leafInfeasSingleton,
    leafIntervalBnd := a.leafIntervalBnd + b.leafIntervalBnd,
    leafPrunedSingleton := a.leafPrunedSingleton + b.leafPrunedSingleton,
    leafSurvivor := a.leafSurvivor + b.leafSurvivor,
    volInfeasRule := a.volInfeasRule + b.volInfeasRule,
    volInfeasBudget := a.volInfeasBudget + b.volInfeasBudget,
    volIntervalBndTotal := a.volIntervalBndTotal + b.volIntervalBndTotal,
    volIntervalBndLegal := a.volIntervalBndLegal + b.volIntervalBndLegal,
    volPrunedSingleton := a.volPrunedSingleton + b.volPrunedSingleton,
    volSurvivor := a.volSurvivor + b.volSurvivor,
    verifyLayerEvals := a.verifyLayerEvals + b.verifyLayerEvals }

partial def collectStats (I : SocInst) (box : IdxBox) : ITree → IStats
  | .leaf .infeasRule => { nodes := 1, leafInfeasRule := 1, volInfeasRule := boxVol box }
  | .leaf .infeasBudget => { nodes := 1, leafInfeasBudget := 1, volInfeasBudget := boxVol box }
  | .leaf .infeasSingleton => { nodes := 1, leafInfeasSingleton := 1 }
  | .leaf (.intervalBnd _ k) =>
    let nEng := I.specs.length
    { nodes := 1, leafIntervalBnd := 1,
      volIntervalBndTotal := boxVol box,
      volIntervalBndLegal := countLegalBox I box,
      verifyLayerEvals := k * nEng }
  | .leaf (.prunedSingleton _) =>
    { nodes := 1, leafPrunedSingleton := 1, volPrunedSingleton := 1,
      verifyLayerEvals := totalLayers I }
  | .leaf .survivor =>
    { nodes := 1, leafSurvivor := 1, volSurvivor := boxVol box }
  | .node ax cut l r =>
    addIStats (collectStats I (splitLeft box ax cut) l) (collectStats I (splitRight box ax cut) r)

/-- Signature `(bits, [t_0, tin_0, gm_0, cw_0, ...])` ignoring buffer size, to count distinct hardware arrays among survivors. -/
def archSig (I : SocInst) (pt : IdxPt) : List Nat := Id.run do
  let mut sig : Array Nat := #[axisVal I.axes 0 (pt.getD 0 0)]
  for e in [:I.specs.length] do
    let base := 1 + 5 * e
    sig := sig.push (axisVal I.axes base (pt.getD base 0))
    sig := sig.push (axisVal I.axes (base + 1) (pt.getD (base + 1) 0))
    sig := sig.push (axisVal I.axes (base + 3) (pt.getD (base + 3) 0))
    sig := sig.push (axisVal I.axes (base + 4) (pt.getD (base + 4) 0))
  return sig.toList

partial def collectSurvivors (I : SocInst) (box : IdxBox) (T : ITree) (acc : Array (IdxPt × Nat)) : Array (IdxPt × Nat) :=
  match T with
  | .leaf .survivor =>
    let pt := boxLoPt box
    acc.push (pt, socCost I pt)
  | .leaf _ => acc
  | .node ax cut l r =>
    let a1 := collectSurvivors I (splitLeft box ax cut) l acc
    collectSurvivors I (splitRight box ax cut) r a1

@[noinline]
def execVerifyRef (ref : IO.Ref (SocInst × List (List Nat) × Nat × Nat × Nat × IdxPt × ITree)) : IO Bool := do
  let (I, ranks, loNum, hiNum, den, bestPt, T) ← ref.get
  return verifyIntervalRegion I ranks loNum hiNum den bestPt T

def runBand (I : SocInst) (ranks : List (List Nat)) (ord : Array (Array AnyLayer))
    (bestPt : IdxPt) (bestEst : Nat) (nTotal nLegal : Nat)
    (label : String) (loNum hiNum den : Nat) : IO String := do
  let t0 ← IO.monoNanosNow
  let (T, buildEvals) := buildIntervalTree I ord loNum hiNum den bestEst (rootBox I.axes)
  let t1 ← IO.monoNanosNow
  let buildMs := Float.ofNat (t1 - t0) / 1.0e6
  -- Store inputs in an IO.Ref and invoke @[noinline] execVerifyRef so Lean 4 CANNOT hoist or CSE across timings!
  let ref ← IO.mkRef (I, ranks, loNum, hiNum, den, bestPt, T)
  let mut ok0 := false
  let mut times : Array Float := #[]
  for r in [:5] do
    let tv0 ← IO.monoNanosNow
    let ok ← execVerifyRef ref
    let tv1 ← IO.monoNanosNow
    if r == 0 then ok0 := ok
    else if ok != ok0 then throw (IO.userError "non-deterministic verify")
    times := times.push (Float.ofNat (tv1 - tv0) / 1.0e6)
  let sortedT := times.qsort (fun a b => a < b)
  let verifyMs := sortedT[2]!
  let st := collectStats I (rootBox I.axes) T
  let survs := collectSurvivors I (rootBox I.axes) T #[]
  -- Count unique non-buffer hardware architectures among survivors
  let mut uniqArch : Array (List Nat) := #[]
  let mut maxSurvEst := bestEst
  let mut runnerUpEst : Option Nat := none
  let bestArch := archSig I bestPt
  let mut runnerUpDiffArch : Option Nat := none
  for (pt, v) in survs do
    if v > maxSurvEst then maxSurvEst := v
    if pt != bestPt then
      runnerUpEst := match runnerUpEst with | none => some v | some old => some (min old v)
    let sg := archSig I pt
    if !uniqArch.contains sg then uniqArch := uniqArch.push sg
    if sg != bestArch then
      runnerUpDiffArch := match runnerUpDiffArch with | none => some v | some old => some (min old v)
  let prunedTotal := nTotal - st.volSurvivor
  let prunedLegal := nLegal - st.volSurvivor
  let prunedTotalPct := Float.ofNat prunedTotal * 100.0 / Float.ofNat (max 1 nTotal)
  let prunedLegalPct := Float.ofNat prunedLegal * 100.0 / Float.ofNat (max 1 nLegal)
  let boxPrunedLegalPct := Float.ofNat st.volIntervalBndLegal * 100.0 / Float.ofNat (max 1 nLegal)
  let verdict := if ok0 then "ACCEPT" else "REJECT"
  let ruStr := match runnerUpEst with | none => "null" | some v => toString v
  let rudaStr := match runnerUpDiffArch with | none => "null" | some v => toString v
  return "{" ++
    s!"\"band_label\": \"{label}\", " ++
    s!"\"loNum\": {loNum}, \"hiNum\": {hiNum}, \"den\": {den}, " ++
    s!"\"verify_verdict\": \"{verdict}\", " ++
    s!"\"N_configs\": {nTotal}, \"N_legal\": {nLegal}, " ++
    s!"\"best_est\": {bestEst}, " ++
    s!"\"survivor_legal_count\": {st.volSurvivor}, " ++
    s!"\"survivor_unique_archs\": {uniqArch.size}, " ++
    s!"\"pruned_total_configs\": {prunedTotal}, " ++
    s!"\"pruned_total_pct\": {prunedTotalPct}, " ++
    s!"\"pruned_legal_configs\": {prunedLegal}, " ++
    s!"\"pruned_legal_pct\": {prunedLegalPct}, " ++
    s!"\"box_interval_pruned_total\": {st.volIntervalBndTotal}, " ++
    s!"\"box_interval_pruned_legal\": {st.volIntervalBndLegal}, " ++
    s!"\"box_interval_pruned_legal_pct\": {boxPrunedLegalPct}, " ++
    s!"\"singleton_pruned_legal\": {st.volPrunedSingleton}, " ++
    s!"\"tree_nodes\": {st.nodes}, " ++
    s!"\"leaf_infeas_rule\": {st.leafInfeasRule}, " ++
    s!"\"leaf_infeas_budget\": {st.leafInfeasBudget}, " ++
    s!"\"leaf_infeas_singleton\": {st.leafInfeasSingleton}, " ++
    s!"\"leaf_interval_bnd\": {st.leafIntervalBnd}, " ++
    s!"\"leaf_pruned_singleton\": {st.leafPrunedSingleton}, " ++
    s!"\"leaf_survivor\": {st.leafSurvivor}, " ++
    s!"\"build_ms\": {buildMs}, " ++
    s!"\"verify_ms\": {verifyMs}, " ++
    s!"\"build_layer_evals\": {buildEvals}, " ++
    s!"\"verify_layer_evals\": {st.verifyLayerEvals}, " ++
    s!"\"max_survivor_est\": {maxSurvEst}, " ++
    s!"\"runner_up_est\": {ruStr}, " ++
    s!"\"runner_up_diff_arch_est\": {rudaStr}" ++
    "}"

def runSpace (name path : String) : IO String := do
  let txt ← IO.FS.readFile path
  let I := parseInst txt
  let nTotal := boxVol (rootBox I.axes)
  let nLegal := countLegalBox I (rootBox I.axes)
  let ranks := computeRanks I
  let ord := orderedLayersOf I ranks
  let some (bestPt, bestEst) := findMinEst I ord
    | throw (IO.userError s!"No legal point in {name}")
  let bands : List (String × Nat × Nat × Nat) := [
    ("exact_0pct", 1000, 1000, 1000),
    ("pm_5pct", 950, 1050, 1000),
    ("pm_8p1pct_lowo_mean", 919, 1081, 1000),
    ("pm_10pct", 900, 1100, 1000),
    ("pm_15pct", 850, 1150, 1000),
    ("pm_17p2pct_lowo_max", 828, 1172, 1000)
  ]
  let mut rows : Array String := #[]
  for (lbl, lo, hi, den) in bands do
    let r ← runBand I ranks ord bestPt bestEst nTotal nLegal lbl lo hi den
    rows := rows.push r
  let ptStr := "[" ++ ", ".intercalate (bestPt.map toString) ++ "]"
  return s!"\"{name}\": \{" ++
    s!"\"N_configs\": {nTotal}, \"N_legal\": {nLegal}, \"E_engines\": {I.specs.length}, " ++
    s!"\"total_layers\": {totalLayers I}, \"best_est\": {bestEst}, \"best_pt\": {ptStr}, " ++
    "\"bands\": [" ++ ",\n      ".intercalate rows.toList ++ "]}"

end IntervalBnbApp

def main : IO Unit := do
  let spaces : List (String × String) := [
    ("scale_1e3", "bench_data/scale_1e3.txt"),
    ("scale_1e4", "bench_data/scale_1e4.txt"),
    ("scale_1e5", "bench_data/scale_1e5.txt"),
    ("scale_1e6", "bench_data/scale_1e6.txt")
  ]
  let mut entries : Array String := #[]
  for (nm, p) in spaces do
    let s ← IntervalBnbApp.runSpace nm p
    entries := entries.push s
  IO.println ("{\n  " ++ ",\n  ".intercalate entries.toList ++ "\n}")
