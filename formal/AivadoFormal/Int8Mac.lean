/-
Int8Mac.lean —— INT8 × INT8 点积(common/core/common_core_mac_int8.v;B3 前是 04_CONV_INT8/int8_mac/convi8_mac_int8.v)的数值规格和位宽定理。

RTL 里一路点积 = TIN 个有符号 8 位乘积,过一棵 clog2(TIN) 级的两两加法树,结果 OUT_DW = 16 + clog2(TIN) 位。
这里证明三件事:
  1. 一个乘积落在 [-16256, 16384](i8_mul_bounds);
  2. TIN = 2^k 时点积落在 (16+k) 位有符号数的范围里,而且 (15+k) 位不够(psum_width_sufficient / psum_width_tight)
     —— 也就是头文件里 `I8_PSUM_DW = 16 + log2_base_Tin` 这个取值不多不少;
  3. 加法树算出来的就是这些乘积的和,并且树上每一级的每个节点都没有超出 OUT_DW(tree_eq_sum / tree_no_overflow)。
-/
import AivadoFormal.Sum

namespace Aivado

/-- 有符号 8 位整数的取值范围。 -/
def IsI8 (x : Int) : Prop := -128 ≤ x ∧ x ≤ 127

/-- 8 位口上的一个码(低 8 位)按补码读出的整数(2026-12-10,前提登记表剩余假设证明:INT8 操作数写成 8 位码,
    `IsI8` 就不再是「模型的类型 = RTL 的位宽」这条信任假设,而是定理 `i8v_isI8`)。 -/
def i8v (c : Nat) : Int := if c % 256 < 128 then ((c % 256 : Nat) : Int) else ((c % 256 : Nat) : Int) - 256

/-- ★任何码按补码读出来都是 INT8。 -/
theorem i8v_isI8 (c : Nat) : IsI8 (i8v c) := by
  unfold i8v IsI8
  have := Nat.mod_lt c (show 256 > 0 by decide)
  split <;> omega

/-- depthwise 一条通路的窗口:n 个激活码、n 个权重码读成的整数都是 INT8(`dw_acc_fits32` 的 hw / ht)。 -/
theorem i8_window_codes (n : Nat) (cw ct : Nat → Nat) :
    (∀ k, k < n → IsI8 (i8v (cw k))) ∧ (∀ k, k < n → IsI8 (i8v (ct k))) :=
  ⟨fun _ _ => i8v_isI8 _, fun _ _ => i8v_isI8 _⟩

/-- INT8 卷积的输入张量(通道, 行, 列)和权重张量(输出通道, 输入通道, ky, kx)都由 8 位码读成(`dse_layer_correct_pc` 的 hx / hw)。 -/
theorem i8_tensor_codes (xc : Nat → Nat → Nat → Nat) (wc : Nat → Nat → Nat → Nat → Nat) :
    (∀ ci h w', IsI8 (i8v (xc ci h w'))) ∧ (∀ co ci ky kx, IsI8 (i8v (wc co ci ky kx))) :=
  ⟨fun _ _ _ => i8v_isI8 _, fun _ _ _ _ => i8v_isI8 _⟩

/-- 两个 INT8 相乘:最小 -128×127 = -16256,最大 (-128)×(-128) = 16384。 -/
theorem i8_mul_bounds {a b : Int} (ha : IsI8 a) (hb : IsI8 b) :
    -16256 ≤ a * b ∧ a * b ≤ 16384 := by
  obtain ⟨ha1, ha2⟩ := ha
  obtain ⟨hb1, hb2⟩ := hb
  have h1 : 0 ≤ (a + 128) * (127 - b) := Int.mul_nonneg (by omega) (by omega)
  have h2 : 0 ≤ (127 - a) * (b + 128) := Int.mul_nonneg (by omega) (by omega)
  have h3 : 0 ≤ (a + 128) * (b + 128) := Int.mul_nonneg (by omega) (by omega)
  have h4 : 0 ≤ (127 - a) * (127 - b) := Int.mul_nonneg (by omega) (by omega)
  have e1 : (a + 128) * (127 - b) = 127 * a - a * b + 16256 - 128 * b := by grind
  have e2 : (127 - a) * (b + 128) = 127 * b - a * b + 16256 - 128 * a := by grind
  have e3 : (a + 128) * (b + 128) = a * b + 128 * a + 128 * b + 16384 := by grind
  have e4 : (127 - a) * (127 - b) = a * b - 127 * a - 127 * b + 16129 := by grind
  rw [e1] at h1; rw [e2] at h2; rw [e3] at h3; rw [e4] at h4
  constructor <;> omega

/-- 点积:Σ_{i<n} a i * w i。 -/
def dot (n : Nat) (a w : Nat → Int) : Int := sumTo n (fun i => a i * w i)

/-- n 项 INT8 点积的范围。 -/
theorem dot_bounds (n : Nat) (a w : Nat → Int)
    (ha : ∀ i, i < n → IsI8 (a i)) (hw : ∀ i, i < n → IsI8 (w i)) :
    n * (-16256) ≤ dot n a w ∧ dot n a w ≤ n * 16384 :=
  ⟨sumTo_ge n _ _ (fun i hi => (i8_mul_bounds (ha i hi) (hw i hi)).1),
   sumTo_le n _ _ (fun i hi => (i8_mul_bounds (ha i hi) (hw i hi)).2)⟩

/-- ★部分和位宽够用:TIN ≤ 2^k 时,点积落在 (16+k) 位有符号数里,即 [-2^(15+k), 2^(15+k) - 1]。
    对应 RTL:OUT_DW = MUL_DW + TREE_LV = 16 + clog2(TIN);头文件:I8_PSUM_DW = 16 + log2_base_Tin。 -/
theorem psum_width_sufficient (k n : Nat) (hn : n ≤ 2 ^ k) (a w : Nat → Int)
    (ha : ∀ i, i < n → IsI8 (a i)) (hw : ∀ i, i < n → IsI8 (w i)) :
    -(2 : Int) ^ (15 + k) ≤ dot n a w ∧ dot n a w ≤ (2 : Int) ^ (15 + k) - 1 := by
  obtain ⟨h1, h2⟩ := dot_bounds n a w ha hw
  have hp : (2 : Int) ^ (15 + k) = 32768 * 2 ^ k := by rw [Int.pow_add]; rfl
  have hn' : (n : Int) ≤ 2 ^ k := by exact_mod_cast hn
  have hpos : (0 : Int) < 2 ^ k := Int.pow_pos (by omega)
  rw [hp]; constructor <;> omega

/-- ★少一位就不够:TIN = 2^k、激活和权重全取 -128 时,点积 = 2^(14+k),
    超出 (15+k) 位有符号数的上限 2^(14+k) - 1。
    所以 16 + clog2(TIN) 是最小的位宽 —— 头文件注释里「原来写死 20,Tin=64 时丢高位」说的就是这个界。 -/
theorem psum_width_tight (k : Nat) :
    dot (2 ^ k) (fun _ => -128) (fun _ => -128) = (2 : Int) ^ (14 + k) := by
  have hp : (2 : Int) ^ (14 + k) = 16384 * 2 ^ k := by rw [Int.pow_add]; rfl
  have : dot (2 ^ k) (fun _ => -128) (fun _ => -128) = ((2 ^ k : Nat) : Int) * 16384 := by
    unfold dot; exact sumTo_const _ _
  rw [this, hp]; push_cast; omega

/-! ### 加法树 -/

/-- 加法树的一级:相邻两个相加。(元素个数是奇数时最后一个原样留下;RTL 里 TIN 是 2 的幂,不会出现。) -/
def pairSum : List Int → List Int
  | a :: b :: rest => (a + b) :: pairSum rest
  | l => l

/-- k 级加法树。 -/
def tree : Nat → List Int → List Int
  | 0, l => l
  | k + 1, l => tree k (pairSum l)

theorem pairSum_sum : ∀ l : List Int, (pairSum l).sum = l.sum
  | [] => rfl
  | [_] => rfl
  | a :: b :: rest => by
    simp only [pairSum, List.sum_cons, pairSum_sum rest]; omega

theorem pairSum_length : ∀ l : List Int, (pairSum l).length = (l.length + 1) / 2
  | [] => rfl
  | [_] => by simp [pairSum]
  | a :: b :: rest => by
    simp only [pairSum, List.length_cons, pairSum_length rest]; omega

/-- 每一级都不改变总和。 -/
theorem tree_sum (k : Nat) (l : List Int) : (tree k l).sum = l.sum := by
  induction k generalizing l with
  | zero => rfl
  | succ k ih => simp only [tree]; rw [ih, pairSum_sum]

theorem tree_length (k : Nat) (l : List Int) (h : l.length = 2 ^ k) : (tree k l).length = 1 := by
  induction k generalizing l with
  | zero => simpa [tree] using h
  | succ k ih =>
    simp only [tree]
    apply ih
    rw [pairSum_length, h, Nat.pow_succ]; omega

/-- ★加法树的输出就是全部乘积的和:2^k 个输入过 k 级之后只剩一个数,等于输入之和。 -/
theorem tree_eq_sum (k : Nat) (l : List Int) (h : l.length = 2 ^ k) : tree k l = [l.sum] := by
  have hl := tree_length k l h
  have hs := tree_sum k l
  match hm : tree k l, hl with
  | [x], _ => rw [hm] at hs; simp at hs; rw [hs]

/-- 列表里每个数都在 [lo, hi] 里。 -/
def AllIn (lo hi : Int) (l : List Int) : Prop := ∀ x, x ∈ l → lo ≤ x ∧ x ≤ hi

theorem pairSum_allIn {lo hi : Int} (hlo : lo ≤ 0) (hhi : 0 ≤ hi) :
    ∀ l : List Int, AllIn lo hi l → AllIn (2 * lo) (2 * hi) (pairSum l)
  | [], _ => by intro x hx; simp [pairSum] at hx
  | [a], h => by
    intro x hx
    simp [pairSum] at hx
    have := h a (by simp)
    subst hx; omega
  | a :: b :: rest, h => by
    intro x hx
    simp only [pairSum, List.mem_cons] at hx
    rcases hx with hx | hx
    · have h1 := h a (by simp)
      have h2 := h b (by simp)
      subst hx; omega
    · exact pairSum_allIn hlo hhi rest (fun y hy => h y (by simp [hy])) x hx

/-- 叶子都在 [lo, hi] 里(lo ≤ 0 ≤ hi)⇒ 过 m 级之后每个节点都在 [lo·2^m, hi·2^m] 里。 -/
theorem tree_bounds (m : Nat) : ∀ (lo hi : Int) (l : List Int), lo ≤ 0 → 0 ≤ hi →
    AllIn lo hi l → AllIn (lo * 2 ^ m) (hi * 2 ^ m) (tree m l) := by
  induction m with
  | zero => intro lo hi l _ _ hl; simpa [tree] using hl
  | succ m ihm =>
    intro lo hi l hlo hhi hl
    simp only [tree]
    have := ihm (2 * lo) (2 * hi) (pairSum l) (by omega) (by omega) (pairSum_allIn hlo hhi l hl)
    have e1 : 2 * lo * 2 ^ m = lo * 2 ^ (m + 1) := by rw [Int.pow_succ]; grind
    have e2 : 2 * hi * 2 ^ m = hi * 2 ^ (m + 1) := by rw [Int.pow_succ]; grind
    rw [e1, e2] at this; exact this

/-- ★加法树每一级都不溢出:叶子(乘积)在 [-16256, 16384] 里,过 j 级之后每个节点都在
    [-16256·2^j, 16384·2^j] 里;j ≤ k 时 16384·2^j ≤ 2^(14+k) < 2^(15+k),落在 OUT_DW = 16+k 位之内。
    RTL 把每一级的节点都声明成 OUT_DW 位,所以树内任何一级都不会回绕。 -/
theorem tree_no_overflow (j : Nat) (l : List Int) (h : AllIn (-16256) 16384 l) :
    AllIn (-16256 * 2 ^ j) (16384 * 2 ^ j) (tree j l) :=
  tree_bounds j (-16256) 16384 l (by omega) (by omega) h

end Aivado
