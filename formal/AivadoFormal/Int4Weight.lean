/-
Int4Weight.lean —— INT8 卷积的 INT4 权重档(W4A8,构建宏 CONV_WT_FMT_SET = 16'h0001)的数值规格。

RTL(src/operator/common/core/common_core_mac_int8.v,参数 B_DW = 4):权重 SRAM 一行 TIN 个 4 位权重,乘法前
`wire signed [3:0] bw; wire signed [7:0] bv = bw;` —— 4 位补码符号扩展成 8 位,再和 INT8 激活相乘;后面的乘积、
加法树、累加、重量化和 INT8 × INT8 档是同一套电路。这里证明:
  1. 符号扩展不改值:4 位位型 n(0..15)按补码读出的值 = 扩成 8 位之后按补码读出的值(sext48_val);
  2. INT4 的值都是 INT8 的值(i4_is_i8)—— 所以 Int8Mac.lean 的全部位宽定理(psum_width_sufficient、
     tree_no_overflow)对 INT4 权重照样成立,RTL 的 OUT_DW = 16 + clog2(TIN) 不用改;
  3. 一个 INT8 × INT4 乘积落在 [-1016, 1024](i8_i4_mul_bounds),TIN ≤ 2^k 时点积落在 (12+k) 位有符号数里
     (psum_width_i4)—— 比 INT8 × INT8 的 16+k 位少 4 位,累加不会更容易溢出。
-/
import AivadoFormal.Int8Mac

namespace Aivado

/-- 有符号 4 位整数的取值范围。 -/
def IsI4 (x : Int) : Prop := -8 ≤ x ∧ x ≤ 7

/-- w 位位型 n 按补码读出的值(n < 2^w)。 -/
def sval (w n : Nat) : Int := if n < 2 ^ (w - 1) then (n : Int) else (n : Int) - 2 ^ w

/-- 4 位位型符号扩展成 8 位位型:最高位是 1 时高 4 位补 1(+240)。对应 `wire signed [7:0] bv = bw;`。 -/
def sext48 (n : Nat) : Nat := if n < 8 then n else n + 240

/-- ★符号扩展不改值:16 种 4 位位型逐个成立。 -/
theorem sext48_val : ∀ n, n < 16 → sval 8 (sext48 n) = sval 4 n := by decide

/-- 4 位位型按补码读出的值正好是 INT4 的范围。 -/
theorem sval4_isI4 : ∀ n, n < 16 → IsI4 (sval 4 n) := by
  intro n hn
  unfold IsI4 sval
  simp only [show (4 : Nat) - 1 = 3 from rfl]
  split <;> omega

/-- INT4 的值都是 INT8 的值。 -/
theorem i4_is_i8 {x : Int} (h : IsI4 x) : IsI8 x := by
  unfold IsI4 at h; unfold IsI8; omega

/-- INT8 × INT4:最小 127×(-8) = -1016,最大 (-128)×(-8) = 1024。 -/
theorem i8_i4_mul_bounds {a b : Int} (ha : IsI8 a) (hb : IsI4 b) :
    -1016 ≤ a * b ∧ a * b ≤ 1024 := by
  obtain ⟨ha1, ha2⟩ := ha
  obtain ⟨hb1, hb2⟩ := hb
  have h1 : 0 ≤ (a + 128) * (7 - b) := Int.mul_nonneg (by omega) (by omega)
  have h2 : 0 ≤ (127 - a) * (b + 8) := Int.mul_nonneg (by omega) (by omega)
  have h3 : 0 ≤ (a + 128) * (b + 8) := Int.mul_nonneg (by omega) (by omega)
  have h4 : 0 ≤ (127 - a) * (7 - b) := Int.mul_nonneg (by omega) (by omega)
  have e1 : (a + 128) * (7 - b) = 7 * a - a * b + 896 - 128 * b := by grind
  have e2 : (127 - a) * (b + 8) = 127 * b - a * b + 1016 - 8 * a := by grind
  have e3 : (a + 128) * (b + 8) = a * b + 8 * a + 128 * b + 1024 := by grind
  have e4 : (127 - a) * (7 - b) = a * b - 7 * a - 127 * b + 889 := by grind
  rw [e1] at h1; rw [e2] at h2; rw [e3] at h3; rw [e4] at h4
  constructor <;> omega

/-- n 项 INT8 × INT4 点积的范围。 -/
theorem dot_bounds_i4 (n : Nat) (a w : Nat → Int)
    (ha : ∀ i, i < n → IsI8 (a i)) (hw : ∀ i, i < n → IsI4 (w i)) :
    n * (-1016) ≤ dot n a w ∧ dot n a w ≤ n * 1024 :=
  ⟨sumTo_ge n _ _ (fun i hi => (i8_i4_mul_bounds (ha i hi) (hw i hi)).1),
   sumTo_le n _ _ (fun i hi => (i8_i4_mul_bounds (ha i hi) (hw i hi)).2)⟩

/-- ★TIN ≤ 2^k 时 INT8 × INT4 点积落在 (12+k) 位有符号数里 —— 远小于 RTL 的 OUT_DW = 16+k。 -/
theorem psum_width_i4 (k n : Nat) (hn : n ≤ 2 ^ k) (a w : Nat → Int)
    (ha : ∀ i, i < n → IsI8 (a i)) (hw : ∀ i, i < n → IsI4 (w i)) :
    -(2 : Int) ^ (11 + k) ≤ dot n a w ∧ dot n a w ≤ (2 : Int) ^ (11 + k) - 1 := by
  obtain ⟨h1, h2⟩ := dot_bounds_i4 n a w ha hw
  have hp : (2 : Int) ^ (11 + k) = 2048 * 2 ^ k := by rw [Int.pow_add]; rfl
  have hn' : (n : Int) ≤ 2 ^ k := by exact_mod_cast hn
  have hpos : (0 : Int) < 2 ^ k := Int.pow_pos (by omega)
  rw [hp]; constructor <;> omega

/-- ★INT4 权重档沿用 INT8 档的位宽定理:权重是 INT4 时 psum_width_sufficient 的前提照样满足。 -/
theorem psum_width_sufficient_i4 (k n : Nat) (hn : n ≤ 2 ^ k) (a w : Nat → Int)
    (ha : ∀ i, i < n → IsI8 (a i)) (hw : ∀ i, i < n → IsI4 (w i)) :
    -(2 : Int) ^ (15 + k) ≤ dot n a w ∧ dot n a w ≤ (2 : Int) ^ (15 + k) - 1 :=
  psum_width_sufficient k n hn a w ha (fun i hi => i4_is_i8 (hw i hi))

end Aivado
