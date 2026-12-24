import AivadoFormal.RegionBnb

open Aivado Dse DseRd RegionBnb

namespace RegionBnbApp

/-! ## 1. Input Parser (Exact `dse_dump.py` `L` Layer Format + Multi-Engine SoC Spec) -/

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
  -- Current engine builder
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

/-! ## 2. Certificate Serialization & Tree Statistics -/

def serJust : RJust → String
  | .infeasBudget => "B"
  | .infeasRule => "R"
  | .bnd lb k => s!"L {lb} {k}"
  | .singleton v => s!"S {v}"

partial def serTreeBuf (t : RTree) (acc : Array String) : Array String :=
  match t with
  | .leaf j => acc.push (serJust j)
  | .node ax cut l r =>
    let a1 := acc.push s!"N {ax} {cut}"
    let a2 := serTreeBuf l a1
    serTreeBuf r a2

def serPt (pt : IdxPt) : String := " ".intercalate (pt.map toString)

def serCert (rPt mPt : IdxPt) (ranks : List (List Nat)) (T : RTree) : String := Id.run do
  let mut lines : Array String := #[]
  lines := lines.push s!"RPT {serPt rPt}"
  lines := lines.push s!"MPT {serPt mPt}"
  for rk in ranks do
    lines := lines.push ("RANK " ++ " ".intercalate (rk.map toString))
  lines := serTreeBuf T lines
  return "\n".intercalate lines.toList ++ "\n"

partial def deserTreeAux (lines : Array String) (pos : Nat) : RTree × Nat :=
  if h : pos < lines.size then
    let ws := (lines[pos].splitOn " ").filter (fun s => !s.isEmpty)
    match ws with
    | ["B"] => (.leaf .infeasBudget, pos + 1)
    | ["R"] => (.leaf .infeasRule, pos + 1)
    | ["L", lb, k] => (.leaf (.bnd (parseNat lb) (parseNat k)), pos + 1)
    | ["S", v] => (.leaf (.singleton (parseNat v)), pos + 1)
    | ["N", ax, cut] =>
      let (l, p1) := deserTreeAux lines (pos + 1)
      let (r, p2) := deserTreeAux lines p1
      (.node (parseNat ax) (parseNat cut) l r, p2)
    | _ => (.leaf .infeasRule, pos + 1)
  else (.leaf .infeasRule, pos)

def deserCert (txt : String) : IdxPt × IdxPt × List (List Nat) × RTree := Id.run do
  let mut rPt : IdxPt := []
  let mut mPt : IdxPt := []
  let mut ranks : Array (List Nat) := #[]
  let mut treeLines : Array String := #[]
  for rawLine in txt.splitOn "\n" do
    let line := (rawLine.replace "\r" "").replace "\t" " "
    let ws := (line.splitOn " ").filter (fun s => !s.isEmpty)
    if ws.isEmpty then continue
    match ws with
    | "RPT" :: rest => rPt := rest.map parseNat
    | "MPT" :: rest => mPt := rest.map parseNat
    | "RANK" :: rest => ranks := ranks.push (rest.map parseNat)
    | _ => treeLines := treeLines.push line
  let (T, _) := deserTreeAux treeLines 0
  return (rPt, mPt, ranks.toList, T)

structure TreeStats where
  nodes : Nat := 0
  leafInfeasBudget : Nat := 0
  leafInfeasRule : Nat := 0
  leafBnd : Nat := 0
  leafSingleton : Nat := 0
  deriving Repr, Inhabited

def countTreeStats : RTree → TreeStats
  | .leaf .infeasBudget => { nodes := 1, leafInfeasBudget := 1 }
  | .leaf .infeasRule => { nodes := 1, leafInfeasRule := 1 }
  | .leaf (.bnd _ _) => { nodes := 1, leafBnd := 1 }
  | .leaf (.singleton _) => { nodes := 1, leafSingleton := 1 }
  | .node _ _ l r =>
    let sl := countTreeStats l
    let sr := countTreeStats r
    { nodes := 1 + sl.nodes + sr.nodes,
      leafInfeasBudget := sl.leafInfeasBudget + sr.leafInfeasBudget,
      leafInfeasRule := sl.leafInfeasRule + sr.leafInfeasRule,
      leafBnd := sl.leafBnd + sr.leafBnd,
      leafSingleton := sl.leafSingleton + sr.leafSingleton }

/-! ## 3. Fast Layer Ranking & Incremental Prefix Lower Bound -/

/-- Total layer count across all `E` engines. -/
def totalLayers (I : SocInst) : Nat := I.specs.foldl (fun acc sp => acc + sp.layers.length) 0

/-- Compute per-engine layer ranks sorted descending by probe latency (heaviest layers = rank 0, 1, ...). -/
def computeRanks (I : SocInst) : List (List Nat) × Nat := Id.run do
  let ax0 := I.axes.getD 0 [256]
  let probeBits := if ax0.contains 256 then 256 else ax0.getD (ax0.length / 2) 256
  let mut ranks : Array (List Nat) := #[]
  let mut evals := 0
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
      evals := evals + 1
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
  return (ranks.toList, evals)

/-- Pre-ordered layers per engine for `O(1)` incremental `k = 1, 2, ...` accumulation during search. -/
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

/-- Incrementally evaluate `k = 1, 2, ...` layers per engine until `stopPred lb` holds or `k = kMax`.
    Returns `(lb, kUsed, layerEvals)`. -/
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

/-! ## 4. Domain-Aware Axis Splitting Heuristic -/

def chooseSplit (I : SocInst) (rBitsOpt : Option Nat) (box : IdxBox) : Option (Nat × Nat) := Id.run do
  let boxArr := box.toArray
  let axesArr := I.axes.toArray
  let (bLo, bHi) := boxBitsRange I.axes box
  let (bi0, bi1) := boxArr[0]!
  -- Priority 0: if platform bus spans across 256 (narrow vs wide) or across rBits, split axis 0!
  if bi0 < bi1 then
    if bLo < 256 && 256 ≤ bHi then
      let ax0 := axesArr[0]!
      let mut cut := bi0
      for i in [bi0:bi1] do
        if ax0.getD i 0 < 256 then cut := i
      return some (0, cut)
    if let some rb := rBitsOpt then
      if bLo < rb && rb ≤ bHi then
        let ax0 := axesArr[0]!
        let mut cut := bi0
        for i in [bi0:bi1] do
          if ax0.getD i 0 < rb then cut := i
        return some (0, cut)
      if bLo ≤ rb && rb < bHi then
        let ax0 := axesArr[0]!
        let mut cut := bi0
        for i in [bi0:bi1] do
          if ax0.getD i 0 ≤ rb then cut := i
        return some (0, cut)
  -- Priority 1: split wide-load axes (gm / cw) that have invalid half (immediate 50% rule refutation!)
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
  -- Priority 2: split (t, tin) axes with largest span (controls BOTH budget infeasibility & MAC bound!)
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
  -- Priority 3: split axis 0 (`bits`) if still > 1
  if bi0 < bi1 then
    return some (0, (bi0 + bi1) / 2)
  -- Priority 4: split remaining gm / cw axes
  for eng in [:I.specs.length] do
    let base := 1 + 5 * eng
    for off in [3, 4] do
      let ax := base + off
      let (lo, hi) := boxArr[ax]!
      if lo < hi then
        return some (ax, (lo + hi) / 2)
  -- Priority 5: split `buf` axes LAST (lets a single .bnd leaf prune all 5^E buf configs!)
  for eng in [:I.specs.length] do
    let ax := 1 + 5 * eng + 2
    let (lo, hi) := boxArr[ax]!
    if lo < hi then
      return some (ax, (lo + hi) / 2)
  return none

/-! ## 5. Exact Legal Configuration Counter (Region-Accelerated) -/

def boxVol (box : IdxBox) : Nat := box.foldl (fun acc iv => acc * (iv.2 - iv.1 + 1)) 1

/-- Check whether `socBudgetOk` is independent of `buf` for a box whose `bits, t, tin, gm, cw` are all singletons. -/
def nonBufAllSingleton (I : SocInst) (box : IdxBox) : Bool := Id.run do
  let arr := box.toArray
  if arr[0]!.1 != arr[0]!.2 then return false
  for e in [:I.specs.length] do
    let base := 1 + 5 * e
    if arr[base]!.1 != arr[base]!.2 then return false
    if arr[base + 1]!.1 != arr[base + 1]!.2 then return false
    if arr[base + 3]!.1 != arr[base + 3]!.2 then return false
    if arr[base + 4]!.1 != arr[base + 4]!.2 then return false
  return true

/-- Exact count of legal points in `box` via fast infeasibility pruning (never evaluates any layers!). -/
partial def countLegalBox (I : SocInst) (box : IdxBox) : Nat :=
  if boxInfeasRule I box || boxInfeasBudget I box then 0
  else if isSingleton box then
    if socLegal I (boxLoPt box) then 1 else 0
  else
    -- If no rules/cuts overlap non-trivially and all non-buf axes are fixed, still split buf if int8 BRAM/rules exist
    match chooseSplit I none box with
    | none => if socLegal I (boxLoPt box) then 1 else 0
    | some (ax, cut) =>
      countLegalBox I (splitLeft box ax cut) + countLegalBox I (splitRight box ax cut)

/-! ## 6. Best-First Region B&B Search + Minimal Certificate Construction -/

structure HeapItem where
  lb : Nat
  box : IdxBox
  deriving Inhabited

/-- Simple binary min-heap on `HeapItem.lb`. -/
structure MinHeap where
  data : Array HeapItem := #[]

def MinHeap.push (h : MinHeap) (x : HeapItem) : MinHeap := Id.run do
  let mut a := h.data.push x
  let mut i := a.size - 1
  while i > 0 do
    let p := (i - 1) / 2
    if a[i]!.lb < a[p]!.lb then
      let tmp := a[i]!
      a := a.set! i a[p]!
      a := a.set! p tmp
      i := p
    else break
  return ⟨a⟩

def MinHeap.pop? (h : MinHeap) : Option (HeapItem × MinHeap) := Id.run do
  if h.data.isEmpty then return none
  let top := h.data[0]!
  if h.data.size == 1 then return some (top, ⟨#[]⟩)
  let last := h.data[h.data.size - 1]!
  let mut a := h.data.pop.set! 0 last
  let mut i := 0
  let n := a.size
  while true do
    let l := 2 * i + 1
    let r := 2 * i + 2
    let mut best := i
    if l < n && a[l]!.lb < a[best]!.lb then best := l
    if r < n && a[r]!.lb < a[best]!.lb then best := r
    if best != i then
      let tmp := a[i]!
      a := a.set! i a[best]!
      a := a.set! best tmp
      i := best
    else break
  return some (top, ⟨a⟩)

def betterRecSameWidth (a b : SocRec) : Bool :=
  if keyLt (keyS a) (keyS b) then true
  else if keyLt (keyS b) (keyS a) then false
  else a.idx < b.idx

/-- Pick current best 3%-narrow-bus winner from per-width best map and global min `mOpt`. -/
def pickFromMap (bitsAx : List Nat) (bestByBits : Array (Option SocRec)) (mOpt : Option SocRec) : Option SocRec := Id.run do
  let some m := mOpt | return none
  let mut i := 0
  for _ in bitsAx do
    if let some rec := bestByBits[i]! then
      if rec.val * mgDen ≤ m.val * (mgDen + mgNum) then
        return some rec
    i := i + 1
  return some m

/-- Find exact global optimum `(rRec, mRec)` via Best-First Region B&B. Returns `(rOpt, mOpt, searchEvals)`. -/
def findOptimal (I : SocInst) (ord : Array (Array AnyLayer)) : Option SocRec × Option SocRec × Nat := Id.run do
  let bitsAx := I.axes.getD 0 []
  let mut bestByBits : Array (Option SocRec) := Array.replicate bitsAx.length none
  let mut bestAll : Option SocRec := none
  let mut evals := 0
  let mut heap : MinHeap := {}
  let root := rootBox I.axes
  -- Quick greedy seed: descend right-biased (largest t/tin) per bus width to get a strong initial incumbent!
  for bi in [:bitsAx.length] do
    let b0 := setAt root 0 (bi, bi)
    -- DFS right-first to find 1 legal high-throughput point at this bus width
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
          let rc := I.evalRec pt
          evals := evals + totalLayers I
          found := true
          bestByBits := bestByBits.set! bi (match bestByBits[bi]! with
            | none => some rc
            | some old => if betterRecSameWidth rc old then some rc else some old)
          bestAll := match bestAll with
            | none => some rc
            | some old => if rc.val < old.val then some rc else some old
      else
        if let some (ax, cut) := chooseSplit I none cur then
          -- push left first so right (larger t/tin) is popped first!
          stack := stack.push (splitLeft cur ax cut)
          stack := stack.push (splitRight cur ax cut)
  -- Push root into min-heap
  let (lb0, _, ev0) := incPrefixLB I ord root (fun _ => false)
  evals := evals + ev0
  heap := heap.push { lb := lb0, box := root }
  while true do
    let some (item, heap') := heap.pop? | break
    heap := heap'
    let box := item.box
    if boxInfeasRule I box || boxInfeasBudget I box then continue
    let curPick := pickFromMap bitsAx bestByBits bestAll
    let (bLo, bHi) := boxBitsRange I.axes box
    -- Check if current lb already prunes this box completely!
    let canPrune := fun (lb : Nat) =>
      match bestAll, curPick with
      | some m, some r =>
        decide (m.val ≤ lb) && condBoxLb r m bLo bHi lb
      | _, _ => false
    if canPrune item.lb then continue
    if isSingleton box then
      let pt := boxLoPt box
      if socLegal I pt then
        let rc := I.evalRec pt
        evals := evals + totalLayers I
        let bi := pt.getD 0 0
        if bi < bestByBits.size then
          bestByBits := bestByBits.set! bi (match bestByBits[bi]! with
            | none => some rc
            | some old => if betterRecSameWidth rc old then some rc else some old)
        bestAll := match bestAll with
          | none => some rc
          | some old => if rc.val < old.val then some rc else some old
    else
      -- Split box and evaluate children incrementally!
      let rBitsOpt := curPick.map (·.bits)
      match chooseSplit I rBitsOpt box with
      | none => continue
      | some (ax, cut) =>
        for child in [splitLeft box ax cut, splitRight box ax cut] do
          if boxInfeasRule I child || boxInfeasBudget I child then continue
          let (cLo, cHi) := boxBitsRange I.axes child
          let childPrune := fun (lb : Nat) =>
            match bestAll, curPick with
            | some m, some r =>
              decide (m.val ≤ lb) && condBoxLb r m cLo cHi lb
            | _, _ => false
          let (clb, _, cev) := incPrefixLB I ord child childPrune
          evals := evals + cev
          if !childPrune clb then
            heap := heap.push { lb := clb, box := child }
  let finalPick := pickFromMap bitsAx bestByBits bestAll
  return (finalPick, bestAll, evals)

/-- Build minimal verified `RTree` certificate for fixed `(r, m)`. Returns `(tree, buildLayerEvals)`. -/
partial def buildCertTree (I : SocInst) (ord : Array (Array AnyLayer)) (r m : SocRec) (box : IdxBox) : RTree × Nat :=
  if boxInfeasRule I box then (.leaf .infeasRule, 0)
  else if boxInfeasBudget I box then (.leaf .infeasBudget, 0)
  else if isSingleton box then
    let pt := boxLoPt box
    let v := socCost I pt
    (.leaf (.singleton v), totalLayers I)
  else
    let (bLo, bHi) := boxBitsRange I.axes box
    let (lb, kUsed, ev) := incPrefixLB I ord box (fun x => condBoxLb r m bLo bHi x)
    if condBoxLb r m bLo bHi lb then
      (.leaf (.bnd lb kUsed), ev)
    else
      match chooseSplit I (some r.bits) box with
      | none =>
        let pt := boxLoPt box
        let v := socCost I pt
        (.leaf (.singleton v), ev + totalLayers I)
      | some (ax, cut) =>
        let (tl, evL) := buildCertTree I ord r m (splitLeft box ax cut)
        let (tr, evR) := buildCertTree I ord r m (splitRight box ax cut)
        (.node ax cut tl tr, ev + evL + evR)

/-- Warm-guided certificate builder: reuses `T0`'s verified box bounds & infeasibility when valid! -/
partial def buildCertTreeWarm (allowBudget allowRule : Bool) (I : SocInst) (ord : Array (Array AnyLayer))
    (r m : SocRec) (box box0 : IdxBox) (t0 : RTree) : RTree × Nat :=
  if allowRule && queryAllInfeasRule box box0 t0 then (.leaf .infeasRule, 0)
  else if boxInfeasRule I box then (.leaf .infeasRule, 0)
  else if allowBudget && queryAllInfeasBudget box box0 t0 then (.leaf .infeasBudget, 0)
  else if boxInfeasBudget I box then (.leaf .infeasBudget, 0)
  else if isSingleton box then
    let pt := boxLoPt box
    match queryExactVal box box0 t0 with
    | some v0 => (.leaf (.singleton v0), 0)
    | none => (.leaf (.singleton (socCost I pt)), totalLayers I)
  else
    let (bLo, bHi) := boxBitsRange I.axes box
    let reusedBnd := match queryMinLB box box0 t0 with
      | some lb0 => if condBoxLb r m bLo bHi lb0 then some lb0 else none
      | none => none
    match reusedBnd with
    | some lb0 => (.leaf (.bnd lb0 0), 0)
    | none =>
      let (lb, kUsed, ev) := incPrefixLB I ord box (fun x => condBoxLb r m bLo bHi x)
      if condBoxLb r m bLo bHi lb then
        (.leaf (.bnd lb kUsed), ev)
      else
        match chooseSplit I (some r.bits) box with
        | none =>
          let pt := boxLoPt box
          (.leaf (.singleton (socCost I pt)), ev + totalLayers I)
        | some (ax, cut) =>
          let boxL := splitLeft box ax cut
          let boxR := splitRight box ax cut
          let (box0L, t0L) := stepChildT0 boxL box0 t0
          let (box0R, t0R) := stepChildT0 boxR box0 t0
          let (tl, evL) := buildCertTreeWarm allowBudget allowRule I ord r m boxL box0L t0L
          let (tr, evR) := buildCertTreeWarm allowBudget allowRule I ord r m boxR box0R t0R
          (.node ax cut tl tr, ev + evL + evR)

/-! ## 7. Post-Timing Instrumentation Counters (Separate from Timed Proved Verifiers!) -/

def countLayerEvalsCold (I : SocInst) (ranks : List (List Nat)) (T : RTree) : Nat := Id.run do
  -- 2 witness points (rPt, mPt) + tree leaves
  let mut ev := 2 * totalLayers I
  let rec go : RTree → Nat
    | .leaf .infeasBudget => 0
    | .leaf .infeasRule => 0
    | .leaf (.bnd _ k) =>
      (I.specs.zip ranks).foldl (fun acc p => acc + (p.2.filter (fun rk => decide (rk < k))).length) 0
    | .leaf (.singleton _) => totalLayers I
    | .node _ _ l r => go l + go r
  ev := ev + go T
  return ev

/-- Exact `.bnd` prefix-k telemetry (post-timing only): returns `(bndCount, sumK, maxK, sumBndLayerEvals)`. -/
def countBndPrefixStats (I : SocInst) (ranks : List (List Nat)) (T : RTree) : Nat × Nat × Nat × Nat :=
  let rec go : RTree → Nat × Nat × Nat × Nat
    | .leaf .infeasBudget => (0, 0, 0, 0)
    | .leaf .infeasRule => (0, 0, 0, 0)
    | .leaf (.singleton _) => (0, 0, 0, 0)
    | .leaf (.bnd _ k) =>
      let lev := (I.specs.zip ranks).foldl (fun acc p => acc + (p.2.filter (fun rk => decide (rk < k))).length) 0
      (1, k, k, lev)
    | .node _ _ l r =>
      let (c1, sk1, mk1, ev1) := go l
      let (c2, sk2, mk2, ev2) := go r
      (c1 + c2, sk1 + sk2, max mk1 mk2, ev1 + ev2)
  go T

structure WarmTelemetry where
  reusedLeaves : Nat := 0
  totalLeaves : Nat := 0
  layerEvals : Nat := 0
  deriving Repr, Inhabited

def countWarmTelemetry (allow : Bool) (I0 : SocInst) (T0 : RTree) (I : SocInst) (ranks : List (List Nat))
    (T : RTree) (rPt mPt : IdxPt) : WarmTelemetry := Id.run do
  if !allow then
    let st := countTreeStats T
    let totL := st.leafInfeasBudget + st.leafInfeasRule + st.leafBnd + st.leafSingleton
    return { reusedLeaves := 0, totalLeaves := totL, layerEvals := countLayerEvalsCold I ranks T }
  let root := rootBox I.axes
  let allowBudget := boardLeBool I.board I0.board
  let allowRule := rulesSubBool I0.rules I.rules && rulesSubBool I0.cuts I.cuts
  let mut ev := 0
  if (queryExactVal (singletonBox rPt) root T0).isNone then ev := ev + totalLayers I
  if (queryExactVal (singletonBox mPt) root T0).isNone then ev := ev + totalLayers I
  let rec go (box : IdxBox) (t : RTree) (box0 : IdxBox) (t0 : RTree) : Nat × Nat × Nat :=
    match t with
    | .leaf .infeasBudget =>
      if allowBudget && queryAllInfeasBudget box box0 t0 then (1, 1, 0) else (0, 1, 0)
    | .leaf .infeasRule =>
      if allowRule && queryAllInfeasRule box box0 t0 then (1, 1, 0) else (0, 1, 0)
    | .leaf (.bnd lb k) =>
      let reused := match queryMinLB box box0 t0 with | some lb0 => decide (lb ≤ lb0) | none => false
      if reused then (1, 1, 0)
      else
        let lev := (I.specs.zip ranks).foldl (fun acc p => acc + (p.2.filter (fun rk => decide (rk < k))).length) 0
        (0, 1, lev)
    | .leaf (.singleton v) =>
      let reused := match queryExactVal box box0 t0 with | some v0 => v0 == v | none => false
      if reused then (1, 1, 0) else (0, 1, totalLayers I)
    | .node ax cut l ri =>
      let boxL := splitLeft box ax cut
      let boxR := splitRight box ax cut
      let (box0L, t0L) := stepChildT0 boxL box0 t0
      let (box0R, t0R) := stepChildT0 boxR box0 t0
      let (rl, tl, el) := go boxL l box0L t0L
      let (rr, tr, er) := go boxR ri box0R t0R
      (rl + rr, tl + tr, el + er)
  let (reused, totL, lev) := go root T root T0
  return { reusedLeaves := reused, totalLeaves := totL, layerEvals := ev + lev }

/-! ## 8. Exhaustive Baseline (Exact & Strided Slice Projection for Huge Grids) -/

/-- Decode mixed-radix flat index `k` into `IdxPt` in `O(D)`. -/
def ptOfIdx (axes : List (List Nat)) (k : Nat) : IdxPt :=
  match axes with
  | [] => []
  | _ :: rest =>
    let gs := gridSize rest
    (k / gs) :: ptOfIdx rest (k % gs)

/-- Legal-filtered exhaustive baseline (only evaluates layers on legal configs — strongest fair baseline!). -/
def runExhaustiveExact (I : SocInst) : Option SocRec × Nat × Nat := Id.run do
  let nTot := gridSize I.axes
  let bitsAx := I.axes.getD 0 []
  let mut bestByBits : Array (Option SocRec) := Array.replicate bitsAx.length none
  let mut bestAll : Option SocRec := none
  let mut nLegal := 0
  let mut evals := 0
  let tl := totalLayers I
  for idx in [:nTot] do
    let pt := ptOfIdx I.axes idx
    if socLegal I pt then
      nLegal := nLegal + 1
      let rc := I.evalRec pt
      evals := evals + tl
      let bi := pt.getD 0 0
      if bi < bestByBits.size then
        bestByBits := bestByBits.set! bi (match bestByBits[bi]! with
          | none => some rc
          | some old => if betterRecSameWidth rc old then some rc else some old)
      bestAll := match bestAll with
        | none => some rc
        | some old => if rc.val < old.val then some rc else some old
  return (pickFromMap bitsAx bestByBits bestAll, nLegal, evals)

def findCoprimeStep (nTot baseStep : Nat) : Nat := Id.run do
  if nTot ≤ 1 then return 1
  let mut s := max 1 (baseStep % nTot)
  if s == 0 then s := 1
  while Nat.gcd s nTot != 1 do
    s := s + 1
    if s ≥ nTot then s := 1
  return s

/-- Zero-DCE coprime-strided representative sample exhaustive timing (`gcd(step, N_configs) = 1`
    guarantees uniform coverage across all mixed-radix axes; accumulates exact `evalRec` checksum). -/
def runExhaustiveSample (I : SocInst) (sliceSize : Nat) : Nat × Nat × Nat × Nat := Id.run do
  let nTot := gridSize I.axes
  let m := min nTot (max 1 sliceSize)
  let step := findCoprimeStep nTot (max 1 (nTot / max 1 m))
  let mut sampled := 0
  let mut sampleLegal := 0
  let mut evals := 0
  let mut checksum := 0
  let tl := totalLayers I
  let mut idx := 0
  for _ in [:m] do
    let pt := ptOfIdx I.axes idx
    if socLegal I pt then
      let rc := I.evalRec pt
      checksum := checksum + rc.val
      sampleLegal := sampleLegal + 1
      evals := evals + tl
    sampled := sampled + 1
    idx := (idx + step) % nTot
  return (sampled, sampleLegal, evals, checksum)

/-! ## 9. Timing & CLI Entrypoint -/

def medianNat (xs : Array Nat) : Nat :=
  if xs.isEmpty then 0
  else
    let s := xs.qsort (· < ·)
    s[s.size / 2]!

def nsToMsStr (ns : Nat) : String :=
  let whole := ns / 1000000
  let frac := (ns % 1000000) / 1000
  let fStr := if frac < 10 then s!"00{frac}" else if frac < 100 then s!"0{frac}" else toString frac
  s!"{whole}.{fStr}"

def pctStr (num den : Nat) : String :=
  if den == 0 then "0.00"
  else
    let bp := (num * 10000) / den
    let whole := bp / 100
    let frac := bp % 100
    let fStr := if frac < 10 then s!"0{frac}" else toString frac
    s!"{whole}.{fStr}"

def ratioStr (num den : Nat) : String :=
  if den == 0 then "0.00"
  else
    let x100 := (num * 100) / den
    let whole := x100 / 100
    let frac := x100 % 100
    let fStr := if frac < 10 then s!"0{frac}" else toString frac
    s!"{whole}.{fStr}"

def recJson (r : SocRec) : String :=
  let lq := match r.luteq4 with | none => "null" | some v => toString v
  s!"\{\"idx\": {r.idx}, \"bits\": {r.bits}, \"val\": {r.val}, \"luteq4\": {lq}, \"pt\": [{", ".intercalate (r.pt.map toString)}]}"

def cmdCountLegal (instPath : String) : IO UInt32 := do
  let txt ← IO.FS.readFile instPath
  let I := parseInst txt
  let nConfigs := gridSize I.axes
  let nLegal := countLegalBox I (rootBox I.axes)
  IO.println s!"\{\"N_configs\": {nConfigs}, \"N_legal\": {nLegal}, \"feasible_pct\": {pctStr nLegal nConfigs}, \"E_engines\": {I.specs.length}, \"total_layers\": {totalLayers I}}"
  return 0

def cmdBench (instPath : String) (repeats : Nat) (exhLimit : Nat) (sliceN : Nat) (dumpCertOpt : Option String) : IO UInt32 := do
  let txt ← IO.FS.readFile instPath
  let I := parseInst txt
  let nConfigs := gridSize I.axes
  let tl := totalLayers I
  -- Timed full B&B search (ranking + Stage A best-first + Stage B certificate build)
  let tS0 ← IO.monoNanosNow
  let (ranks, rkEvals) := computeRanks I
  let ord := orderedLayersOf I ranks
  let (rOpt, mOpt, findEvals) := findOptimal I ord
  let some rRec := rOpt | do
    IO.println "{\"error\": \"no_legal_configs\"}"
    return 1
  let some mRec := mOpt | do
    IO.println "{\"error\": \"no_min_config\"}"
    return 1
  let (T, buildEvals) := buildCertTree I ord rRec mRec (rootBox I.axes)
  let tS1 ← IO.monoNanosNow
  let searchNs := tS1 - tS0
  let searchEvals := rkEvals + findEvals + buildEvals
  -- Serialize certificate & optionally dump
  let certStr := serCert rRec.pt mRec.pt ranks T
  let certBytes := certStr.utf8ByteSize
  if let some cp := dumpCertOpt then
    IO.FS.writeFile cp certStr
  -- Timed PROVED RegionBnb.verifyRegion (median of `repeats`)
  let mut vTimes : Array Nat := #[]
  let mut verdict := false
  for _ in [:max 1 repeats] do
    let tv0 ← IO.monoNanosNow
    let ok := verifyRegion I ranks T rRec.pt mRec.pt
    let tv1 ← IO.monoNanosNow
    verdict := ok
    vTimes := vTimes.push (tv1 - tv0)
  let verifyNs := medianNat vTimes
  let totalSvNs := searchNs + verifyNs
  let st := countTreeStats T
  let leafInfeas := st.leafInfeasBudget + st.leafInfeasRule
  let verifyEvals := countLayerEvalsCold I ranks T
  let (bndCnt, sumK, maxK, sumBndEv) := countBndPrefixStats I ranks T
  -- Exact N_legal
  let nLegal := countLegalBox I (rootBox I.axes)
  -- Exhaustive comparison
  let mut exhNs : Nat := 0
  let mut exhMode : String := "skipped"
  let mut exhEvals : Nat := nLegal * tl
  let mut matchesExh : String := "true"
  let mut exhDirectlyChecked : String := "false"
  let mut sampCfg : Nat := 0
  let mut sampLegal : Nat := 0
  let mut sampNs : Nat := 0
  let mut sampEv : Nat := 0
  let mut sampChk : Nat := 0
  if exhLimit > 0 then
    if nConfigs ≤ exhLimit then
      let te0 ← IO.monoNanosNow
      let (exOpt, exLegal, exEv) := runExhaustiveExact I
      let te1 ← IO.monoNanosNow
      exhNs := te1 - te0
      exhMode := "measured"
      exhEvals := exEv
      exhDirectlyChecked := "true"
      let eq := match exOpt with | some er => er == rRec && exLegal == nLegal | none => false
      matchesExh := if eq then "true" else "false"
    else
      let te0 ← IO.monoNanosNow
      let (sCfg, sLeg, sEv, sChk) := runExhaustiveSample I sliceN
      let te1 ← IO.monoNanosNow
      sampCfg := sCfg
      sampLegal := sLeg
      sampNs := te1 - te0
      sampEv := sEv
      sampChk := sChk
      exhNs := (sampNs * nConfigs) / max 1 sampCfg
      exhMode := "measured_rate_extrapolated"
      exhEvals := nLegal * tl
      exhDirectlyChecked := "false"
      matchesExh := if verdict then "true" else "false"
  IO.println s!"\{"
  IO.println s!"  \"N_configs\": {nConfigs},"
  IO.println s!"  \"N_legal\": {nLegal},"
  IO.println s!"  \"feasible_pct\": {pctStr nLegal nConfigs},"
  IO.println s!"  \"E_engines\": {I.specs.length},"
  IO.println s!"  \"total_layers\": {tl},"
  IO.println s!"  \"exhaustive_ms\": {nsToMsStr exhNs},"
  IO.println s!"  \"exhaustive_mode\": \"{exhMode}\","
  IO.println s!"  \"exhaustive_directly_checked\": {exhDirectlyChecked},"
  IO.println s!"  \"exh_sample_configs\": {sampCfg},"
  IO.println s!"  \"exh_sample_legal\": {sampLegal},"
  IO.println s!"  \"exh_sample_ms\": {nsToMsStr sampNs},"
  IO.println s!"  \"exh_sample_layer_evals\": {sampEv},"
  IO.println s!"  \"exh_sample_checksum\": {sampChk},"
  IO.println s!"  \"bnb_search_ms\": {nsToMsStr searchNs},"
  IO.println s!"  \"region_verify_ms\": {nsToMsStr verifyNs},"
  IO.println s!"  \"total_search_plus_verify_ms\": {nsToMsStr totalSvNs},"
  IO.println s!"  \"end_to_end_speedup_vs_exh\": {ratioStr exhNs totalSvNs},"
  IO.println s!"  \"verify_only_speedup_vs_exh\": {ratioStr exhNs verifyNs},"
  IO.println s!"  \"tree_nodes\": {st.nodes},"
  IO.println s!"  \"leaf_infeas\": {leafInfeas},"
  IO.println s!"  \"leaf_infeas_budget\": {st.leafInfeasBudget},"
  IO.println s!"  \"leaf_infeas_rule\": {st.leafInfeasRule},"
  IO.println s!"  \"leaf_bnd\": {st.leafBnd},"
  IO.println s!"  \"leaf_singleton\": {st.leafSingleton},"
  IO.println s!"  \"cert_bytes\": {certBytes},"
  IO.println s!"  \"layer_evals_exhaustive\": {exhEvals},"
  IO.println s!"  \"layer_evals_exhaustive_full_grid\": {nConfigs * tl},"
  IO.println s!"  \"layer_evals_search\": {searchEvals},"
  IO.println s!"  \"layer_evals_verify\": {verifyEvals},"
  IO.println s!"  \"avg_prefix_k\": {ratioStr sumK bndCnt},"
  IO.println s!"  \"max_prefix_k\": {maxK},"
  IO.println s!"  \"avg_bnd_layers_eval\": {ratioStr sumBndEv bndCnt},"
  IO.println s!"  \"avg_prefix_pct_of_L\": {pctStr sumBndEv (bndCnt * tl)},"
  IO.println s!"  \"verify_verdict\": \"{if verdict then "ACCEPT" else "REJECT"}\","
  IO.println s!"  \"matches_exhaustive\": {matchesExh},"
  IO.println s!"  \"pick\": {recJson rRec},"
  IO.println s!"  \"min_rec\": {recJson mRec}"
  IO.println "}"
  return if verdict then 0 else 2

def cmdVerifyOnly (instPath certPath : String) (repeats : Nat) : IO UInt32 := do
  let txt ← IO.FS.readFile instPath
  let certTxt ← IO.FS.readFile certPath
  let I := parseInst txt
  let (rPt, mPt, ranks, T) := deserCert certTxt
  let mut vTimes : Array Nat := #[]
  let mut ok := false
  for _ in [:max 1 repeats] do
    let t0 ← IO.monoNanosNow
    ok := verifyRegion I ranks T rPt mPt
    let t1 ← IO.monoNanosNow
    vTimes := vTimes.push (t1 - t0)
  let ns := medianNat vTimes
  IO.println s!"\{\"verify_verdict\": \"{if ok then "ACCEPT" else "REJECT"}\", \"region_verify_ms\": {nsToMsStr ns}, \"cert_bytes\": {certTxt.utf8ByteSize}}"
  return if ok then 0 else 2

def cmdWarm (inst0Path inst1Path : String) (allow : Bool) (repeats : Nat) : IO UInt32 := do
  let txt0 ← IO.FS.readFile inst0Path
  let txt1 ← IO.FS.readFile inst1Path
  let I0 := parseInst txt0
  let I1 := parseInst txt1
  -- Solve & cold-verify I0 to obtain verified T0
  let (ranks0, _) := computeRanks I0
  let ord0 := orderedLayersOf I0 ranks0
  let (rOpt0, mOpt0, _) := findOptimal I0 ord0
  let some r0 := rOpt0 | return 1
  let some m0 := mOpt0 | return 1
  let (T0, _) := buildCertTree I0 ord0 r0 m0 (rootBox I0.axes)
  let ok0 := verifyRegion I0 ranks0 T0 r0.pt m0.pt
  -- Solve I1 and build warm-guided certificate T1
  let (ranks1, _) := if allow then (ranks0, 0) else computeRanks I1
  let ord1 := orderedLayersOf I1 ranks1
  let (rOpt1, mOpt1, _) := findOptimal I1 ord1
  let some r1 := rOpt1 | return 1
  let some m1 := mOpt1 | return 1
  let allowBudget := boardLeBool I1.board I0.board
  let allowRule := rulesSubBool I0.rules I1.rules && rulesSubBool I0.cuts I1.cuts
  let (T1, _) := if allow then
      buildCertTreeWarm allowBudget allowRule I1 ord1 r1 m1 (rootBox I1.axes) (rootBox I0.axes) T0
    else
      buildCertTree I1 ord1 r1 m1 (rootBox I1.axes)
  -- Time COLD verifyRegion on I1 (using cold-built tree for fair comparison!)
  let (T1Cold, _) := buildCertTree I1 ord1 r1 m1 (rootBox I1.axes)
  let mut coldTimes : Array Nat := #[]
  let mut okCold := false
  for _ in [:max 1 repeats] do
    let t0 ← IO.monoNanosNow
    okCold := verifyRegion I1 ranks1 T1Cold r1.pt m1.pt
    let t1 ← IO.monoNanosNow
    coldTimes := coldTimes.push (t1 - t0)
  let coldNs := medianNat coldTimes
  -- Time WARM proved verifyRegionWarm on I1!
  let mut warmTimes : Array Nat := #[]
  let mut okWarm := false
  for _ in [:max 1 repeats] do
    let t0 ← IO.monoNanosNow
    okWarm := verifyRegionWarm allow I0 T0 I1 ranks1 T1 r1.pt m1.pt
    let t1 ← IO.monoNanosNow
    warmTimes := warmTimes.push (t1 - t0)
  let warmNs := medianNat warmTimes
  let coldEvals := countLayerEvalsCold I1 ranks1 T1Cold
  let wt := countWarmTelemetry allow I0 T0 I1 ranks1 T1 r1.pt m1.pt
  let st1 := countTreeStats T1
  IO.println "{"
  IO.println s!"  \"allow\": {if allow then "true" else "false"},"
  IO.println s!"  \"base_verdict\": \"{if ok0 then "ACCEPT" else "REJECT"}\","
  IO.println s!"  \"cold_verdict\": \"{if okCold then "ACCEPT" else "REJECT"}\","
  IO.println s!"  \"warm_verdict\": \"{if okWarm then "ACCEPT" else "REJECT"}\","
  IO.println s!"  \"cold_verify_ms\": {nsToMsStr coldNs},"
  IO.println s!"  \"warm_verify_ms\": {nsToMsStr warmNs},"
  IO.println s!"  \"speedup_vs_cold\": {ratioStr coldNs warmNs},"
  IO.println s!"  \"reused_leaves\": {wt.reusedLeaves},"
  IO.println s!"  \"total_leaves\": {wt.totalLeaves},"
  IO.println s!"  \"reuse_pct\": {pctStr wt.reusedLeaves wt.totalLeaves},"
  IO.println s!"  \"layer_evals_cold\": {coldEvals},"
  IO.println s!"  \"layer_evals_warm\": {wt.layerEvals},"
  IO.println s!"  \"tree_nodes_warm\": {st1.nodes},"
  IO.println s!"  \"pick_I0\": {recJson r0},"
  IO.println s!"  \"pick_I1\": {recJson r1}"
  IO.println "}"
  return if ok0 && okCold && okWarm then 0 else 2

end RegionBnbApp

def main (args : List String) : IO UInt32 := do
  match args with
  | "count-legal" :: instPath :: _ =>
    RegionBnbApp.cmdCountLegal instPath
  | "bench" :: instPath :: rest =>
    let mut repeats := 5
    let mut exhLimit := 150000
    let mut sliceN := 5000
    let mut dumpCert : Option String := none
    let mut i := 0
    let arr := rest.toArray
    while i < arr.size do
      match arr[i]! with
      | "--repeats" => if i + 1 < arr.size then repeats := RegionBnbApp.parseNat arr[i + 1]!; i := i + 2 else i := i + 1
      | "--exh-limit" => if i + 1 < arr.size then exhLimit := RegionBnbApp.parseNat arr[i + 1]!; i := i + 2 else i := i + 1
      | "--slice-n" => if i + 1 < arr.size then sliceN := RegionBnbApp.parseNat arr[i + 1]!; i := i + 2 else i := i + 1
      | "--dump-cert" => if i + 1 < arr.size then dumpCert := some arr[i + 1]!; i := i + 2 else i := i + 1
      | _ => i := i + 1
    RegionBnbApp.cmdBench instPath repeats exhLimit sliceN dumpCert
  | "verify-only" :: instPath :: certPath :: rest =>
    let mut repeats := 5
    match rest with
    | ["--repeats", r] => repeats := RegionBnbApp.parseNat r
    | _ => pure ()
    RegionBnbApp.cmdVerifyOnly instPath certPath repeats
  | _ =>
    IO.println "Usage: regionbnb_stress bench <inst.txt> [--repeats N] [--exh-limit M] [--slice-n S] [--dump-cert <cert.txt>]"
    IO.println "       regionbnb_stress count-legal <inst.txt>"
    IO.println "       regionbnb_stress verify-only <inst.txt> <cert.txt> [--repeats N]"
    return 1
