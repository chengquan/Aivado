import AivadoFormal.SecondGen.FinnCore

/-
  P7 FINN 移植(二):在范围里的 finn-hlslib 核的转写模型(手抄,逐条对照源码;C-sim 对照见 formal/secondgen/finn)。
  每个模型拿 FINN 流程推出来的类型(accDataType、阈值类型、输出类型、Size / AccumBits……)当参数,和 C-sim 的
  输入一样;算的是 C++ 的整数 / 浮点语义,不是规格。规格在 FinnSpec.lean,两者相等的条件(前提)在 FinnThm.lean。

  · MVAU / VVAU(mvau.hpp / vvau.hpp + mac.hpp + activations.hpp):TAcc = decltype(activation.init) ——
    有阈值时 = 阈值类型 TT,没有时 = PassThroughActivation<TO> 的 TO;`acc += w * a` 逐项回绕;
    Bipolar × Bipolar = (a.v == b.v)(bipolar.hpp);ThresholdsActivation:count = Σ(T_i ≤ acc)(comp::less_equal),
    result_t(RESULT_BITS 位)= ActVal + count,`TR(result)`;BIPOLAR 输出按 BINARY 导出,FINN 读回后 2·y − 1。
    阈值先经 RoundAndClipThresholds(ceil、裁到 [acc.min, acc.max + 1]),再 `TT(t)` 存进 thresh.h。
  · Thresholding(thresholding.hpp thresholding<>):输入先 clamp 到 cmp_type(TT 的整数位 + TI 的符号位),
    M = clog2(N + 1) 级二分查找(`bstage`),`TO(ap_int<M+1>(res) + BIAS)`。阈值由 round_thresholds.py 处理:
    ceil、裁到 [min(TI), max(TI) + 1];非运行时可写时每行排序、删掉所有通道都恒满足 / 恒不满足的列,恒满足的列数加到 ActVal。
  · Requant(requant.hpp):`float(x) * scale + bias`(两次 float32 舍入,--std=c++17 下不融合成 FMA)、`hls::lrintf`
    (最近偶数)、clamp 到 [MIN, MAX]、`TO(rounded)`。float32 用「× 2^149 的整数」表示(最小的次正规数是 2^−149)。
  · ElementwiseBinary(elementwise_binary_hls.py 生成的 C++):`out_t[pe] = (lhs op rhs)`,赋给 OutType 回绕。
  · Pool(pool.hpp pool<F> + pad.hpp):MaxOp 初值 numeric_limits<TO>::lowest()(utils.hpp 的特化 = min(TO)),补的位置是
    PadValue;QuantAvgOp:累加器 ap_[u]int<AccumBits>(符号随输入)回绕累加、`EO(a >> SHIFT)`。
  · GlobalAccPool(pool_global<SumPool<tensor<TO,PE>>>):在输出类型里回绕累加。
-/

namespace Aivado
namespace SecondGen
namespace Finn

/-! ## 1. MVAU / VVAU -/

/-- ThresholdsActivation 的 result_t:ActVal ≥ 0 时 ap_uint<clog2(N + ActVal + 1)>,否则
    ap_int<1 + clog2(max(−ActVal, N + ActVal + 1))>。 -/
def resTy (av : Int) (n : Nat) : Ty :=
  if 0 ≤ av then ⟨clog2 (n + av.toNat + 1), 0⟩
  else ⟨1 + clog2 (max ((-av).toNat) ((n : Int) + av + 1).toNat), 1⟩

/-- 一个 MVAU / VVAU 节点推出来的类型。 -/
structure DotM where
  k : Ty            -- TAcc:有阈值时 = 阈值类型 TT(tensor_dt_in2),没有时 = 输出类型
  a : Ty            -- accDataType(RoundAndClipThresholds 的裁剪范围)
  o : Ty            -- 输出类型(BIPOLAR 输出 = BINARY)
  bipO : Bool       -- 输出是 BIPOLAR
  act : Option Int  -- ActVal;none = noActivation
deriving Repr, Inhabited

/-- activation.activate(nf, pe, accu)。thr 是这一路输出的阈值行(原始的半整数分子 2·T)。 -/
def actOut (m : DotM) (thr : List Int) (acc : Int) : Int :=
  match m.act with
  | none => acc
  | some av =>
    let c := countLe (thr.map (fun t2 => m.k.wrap (rcv m.a.lo m.a.hi t2))) acc
    let r := (resTy av thr.length).wrap (av + c)
    let y := m.o.wrap r
    if m.bipO then 2 * y - 1 else y

/-- 一路输出:`accu = init`,按折叠顺序 `mac`,再 activate。 -/
def dotCol (m : DotM) (ps : List Int) (thr : List Int) : Int := actOut m thr (accum m.k (m.k.wrap 0) ps)

/-- MVAU 一个输入向量:输出 o = nf·PE + pe(nf < NF、pe < PE),每路按 tile = nf·SF + sf、i < SIMD 的顺序累加
    下标 j = sf·SIMD + i 的乘积 pr o j。VVAU 同一个形状(MW → k_h·k_w,MH → Channels)。 -/
def dotVec (m : DotM) (MW MH SIMD PE : Nat) (pr : Nat → Nat → Int) (thrOf : Nat → List Int) : List Int :=
  (foldIdx (MH / PE) PE).map (fun o => dotCol m ((foldIdx (MW / SIMD) SIMD).map (pr o)) (thrOf o))

/-! ## 2. Thresholding -/

/-- cmp_type + clamp:TT 比 TI 窄(I_TT + S_TI < W_TI)时,输入先 clamp 到 (I_TT + S_TI) 位、TI 的符号。
    C++ 按位判断「高位都是符号扩展」,对 TI 范围里的值就是按值 clamp。 -/
def clampTC (ti tt : Ty) (x : Int) : Int :=
  if tt.w + ti.s < ti.w then
    let tc : Ty := ⟨tt.w + ti.s, ti.s⟩
    if tc.hi < x then tc.hi else if x < tc.lo then tc.lo else x
  else x

/-- 第 S 级(解出结果位 SN = M − 1 − S):k = res >> (SN + 1),K = ((N >> SN) + 1) / 2,
    scope = (K == 2^S) || k < K;这一级的存储放的是第 (2k + 1)·2^SN − 1 个阈值(INIT<S> 的布局)。 -/
def bstage (thr : Nat → Int) (N M : Nat) (x : Int) (res S : Nat) : Nat :=
  let SN := M - 1 - S
  let k := res / 2 ^ (SN + 1)
  let K := (N / 2 ^ SN + 1) / 2
  if (K == 2 ^ S || decide (k < K)) && decide (thr ((2 * k + 1) * 2 ^ SN - 1) ≤ x) then res + 2 ^ SN else res

/-- search():M = clog2(N + 1) 级,res 从 0 开始。 -/
def bsearch (thr : Nat → Int) (N : Nat) (x : Int) : Nat :=
  (List.range (clog2 (N + 1))).foldl (bstage thr N (clog2 (N + 1)) x) 0

structure ThrM where
  ti : Ty      -- 输入类型
  tt : Ty      -- 阈值类型(流程结束时的 weightDataType)
  o : Ty       -- 输出类型(BIPOLAR 输出 = BINARY)
  bipO : Bool
deriving Repr, Inhabited

/-- 一个输入:thr 是这个通道处理过的阈值(round_thresholds.py 之后),bias 是流程结束时的 ActVal。 -/
def thrOne (m : ThrM) (thr : List Int) (bias : Int) (x : Int) : Int :=
  let tv := thr.map m.tt.wrap
  let res := bsearch (fun i => tv.getD i 0) thr.length (clampTC m.ti m.tt x)
  let y := m.o.wrap ((res : Int) + bias)
  if m.bipO then 2 * y - 1 else y

/-- round_thresholds.py 对 Thresholding 的处理(整数输入):ceil、裁到 [lo, hi + 1];非运行时可写时每行排序,
    删掉所有行都 ≤ lo 的列(恒满足,个数加到 ActVal)和所有行都 ≥ hi + 1 的列(恒不满足);全部恒定时 ValueError。
    返回 (处理后的行, 恒满足的列数);none = ValueError。 -/
def thrPrep (lo hi : Int) (rows : List (List Int)) (runtime : Bool) : Option (List (List Int) × Nat) :=
  let r1 := rows.map (fun r => r.map (rcv lo hi))
  if r1.all (fun r => r.all (fun t => t ≤ lo || hi + 1 ≤ t)) then none
  else if runtime then some (r1, 0)
  else
    let r2 := r1.map (fun r => r.mergeSort (fun a b => decide (a ≤ b)))
    let n := (r2.headD []).length
    let col (j : Nat) := r2.map (fun r => r.getD j 0)
    let na := ((List.range n).filter (fun j => (col j).all (· ≤ lo))).length
    let nn := ((List.range n).filter (fun j => (col j).all (fun t => hi + 1 ≤ t))).length
    some (r2.map (fun r => (r.drop na).take (n - na - nn)), na)

/-! ## 3. Requant(float32 = 整数 × 2^−149) -/

/-- float32 位型 → 值 × 2^149(只用有限值)。 -/
def f32q (bits : Nat) : Int :=
  let e := bits / 2 ^ 23 % 256
  let m := bits % 2 ^ 23
  let mag : Nat := if e = 0 then m else (m + 2 ^ 23) * 2 ^ (e - 1)
  if bits / 2 ^ 31 % 2 = 1 then -(mag : Int) else mag

/-- n / 2^k 舍入到最近的整数,一半时取偶数。 -/
def rneNat (n k : Nat) : Nat :=
  if k = 0 then n else
  let d := n / 2 ^ k
  let r := n % 2 ^ k
  let h := 2 ^ (k - 1)
  if h < r || (r == h && d % 2 == 1) then d + 1 else d

/-- 位数(0 的位数是 0)。 -/
def bitlen (n : Nat) : Nat := if n = 0 then 0 else Nat.log2 n + 1

/-- 舍入到 float32(最近偶数;24 位有效数字,次正规区的单位是 2^−149 = 1)。不处理溢出(定义域保证不会)。 -/
def round32 (q : Int) : Int :=
  let n := q.natAbs
  let k := bitlen n - 24
  let v : Int := ((rneNat n k * 2 ^ k : Nat) : Int)
  if q < 0 then -v else v

/-- hls::lrintf(= std::lrintf,缺省舍入模式):q × 2^−149 舍入到最近整数,一半取偶。 -/
def lrintQ (q : Int) : Int :=
  let v : Int := rneNat q.natAbs 149
  if q < 0 then -v else v

structure RqM where
  o : Ty
  mn : Int     -- MIN_VAL = min_int(signed, narrow, bits)
  mx : Int     -- MAX_VAL = max_int(signed, narrow, bits)
deriving Repr, Inhabited

def rqOne (m : RqM) (sq bq : Int) (x : Int) : Int :=
  let xf := round32 (x * 2 ^ 149)                -- float(x[pe])
  let sc := round32 (round32 (xf * sq / 2 ^ 149) + bq)
  let r := lrintQ sc
  let r1 := if r < m.mn then m.mn else r
  let r2 := if r1 > m.mx then m.mx else r1
  m.o.wrap r2

/-! ## 4. ElementwiseBinary -/

inductive EOp | add | sub | mul
deriving Repr, BEq, DecidableEq, Inhabited

def EOp.ap : EOp → Int → Int → Int
  | .add, a, b => a + b
  | .sub, a, b => a - b
  | .mul, a, b => a * b

/-- `out_t[pe] = (lhs op rhs)`:ap_int 的运算是全精度的,赋给 OutType 回绕。 -/
def eltOne (o : Ty) (op : EOp) (l r : Int) : Int := o.wrap (op.ap l r)

/-! ## 5. Pool / GlobalAccPool -/

/-- MaxPool 一个窗口:none 是补的位置(值 PadValue);初值 lowest(TO) = TO.lo。 -/
def maxWin (o : Ty) (pad : Int) (win : List (Option Int)) : Int :=
  win.foldl (fun a v => max a (v.getD pad)) o.lo

/-- QuantAvgPool 一个窗口:累加器 ap_[u]int<AccumBits> 回绕累加,`EO(a >> SHIFT)`(算术右移 = 向下取整)。 -/
def qavgWin (acc o : Ty) (shift : Nat) (win : List Int) : Int :=
  o.wrap (accum acc (acc.wrap 0) win / 2 ^ shift)

/-- GlobalAccPool 一个通道:SumPool<TO>,在 TO 里回绕累加。 -/
def gapOne (o : Ty) (xs : List Int) : Int := accum o (o.wrap 0) xs

end Finn
end SecondGen
end Aivado
