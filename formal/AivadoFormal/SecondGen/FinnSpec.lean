import AivadoFormal.SecondGen.FinnCore

/-
  P7 FINN 移植(三):可执行规格(= 声明的取值域表 formal/secondgen/finn/finn_domain.json 的 spec 列,写在定理之前)。
  P7 的预注册 §6.1:这就是各臂的判据(oracle)。全是精确的整数 / 有理数运算,不碰任何硬件类型:

  · MVAU / VVAU:y = Σ_j x_j·w_j(BIPOLAR × BIPOLAR:符号相同的个数);有阈值时 y' = ActVal + #{i : T_i ≤ y},
    输出 BIPOLAR 时 y' = 2·count − 1(MVAU.execute_node + qonnx multithreshold)。阈值是半整数,存分子 2·T。
  · Thresholding:同上,输入是 x 本身。
  · Requant:y = clip(floor(x·s + b + 1/2), MIN, MAX),s、b 取 float32 的精确值;MIN / MAX = min_int / max_int。
  · ElementwiseBinary:y = l op r(精确整数;广播在 FinnOracle.lean 里按 numpy 的规则)。
  · MaxPool:窗口里真实像素的最大值(补的位置不参与);没有真实像素的窗口,规格没有定义(none)。
  · QuantAvgPool2d:floor(Σ / 2^shifts),shifts = max(0, bitlen((2^ibits − 1)·k²) − obits)。
  · GlobalAccPool:y = Σ。
-/

namespace Aivado
namespace SecondGen
namespace Finn

/-- 一路 MVAU / VVAU 输出的规格:ps 是乘积,thr 是这一路的阈值分子(2·T)。 -/
def dotSpecCol (act : Option Int) (bipO : Bool) (ps : List Int) (thr : List Int) : Int :=
  let y := lsum ps
  match act with
  | none => y
  | some av => if bipO then 2 * (countLe2 thr y : Int) - 1 else av + countLe2 thr y

/-- 一个输入向量:输出 o < MH,y_o = Σ_{j < MW} pr o j。 -/
def dotSpecVec (act : Option Int) (bipO : Bool) (MW MH : Nat) (pr : Nat → Nat → Int) (thrOf : Nat → List Int) :
    List Int :=
  (List.range MH).map (fun o => dotSpecCol act bipO ((List.range MW).map (pr o)) (thrOf o))

/-- Thresholding 一个输入。 -/
def thrSpec (av : Int) (bipO : Bool) (thr : List Int) (x : Int) : Int :=
  if bipO then 2 * (countLe2 thr x : Int) - 1 else av + countLe2 thr x

/-- qonnx min_int(signed, narrow, bits)。 -/
def minInt (signed narrow : Bool) (bits : Nat) : Int :=
  if signed then (if narrow then -((2 ^ (bits - 1) : Nat) : Int) + 1 else -((2 ^ (bits - 1) : Nat) : Int)) else 0

/-- qonnx max_int(signed, narrow, bits)。 -/
def maxInt (signed narrow : Bool) (bits : Nat) : Int :=
  if signed then ((2 ^ (bits - 1) : Nat) : Int) - 1
  else (if narrow then ((2 ^ bits : Nat) : Int) - 2 else ((2 ^ bits : Nat) : Int) - 1)

/-- Requant 一个输入:sq、bq 是 s、b × 2^149(float32 的精确值)。floor((x·sq + bq)/2^149 + 1/2)。 -/
def rqSpec (mn mx : Int) (sq bq : Int) (x : Int) : Int :=
  let r := (x * sq + bq + 2 ^ 148) / 2 ^ 149
  max mn (min mx r)

/-- MaxPool 一个窗口的规格:真实像素的最大值;没有真实像素时 none。 -/
def maxSpec (win : List (Option Int)) : Option Int :=
  win.foldl (fun a v => match a, v with
    | none, v => v
    | some a, none => some a
    | some a, some b => some (max a b)) none

/-- qonnx QuantAvgPool2d.get_shifts。 -/
def qShift (ibits k obits : Nat) : Nat :=
  let acc := (Nat.log2 ((2 ^ ibits - 1) * k * k)) + (if (2 ^ ibits - 1) * k * k = 0 then 0 else 1)
  acc - obits

def qavgSpec (shift : Nat) (win : List Int) : Int := lsum win / 2 ^ shift

end Finn
end SecondGen
end Aivado
