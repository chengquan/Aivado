/-
Rtl/MacSpec.lean —— INT8 点积核 common_core_mac_int8 的 RTL → Lean 对应:各组合共用的引理(手写,证出来的,不在信任基里)。

生成的网表(Rtl/Gen/Mac8_*.lean)里,一个点积核是一条纯前馈流水:输入寄存 → TIN 个乘法 → clog2(TIN) 级两两相加 → 输出补拍。
每个组合的证明(Rtl/Proof/Mac8_*.lean,按 formal/rtl/templates/Mac8.lean.in 生成)把这条流水接到手写模型
Int8Mac.lean 上:乘积就是 `lane` 取出来的有符号数相乘,加法树的每一级就是模型的 `pairSum`,末级 = `dot`。
这里放与组合无关的部分:
  · 位向量那一层的两两相加 `pairAdd` / 加法树 `treeBV`,和模型(整数)那一层的 `pairSum` / `tree` 在不溢出时一致;
  · 乘法叶子:两个 8 位有符号数符号扩展到 16 位再相乘,取有符号值 = 两数之积(INT8 × INT8 落在 16 位里);
  · 符号扩展叶子:网表里「把符号位一位一位拼到高位」的写法 = `signExtend`;
  · 列表求和 = `sumTo`(模型的 `dot` 用的求和)。
全部只用 Lean 核心的 BitVec / Int 引理,没有 bv_decide,公理只有那三条标准的。
-/
import AivadoFormal.Int8Mac
import AivadoFormal.Int4Weight
import AivadoFormal.Rtl.BtorSem

namespace Aivado.Rtl.MacSpec
open Aivado Aivado.Btor

/-- 第 k 个通道:x 的第 k·slot 位起取 w 位,当有符号数。和网表里 `slice w _ (k·slot) x` 取的是同一段。 -/
def lane (w slot k : Nat) {n : Nat} (x : BitVec n) : Int := (slice w 0 (k * slot) x).toInt

/-- 位向量那一层的「一级加法树」:相邻两个相加(和模型的 `pairSum` 同形)。 -/
def pairAdd {w : Nat} : List (BitVec w) → List (BitVec w)
  | a :: b :: rest => (a + b) :: pairAdd rest
  | l => l

/-- 位向量那一层的 k 级加法树。 -/
def treeBV {w : Nat} : Nat → List (BitVec w) → List (BitVec w)
  | 0, l => l
  | k + 1, l => treeBV k (pairAdd l)

/-- 一串位向量的有符号值。 -/
def ints {w : Nat} (l : List (BitVec w)) : List Int := l.map BitVec.toInt

/-! ### 不溢出时,位向量加法 = 整数加法 -/

theorem toInt_add_of_range {w : Nat} (x y : BitVec w)
    (h1 : -(2 ^ w : Int) ≤ 2 * (x.toInt + y.toInt)) (h2 : 2 * (x.toInt + y.toInt) < 2 ^ w) :
    (x + y).toInt = x.toInt + y.toInt := by
  rw [BitVec.toInt_add]
  apply Int.bmod_eq_of_le_mul_two
  · push_cast; omega
  · push_cast; omega

/-- 一级:每个数都在 [lo, hi] 里、两两之和不出 w 位 ⇒ 位向量那层的一级 = 模型的 `pairSum`。 -/
theorem pairAdd_ints {w : Nat} {lo hi : Int}
    (hlo : -(2 ^ w : Int) ≤ 2 * (2 * lo)) (hhi : 2 * (2 * hi) < 2 ^ w) :
    ∀ l : List (BitVec w), AllIn lo hi (ints l) → ints (pairAdd l) = pairSum (ints l)
  | [], _ => rfl
  | [_], _ => rfl
  | a :: b :: rest, h => by
    have ha := h a.toInt (by simp [ints])
    have hb := h b.toInt (by simp [ints])
    have hr : AllIn lo hi (ints rest) := fun x hx => h x (by simp [ints] at hx ⊢; simp [hx])
    simp only [pairAdd, ints, List.map_cons, pairSum] at *
    rw [toInt_add_of_range a b (by omega) (by omega)]
    rw [show List.map BitVec.toInt (pairAdd rest) = pairSum (List.map BitVec.toInt rest) from
      pairAdd_ints hlo hhi rest hr]

/-- k 级:叶子都在 [lo, hi] 里(lo ≤ 0 ≤ hi),而且 lo·2^k、hi·2^k 的两倍都不出 w 位 ⇒ 位向量那层的加法树 = 模型的 `tree`。
    (模型的 `tree_bounds` 给出每一级的范围,所以每一级的加法都不回绕。) -/
theorem treeBV_ints {w : Nat} (k : Nat) :
    ∀ (lo hi : Int) (l : List (BitVec w)), lo ≤ 0 → 0 ≤ hi →
    -(2 ^ w : Int) ≤ 2 * (lo * 2 ^ k) → 2 * (hi * 2 ^ k) < 2 ^ w →
    AllIn lo hi (ints l) → ints (treeBV k l) = tree k (ints l) := by
  induction k with
  | zero => intro lo hi l _ _ _ _ _; rfl
  | succ k ih =>
    intro lo hi l hlo hhi h1 h2 hl
    have e : (2 : Int) ^ (k + 1) = 2 * 2 ^ k := by rw [Int.pow_succ]; omega
    have hp : (1 : Int) ≤ 2 ^ k := Int.pow_pos (by omega)
    rw [e] at h1 h2
    have hlo2 : -(2 ^ w : Int) ≤ 2 * (2 * lo) := by
      have : lo * (2 * 2 ^ k) ≤ 2 * lo := by
        have : lo * (2 ^ k - 1) ≤ 0 := Int.mul_nonpos_of_nonpos_of_nonneg hlo (by omega)
        rw [Int.mul_sub] at this; rw [Int.mul_comm 2 (2 ^ k), ← Int.mul_assoc]; omega
      omega
    have hhi2 : 2 * (2 * hi) < 2 ^ w := by
      have : 2 * hi ≤ hi * (2 * 2 ^ k) := by
        have : 0 ≤ hi * (2 ^ k - 1) := Int.mul_nonneg hhi (by omega)
        rw [Int.mul_sub] at this; rw [Int.mul_comm 2 (2 ^ k), ← Int.mul_assoc]; omega
      omega
    simp only [treeBV, tree]
    rw [← pairAdd_ints hlo2 hhi2 l hl]
    apply ih (2 * lo) (2 * hi) (pairAdd l) (by omega) (by omega)
    · rw [Int.mul_assoc, ← Int.mul_left_comm lo 2 (2 ^ k)]; exact h1
    · rw [Int.mul_assoc, ← Int.mul_left_comm hi 2 (2 ^ k)]; exact h2
    · rw [pairAdd_ints hlo2 hhi2 l hl]; exact pairSum_allIn hlo hhi _ hl

/-! ### 乘法叶子和符号扩展叶子 -/

theorem toInt_isI8 (x : BitVec 8) : IsI8 x.toInt := by
  have h1 : -128 ≤ x.toInt := BitVec.le_toInt x
  have h2 : x.toInt < 128 := BitVec.toInt_lt
  constructor <;> omega

/-- INT8 × INT8:两个 8 位有符号数各自符号扩展到 16 位再做 16 位乘法,有符号值就是两数之积(不回绕)。 -/
theorem mul_sext_toInt (x y : BitVec 8) :
    (mul (sext 16 x) (sext 16 y)).toInt = x.toInt * y.toInt := by
  simp only [mul, sext]
  rw [BitVec.toInt_mul, BitVec.toInt_signExtend_of_le (by omega), BitVec.toInt_signExtend_of_le (by omega)]
  have hb := i8_mul_bounds (toInt_isI8 x) (toInt_isI8 y)
  apply Int.bmod_eq_of_le_mul_two
  · show -(65536 : Int) ≤ _; omega
  · show _ < (65536 : Int); omega

/-- 符号扩展不改有符号值。 -/
theorem toInt_sext {n : Nat} (w : Nat) (x : BitVec n) (h : n ≤ w) : (sext w x).toInt = x.toInt :=
  BitVec.toInt_signExtend_of_le h

/-- 网表里的符号扩展写法:把 x 的符号位(第 n−1 位)拼在 y = signExtend m x 的上面,得到 signExtend (m+1) x。 -/
theorem concat_sign {n m : Nat} (w hi : Nat) (x : BitVec n) (hnm : n ≤ m) (hw : w = m + 1)
    (hh : hi = n - 1) :
    concat w (slice 1 hi hi x) (x.signExtend m) = x.signExtend w := by
  subst hw hh
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  simp only [concat, slice, BitVec.getLsbD_setWidth, BitVec.getLsbD_append, BitVec.getLsbD_signExtend,
    BitVec.getLsbD_ushiftRight, BitVec.msb_eq_getLsbD_last]
  by_cases h1 : i < m
  · simp [h1, hi]
  · have him : i = m := by omega
    have h2 : ¬ m < n := by omega
    subst him
    simp [h2, hi]

/-- 最里面那一层:y 就是 x 自己(m = n)。 -/
theorem concat_sign0 {n : Nat} (w hi : Nat) (x : BitVec n) (hw : w = n + 1) (hh : hi = n - 1) :
    concat w (slice 1 hi hi x) x = x.signExtend w := by
  have := concat_sign w hi x (Nat.le_refl n) hw hh
  rwa [show x.signExtend n = x from BitVec.signExtend_eq x] at this

/-- 同一种写法,但符号位是从原来那根宽线上直接取的那一位(INT4 权重档:`slice 1 (lo+n−1) (lo+n−1) y` 拼在
    `slice n _ lo y` 的扩展上面)。那一位就是 `slice n _ lo y` 的最高位,所以结果一样是符号扩展。 -/
theorem concat_sign_slice {N n m : Nat} (w h hi lo : Nat) (y : BitVec N) (hn : 0 < n) (hnm : n ≤ m)
    (hw : w = m + 1) (hh : h = lo + (n - 1)) :
    concat w (slice 1 h h y) ((slice n hi lo y).signExtend m) = (slice n hi lo y).signExtend w := by
  have e : slice 1 h h y = slice 1 (n - 1) (n - 1) (slice n hi lo y) := by
    apply BitVec.eq_of_getLsbD_eq
    intro i hi1
    have : i = 0 := by omega
    subst this
    simp only [slice, BitVec.getLsbD_setWidth, BitVec.getLsbD_ushiftRight]
    simp [hh, show n - 1 < n by omega, Nat.add_comm]
  rw [e]
  exact concat_sign w (n - 1) (slice n hi lo y) hnm hw rfl

theorem concat_sign_slice0 {N n : Nat} (w h hi lo : Nat) (y : BitVec N) (hn : 0 < n)
    (hw : w = n + 1) (hh : h = lo + (n - 1)) :
    concat w (slice 1 h h y) (slice n hi lo y) = (slice n hi lo y).signExtend w := by
  have := concat_sign_slice w h hi lo y hn (Nat.le_refl n) hw hh
  rwa [show (slice n hi lo y).signExtend n = slice n hi lo y from BitVec.signExtend_eq _] at this

/-- 一串位向量各自符号扩展(变宽)不改有符号值。 -/
theorem ints_map_sext {n : Nat} (w : Nat) (l : List (BitVec n)) (h : n ≤ w) :
    ints (l.map (fun x => x.signExtend w)) = ints l := by
  simp only [ints, List.map_map]
  apply List.map_congr_left
  intro x _
  exact BitVec.toInt_signExtend_of_le h

/-! ### 列表求和 = sumTo -/

theorem sum_map_range (n : Nat) (f : Nat → Int) : ((List.range n).map f).sum = sumTo n f := by
  induction n with
  | zero => rfl
  | succ n ih => rw [List.range_succ, List.map_append, List.sum_append, ih]; simp [sumTo_succ]

/-! ### 模型那边的乘积列表 -/

/-- TIN 个乘积:第 k 个 = a 的第 k 个通道(wa 位、槽宽 sa)× b 的第 k 个通道(wb 位、槽宽 sb),都当有符号数。 -/
def prods (n wa sa wb sb : Nat) {N M : Nat} (a : BitVec N) (b : BitVec M) : List Int :=
  (List.range n).map (fun k => lane wa sa k a * lane wb sb k b)

theorem prods_length (n wa sa wb sb : Nat) {N M : Nat} (a : BitVec N) (b : BitVec M) :
    (prods n wa sa wb sb a b).length = n := by simp [prods]

/-- 乘积之和就是模型的点积 `Int8Mac.dot`。 -/
theorem prods_sum (n wa sa wb sb : Nat) {N M : Nat} (a : BitVec N) (b : BitVec M) :
    (prods n wa sa wb sb a b).sum = dot n (fun k => lane wa sa k a) (fun k => lane wb sb k b) :=
  sum_map_range n _

theorem toInt_isI4 (x : BitVec 4) : IsI4 x.toInt := by
  have h1 : -8 ≤ x.toInt := BitVec.le_toInt x
  have h2 : x.toInt < 8 := BitVec.toInt_lt
  constructor <;> omega

/-- INT8 × INT8:每个乘积在 [−16256, 16384] 里(Int8Mac.i8_mul_bounds)。 -/
theorem prods_allIn8 (n sa sb : Nat) {N M : Nat} (a : BitVec N) (b : BitVec M) :
    AllIn (-16256) 16384 (prods n 8 sa 8 sb a b) := by
  intro x hx
  simp only [prods, List.mem_map, List.mem_range] at hx
  obtain ⟨k, _, rfl⟩ := hx
  exact i8_mul_bounds (toInt_isI8 _) (toInt_isI8 _)

/-- INT8 × INT4:INT4 ⊂ INT8(Int4Weight.i4_is_i8),所以同一个范围照用。 -/
theorem prods_allIn4 (n sa sb : Nat) {N M : Nat} (a : BitVec N) (b : BitVec M) :
    AllIn (-16256) 16384 (prods n 8 sa 4 sb a b) := by
  intro x hx
  simp only [prods, List.mem_map, List.mem_range] at hx
  obtain ⟨k, _, rfl⟩ := hx
  exact i8_mul_bounds (toInt_isI8 _) (i4_is_i8 (toInt_isI4 _))

theorem length_ints {w : Nat} (l : List (BitVec w)) : (ints l).length = l.length := by simp [ints]

end Aivado.Rtl.MacSpec
