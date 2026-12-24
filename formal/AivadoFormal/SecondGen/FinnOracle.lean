import Lean.Data.Json
import AivadoFormal.SecondGen.FinnModel
import AivadoFormal.SecondGen.FinnSpec

/-
  P7 FINN 移植(六):判据可执行程序的输入 / 输出(`lake exe finnprem --spec` / `--model`)。
  一行一个 case(和 formal/secondgen/finn/finn_csim.py 同一个 JSON 格式:op、cfg、inputs,张量按规范次序展平);
  `--spec` 按 FinnSpec.lean 的规格算输出(预注册 §6.1 的判据);`--model` 另外读 FINN 推出的属性(harness 的 derived),
  按 FinnModel.lean 的转写模型算(移植验证:模型 ≡ C-sim)。张量的布局(规范次序、numpy 广播、ONNX 池化窗口和输出形状)
  也是规格的一部分,写在这里。float32 的位型按 IEEE-754 解码(`f32q`,模型和规格共用)。
-/

namespace Aivado
namespace SecondGen
namespace Finn
namespace Oracle

open Lean

/-! ## 1. JSON 工具 -/

abbrev R := Except String

def getO (j : Json) (k : String) : R Json := j.getObjVal? k
def getI (j : Json) (k : String) : R Int := do (← getO j k).getInt?
def getN (j : Json) (k : String) : R Nat := do
  let i ← getI j k
  if i < 0 then throw s!"{k} < 0" else pure i.toNat
def getS (j : Json) (k : String) : R String := do (← getO j k).getStr?
def getArr (j : Json) (k : String) : R (Array Json) := do (← getO j k).getArr?
def intsOf (a : Array Json) : R (Array Int) := a.mapM (·.getInt?)
def getInts (j : Json) (k : String) : R (Array Int) := do intsOf (← getArr j k)
def getNats (j : Json) (k : String) : R (List Nat) := do
  let a ← getInts j k
  a.toList.mapM fun i => if i < 0 then throw s!"{k}: negative" else pure i.toNat

/-- JSON 数 → 2·值(半整数阈值的分子);不是半整数时报错。 -/
def twiceOf (j : Json) : R Int := do
  let x ← j.getNum?
  let p : Int := 10 ^ x.exponent
  if (2 * x.mantissa) % p == 0 then pure ((2 * x.mantissa) / p) else throw "threshold is not a half-integer"

/-- 阈值表 → 每行的分子列表。 -/
def thrRows (j : Json) : R (Array (List Int)) := do
  let rows ← j.getArr?
  rows.mapM fun r => do pure (← (← r.getArr?).mapM twiceOf).toList

/-- QONNX 数据类型:none = BIPOLAR。 -/
def parseDT (s : String) : R (Option Ty) :=
  if s == "BIPOLAR" then pure none
  else if s == "BINARY" then pure (some ⟨1, 0⟩)
  else if s.startsWith "UINT" then
    match (s.drop 4).toNat? with | some w => pure (some ⟨w, 0⟩) | none => throw s!"bad datatype {s}"
  else if s.startsWith "INT" then
    match (s.drop 3).toNat? with | some w => pure (some ⟨w, 1⟩) | none => throw s!"bad datatype {s}"
  else throw s!"unsupported datatype {s}"

/-- 硬件里的类型(BIPOLAR 按 BINARY 导出)。 -/
def hwTy (s : String) : R Ty := do
  match ← parseDT s with | some t => pure t | none => pure ⟨1, 0⟩

def at! (a : Array Int) (i : Nat) : Int := a.getD i 0

def nvec (cfg : Json) : Nat :=
  match getNats cfg "numInputVectors" with
  | .ok l => l.foldl (· * ·) 1
  | .error _ => 1

def rowOf (rows : Array (List Int)) (c : Nat) : List Int := if rows.size == 1 then rows.getD 0 [] else rows.getD c []

/-! ## 2. 规格 -/

/-- MVAU / VVAU 的公共部分:一个像素 / 向量 p 的输出。 -/
def dotPixelSpec (act : Option Int) (bipO : Bool) (MW MH : Nat) (pr : Nat → Nat → Int) (rows : Array (List Int)) :
    List Int :=
  dotSpecVec act bipO MW MH pr (rowOf rows)

def actOf (cfg : Json) : R (Option Int × Bool) := do
  if (← getN cfg "noActivation") == 1 then pure (none, false)
  else pure (some (← getI cfg "ActVal"), (← getS cfg "outputDataType") == "BIPOLAR")

def specMVAU (cfg inp : Json) : R (List Int) := do
  let MW ← getN cfg "MW"; let MH ← getN cfg "MH"
  let bx := (← parseDT (← getS cfg "inputDataType")).isNone
  let bw := (← parseDT (← getS cfg "weightDataType")).isNone
  let x ← getInts inp "x"; let W ← getInts inp "W"
  let (act, bipO) ← actOf cfg
  let rows ← if act.isSome then thrRows (← getO inp "T") else pure #[]
  pure <| (List.range (nvec cfg)).flatMap fun p =>
    dotPixelSpec act bipO MW MH (fun o j => prodV bx bw (at! x (p * MW + j)) (at! W (j * MH + o))) rows

def vvGeom (cfg : Json) : R (Nat × Nat × Nat) := do
  let ch ← getN cfg "Channels"
  let k ← getNats cfg "Kernel"; let d ← getNats cfg "Dim"
  pure (ch, k.foldl (· * ·) 1, d.foldl (· * ·) 1)

def specVVAU (cfg inp : Json) : R (List Int) := do
  let (ch, kk, px) ← vvGeom cfg
  let bx := (← parseDT (← getS cfg "inputDataType")).isNone
  let bw := (← parseDT (← getS cfg "weightDataType")).isNone
  let x ← getInts inp "x"; let W ← getInts inp "W"
  let (act, bipO) ← actOf cfg
  let rows ← if act.isSome then thrRows (← getO inp "T") else pure #[]
  pure <| (List.range px).flatMap fun p =>
    dotPixelSpec act bipO kk ch (fun c k => prodV bx bw (at! x (p * kk * ch + k * ch + c)) (at! W (c * kk + k))) rows

def specThr (cfg inp : Json) : R (List Int) := do
  let C ← getN cfg "NumChannels"
  let x ← getInts inp "x"
  let rows ← thrRows (← getO inp "T")
  let av ← getI cfg "ActVal"
  let bipO := (← getS cfg "outputDataType") == "BIPOLAR"
  pure <| (List.range (nvec cfg * C)).map fun i => thrSpec av bipO (rowOf rows (i % C)) (at! x i)

def rqBounds (cfg : Json) : R (Int × Int × Ty) := do
  let o ← hwTy (← getS cfg "outputDataType")
  let narrow := (← getN cfg "narrow") == 1
  pure (minInt (o.s == 1) narrow o.w, maxInt (o.s == 1) narrow o.w, o)

def specRq (cfg inp : Json) : R (List Int) := do
  let C ← getN cfg "NumChannels"
  let x ← getInts inp "x"
  let sb ← getInts inp "scale_bits"; let bb ← getInts inp "bias_bits"
  let (mn, mx, _) ← rqBounds cfg
  let pick (a : Array Int) (c : Nat) : Int := if a.size == 1 then at! a 0 else at! a c
  pure <| (List.range (nvec cfg * C)).map fun i =>
    rqSpec mn mx (f32q (pick sb (i % C)).toNat) (f32q (pick bb (i % C)).toNat) (at! x i)

/-! ### numpy 广播 -/

def prodL (l : List Nat) : Nat := l.foldl (· * ·) 1

/-- 右对齐补 1。 -/
def padShape (r : Nat) (s : List Nat) : List Nat := List.replicate (r - s.length) 1 ++ s

def bshape (a b : List Nat) : List Nat :=
  let r := max a.length b.length
  (List.zip (padShape r a) (padShape r b)).map fun (x, y) => max x y

/-- 输出的平坦下标 i → 操作数(形状 s,已补齐到输出的秩)的平坦下标:广播的维取 0。 -/
def bidx (out s : List Nat) (i : Nat) : Nat :=
  let rec go : List Nat → List Nat → Nat → Nat × Nat   -- (操作数下标, 剩余的 i)
    | [], [], i => (0, i)
    | o :: os, d :: ds, i =>
      let (acc, rest) := go os ds i
      let c := rest % o
      let r := rest / o
      (acc + (if d == 1 then 0 else c) * prodL ds, r)
    | _, _, i => (0, i)
  (go out s i).1

def specElt (cfg inp : Json) : R (List Int) := do
  let ls ← getNats cfg "lhs_shape"; let rs ← getNats cfg "rhs_shape"
  let op ← match ← getS cfg "op" with
    | "Add" => pure EOp.add | "Sub" => pure EOp.sub | "Mul" => pure EOp.mul | s => throw s!"op {s}"
  let l ← getInts inp "lhs"; let r ← getInts inp "rhs"
  let os := bshape ls rs
  let lp := padShape os.length ls; let rp := padShape os.length rs
  pure <| (List.range (prodL os)).map fun i => EOp.ap op (at! l (bidx os lp i)) (at! r (bidx os rp i))

/-! ### 池化 -/

/-- ONNX MaxPool 的输出长度:floor / ceil;ceil 时从右侧补齐区开始的窗口丢掉(ONNX 文档,onnxruntime 照此)。 -/
def poolOut (i k s a b : Nat) (ceil : Bool) : Nat :=
  if i + a + b < k then 0 else
  let n := i + a + b - k
  if !ceil then n / s + 1 else
  let o := (n + s - 1) / s + 1
  if (o - 1) * s ≥ i + a then o - 1 else o

/-- 窗口(规范次序 x[h][w][c]):起点 (r0, c0) 是去掉补齐后的坐标(可以是负的)。 -/
def window (x : Array Int) (ih iw C : Nat) (r0 c0 : Int) (kh kw c : Nat) : List (Option Int) :=
  (List.range kh).flatMap fun (a : Nat) => (List.range kw).map fun (b : Nat) =>
    let r : Int := r0 + (a : Int); let q : Int := c0 + (b : Int)
    if 0 ≤ r ∧ r < ih ∧ 0 ≤ q ∧ q < iw then some (at! x ((r.toNat * iw + q.toNat) * C + c)) else none

def specPool (cfg inp : Json) : R (List (Option Int)) := do
  let C ← getN cfg "Channels"
  let dims ← getNats cfg "IFMDim"; let ih := dims.getD 0 0; let iw := dims.getD 1 0
  let x ← getInts inp "x"
  match ← getS cfg "op" with
  | "MaxPool" =>
    let k ← getNats cfg "kernel"; let s ← getNats cfg "stride"; let p ← getNats cfg "pads"
    let ceil := (← getN cfg "ceil_mode") == 1
    let oh := poolOut ih (k.getD 0 1) (s.getD 0 1) (p.getD 0 0) (p.getD 2 0) ceil
    let ow := poolOut iw (k.getD 1 1) (s.getD 1 1) (p.getD 1 0) (p.getD 3 0) ceil
    pure <| (List.range (oh * ow * C)).map fun i =>
      let c := i % C; let q := i / C % ow; let r := i / C / ow
      maxSpec (window x ih iw C ((r * s.getD 0 1 : Nat) - (p.getD 0 0 : Int)) ((q * s.getD 1 1 : Nat) - (p.getD 1 0 : Int))
        (k.getD 0 1) (k.getD 1 1) c)
  | "QuantAvgPool2d" =>
    let k ← getN cfg "kernel"; let s ← getN cfg "stride"; let ob ← getN cfg "obits"
    let ib := (← hwTy (← getS cfg "inputDataType")).w
    let oh := if ih < k then 0 else (ih - k) / s + 1
    let ow := if iw < k then 0 else (iw - k) / s + 1
    let sh := qShift ib k ob
    pure <| (List.range (oh * ow * C)).map fun i =>
      let c := i % C; let q := i / C % ow; let r := i / C / ow
      some (qavgSpec sh ((window x ih iw C (r * s : Nat) (q * s : Nat) k k c).filterMap id))
  | o => throw s!"pool op {o}"

def specGap (cfg inp : Json) : R (List Int) := do
  let C ← getN cfg "NumChannels"
  let px := nvec cfg
  let x ← getInts inp "x"
  pure <| (List.range C).map fun c => lsum ((List.range px).map fun p => at! x (p * C + c))

def spec (cas : Json) : R (List (Option Int)) := do
  let op ← getS cas "op"
  let cfg ← getO cas "cfg"; let inp ← getO cas "inputs"
  let some' (l : List Int) := l.map some
  match op with
  | "MVAU" => some' <$> specMVAU cfg inp
  | "VVAU" => some' <$> specVVAU cfg inp
  | "Thresholding" => some' <$> specThr cfg inp
  | "Requant" => some' <$> specRq cfg inp
  | "ElementwiseBinary" => some' <$> specElt cfg inp
  | "Pool" => specPool cfg inp
  | "GlobalAccPool" => some' <$> specGap cfg inp
  | o => throw s!"unknown op {o}"

/-! ## 3. 模型(读 FINN 推出的属性:类型、折叠、ActVal 等都取 FINN 最后写进节点的值) -/

/-- derived 里唯一的那个 HW 节点的属性。 -/
def node (der : Json) : R Json := do
  match der with
  | .obj kvs =>
    match kvs.toArray.toList with
    | [(_, v)] => pure v
    | l => match l.find? (fun (k, _) => !k.startsWith "Transpose") with
      | some (_, v) => pure v
      | none => throw "no node in derived"
  | _ => throw "derived is not an object"

def dotM (cfg nd : Json) : R DotM := do
  let noact := (← getN cfg "noActivation") == 1
  let o ← hwTy (← getS nd "outputDataType")
  let bipO := (← getS nd "outputDataType") == "BIPOLAR"
  let a ← hwTy (← getS nd "accDataType")
  if noact then pure { k := o, a := a, o := o, bipO := false, act := none }
  else pure { k := ← hwTy (← getS nd "tensor_dt_in2"), a := a, o := o, bipO := bipO, act := some (← getI nd "ActVal") }

def modelMVAU (cfg inp nd : Json) : R (List Int) := do
  let m ← dotM cfg nd
  let MW ← getN nd "MW"; let MH ← getN nd "MH"; let SIMD ← getN nd "SIMD"; let PE ← getN nd "PE"
  let bx := (← parseDT (← getS nd "inputDataType")).isNone
  let bw := (← parseDT (← getS nd "weightDataType")).isNone
  let x ← getInts inp "x"; let W ← getInts inp "W"
  let rows ← if m.act.isSome then thrRows (← getO inp "T") else pure #[]
  pure <| (List.range (nvec cfg)).flatMap fun p =>
    dotVec m MW MH SIMD PE (fun o j => prodV bx bw (at! x (p * MW + j)) (at! W (j * MH + o))) (rowOf rows)

def modelVVAU (cfg inp nd : Json) : R (List Int) := do
  let m ← dotM cfg nd
  let (ch, kk, px) ← vvGeom cfg
  let SIMD ← getN nd "SIMD"; let PE ← getN nd "PE"
  let bx := (← parseDT (← getS nd "inputDataType")).isNone
  let bw := (← parseDT (← getS nd "weightDataType")).isNone
  let x ← getInts inp "x"; let W ← getInts inp "W"
  let rows ← if m.act.isSome then thrRows (← getO inp "T") else pure #[]
  pure <| (List.range px).flatMap fun p =>
    dotVec m kk ch SIMD PE (fun c k => prodV bx bw (at! x (p * kk * ch + k * ch + c)) (at! W (c * kk + k))) (rowOf rows)

/-- Thresholding:先按 round_thresholds.py 处理(thrPrep),再按核算;另外返回处理后的 (numSteps, ActVal),
    和 FINN 推出的属性对照。 -/
def modelThr (cfg inp nd : Json) : R (List Int × Nat × Int) := do
  let C ← getN cfg "NumChannels"
  let x ← getInts inp "x"
  let ti ← hwTy (← getS cfg "inputDataType")
  let rows ← thrRows (← getO inp "T")
  let runtime := (← getN cfg "runtime_writeable_weights") == 1
  let some (prows, na) := thrPrep ti.lo ti.hi rows.toList runtime | throw "rejected: every threshold constant (ValueError)"
  let m : ThrM := { ti := ti, tt := ← hwTy (← getS nd "weightDataType"), o := ← hwTy (← getS nd "outputDataType"),
                    bipO := (← getS nd "outputDataType") == "BIPOLAR" }
  let bias := (← getI cfg "ActVal") + na
  let pa := prows.toArray
  let out := (List.range (nvec cfg * C)).map fun i => thrOne m (rowOf pa (i % C)) bias (at! x i)
  pure (out, (pa.getD 0 []).length, bias)

def modelRq (cfg inp nd : Json) : R (List Int) := do
  let C ← getN cfg "NumChannels"
  let x ← getInts inp "x"
  let sb ← getInts inp "scale_bits"; let bb ← getInts inp "bias_bits"
  let o ← hwTy (← getS nd "outputDataType")
  let narrow := (← getN nd "narrow") == 1
  let m : RqM := { o := o, mn := minInt (o.s == 1) narrow o.w, mx := maxInt (o.s == 1) narrow o.w }
  let pick (a : Array Int) (c : Nat) : Int := if a.size == 1 then at! a 0 else at! a c
  pure <| (List.range (nvec cfg * C)).map fun i =>
    rqOne m (f32q (pick sb (i % C)).toNat) (f32q (pick bb (i % C)).toNat) (at! x i)

def modelElt (cfg inp nd : Json) : R (List Int) := do
  let ls ← getNats cfg "lhs_shape"; let rs ← getNats cfg "rhs_shape"
  let op ← match ← getS cfg "op" with
    | "Add" => pure EOp.add | "Sub" => pure EOp.sub | "Mul" => pure EOp.mul | s => throw s!"op {s}"
  let o ← hwTy (← getS nd "out_dtype")
  let l ← getInts inp "lhs"; let r ← getInts inp "rhs"
  let os := bshape ls rs
  let lp := padShape os.length ls; let rp := padShape os.length rs
  pure <| (List.range (prodL os)).map fun i => eltOne o op (at! l (bidx os lp i)) (at! r (bidx os rp i))

def modelPool (cfg inp nd : Json) : R (List Int) := do
  let C ← getN cfg "Channels"
  let dims ← getNats cfg "IFMDim"; let ih := dims.getD 0 0; let iw := dims.getD 1 0
  let x ← getInts inp "x"
  let k ← getNats nd "KernelSize"; let s ← getNats nd "Stride"; let p ← getNats nd "Padding"
  let od ← getNats nd "OutImgDims"; let oh := od.getD 0 0; let ow := od.getD 1 0
  let idt ← hwTy (← getS nd "InputDataType")
  let o ← hwTy (← getS nd "OutputDataType")
  let win (i : Nat) := window x ih iw C ((i / C / ow * s.getD 0 1 : Nat) - (p.getD 0 0 : Int))
    ((i / C % ow * s.getD 1 1 : Nat) - (p.getD 1 0 : Int)) (k.getD 0 1) (k.getD 1 1) (i % C)
  match ← getS nd "Function" with
  | "MaxPool" =>
    let pad ← getI nd "PadValue"
    pure <| (List.range (oh * ow * C)).map fun i => maxWin o pad (win i)
  | "QuantAvgPool" =>
    let acc : Ty := ⟨← getN nd "AccumBits", idt.s⟩
    let sh ← getN nd "Size"
    pure <| (List.range (oh * ow * C)).map fun i => qavgWin acc o sh ((win i).filterMap id)
  | f => throw s!"pool function {f}"

def modelGap (cfg inp nd : Json) : R (List Int) := do
  let C ← getN cfg "NumChannels"
  let px := nvec cfg
  let x ← getInts inp "x"
  let o ← hwTy (← getS nd "tensor_dt_out")
  pure <| (List.range C).map fun c => gapOne o ((List.range px).map fun p => at! x (p * C + c))

/-- 返回 (模型输出, 附加信息)。 -/
def model (cas der : Json) : R (List Int × List (String × Json)) := do
  let op ← getS cas "op"
  let cfg ← getO cas "cfg"; let inp ← getO cas "inputs"
  let nd ← node der
  match op with
  | "MVAU" => pure (← modelMVAU cfg inp nd, [])
  | "VVAU" => pure (← modelVVAU cfg inp nd, [])
  | "Thresholding" =>
    let (out, ns, av) ← modelThr cfg inp nd
    pure (out, [("prep_numSteps", toJson ns), ("prep_ActVal", toJson av)])
  | "Requant" => pure (← modelRq cfg inp nd, [])
  | "ElementwiseBinary" => pure (← modelElt cfg inp nd, [])
  | "Pool" => pure (← modelPool cfg inp nd, [])
  | "GlobalAccPool" => pure (← modelGap cfg inp nd, [])
  | o => throw s!"unknown op {o}"

/-! ## 4. 一行进、一行出 -/

def jOpt : Option Int → Json
  | some i => toJson i
  | none => Json.null

def specLine (line : String) : String :=
  match Json.parse line with
  | .error e => (Json.mkObj [("error", toJson ("parse: " ++ e))]).compress
  | .ok cas =>
    let id := (cas.getObjVal? "id").toOption.getD Json.null
    match spec cas with
    | .ok out => (Json.mkObj [("id", id), ("spec", Json.arr (out.map jOpt).toArray)]).compress
    | .error e => (Json.mkObj [("id", id), ("error", toJson e)]).compress

/-- `--model` 的一行:{"case": …, "derived": …}。 -/
def modelLine (line : String) : String :=
  match Json.parse line with
  | .error e => (Json.mkObj [("error", toJson ("parse: " ++ e))]).compress
  | .ok j =>
    let cas := (j.getObjVal? "case").toOption.getD Json.null
    let der := (j.getObjVal? "derived").toOption.getD Json.null
    let id := (cas.getObjVal? "id").toOption.getD Json.null
    match model cas der with
    | .ok (out, extra) => (Json.mkObj ([("id", id), ("model", Json.arr (out.map toJson).toArray)] ++ extra)).compress
    | .error e => (Json.mkObj [("id", id), ("error", toJson e)]).compress

end Oracle
end Finn
end SecondGen
end Aivado
