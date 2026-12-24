import AivadoFormal.DseBnb
import Std.Data.HashMap

/-! `lake exe dsebnb`:分支定界(B&B)选择 + 证书 + 检查(定理在 `AivadoFormal/DseBnb.lean`)。

    dsebnb <输入> [--out <证书>] [--prior <旧输入> <旧证书>] [--verify-prior] [--check-only <证书>] [--no-exhaustive]

输入 = `models/selection_cert.py` 的候选表(R / B / M / I / O / L / K / KM / W / X / A / Q / U 行,格式见 `DseCertMain.lean`),
外加:

  H <RTL 版本哈希>                                   旧证书的哈希不同 ⇒ 什么都不复用(`DseBnb.warm_reset`)
  RULE <名字> <lo hi> × 8                             静态规则:落在这个盒子里的点不合法(坐标见 `DseBnb.coords`)
  CUT <名字> <lo hi> × 8                              冲突割:已知物理失败的配置(例:时序不过)

代价:不信任的点(层表走一遍、层全建模、不用 MX 档)由 Lean 自己算(`netCostRd`),**不读** X 行的目标值;信任的点取 X 行
(和 dsecert 的 trusted-cost 同一条规矩)。搜索(这个文件里的 `search`,没有证明)是 best-first:每个合法点先算「秩最高的 k0 层」
的部分和当下界,每次取下界最小的点把 k 加倍、算到全量为止;剩下的点下界都超过 (1 + δ) × 已知最好就停。证书交给
`DseBnb.check`(冷)或 `DseBnb.checkW`(带旧证书)检查。印 `key=value` 行,最后一行 `VERDICT`。
计时 = 这个编出来的程序里各段的墙钟时间(`IO.monoNanosNow`),不是 Lean 内核检查。 -/

open Aivado Aivado.Dse Aivado.DseRd Aivado.DseCert Aivado.DseBnb

def parseInt (s : String) : Option Int :=
  if s.startsWith "-" then (s.drop 1).toNat?.map (fun n => -(n : Int)) else s.toNat?.map (fun n => (n : Int))

def optNat (i : Int) : Option Nat := if i < 0 then none else some i.toNat

def rdS (r : Rd) : String := s!"{r.bits}/{r.gw}/{r.cw}"

def fnv (s : String) : UInt64 :=
  s.foldl (fun h c => (h ^^^ c.toNat.toUInt64) * 1099511628211) 14695981039346656037

def hex64 (x : UInt64) : String :=
  let digits := "0123456789abcdef".toList
  String.ofList ((List.range 16).reverse.map (fun i => digits.getD ((x >>> (4 * i).toUInt64) &&& 15).toNat '0'))

/-! ## 输入 -/

structure Parsed where
  inst : Inst
  name : String := ""
  objKind : String := ""
  rtl : String := ""
  claimA : Int := -1
  nX : Nat := 0
  costLines : String := ""
  nRules : Nat := 0
  nCuts : Nat := 0
  errs : Array String := #[]

def boxOf (a : Array Nat) (off : Nat) : Box :=
  (List.range 8).map (fun j => (a.getD (off + 2 * j) 0, a.getD (off + 2 * j + 1) 0))

def parseInput (s : String) : Parsed := Id.run do
  let mut board : Board := zcu102
  let mut name := ""
  let mut prec : Prec := .int8
  let mut dw := false
  let mut tun := false
  let mut mi : MInfo := { prec := .int8, dw := false, gemm := false, conv := false }
  let mut objKind := ""
  let mut layers : Array (Option AnyLayer) := #[]
  let mut cands : Array CandInfo := #[]
  let mut kms : Array KMx := #[]
  let mut wtab : Array WTier := #[]
  let mut tab : Std.HashMap (List Nat) TRec := {}
  let mut nX := 0
  let mut aBest : Int := -1
  let mut rtl := ""
  let mut rules : Array Box := #[]
  let mut cuts : Array Box := #[]
  let mut cost : Array String := #[]
  let mut errs : Array String := #[]
  for line0 in s.splitOn "\n" do
    let line := line0.replace "\r" ""
    let ws := (line.splitOn " ").filter (· ≠ "")
    let a : Array Int := (ws.drop 1).toArray.map (fun x => (parseInt x).getD (-999))
    let n : Nat → Nat := fun i => (a.getD i 0).toNat
    match ws.head? with
    | some "B" => board := ⟨n 0, n 1, n 2⟩
    | some "M" =>
      cost := cost.push line
      name := ws.getD 1 ""
      prec := if n 1 == 1 then .fp16 else .int8
      dw := n 2 == 1
      tun := n 3 == 1
      mi := { mi with prec := prec, dw := dw }
    | some "I" => cost := cost.push line; mi := { mi with gemm := n 0 == 1, conv := n 1 == 1 }
    | some "O" => cost := cost.push line; objKind := ws.getD 1 ""
    | some "L" => cost := cost.push line; layers := layers.push (layerOfRow ws)
    | some "K" =>
      cost := cost.push line
      if n 0 != cands.size then errs := errs.push s!"K 行的方案号不连续:{line}"
      cands := cands.push { fmtOk := n 1 == 1, wbs := ((ws.drop 3).map (fun x => x.toNat?.getD 8)) }
    | some "KM" =>
      if n 0 != kms.size then errs := errs.push s!"KM 行的方案号不连续:{line}"
      let f := ws.getD 4 "-"
      kms := kms.push { uses := n 1 == 1, busOk := n 2 == 1, fmts := if f == "-" then [] else f.splitOn "," }
    | some "W" =>
      if n 0 != wtab.size then errs := errs.push s!"W 行的序号不连续:{line}"
      let f := ws.getD 5 "-"
      wtab := wtab.push { tout := n 1, rdDw := n 2, calibrated := n 3 == 1,
                          fmts := if f == "-" then none else some (f.splitOn ",") }
    | some "X" =>
      if a.size != 19 then errs := errs.push s!"X 行字段数不对:{line}"
      let r : TRec := { idx := n 0, tout := n 1, tin := n 2, buf := n 3, cand := n 4, tier := optNat (a.getD 5 0),
                        usesMx := n 6 == 1, mxRd := n 7, rd := ⟨n 8, n 9, n 10⟩, value := n 11,
                        luteq4 := optNat (a.getD 12 0), budgetOk := n 13 == 1, overTier := n 14 == 1,
                        calibrated := n 15 == 1, fmtOk := n 16 == 1 }
      tab := tab.insert (coordsR r) r
      nX := nX + 1
    | some "A" => aBest := a.getD 0 (-1)
    | some "H" => rtl := ws.getD 1 ""
    | some "RULE" =>
      let b : Array Nat := (ws.drop 2).toArray.map (fun x => x.toNat?.getD 0)
      if b.size != 16 then errs := errs.push s!"RULE 行要 16 个数:{line}"
      rules := rules.push (boxOf b 0)
    | some "CUT" =>
      let b : Array Nat := (ws.drop 2).toArray.map (fun x => x.toNat?.getD 0)
      if b.size != 16 then errs := errs.push s!"CUT 行要 16 个数:{line}"
      cuts := cuts.push (boxOf b 0)
    | some w => if !(w.startsWith "#" || ["R", "Q", "U"].contains w) then errs := errs.push s!"不认识的行 {w}"
    | none => pure ()
  let ls := layers.toList.filterMap id
  let withOver := ls.any (fun l => match l with | .tf (.proj _ _ tok _) => decide (0 < tok) | _ => false)
  let valueModeled := layers.all (·.isSome) && objKind == "table"
  let tabF := tab
  let inst : Inst := { board := board, prec := prec, dw := dw, tun := tun, withOver := withOver, mi := mi, ls := ls,
                       cs := cands.toList, kms := kms.toList, ws := wtab.toList, valueModeled := valueModeled,
                       tab := fun k => tabF.get? (coords k), rules := rules.toList, cuts := cuts.toList, all := false }
  return { inst := inst, name := name, objKind := objKind, rtl := rtl, claimA := aBest, nX := nX,
           costLines := "\n".intercalate cost.toList, nRules := rules.size, nCuts := cuts.size, errs := errs }

/-! ## 证书的文本 -/

def whyCode : Why → Nat
  | .budget => 0 | .over => 1 | .static => 2 | .rule => 3 | .cut => 4

def whyOf : Nat → Why
  | 0 => .budget | 1 => .over | 2 => .static | 3 => .rule | _ => .cut

def whyName : Why → String
  | .budget => "budget" | .over => "over_tier" | .static => "static" | .rule => "rule" | .cut => "cut"

def boxS (b : Box) : String := " ".intercalate (b.map (fun iv => s!"{iv.1} {iv.2}"))

partial def treeLines (t : Tree) (acc : Array String) : Array String :=
  match t with
  | .leaf b (.infeas w) => acc.push s!"L I {whyCode w} {boxS b}"
  | .leaf b (.bnd lb k) => acc.push s!"L B {lb} {k} {boxS b}"
  | .leaf b (.exact v) => acc.push s!"L E {v} {boxS b}"
  | .node b ax c l r => treeLines r (treeLines l (acc.push s!"N {ax} {c} {boxS b}"))

partial def parseTree (ls : Array (List String)) (i : Nat) : Option (Tree × Nat) :=
  match ls[i]? with
  | none => none
  | some ws =>
    let a : Array Nat := (ws.drop 1).toArray.map (fun x => x.toNat?.getD 0)
    match ws.head? with
    | some "N" =>
      if a.size != 18 then none else
      match parseTree ls (i + 1) with
      | none => none
      | some (l, j) =>
        match parseTree ls j with
        | none => none
        | some (r, k) => some (.node (boxOf a 2) (a.getD 0 0) (a.getD 1 0) l r, k)
    | some "L" =>
      let kind := ws.getD 1 ""
      let b : Array Nat := (ws.drop 2).toArray.map (fun x => x.toNat?.getD 0)
      if kind == "B" then (if b.size != 18 then none else some (.leaf (boxOf b 2) (.bnd (b.getD 0 0) (b.getD 1 0)), i + 1))
      else if b.size != 17 then none
      else if kind == "I" then some (.leaf (boxOf b 1) (.infeas (whyOf (b.getD 0 0))), i + 1)
      else if kind == "E" then some (.leaf (boxOf b 1) (.exact (b.getD 0 0)), i + 1)
      else none
    | _ => none

structure Cert where
  rtl : String := ""
  rank : List Nat := []
  ri : Nat := 0
  mi : Nat := 0
  tree : Tree := .leaf [] (.infeas .static)
  valid : Bool := false
  digest : String := ""
  body : String := ""

def certBody (c : Cert) : String :=
  let tl := treeLines c.tree #[]
  "\n".intercalate (["DSEBNB 1", s!"H {c.rtl}", "RANK " ++ " ".intercalate (c.rank.map toString), s!"INC {c.ri} {c.mi}"] ++
    tl.toList ++ ["END", s!"VALID {if c.valid then 1 else 0}"]) ++ "\n"

def parseCert (s : String) : Option Cert := Id.run do
  let lines := (s.splitOn "\n").toArray.map (fun l => ((l.replace "\r" "").splitOn " ").filter (· ≠ ""))
  let mut c : Cert := {}
  let mut tstart := 0
  let mut tend := 0
  let mut i := 0
  for ws in lines do
    match ws.head? with
    | some "H" => c := { c with rtl := ws.getD 1 "" }
    | some "RANK" => c := { c with rank := (ws.drop 1).map (fun x => x.toNat?.getD 0) }
    | some "INC" => c := { c with ri := (ws.getD 1 "0").toNat?.getD 0, mi := (ws.getD 2 "0").toNat?.getD 0 }
    | some "VALID" => c := { c with valid := ws.getD 1 "0" == "1" }
    | some "DIGEST" => c := { c with digest := ws.getD 1 "" }
    | some "N" => if tstart == 0 then tstart := i
    | some "L" => if tstart == 0 then tstart := i
    | some "END" => tend := i
    | _ => pure ()
    i := i + 1
  if tstart == 0 then return none
  match parseTree (lines.extract tstart tend) 0 with
  | none => return none
  | some (t, _) =>
    let bodyLines := (s.splitOn "\n").filter (fun l => !l.startsWith "DIGEST")
    return some { c with tree := t, body := "\n".intercalate bodyLines }

/-! ## 搜索(没有证明;只出证书) -/

inductive Cls where
  | ill (w : Why)
  | bd (k : Nat)
  | ex (v : Nat)
  deriving Inhabited, BEq

structure Pt where
  key : KeyX
  idx : Nat
  xs : List Nat
  legal : Bool
  cls : Cls
  lb : Nat
  trusted : Bool
  reused : Bool
  deriving Inhabited

def whyFirst (I : Inst) (r : TRec) : Why :=
  if whyOk I r .cut then .cut else if whyOk I r .rule then .rule else if whyOk I r .static then .static
  else if whyOk I r .over then .over else .budget

/-- 按秩排好的层 j ∈ [k0, k1) 的延迟之和。 -/
def rangeSum (ls : Array AnyLayer) (order : Array Nat) (k0 k1 : Nat) (x : Cand × Rd) : Nat := Id.run do
  let mut s := 0
  for j in [k0:k1] do
    match order[j]? with
    | some li => match ls[li]? with
      | some l => s := s + layerBestRd l x.1.1 x.1.2.1 x.1.2.2 x.2
      | none => pure ()
    | none => pure ()
  return s

partial def mkTree (pts : Array Pt) (b : Box) (ids : Array Nat) : Tree :=
  let ps := ids.map (fun i => pts[i]!)
  let lg := ps.filter (·.legal)
  let leaf? : Option Just :=
    if lg.isEmpty then
      match ps[0]? with
      | some p0 => match p0.cls with
        | .ill w => if ps.all (fun p => p.cls == .ill w) then some (.infeas w) else none
        | _ => none
      | none => some (.infeas .static)
    else
      match lg[0]!.cls with
      | .bd k => if lg.all (fun p => p.cls == .bd k) then some (.bnd (lg.foldl (fun m p => min m p.lb) lg[0]!.lb) k) else none
      | .ex v => if lg.all (fun p => p.cls == .ex v) then some (.exact v) else none
      | _ => none
  match leaf? with
  | some j => .leaf b j
  | none =>
    let axes := [5, 4, 0, 1, 3, 2, 6, 7]
    let pickAx := axes.find? (fun ax =>
      let vs := ps.map (fun p => p.xs.getD ax 0)
      vs.any (fun v => v != vs[0]!))
    match pickAx with
    | none => .leaf b (.infeas .static)    -- 同坐标的两点(不会出现):检查器会拒绝
    | some ax =>
      let vs := (ps.map (fun p => p.xs.getD ax 0)).qsort (· < ·)
      let ds := vs.foldl (fun acc v => if acc.back? == some v then acc else acc.push v) #[]
      let c := ds[ds.size / 2]!
      let iv := b.getD ax (0, 0)
      let lids := ids.filter (fun i => pts[i]!.xs.getD ax 0 < c)
      let rids := ids.filter (fun i => !(pts[i]!.xs.getD ax 0 < c))
      .node b ax c (mkTree pts (b.set ax (iv.1, c)) lids) (mkTree pts (b.set ax (c, iv.2)) rids)

structure SearchOut where
  cert : Option Cert
  pts : Array Pt
  evals : Nat
  probeEvals : Nat
  nExact : Nat
  nLegal : Nat

/-- 搜索。`prior` = (旧实例, 旧树, 旧秩):给了就把旧证书里的代价事实当初始下界(`reuseFact`)。 -/
def search (I : Inst) (rtl : String) (prior : Option (Inst × Tree × List Nat)) (k0frac : Nat := 25) : SearchOut := Id.run do
  let dom := (withIdx I.dom 0).toArray
  let L := I.ls.length
  let mut evals := 0
  -- 秩:有旧证书就沿用;否则在一个探测点上量每层的延迟,按从大到小排
  let mut order : Array Nat := (List.range L).toArray
  let mut probeEvals := 0
  match prior with
  | some (_, _, r0) =>
    if r0.length == L then
      order := ((List.range L).toArray.qsort (fun a b => r0.getD a 0 < r0.getD b 0))
  | none =>
    let probe := dom.find? (fun p => I.legal (I.recAt p.2 p.1 0) && !I.trusted p.1)
    match probe with
    | some p =>
      let lsA := (I.layersAt p.1).toArray
      let x := candOf p.1
      let cs := lsA.map (fun l => layerBestRd l x.1.1 x.1.2.1 x.1.2.2 x.2)
      probeEvals := L
      order := (List.range L).toArray.qsort (fun a b => cs.getD a 0 > cs.getD b 0 || (cs.getD a 0 == cs.getD b 0 && a < b))
    | none => pure ()
  let mut rankA : Array Nat := Array.replicate L 0
  for j in [0:L] do
    rankA := rankA.set! (order.getD j 0) j
  let rank := rankA.toList
  -- 初始 k0:秩最高的层里,第一个累计达到 k0frac% 的(按探测点;没有探测点就 1)
  let k0 := Id.run do
    match prior with
    | some _ => return (max 1 (L / 8))
    | none =>
      let probe := dom.find? (fun p => I.legal (I.recAt p.2 p.1 0) && !I.trusted p.1)
      match probe with
      | none => return 1
      | some p =>
        let lsA := (I.layersAt p.1).toArray
        let x := candOf p.1
        let cs := order.map (fun li => match lsA[li]? with | some l => layerBestRd l x.1.1 x.1.2.1 x.1.2.2 x.2 | none => 0)
        let tot := cs.foldl (· + ·) 0
        let mut acc := 0
        let mut k := 0
        for c in cs do
          if acc * 100 ≥ tot * k0frac then break
          acc := acc + c
          k := k + 1
        return max 1 k
  evals := evals + probeEvals
  -- 每一点
  let mut pts : Array Pt := #[]
  for (k, i) in dom do
    let b := I.recAt i k 0
    let lg := I.legal b
    if !lg then
      pts := pts.push { key := k, idx := i, xs := coords k, legal := false, cls := .ill (whyFirst I b), lb := 0,
                        trusted := I.trusted k, reused := false }
    else if I.trusted k then
      pts := pts.push { key := k, idx := i, xs := coords k, legal := true, cls := .ex (I.value k), lb := I.value k,
                        trusted := true, reused := false }
    else
      let fact := match prior with
        | some (I0, T0, _) => reuseFact true I0 T0 k
        | none => none
      match fact with
      | some (.bnd lb0 kk0) =>
        pts := pts.push { key := k, idx := i, xs := coords k, legal := true, cls := .bd kk0, lb := lb0,
                          trusted := false, reused := true }
      | some (.exact v0) =>
        pts := pts.push { key := k, idx := i, xs := coords k, legal := true, cls := .ex v0, lb := v0,
                          trusted := false, reused := true }
      | _ =>
        let kk := min k0 L
        let lsA := (I.layersAt k).toArray
        let s := rangeSum lsA order 0 kk (candOf k)
        evals := evals + kk
        pts := pts.push { key := k, idx := i, xs := coords k, legal := true, cls := (if kk ≥ L then .ex s else .bd kk),
                          lb := s, trusted := false, reused := false }
  -- best-first
  let nLegal := (pts.filter (·.legal)).size
  let mut tup : Option Nat := none
  for p in pts do
    match p.cls with
    | .ex v => if p.legal then tup := some (match tup with | some t => min t v | none => v)
    | _ => pure ()
  let mut guard := 0
  while guard < 1000000 do
    guard := guard + 1
    -- 下界最小的没算全量的合法点
    let mut best : Option Nat := none
    for j in [0:pts.size] do
      let p := pts[j]!
      match p.cls with
      | .bd _ =>
        match best with
        | none => best := some j
        | some b0 => if p.lb < pts[b0]!.lb then best := some j
      | _ => pure ()
    match best with
    | none => break
    | some j =>
      let p := pts[j]!
      let stop := match tup with
        | some t => decide (p.lb * mgDen > t * (mgDen + mgNum))
        | none => false
      if stop then break
      let kOld := match p.cls with | .bd k => k | _ => L
      let kNew := min L (max (kOld * 2) (kOld + 1))
      let lsA := (I.layersAt p.key).toArray
      let s := if p.reused then rangeSum lsA order 0 kNew (candOf p.key)
               else p.lb + rangeSum lsA order kOld kNew (candOf p.key)
      evals := evals + (if p.reused then kNew else kNew - kOld)
      if kNew ≥ L then
        pts := pts.set! j { p with cls := .ex s, lb := s, reused := false }
        tup := some (match tup with | some t => min t s | none => s)
      else
        pts := pts.set! j { p with cls := .bd kNew, lb := s, reused := false }
  -- 在算了全量的合法点上做两段选择(和穷举同一个 `sel`)
  let exRecs : List TRec := (pts.toList.filter (fun p => p.legal && match p.cls with | .ex _ => true | _ => false)).map
    (fun p => I.recAt p.idx p.key (match p.cls with | .ex v => v | _ => 0))
  let nExact := exRecs.length
  match sel I.legal exRecs with
  | none => return { cert := none, pts := pts, evals := evals, probeEvals := probeEvals, nExact := nExact, nLegal := nLegal }
  | some r =>
    let m := exRecs.foldl (fun (acc : Option TRec) z => match acc with
      | none => some z
      | some y => if z.value < y.value then some z else some y) none
    let mIdx := (m.map (·.idx)).getD r.idx
    -- 根盒子:每根轴 [最小, 最大 + 1)
    let root : Box := (List.range 8).map (fun ax =>
      let vs := pts.map (fun p => p.xs.getD ax 0)
      (vs.foldl min (vs.getD 0 0), vs.foldl max 0 + 1))
    let tree := mkTree pts root (List.range pts.size).toArray
    return { cert := some { rtl := rtl, rank := rank, ri := r.idx, mi := mIdx, tree := tree },
             pts := pts, evals := evals, probeEvals := probeEvals, nExact := nExact, nLegal := nLegal }

/-! ## 统计 -/

partial def treeStats (t : Tree) : Nat × Nat × Nat × Nat × Nat × Nat × Nat × Nat × Nat :=
  -- 结点、叶子、infeas(budget/over/static/rule/cut 合计)、bnd、exact、budget、static+over、rule、cut
  match t with
  | .leaf _ (.infeas w) =>
    (1, 1, 1, 0, 0, if w == .budget then 1 else 0, if w == .static || w == .over then 1 else 0,
     if w == .rule then 1 else 0, if w == .cut then 1 else 0)
  | .leaf _ (.bnd _ _) => (1, 1, 0, 1, 0, 0, 0, 0, 0)
  | .leaf _ (.exact _) => (1, 1, 0, 0, 1, 0, 0, 0, 0)
  | .node _ _ _ l r =>
    let a := treeStats l
    let b := treeStats r
    (1 + a.1 + b.1, a.2.1 + b.2.1, a.2.2.1 + b.2.2.1, a.2.2.2.1 + b.2.2.2.1, a.2.2.2.2.1 + b.2.2.2.2.1,
     a.2.2.2.2.2.1 + b.2.2.2.2.2.1, a.2.2.2.2.2.2.1 + b.2.2.2.2.2.2.1, a.2.2.2.2.2.2.2.1 + b.2.2.2.2.2.2.2.1,
     a.2.2.2.2.2.2.2.2 + b.2.2.2.2.2.2.2.2)

/-- 检查器要算的层数(不改检查器本身:按同样的走树规则另数一遍)。复用的点不算。 -/
def checkEvals (allow : Bool) (prior : Option (Inst × Tree)) (I : Inst) (T : Tree) : Nat × Nat × Nat := Id.run do
  -- (层数, 复用的合法点, 重算的合法点)
  let L := I.ls.length
  let mut ev := 0
  let mut reused := 0
  let mut reopened := 0
  for (k, i) in withIdx I.dom 0 do
    let b := I.recAt i k 0
    if I.legal b && !I.trusted k then
      let fact := match prior with
        | some (I0, T0) => reuseFact allow I0 T0 k
        | none => none
      match find (coords k) T with
      | some (.bnd lb kk) =>
        let ok := match fact with
          | some (.bnd lb0 _) => decide (lb ≤ lb0)
          | some (.exact v0) => decide (lb ≤ v0)
          | _ => false
        if ok then reused := reused + 1
        else
          ev := ev + min kk L
          reopened := reopened + 1
      | some (.exact v) =>
        let ok := match fact with
          | some (.exact v0) => v0 == v
          | _ => false
        if ok then reused := reused + 1
        else
          ev := ev + L
          reopened := reopened + 1
      | _ => pure ()
  return (ev, reused, reopened)

def timeNs (f : Unit → α) : IO (α × Nat) := do
  let t0 ← IO.monoNanosNow
  let r ← IO.lazyPure f
  let t1 ← IO.monoNanosNow
  return (r, t1 - t0)

/-- 定义域枚举计数。单独成函数且不内联,免得编译器把它和别处的 `I.dom` 合并,计时变成 0。 -/
@[noinline] def domCount (I : Inst) : Nat := I.dom.length

/-- 穷举基线:同一个 `sel`,在整个定义域上全量算一遍。 -/
@[noinline] def exhaustive (I : Inst) : Option TRec := sel I.legal I.recs

def us (ns : Nat) : String := s!"{ns / 1000}"

def b2s (b : Bool) : String := if b then "true" else "false"

def recS (r : TRec) : String :=
  s!"idx={r.idx} tout={r.tout} tin={r.tin} buf={r.buf} cand={r.cand} tier={match r.tier with | some j => toString j | none => "-1"} rd={rdS r.rd} value={r.value}"

def main (args : List String) : IO UInt32 := do
  let usage := "用法:lake exe dsebnb <输入> [--out <证书>] [--prior <旧输入> <旧证书>] [--verify-prior] [--check-only <证书>] [--no-exhaustive] [--k0 <百分比>] [--points]"
  let some inPath := args.head? | do IO.eprintln usage; return 2
  let rest := args.drop 1
  let argAfter (flag : String) (n : Nat) : Option String :=
    match rest.findIdx? (· == flag) with
    | some j => rest[j + n]?
    | none => none
  let src ← IO.FS.readFile inPath
  let P := parseInput src
  if !P.errs.isEmpty then
    for e in P.errs do IO.eprintln e
    return 2
  let I := P.inst
  let L := I.ls.length
  IO.println s!"dsebnb: model={P.name} objective={P.objKind} layers={L} table_rows={P.nX} rules={P.nRules} cuts={P.nCuts} value_modeled={b2s I.valueModeled} rtl={P.rtl}"
  -- 只检查一份给定的证书(故障注入用)
  match argAfter "--check-only" 1 with
  | some cpath =>
    let cs ← IO.FS.readFile cpath
    match parseCert cs with
    | none => IO.println "check_only: parse=false"; IO.println "VERDICT REJECT parse"; return 1
    | some c =>
      let priorC ← match argAfter "--prior" 1, argAfter "--prior" 2 with
        | some pi, some pc => do
          let ps ← IO.FS.readFile pi
          let pcs ← IO.FS.readFile pc
          pure ((parseCert pcs).map (fun c0 => (parseInput ps, c0)))
        | _, _ => pure none
      let ok := match priorC with
        | some (P0, c0) =>
          let allow := P0.rtl == P.rtl && P0.costLines == P.costLines
          let I' : Inst := if allow then { I with prec := P0.inst.prec, ls := P0.inst.ls, cs := P0.inst.cs,
                                                    valueModeled := P0.inst.valueModeled } else I
          checkW allow P0.inst c0.tree I' c.rank c.tree c.ri c.mi
        | none => check I c.rank c.tree c.ri c.mi
      IO.println s!"check_only: parse=true valid={b2s ok} mode={if priorC.isSome then "warm" else "cold"} ri={c.ri} mi={c.mi}"
      IO.println s!"VERDICT {if ok then "ACCEPT" else "REJECT"}"
      return (if ok then 0 else 1)
  | none => pure ()
  -- 旧证书
  let priorIn ← match argAfter "--prior" 1, argAfter "--prior" 2 with
    | some pi, some pc => do
      let ps ← IO.FS.readFile pi
      let pcs ← IO.FS.readFile pc
      pure (some (ps, pcs))
    | _, _ => pure none
  let mut prior : Option (Parsed × Cert) := none
  let mut priorNote := "none"
  match priorIn with
  | some (ps, pcs) =>
    let P0 := parseInput ps
    match parseCert pcs with
    | none => priorNote := "rejected_parse"
    | some c0 =>
      let dg := hex64 (fnv (ps ++ c0.body))
      if !c0.valid then priorNote := "rejected_not_valid"
      else if dg != c0.digest then priorNote := "rejected_digest"
      else
        prior := some (P0, c0)
        priorNote := "accepted"
  | none => pure ()
  if rest.contains "--verify-prior" then
    match prior with
    | some (P0, c0) =>
      let (ok0, t) ← timeNs (fun _ => check P0.inst c0.rank c0.tree c0.ri c0.mi)
      IO.println s!"prior_verify: valid={b2s ok0} us={us t}"
      if !ok0 then
        prior := none
        priorNote := "rejected_verify"
    | none => pure ()
  let allow := match prior with
    | some (P0, c0) => c0.rtl == P.rtl && P0.costLines == P.costLines
    | none => false
  let rtlChanged := match prior with
    | some (_, c0) => c0.rtl != P.rtl
    | none => false
  IO.println s!"prior: {priorNote} allow_reuse={b2s allow} rtl_changed={b2s rtlChanged}"
  -- 逐点打印规格值(故障注入的参照用;这是规格函数 `Inst.legal` / `Inst.value` 的求值,不进证书)
  if rest.contains "--points" then
    for (k, i) in withIdx I.dom 0 do
      let r := I.recAt i k (I.value k)
      IO.println s!"P {i} {if I.legal r then 1 else 0} {r.value} {" ".intercalate ((coords k).map toString)}"
  let k0f : Nat := ((argAfter "--k0" 1).bind String.toNat?).getD 25
  let (domN, tDom) ← timeNs (fun _ => domCount I)
  IO.println s!"domain_enum: points={domN} us={us tDom}"
  -- 冷:搜索 + 检查
  let (so, tsC) ← timeNs (fun _ => search I P.rtl none k0f)
  let some cc := so.cert | do
    IO.println s!"pick: none legal={so.nLegal}"
    IO.println "VERDICT FAIL no-legal-point"
    return 1
  let (okC, tcC) ← timeNs (fun _ => check I cc.rank cc.tree cc.ri cc.mi)
  let (ceC, _, _) := checkEvals false none I cc.tree
  let st := treeStats cc.tree
  -- 带旧证书:增量搜索 + 增量检查
  let mut outCert := { cc with valid := okC }
  let mut okOut := okC
  match prior with
  | some (P0, c0) =>
    let I' : Inst := if allow then { I with prec := P0.inst.prec, ls := P0.inst.ls, cs := P0.inst.cs,
                                             valueModeled := P0.inst.valueModeled } else I
    let pr : Option (Inst × Tree × List Nat) := if allow then some (P0.inst, c0.tree, c0.rank) else none
    let (sw, tsW) ← timeNs (fun _ => search I' P.rtl pr k0f)
    match sw.cert with
    | none => IO.println "warm: no certificate"; okOut := false
    | some cw =>
      let (okW, tcW) ← timeNs (fun _ => checkW allow P0.inst c0.tree I' cw.rank cw.tree cw.ri cw.mi)
      let (ceW, reused, reopened) := checkEvals allow (some (P0.inst, c0.tree)) I' cw.tree
      let stW := treeStats cw.tree
      let samePick := cw.ri == cc.ri
      IO.println s!"warm: valid={b2s okW} same_pick_as_cold={b2s samePick} reused={reused} reopened={reopened} nodes={stW.1} leaves={stW.2.1} search_evals={sw.evals} check_evals={ceW} search_us={us tsW} check_us={us tcW} warm_us={us (tsW + tcW)}"
      outCert := { cw with valid := okW }
      okOut := okW && samePick
  | none => pure ()
  IO.println s!"cold: valid={b2s okC} nodes={st.1} leaves={st.2.1} infeas_leaves={st.2.2.1} bnd_leaves={st.2.2.2.1} exact_leaves={st.2.2.2.2.1} budget_leaves={st.2.2.2.2.2.1} static_leaves={st.2.2.2.2.2.2.1} rule_leaves={st.2.2.2.2.2.2.2.1} cut_leaves={st.2.2.2.2.2.2.2.2} legal={so.nLegal} exact_points={so.nExact} search_evals={so.evals} probe_evals={so.probeEvals} check_evals={ceC} search_us={us tsC} check_us={us tcC} cold_us={us (tsC + tcC)}"
  -- 选择
  let dom' := I.dom
  match dom'[outCert.ri]? with
  | some rk =>
    let r := I.recAt outCert.ri rk (I.value rk)
    IO.println s!"pick: {recS r} luteq4={match r.luteq4 with | some q => toString q | none => "-1"} claimA={P.claimA} agrees_with_table_claim={b2s (decide ((outCert.ri : Int) = P.claimA))}"
  | none => IO.println "pick: index out of range"
  -- 穷举(同一个 `sel`,整个定义域全量)
  if !(rest.contains "--no-exhaustive") then
    let (ex, te) ← timeNs (fun _ => exhaustive I)
    let exIdx : Int := match ex with | some r => r.idx | none => -1
    IO.println s!"exhaustive: idx={exIdx} evals={(I.dom.filter (fun k => !I.trusted k)).length * L} us={us te} exact_opt={b2s (decide (exIdx = (outCert.ri : Int)))}"
  -- 证书
  match argAfter "--out" 1 with
  | some op =>
    let body := certBody outCert
    IO.FS.writeFile op (body ++ s!"DIGEST {hex64 (fnv (src ++ body))}\n")
  | none => pure ()
  IO.println s!"VERDICT {if okOut then "PASS" else "FAIL"} valid={b2s okOut}"
  return (if okOut then 0 else 1)
