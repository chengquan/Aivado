import AivadoFormal.DseRd

/-! `lake exe dseselect <表>`:表驱动的两段选择(改进清单第 32 条)。

读 `formal/dse/dse_table.py` 导出的候选表(每条候选的目标值、C_LUTeq、预算、档,Python 算的),
用 `DseRd.tableSelect` / `DseRd.tablePickRd`(定理 `DseRd.tableSelect_spec`)自己判读通路合法性、自己做两段选择,
把结果按 dse_table.py 答案文件的格式印到 stdout:

  B <板子>
  C <名字> <selectable 选中的序号> <sel_all 选中的序号>(没有 -1)
  S <名字> <每条记录两位:selectable sel_all>(Lean 判的合法性)
  P <名字> <Tout> <Tin> <mx=False> <平台> <GEMM> <卷积>        `pick_rd` 的结果

`scripts/check_dse_select_lean.py` 拿它和 Python 的答案逐字节比。表有格式错时印到 stderr、退出码 1。 -/

open Aivado Aivado.Dse Aivado.DseRd

def parseInt (s : String) : Option Int :=
  if s.startsWith "-" then (s.drop 1).toNat?.map (fun n => -(n : Int)) else s.toNat?.map (fun n => (n : Int))

def optNat (i : Int) : Option Nat := if i < 0 then none else some i.toNat

def b01 (x : Bool) : String := if x then "1" else "0"

def optStr (o : Option TRec) : String := match o with | some r => toString r.idx | none => "-1"

structure Block where
  name : String
  mi : MInfo
  recs : Array TRec
  qs : Array (Nat × Option Nat × Bool)

def emit (blk : Block) : Array String := Id.run do
  let rs := blk.recs.toList
  let mut out : Array String := #[]
  out := out.push s!"C {blk.name} {optStr (tableSelect blk.mi false rs)} {optStr (tableSelect blk.mi true rs)}"
  let flags := String.join (rs.map (fun r => b01 (tLegal blk.mi false r) ++ b01 (tLegal blk.mi true r)))
  out := out.push s!"S {blk.name} {flags}"
  for (t, ti, mxf) in blk.qs do
    let r := tablePickRd blk.mi rs t ti mxf
    let tiS := match ti with | some x => toString x | none => "-1"
    out := out.push s!"P {blk.name} {t} {tiS} {b01 mxf} {r.bits} {r.gw} {r.cw}"
  return out

def main (args : List String) : IO UInt32 := do
  match args with
  | [path] =>
    let s ← IO.FS.readFile path
    let mut out : Array String := #[]
    let mut cur : Option Block := none
    let mut errs : Array String := #[]
    for line in s.splitOn "\n" do
      let ws := (line.splitOn " ").filter (· ≠ "")
      let a : Array Int := (ws.drop 1).toArray.map (fun x => (parseInt x).getD (-999))
      let n : Nat → Nat := fun i => (a.getD i 0).toNat
      match ws.head? with
      | some "B" =>
        if let some blk := cur then out := out ++ emit blk
        cur := none
        out := out.push line
      | some "M" =>
        if let some blk := cur then out := out ++ emit blk
        let mi : MInfo := { prec := if n 1 == 1 then .fp16 else .int8, dw := n 2 == 1, gemm := n 3 == 1, conv := n 4 == 1 }
        cur := some { name := ws.getD 1 "", mi := mi, recs := #[], qs := #[] }
      | some "X" =>
        if a.size != 17 then errs := errs.push s!"X 行字段数不对:{line}"
        let r : TRec := { idx := n 0, tout := n 1, tin := n 2, buf := n 3, cand := n 4, tier := optNat (a.getD 5 0),
                          usesMx := n 6 == 1, mxRd := n 7, rd := ⟨n 8, n 9, n 10⟩, value := n 11,
                          luteq4 := optNat (a.getD 12 0), budgetOk := n 13 == 1, overTier := n 14 == 1,
                          calibrated := n 15 == 1, fmtOk := n 16 == 1 }
        match cur with
        | some blk => cur := some { blk with recs := blk.recs.push r }
        | none => errs := errs.push s!"X 行前面没有 M 行:{line}"
      | some "Q" =>
        match cur with
        | some blk => cur := some { blk with qs := blk.qs.push (n 0, optNat (a.getD 1 0), n 2 == 1) }
        | none => errs := errs.push s!"Q 行前面没有 M 行:{line}"
      | some w => errs := errs.push s!"不认识的行 {w}"
      | none => pure ()
    if let some blk := cur then out := out ++ emit blk
    if !errs.isEmpty then
      for e in errs do IO.eprintln e
      return 1
    IO.print (String.join (out.toList.map (· ++ "\n")))
    return 0
  | _ =>
    IO.eprintln "用法:lake exe dseselect <formal/dse/dse_table.py 导出的表>"
    return 1
