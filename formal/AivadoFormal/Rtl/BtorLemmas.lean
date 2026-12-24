/-
Rtl/BtorLemmas.lean —— BtorSem.lean 里那些算子的引理:取值(toNat)怎么算、1 位的量什么时候是 1。
这些都是证出来的(不在信任基里),给生成网表的证明用:把网表里的位向量式子换成自然数的式子,再交给 omega。
-/
import AivadoFormal.Rtl.BtorSem

namespace Aivado.Btor

theorem bv1_cases (x : BitVec 1) : x = 0#1 ∨ x = 1#1 := by
  have h : x.toNat = 0 ∨ x.toNat = 1 := by have := x.isLt; omega
  rcases h with h | h
  · exact Or.inl (BitVec.eq_of_toNat_eq (by simp [h]))
  · exact Or.inr (BitVec.eq_of_toNat_eq (by simp [h]))

theorem bv1_ne_one {x : BitVec 1} : ¬ x = 1#1 ↔ x = 0#1 := by
  rcases bv1_cases x with h | h <;> simp [h]

/-- 两根 1 位的线「= 1 的条件」相同,它们就相等。 -/
theorem bv1_eq_of_iff {a b : BitVec 1} (h : a = 1#1 ↔ b = 1#1) : a = b := by
  rcases bv1_cases a with ha | ha <;> rcases bv1_cases b with hb | hb <;> subst ha hb <;> simp_all

theorem bv1_zero_ne_one : (0#1 = 1#1) = False := by decide

theorem ofBool_eq_one (p : Bool) : BitVec.ofBool p = 1#1 ↔ p = true := by
  cases p <;> decide

theorem ite_def {w} (c : BitVec 1) (a b : BitVec w) : ite c a b = if c = 1#1 then a else b := rfl

theorem ite_one {w} (a b : BitVec w) : ite 1#1 a b = a := rfl
theorem ite_zero {w} (a b : BitVec w) : ite 0#1 a b = b := rfl

theorem toNat_ite {w} (c : BitVec 1) (a b : BitVec w) :
    (ite c a b).toNat = if c = 1#1 then a.toNat else b.toNat := by
  unfold ite; split <;> rfl

theorem eq_one {w} (a b : BitVec w) : eq a b = 1#1 ↔ a.toNat = b.toNat := by
  unfold eq; rw [ofBool_eq_one]; simp [BitVec.toNat_eq]

theorem neq_one {w} (a b : BitVec w) : neq a b = 1#1 ↔ a.toNat ≠ b.toNat := by
  unfold neq; rw [ofBool_eq_one]; simp [BitVec.toNat_eq]

theorem ult_one {w} (a b : BitVec w) : ult a b = 1#1 ↔ a.toNat < b.toNat := by
  unfold ult; rw [ofBool_eq_one]; simp

theorem ulte_one {w} (a b : BitVec w) : ulte a b = 1#1 ↔ a.toNat ≤ b.toNat := by
  unfold ulte; rw [ofBool_eq_one]; simp

theorem ugt_one {w} (a b : BitVec w) : ugt a b = 1#1 ↔ b.toNat < a.toNat := by
  unfold ugt; rw [ofBool_eq_one]; simp

theorem ugte_one {w} (a b : BitVec w) : ugte a b = 1#1 ↔ b.toNat ≤ a.toNat := by
  unfold ugte; rw [ofBool_eq_one]; simp

theorem band_one (a b : BitVec 1) : band a b = 1#1 ↔ a = 1#1 ∧ b = 1#1 := by
  rcases bv1_cases a with h | h <;> rcases bv1_cases b with h' | h' <;> subst h h' <;> decide

theorem bor_one (a b : BitVec 1) : bor a b = 1#1 ↔ a = 1#1 ∨ b = 1#1 := by
  rcases bv1_cases a with h | h <;> rcases bv1_cases b with h' | h' <;> subst h h' <;> decide

theorem bnot_one (a : BitVec 1) : bnot a = 1#1 ↔ ¬ a = 1#1 := by
  rcases bv1_cases a with h | h <;> subst h <;> decide

theorem bxor_one (a b : BitVec 1) : bxor a b = 1#1 ↔ ¬ (a = 1#1 ↔ b = 1#1) := by
  rcases bv1_cases a with h | h <;> rcases bv1_cases b with h' | h' <;> subst h h' <;> decide

theorem bxnor_one (a b : BitVec 1) : bxnor a b = 1#1 ↔ (a = 1#1 ↔ b = 1#1) := by
  rcases bv1_cases a with h | h <;> rcases bv1_cases b with h' | h' <;> subst h h' <;> decide

/-- 1 位的量是 1 ⇔ 它的值是 1(把剩下的 1 位原子交给 omega 时用)。 -/
theorem bv1_one_iff (x : BitVec 1) : x = 1#1 ↔ x.toNat = 1 := by
  constructor
  · intro h; subst h; rfl
  · intro h; exact BitVec.eq_of_toNat_eq (by simp [h])

theorem toNat_bnot1 (a : BitVec 1) : (bnot a).toNat = 1 - a.toNat := by
  rcases bv1_cases a with h | h <;> subst h <;> decide

theorem redor_one {w} (a : BitVec w) : redor a = 1#1 ↔ a.toNat ≠ 0 := by
  unfold redor; rw [ofBool_eq_one]
  constructor
  · intro h h0; apply (bne_iff_ne.mp h); exact BitVec.eq_of_toNat_eq (by simp [h0])
  · intro h; apply bne_iff_ne.mpr; intro h0; apply h; simp [h0]

theorem toNat_const (w v : Nat) : (const w v).toNat = v % 2 ^ w := by
  simp [const]

theorem toNat_add {w} (a b : BitVec w) : (add a b).toNat = (a.toNat + b.toNat) % 2 ^ w := by
  simp [add, BitVec.toNat_add]

theorem toNat_sub {w} (a b : BitVec w) : (sub a b).toNat = (2 ^ w - b.toNat + a.toNat) % 2 ^ w := by
  simp [sub, BitVec.toNat_sub]

theorem toNat_uext {n} (w : Nat) (x : BitVec n) : (uext w x).toNat = x.toNat % 2 ^ w := by
  simp [uext, BitVec.toNat_setWidth]

theorem toNat_slice {n} (w hi lo : Nat) (x : BitVec n) : (slice w hi lo x).toNat = x.toNat / 2 ^ lo % 2 ^ w := by
  simp [slice, BitVec.toNat_setWidth, BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]

theorem toNat_concat {n m} (w : Nat) (a : BitVec n) (b : BitVec m) :
    (concat w a b).toNat = (a.toNat * 2 ^ m + b.toNat) % 2 ^ w := by
  simp only [concat, BitVec.toNat_setWidth, BitVec.toNat_append]
  rw [← Nat.shiftLeft_add_eq_or_of_lt b.isLt, Nat.shiftLeft_eq]

/-- 取值引理一起用。 -/
theorem lt_pow {w} (x : BitVec w) : x.toNat < 2 ^ w := x.isLt

end Aivado.Btor
