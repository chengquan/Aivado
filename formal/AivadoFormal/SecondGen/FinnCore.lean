/-
  P7 第二阶段之前的移植(一):FINN(Xilinx/finn 893210c3 + finn-hlslib be12614d + QONNX 4c1f9b44)的公共部分。

  这个文件只放各个算子共用的东西:
  · `Ty`:QONNX 的整数类型(位宽 w、有符号 s ∈ {0, 1}),取值范围 [lo, hi] 和 ap_[u]int<w> 的赋值语义 `wrap`
    (取模 2^w,有符号时补码);
  · `accum`:按 C++ 逐项 `acc += v` 的回绕累加(mac.hpp `acc += w * a`、pool.hpp SumOp),和它等于「和的回绕」的引理;
  · `countLe` / `countLe2`:阈值计数(Σ(T_i ≤ x));阈值在规格里是半整数,存成分子(2·T),比较 2·T ≤ 2·x;
  · `rcv`:RoundAndClipThresholds(finn/transformation/streamline/round_thresholds.py)对一个阈值做的事:
    ceil,再裁到 [lo, hi + 1];
  · `clog2`:finn-hlslib utils.hpp 的 clog2,和 `n ≤ 2^clog2 n`;
  · `foldIdx`:折叠循环(外层 a < q、内层 b < d、下标 a·d + b)访问的下标序列 = [0, q·d)。

  只用 Lean 核心库(没有 Mathlib)。
-/

namespace Aivado
namespace SecondGen
namespace Finn

/-! ## 1. 整数类型 -/

/-- QONNX 的整数类型:INT<w>(s = 1)、UINT<w> / BINARY(s = 0)。BIPOLAR 不是这个形状(值 ±1),单独处理。 -/
structure Ty where
  w : Nat
  s : Nat
deriving Repr, BEq, DecidableEq, Inhabited

/-- 最大值 2^(w − s) − 1。 -/
def Ty.hi (t : Ty) : Int := ((2 ^ (t.w - t.s) : Nat) : Int) - 1
/-- 最小值 −s·2^(w − 1)。 -/
def Ty.lo (t : Ty) : Int := -(((t.s * 2 ^ (t.w - 1)) : Nat) : Int)
/-- 合法的类型:w ≥ 1、s ∈ {0, 1}。 -/
def Ty.ok (t : Ty) : Prop := 1 ≤ t.w ∧ t.s ≤ 1

/-- ap_int<w> / ap_uint<w> 的赋值(任意整数 → 取模 2^w;有符号时 ≥ 2^(w−1) 的减 2^w)。 -/
def Ty.wrap (t : Ty) (x : Int) : Int :=
  if t.s = 1 ∧ x % ((2 ^ t.w : Nat) : Int) ≥ ((2 ^ (t.w - 1) : Nat) : Int)
  then x % ((2 ^ t.w : Nat) : Int) - ((2 ^ t.w : Nat) : Int)
  else x % ((2 ^ t.w : Nat) : Int)

theorem pow_split (w : Nat) (h : 1 ≤ w) : 2 ^ w = 2 * 2 ^ (w - 1) := by
  obtain ⟨k, rfl⟩ : ∃ k, w = k + 1 := ⟨w - 1, by omega⟩
  simp only [Nat.add_sub_cancel, Nat.pow_succ]
  omega

theorem pow_pos2 (w : Nat) : 0 < 2 ^ w := Nat.pow_pos (by decide)

theorem wrap_emod (t : Ty) (x : Int) :
    t.wrap x % ((2 ^ t.w : Nat) : Int) = x % ((2 ^ t.w : Nat) : Int) := by
  unfold Ty.wrap
  split
  · have : x % ((2 ^ t.w : Nat) : Int) - ((2 ^ t.w : Nat) : Int)
        = x % ((2 ^ t.w : Nat) : Int) + (-1) * ((2 ^ t.w : Nat) : Int) := by omega
    rw [this, Int.add_mul_emod_self_right, Int.emod_emod]
  · rw [Int.emod_emod]

/-- `wrap` 只看 x mod 2^w。 -/
theorem wrap_congr (t : Ty) (x y : Int) (h : x % ((2 ^ t.w : Nat) : Int) = y % ((2 ^ t.w : Nat) : Int)) :
    t.wrap x = t.wrap y := by
  unfold Ty.wrap
  rw [h]

theorem wrap_wrap_add (t : Ty) (a b : Int) : t.wrap (t.wrap a + b) = t.wrap (a + b) := by
  apply wrap_congr
  rw [Int.add_emod, wrap_emod, ← Int.add_emod]

/-- 在范围里的值赋过去不变。 -/
theorem wrap_of_fits (t : Ty) (x : Int) (hok : t.ok) (hl : t.lo ≤ x) (hh : x ≤ t.hi) : t.wrap x = x := by
  obtain ⟨hw, hs⟩ := hok
  have hsp := pow_split t.w hw
  have hp := pow_pos2 (t.w - 1)
  unfold Ty.hi at hh
  unfold Ty.lo at hl
  unfold Ty.wrap
  generalize hP : 2 ^ (t.w - 1) = P at hsp hp hl hh
  rw [hsp]
  rcases Nat.lt_or_ge t.s 1 with h0 | h1
  · -- 无符号
    have hs0 : t.s = 0 := by omega
    rw [hs0, Nat.sub_zero, hsp] at hh
    have e : x % ((2 * P : Nat) : Int) = x := Int.emod_eq_of_lt (by rw [hs0] at hl; simp at hl; omega) (by omega)
    rw [e]
    simp [hs0]
  · have hs1 : t.s = 1 := by omega
    rw [hs1, hP] at hh
    rw [hs1, Nat.one_mul] at hl
    rcases Int.lt_or_le x 0 with hneg | hnn
    · have e : x % ((2 * P : Nat) : Int) = x + (2 * P : Nat) := by
        have e1 : x % ((2 * P : Nat) : Int) = (x + 1 * ((2 * P : Nat) : Int)) % ((2 * P : Nat) : Int) := by
          rw [Int.add_mul_emod_self_right]
        rw [e1, Int.one_mul]
        exact Int.emod_eq_of_lt (by omega) (by omega)
      rw [e]
      simp [hs1]
      omega
    · have e : x % ((2 * P : Nat) : Int) = x := Int.emod_eq_of_lt hnn (by omega)
      rw [e]
      simp [hs1]
      omega

/-! ## 2. 回绕累加 -/

/-- C++ `acc += v` 逐项(acc 的类型是 t)。 -/
def accum (t : Ty) (a : Int) : List Int → Int
  | [] => a
  | v :: vs => accum t (t.wrap (a + v)) vs

def lsum : List Int → Int
  | [] => 0
  | v :: vs => v + lsum vs

theorem accum_wrap (t : Ty) : ∀ (l : List Int) (a : Int), accum t (t.wrap a) l = t.wrap (a + lsum l)
  | [], a => by simp [accum, lsum]
  | v :: vs, a => by
    simp only [accum, lsum]
    rw [wrap_wrap_add, accum_wrap t vs (a + v)]
    congr 1
    omega

/-- 累加器初值是 TAcc(0):和在类型范围里时,回绕累加 = 精确的和。 -/
theorem accum_exact (t : Ty) (l : List Int) (hok : t.ok) (hl : t.lo ≤ lsum l) (hh : lsum l ≤ t.hi) :
    accum t (t.wrap 0) l = lsum l := by
  rw [accum_wrap, Int.zero_add]
  exact wrap_of_fits t _ hok hl hh

theorem lsum_append : ∀ (a b : List Int), lsum (a ++ b) = lsum a + lsum b
  | [], b => by simp [lsum]
  | v :: vs, b => by simp only [List.cons_append, lsum]; rw [lsum_append vs b]; omega

/-! ## 3. 阈值计数 -/

/-- Σ(T_i ≤ y)(整数阈值,硬件里的比较)。 -/
def countLe : List Int → Int → Nat
  | [], _ => 0
  | t :: ts, y => (if t ≤ y then 1 else 0) + countLe ts y

/-- Σ(T_i ≤ y),阈值是半整数,存分子 t2 = 2·T_i(规格:qonnx multithreshold 的 `thresholds <= x`)。 -/
def countLe2 : List Int → Int → Nat
  | [], _ => 0
  | t :: ts, y => (if t ≤ 2 * y then 1 else 0) + countLe2 ts y

theorem countLe_le : ∀ (l : List Int) (y : Int), countLe l y ≤ l.length
  | [], _ => by simp [countLe]
  | t :: ts, y => by
    simp only [countLe, List.length_cons]
    have := countLe_le ts y
    split <;> omega

theorem countLe2_le : ∀ (l : List Int) (y : Int), countLe2 l y ≤ l.length
  | [], _ => by simp [countLe2]
  | t :: ts, y => by
    simp only [countLe2, List.length_cons]
    have := countLe2_le ts y
    split <;> omega

/-- ceil(t2 / 2)。 -/
def ceil2 (t2 : Int) : Int := (t2 + 1) / 2

/-- RoundAndClipThresholds:`np.clip(np.ceil(T), lo, hi + 1)`。 -/
def rcv (lo hi t2 : Int) : Int := max lo (min (hi + 1) (ceil2 t2))

theorem rcv_le_iff (lo hi t2 y : Int) (hl : lo ≤ y) (hh : y ≤ hi) : rcv lo hi t2 ≤ y ↔ t2 ≤ 2 * y := by
  unfold rcv ceil2
  omega

theorem rcv_range (lo hi t2 : Int) (h : lo ≤ hi) : lo ≤ rcv lo hi t2 ∧ rcv lo hi t2 ≤ hi + 1 := by
  unfold rcv
  omega

/-- 先 RoundAndClip、再按类型 t 存(`TT(threshold)`),在 [lo, hi] 里的 y 的计数和规格的计数相同
    (存的类型放得下这一行裁过的阈值)。 -/
theorem countLe_rc (t : Ty) (lo hi y : Int) (hok : t.ok) (hl : lo ≤ y) (hh : y ≤ hi) :
    ∀ l : List Int, (∀ t2 ∈ l, t.lo ≤ rcv lo hi t2 ∧ rcv lo hi t2 ≤ t.hi) →
      countLe (l.map (fun t2 => t.wrap (rcv lo hi t2))) y = countLe2 l y
  | [], _ => by simp [countLe, countLe2]
  | t2 :: ts, hfit => by
    simp only [List.map_cons, countLe, countLe2]
    rw [countLe_rc t lo hi y hok hl hh ts (fun u hu => hfit u (List.mem_cons_of_mem _ hu))]
    have h0 := hfit t2 (List.mem_cons_self ..)
    rw [wrap_of_fits t _ hok h0.1 h0.2]
    by_cases h : t2 ≤ 2 * y
    · simp [h, (rcv_le_iff lo hi t2 y hl hh).mpr h]
    · have h' : ¬ rcv lo hi t2 ≤ y := fun h' => h ((rcv_le_iff lo hi t2 y hl hh).mp h')
      simp [h, h']

/-- bipolar.hpp:Bipolar × Bipolar = (a == b)(xnor);其余是普通乘法(Bipolar × ap_int = ±x)。值用 ±1 表示 BIPOLAR。
    规格(MVAU.execute_node 的 xnorpopcount、VVAU 的 (Σ + K)/2)对 ±1 的值是同一个数,所以模型和规格共用这个定义。 -/
def prodV (bx bw : Bool) (x w : Int) : Int :=
  if bx && bw then (if x == w then 1 else 0) else x * w

/-! ## 4. clog2(finn-hlslib utils.hpp:`x<2? 0 : 1+clog2((x+1)/2)`) -/

def clog2 (x : Nat) : Nat :=
  if h : x < 2 then 0 else 1 + clog2 ((x + 1) / 2)
termination_by x
decreasing_by omega

theorem le_pow_clog2 : ∀ (x : Nat), x ≤ 2 ^ clog2 x := by
  intro x
  induction x using Nat.strongRecOn with
  | ind x ih =>
    unfold clog2
    split
    · simp; omega
    · rename_i h
      have := ih ((x + 1) / 2) (by omega)
      rw [Nat.pow_add, Nat.pow_one]
      omega

/-! ## 5. 折叠循环的下标 -/

/-- `for a < q: for b < d: 下标 a·d + b`。 -/
def foldIdx (q d : Nat) : List Nat := (List.range q).flatMap (fun a => (List.range d).map (fun b => a * d + b))

theorem foldIdx_eq : ∀ (q d : Nat), foldIdx q d = List.range (q * d)
  | 0, d => by simp [foldIdx]
  | q + 1, d => by
    unfold foldIdx
    rw [List.range_succ, List.flatMap_append, Nat.succ_mul, List.range_add]
    have := foldIdx_eq q d
    unfold foldIdx at this
    rw [this]
    simp

end Finn
end SecondGen
end Aivado
