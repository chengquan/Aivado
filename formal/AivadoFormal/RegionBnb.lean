import AivadoFormal.DseRd

/-!
# RegionBnb — Formally Verified O(|T|) Region-Level (Box-Level) Interval Branch-and-Bound
over Aivado's unmodified non-monotonic `DseRd.layerBestRd` cost model.

All proofs use ZERO `sorry` and ONLY standard Lean axioms.
-/

namespace Aivado
namespace RegionBnb
open Dse DseRd

/-! ## 1. Elementary `Nat` / `ceilDiv` / `Nat.log2` monotonicity lemmas -/

theorem ceilDiv_mono_left {a a' b : Nat} (h : a ≤ a') : ceilDiv a b ≤ ceilDiv a' b := by
  unfold ceilDiv
  exact Nat.div_le_div_right (by omega)

theorem ceilDiv_anti_right {a b b' : Nat} (hb : 0 < b) (h : b ≤ b') : ceilDiv a b' ≤ ceilDiv a b := by
  unfold ceilDiv
  by_cases ha : a = 0
  · subst ha
    have h1 : (b' - 1) / b' = 0 := Nat.div_eq_of_lt (by omega)
    simp [h1]
  · have hq1 : (a + b' - 1) / b' = (a - 1) / b' + 1 := by
      have : a + b' - 1 = (a - 1) + b' := by omega
      rw [this, Nat.add_div_right _ (by omega)]
    have hq2 : (a + b - 1) / b = (a - 1) / b + 1 := by
      have : a + b - 1 = (a - 1) + b := by omega
      rw [this, Nat.add_div_right _ hb]
    rw [hq1, hq2]
    exact Nat.add_le_add_right (Nat.div_le_div_left h hb) 1

theorem ceilDiv_mul_cancel (k b : Nat) (hb : 0 < b) : ceilDiv (k * b) b = k := by
  unfold ceilDiv
  have h1 : k * b + b - 1 = (b - 1) + k * b := by omega
  rw [h1, Nat.add_mul_div_right _ _ hb, Nat.div_eq_of_lt (by omega), Nat.zero_add]

theorem ceilDiv_one (a : Nat) : ceilDiv a 1 = a := by
  unfold ceilDiv; omega

theorem ceilDiv_zero_left (b : Nat) (hb : 0 < b) : ceilDiv 0 b = 0 := by
  unfold ceilDiv
  exact Nat.div_eq_of_lt (by omega)

theorem ceilDiv_le_of_le_mul {a b k : Nat} (hb : 0 < b) (h : a ≤ k * b) : ceilDiv a b ≤ k := by
  have h1 := ceilDiv_mono_left (b := b) h
  rwa [ceilDiv_mul_cancel k b hb] at h1

theorem mul_ceilDiv_le_add (a b : Nat) : ceilDiv a b * b ≤ a + b - 1 := by
  unfold ceilDiv
  exact Nat.div_mul_le_self (a + b - 1) b

theorem log2_mono {a b : Nat} (h : a ≤ b) : Nat.log2 a ≤ Nat.log2 b := by
  by_cases ha : a = 0
  · subst ha
    have : Nat.log2 0 = 0 := by decide
    omega
  · apply Nat.le_of_not_lt
    intro hgt
    have h1 : 2 ^ Nat.log2 a ≤ a := Nat.log2_self_le ha
    have h2 : b < 2 ^ (Nat.log2 b + 1) := Nat.lt_log2_self
    have h3 : 2 ^ (Nat.log2 b + 1) ≤ 2 ^ Nat.log2 a := Nat.pow_le_pow_right (by decide) (by omega)
    omega

/-- Sound lower bound on padded channel count `ceilDiv x d * d` for `d ∈ [lo, hi]`. -/
def padLo (x lo hi : Nat) : Nat :=
  if x = 0 then 0 else max x (ceilDiv x hi * lo)

theorem padLo_le {x d lo hi : Nat} (hlo : 0 < lo) (hd1 : lo ≤ d) (hd2 : d ≤ hi) :
    padLo x lo hi ≤ ceilDiv x d * d := by
  unfold padLo
  split
  · exact Nat.zero_le _
  · apply Nat.max_le.2
    refine ⟨le_ceilDiv_mul x d (by omega), ?_⟩
    exact Nat.mul_le_mul (ceilDiv_anti_right (by omega) hd2) hd1

/-! ## 2. Exact Rational (`Dse.Q`) Order & IEEE-754 `fl` / `pyRound` Lemmas -/

abbrev QPos (q : Q) : Prop := 0 < q.den
abbrev QNonneg (q : Q) : Prop := QPos q ∧ 0 ≤ q.num
abbrev QLe (a b : Q) : Prop := a.num * (b.den : Int) ≤ b.num * (a.den : Int)
abbrev QEq (a b : Q) : Prop := a.num * (b.den : Int) = b.num * (a.den : Int)

theorem int_dvd_of_natAbs {g : Nat} {z : Int} (h : g ∣ z.natAbs) : (g : Int) ∣ z := by
  obtain ⟨k, hk⟩ := h
  rcases Int.natAbs_eq z with hz | hz
  · refine ⟨(k : Int), ?_⟩
    rw [hz, hk, Int.natCast_mul]
  · refine ⟨-(k : Int), ?_⟩
    rw [hz, hk, Int.natCast_mul, Int.mul_neg]

theorem QPos_norm (a : Q) (ha : QPos a) : QPos (Q.norm a) := by
  unfold Q.norm
  simp only
  split
  · exact ha
  · have hg : 0 < Nat.gcd a.num.natAbs a.den := Nat.gcd_pos_of_pos_right _ ha
    have hdvd : Nat.gcd a.num.natAbs a.den ∣ a.den := Nat.gcd_dvd_right _ _
    have hle : Nat.gcd a.num.natAbs a.den ≤ a.den := Nat.le_of_dvd ha hdvd
    exact Nat.div_pos hle hg

theorem QEq_norm (a : Q) (_ha : QPos a) : QEq (Q.norm a) a := by
  unfold Q.norm
  simp only
  split
  · rfl
  · generalize hgdef : Nat.gcd a.num.natAbs a.den = g
    have hd1 : (g : Int) ∣ a.num := int_dvd_of_natAbs (hgdef ▸ Nat.gcd_dvd_left _ _)
    have hd2 : g ∣ a.den := hgdef ▸ Nat.gcd_dvd_right _ _
    have hmul1 : (a.num / (g : Int)) * (g : Int) = a.num := Int.ediv_mul_cancel hd1
    have hmul2 : (a.den / g) * g = a.den := Nat.div_mul_cancel hd2
    have hmul2i : ((a.den / g : Nat) : Int) * (g : Int) = (a.den : Int) := by
      rw [← Int.natCast_mul, hmul2]
    show a.num / (g : Int) * (a.den : Int) = a.num * ((a.den / g : Nat) : Int)
    calc
      a.num / (g : Int) * (a.den : Int)
          = a.num / (g : Int) * (((a.den / g : Nat) : Int) * (g : Int)) := by rw [hmul2i]
      _ = (a.num / (g : Int) * (g : Int)) * ((a.den / g : Nat) : Int) := by ac_rfl
      _ = a.num * ((a.den / g : Nat) : Int) := by rw [hmul1]

theorem QLe_refl (a : Q) : QLe a a := Int.le_refl _

theorem QLe_trans {a b c : Q} (hb : QPos b) (h1 : QLe a b) (h2 : QLe b c) : QLe a c := by
  have hbd : (0 : Int) < (b.den : Int) := by omega
  have hmul : a.num * (c.den : Int) * (b.den : Int) ≤ c.num * (a.den : Int) * (b.den : Int) := by
    have p1 : a.num * (b.den : Int) * (c.den : Int) ≤ b.num * (a.den : Int) * (c.den : Int) :=
      Int.mul_le_mul_of_nonneg_right h1 (Int.natCast_nonneg c.den)
    have p2 : b.num * (c.den : Int) * (a.den : Int) ≤ c.num * (b.den : Int) * (a.den : Int) :=
      Int.mul_le_mul_of_nonneg_right h2 (Int.natCast_nonneg a.den)
    have e1 : a.num * (c.den : Int) * (b.den : Int) = a.num * (b.den : Int) * (c.den : Int) := by ac_rfl
    have e2 : b.num * (a.den : Int) * (c.den : Int) = b.num * (c.den : Int) * (a.den : Int) := by ac_rfl
    have e3 : c.num * (b.den : Int) * (a.den : Int) = c.num * (a.den : Int) * (b.den : Int) := by ac_rfl
    omega
  exact Int.le_of_mul_le_mul_right hmul hbd

theorem QLe_of_QEq {a b : Q} (h : QEq a b) : QLe a b := by omega
theorem QEq_symm {a b : Q} (h : QEq a b) : QEq b a := h.symm

theorem QLe_norm_left {a b : Q} (ha : QPos a) (h : QLe a b) : QLe (Q.norm a) b :=
  QLe_trans ha (QLe_of_QEq (QEq_norm a ha)) h

theorem QLe_norm_right {a b : Q} (hb : QPos b) (h : QLe a b) : QLe a (Q.norm b) :=
  QLe_trans hb h (QLe_of_QEq (QEq_symm (QEq_norm b hb)))

theorem QNonneg_norm {a : Q} (ha : QNonneg a) : QNonneg (Q.norm a) := by
  refine ⟨QPos_norm a ha.1, ?_⟩
  have he := QEq_norm a ha.1
  have h1 : 0 ≤ a.num * ((Q.norm a).den : Int) := Int.mul_nonneg ha.2 (Int.natCast_nonneg _)
  rw [← he] at h1
  have hd : (0 : Int) < (a.den : Int) := by omega
  by_cases hneg : (Q.norm a).num < 0
  · have : (Q.norm a).num * (a.den : Int) < 0 := Int.mul_neg_of_neg_of_pos hneg hd
    omega
  · omega

theorem QPos_nat (n : Nat) : QPos (Q.nat n) := by simp [Q.nat]
theorem QNonneg_nat (n : Nat) : QNonneg (Q.nat n) := ⟨QPos_nat n, Int.natCast_nonneg n⟩

theorem QPos_frac (n d : Nat) (hd : 0 < d) : QPos (Q.frac n d) := QPos_norm ⟨n, d⟩ hd
theorem QNonneg_frac (n d : Nat) (hd : 0 < d) : QNonneg (Q.frac n d) :=
  QNonneg_norm ⟨hd, Int.natCast_nonneg n⟩

theorem QEq_frac (n d : Nat) (hd : 0 < d) : QEq (Q.frac n d) ⟨n, d⟩ := QEq_norm ⟨n, d⟩ hd

theorem QLe_frac_right {a : Q} {n d : Nat} (hd : 0 < d) (h : QLe a ⟨(n : Int), d⟩) : QLe a (Q.frac n d) :=
  QLe_norm_right (b := ⟨(n : Int), d⟩) hd h

theorem QLe_frac_left {b : Q} {n d : Nat} (hd : 0 < d) (h : QLe ⟨(n : Int), d⟩ b) : QLe (Q.frac n d) b :=
  QLe_norm_left (a := ⟨(n : Int), d⟩) hd h

theorem QEq_num_pos {a : Q} {n d : Nat} (ha : QPos a) (hn : 0 < n) (hd : 0 < d) (h : QEq a ⟨(n : Int), d⟩) :
    0 < a.num := by
  change a.num * (d : Int) = (n : Int) * (a.den : Int) at h
  have hr : (0 : Int) < (n : Int) * (a.den : Int) := Int.mul_pos (by omega) (by omega)
  by_cases hle : a.num ≤ 0
  · have : a.num * (d : Int) ≤ 0 := Int.mul_nonpos_of_nonpos_of_nonneg hle (by omega)
    omega
  · omega

theorem QPos_add {a b : Q} (ha : QPos a) (hb : QPos b) : QPos (a + b) :=
  QPos_norm _ (Nat.mul_pos ha hb)

theorem QNonneg_add {a b : Q} (ha : QNonneg a) (hb : QNonneg b) : QNonneg (a + b) := by
  apply QNonneg_norm
  refine ⟨Nat.mul_pos ha.1 hb.1, ?_⟩
  have h1 : 0 ≤ a.num * (b.den : Int) := Int.mul_nonneg ha.2 (Int.natCast_nonneg _)
  have h2 : 0 ≤ b.num * (a.den : Int) := Int.mul_nonneg hb.2 (Int.natCast_nonneg _)
  show 0 ≤ a.num * (b.den : Int) + b.num * (a.den : Int)
  omega

theorem QPos_sub {a b : Q} (ha : QPos a) (hb : QPos b) : QPos (a - b) :=
  QPos_norm _ (Nat.mul_pos ha hb)

theorem QPos_mul {a b : Q} (ha : QPos a) (hb : QPos b) : QPos (a * b) :=
  QPos_norm _ (Nat.mul_pos ha hb)

theorem QNonneg_mul {a b : Q} (ha : QNonneg a) (hb : QNonneg b) : QNonneg (a * b) :=
  QNonneg_norm ⟨Nat.mul_pos ha.1 hb.1, Int.mul_nonneg ha.2 hb.2⟩

theorem QPos_div {a b : Q} (ha : QPos a) (hb : 0 < b.num) : QPos (a / b) := by
  apply QPos_norm
  have hba : 0 < b.num.natAbs := by omega
  exact Nat.mul_pos ha hba

theorem QNonneg_div {a b : Q} (ha : QNonneg a) (hbn : 0 < b.num) : QNonneg (a / b) := by
  apply QNonneg_norm
  have hba : 0 < b.num.natAbs := by omega
  have hsign : b.num.sign = 1 := Int.sign_eq_one_of_pos hbn
  refine ⟨Nat.mul_pos ha.1 hba, ?_⟩
  show 0 ≤ a.num * (b.den : Int) * b.num.sign
  rw [hsign, Int.mul_one]
  exact Int.mul_nonneg ha.2 (Int.natCast_nonneg _)

theorem QLe_add {a a' b b' : Q} (ha : QPos a) (ha' : QPos a') (hb : QPos b) (hb' : QPos b')
    (h1 : QLe a a') (h2 : QLe b b') : QLe (a + b) (a' + b') := by
  apply QLe_norm_left (Nat.mul_pos ha hb)
  apply QLe_norm_right (Nat.mul_pos ha' hb')
  show (a.num * (b.den : Int) + b.num * (a.den : Int)) * ((a'.den * b'.den : Nat) : Int) ≤
       (a'.num * (b'.den : Int) + b'.num * (a'.den : Int)) * ((a.den * b.den : Nat) : Int)
  simp only [Int.natCast_mul]
  have p1 : a.num * (a'.den : Int) * ((b.den : Int) * (b'.den : Int)) ≤
            a'.num * (a.den : Int) * ((b.den : Int) * (b'.den : Int)) :=
    Int.mul_le_mul_of_nonneg_right h1 (Int.mul_nonneg (Int.natCast_nonneg _) (Int.natCast_nonneg _))
  have p2 : b.num * (b'.den : Int) * ((a.den : Int) * (a'.den : Int)) ≤
            b'.num * (b.den : Int) * ((a.den : Int) * (a'.den : Int)) :=
    Int.mul_le_mul_of_nonneg_right h2 (Int.mul_nonneg (Int.natCast_nonneg _) (Int.natCast_nonneg _))
  have e1 : (a.num * (b.den : Int) + b.num * (a.den : Int)) * ((a'.den : Int) * (b'.den : Int)) =
      a.num * (a'.den : Int) * ((b.den : Int) * (b'.den : Int)) +
      b.num * (b'.den : Int) * ((a.den : Int) * (a'.den : Int)) := by
    rw [Int.add_mul]; congr 1 <;> ac_rfl
  have e2 : (a'.num * (b'.den : Int) + b'.num * (a'.den : Int)) * ((a.den : Int) * (b.den : Int)) =
      a'.num * (a.den : Int) * ((b.den : Int) * (b'.den : Int)) +
      b'.num * (b.den : Int) * ((a.den : Int) * (a'.den : Int)) := by
    rw [Int.add_mul]; congr 1 <;> ac_rfl
  omega

theorem QLe_mul_nonneg {a a' b b' : Q} (ha : QNonneg a) (ha' : QNonneg a') (hb : QNonneg b) (hb' : QNonneg b')
    (h1 : QLe a a') (h2 : QLe b b') : QLe (a * b) (a' * b') := by
  apply QLe_norm_left (Nat.mul_pos ha.1 hb.1)
  apply QLe_norm_right (Nat.mul_pos ha'.1 hb'.1)
  show a.num * b.num * ((a'.den * b'.den : Nat) : Int) ≤ a'.num * b'.num * ((a.den * b.den : Nat) : Int)
  simp only [Int.natCast_mul]
  have step1 : (a.num * (a'.den : Int)) * (b.num * (b'.den : Int)) ≤
      (a'.num * (a.den : Int)) * (b.num * (b'.den : Int)) :=
    Int.mul_le_mul_of_nonneg_right h1 (Int.mul_nonneg hb.2 (Int.natCast_nonneg _))
  have step2 : (a'.num * (a.den : Int)) * (b.num * (b'.den : Int)) ≤
      (a'.num * (a.den : Int)) * (b'.num * (b.den : Int)) :=
    Int.mul_le_mul_of_nonneg_left h2 (Int.mul_nonneg ha'.2 (Int.natCast_nonneg _))
  have e1 : a.num * b.num * ((a'.den : Int) * (b'.den : Int)) =
      (a.num * (a'.den : Int)) * (b.num * (b'.den : Int)) := by ac_rfl
  have e2 : a'.num * b'.num * ((a.den : Int) * (b.den : Int)) =
      (a'.num * (a.den : Int)) * (b'.num * (b.den : Int)) := by ac_rfl
  omega

theorem QLe_div_anti {a a' b b' : Q} (ha : QNonneg a) (ha' : QNonneg a')
    (hbn : 0 < b.num) (hb'n : 0 < b'.num)
    (h1 : QLe a a') (h2 : QLe b' b) : QLe (a / b) (a' / b') := by
  have hba : 0 < b.num.natAbs := by omega
  have hb'a : 0 < b'.num.natAbs := by omega
  apply QLe_norm_left (Nat.mul_pos ha.1 hba)
  apply QLe_norm_right (Nat.mul_pos ha'.1 hb'a)
  have hs1 : b.num.sign = 1 := Int.sign_eq_one_of_pos hbn
  have hs2 : b'.num.sign = 1 := Int.sign_eq_one_of_pos hb'n
  have hna1 : (b.num.natAbs : Int) = b.num := Int.natAbs_of_nonneg (by omega)
  have hna2 : (b'.num.natAbs : Int) = b'.num := Int.natAbs_of_nonneg (by omega)
  show a.num * (b.den : Int) * b.num.sign * ((a'.den * b'.num.natAbs : Nat) : Int) ≤
       a'.num * (b'.den : Int) * b'.num.sign * ((a.den * b.num.natAbs : Nat) : Int)
  simp only [hs1, hs2, Int.mul_one, Int.natCast_mul, hna1, hna2]
  have step1 : (a.num * (a'.den : Int)) * ((b.den : Int) * b'.num) ≤
      (a'.num * (a.den : Int)) * ((b.den : Int) * b'.num) :=
    Int.mul_le_mul_of_nonneg_right h1 (Int.mul_nonneg (Int.natCast_nonneg _) (by omega))
  have step2 : (a'.num * (a.den : Int)) * (b'.num * (b.den : Int)) ≤
      (a'.num * (a.den : Int)) * (b.num * (b'.den : Int)) :=
    Int.mul_le_mul_of_nonneg_left h2 (Int.mul_nonneg ha'.2 (Int.natCast_nonneg _))
  have e1 : a.num * (b.den : Int) * ((a'.den : Int) * b'.num) =
      (a.num * (a'.den : Int)) * ((b.den : Int) * b'.num) := by ac_rfl
  have e2 : (a'.num * (a.den : Int)) * ((b.den : Int) * b'.num) =
      (a'.num * (a.den : Int)) * (b'.num * (b.den : Int)) := by ac_rfl
  have e3 : a'.num * (b'.den : Int) * ((a.den : Int) * b.num) =
      (a'.num * (a.den : Int)) * (b.num * (b'.den : Int)) := by ac_rfl
  omega

theorem QPos_max {a b : Q} (ha : QPos a) (hb : QPos b) : QPos (Q.max a b) := by
  unfold Q.max; split <;> assumption

theorem QNonneg_max {a b : Q} (ha : QNonneg a) (hb : QNonneg b) : QNonneg (Q.max a b) := by
  unfold Q.max; split <;> assumption

theorem QLe_max_left (a b : Q) : QLe a (Q.max a b) := by
  unfold Q.max Q.le
  split
  · rename_i h; exact of_decide_eq_true h
  · exact Int.le_refl _

theorem QLe_max_right (a b : Q) : QLe b (Q.max a b) := by
  unfold Q.max Q.le
  split
  · exact Int.le_refl _
  · rename_i h
    simp only [decide_eq_true_eq] at h
    omega

theorem QMax_le {a b c : Q} (h1 : QLe a c) (h2 : QLe b c) : QLe (Q.max a b) c := by
  unfold Q.max; split <;> assumption

theorem QPos_min {a b : Q} (ha : QPos a) (hb : QPos b) : QPos (Q.min a b) := by
  unfold Q.min; split <;> assumption

theorem QNonneg_min {a b : Q} (ha : QNonneg a) (hb : QNonneg b) : QNonneg (Q.min a b) := by
  unfold Q.min; split <;> assumption

theorem QMin_le_left (a b : Q) : QLe (Q.min a b) a := by
  unfold Q.min Q.le
  split
  · exact Int.le_refl _
  · rename_i h
    simp only [decide_eq_true_eq] at h
    omega

theorem QMin_le_right (a b : Q) : QLe (Q.min a b) b := by
  unfold Q.min Q.le
  split
  · rename_i h; exact of_decide_eq_true h
  · exact Int.le_refl _

theorem QLe_min {a b c : Q} (h1 : QLe c a) (h2 : QLe c b) : QLe c (Q.min a b) := by
  unfold Q.min; split <;> assumption

theorem QFloor_ge_nat {k : Nat} {a : Q} (ha : QPos a) (h : QLe (Q.nat k) a) : k ≤ a.floor.toNat := by
  have h1 : (k : Int) * (a.den : Int) ≤ a.num := by
    change (k : Int) * (a.den : Int) ≤ a.num * 1 at h
    omega
  unfold Q.floor
  have hd : (0 : Int) < (a.den : Int) := by omega
  have hdiv : (k : Int) ≤ a.num / (a.den : Int) := by
    have := Int.ediv_le_ediv hd h1
    rw [Int.mul_ediv_cancel _ (by omega : (a.den : Int) ≠ 0)] at this
    exact this
  omega

theorem QFloor_ge_div {n d : Nat} {a : Q} (hd : 0 < d) (ha : QPos a) (h : QLe (Q.frac n d) a) :
    n / d ≤ a.floor.toNat := by
  have h1 : QLe (Q.nat (n / d)) (Q.frac n d) := by
    apply QLe_norm_right (b := ⟨n, d⟩) hd
    show ((n / d : Nat) : Int) * (d : Int) ≤ (n : Int) * (1 : Int)
    rw [Int.mul_one, ← Int.natCast_mul]
    exact Int.ofNat_le.2 (Nat.div_mul_le_self n d)
  exact QFloor_ge_nat ha (QLe_trans (QPos_frac n d hd) h1 h)

/-! ### IEEE-754 `fl` and `pyRound` Exact Lower Bound Trick -/

theorem pow2Q_pos (e : Int) : QPos (pow2Q e) := by
  unfold pow2Q
  split
  · exact QPos_nat _
  · exact QPos_frac 1 _ (Nat.two_pow_pos _)

theorem pow2Q_nonneg (e : Int) : QNonneg (pow2Q e) := by
  unfold pow2Q
  split
  · exact QNonneg_nat _
  · exact QNonneg_frac 1 _ (Nat.two_pow_pos _)

theorem fl_nonneg {x : Q} (hx : QNonneg x) : QNonneg (fl x) := by
  unfold fl
  split
  · exact hx
  · exact QNonneg_norm (QNonneg_mul (QNonneg_nat _) (pow2Q_nonneg _))

theorem flog2_spec {n d : Nat} (hd : 0 < d) (hle : d ≤ n) :
    0 ≤ flog2 n d ∧ d * 2 ^ (flog2 n d).toNat ≤ n := by
  unfold flog2
  have hlog : Nat.log2 d ≤ Nat.log2 n := log2_mono hle
  generalize he0def : (Nat.log2 n : Int) - (Nat.log2 d : Int) = e0
  have he0 : 0 ≤ e0 := by omega
  simp only [he0, ↓reduceIte]
  split
  · rename_i h
    exact ⟨he0, h⟩
  · rename_i h
    have hpos : 0 < e0 := by
      by_cases hle0 : e0 ≤ 0
      · have hez : e0 = 0 := by omega
        simp [hez] at h
        omega
      · omega
    have he1 : 0 ≤ e0 - 1 := by omega
    refine ⟨he1, ?_⟩
    have hn0 : n ≠ 0 := by omega
    have h1 : 2 ^ Nat.log2 n ≤ n := Nat.log2_self_le hn0
    have h2 : d < 2 ^ (Nat.log2 d + 1) := Nat.lt_log2_self
    have hexp : (e0 - 1).toNat + (Nat.log2 d + 1) = Nat.log2 n := by omega
    have hpow : 2 ^ (Nat.log2 d + 1) * 2 ^ (e0 - 1).toNat = 2 ^ Nat.log2 n := by
      rw [← Nat.pow_add, Nat.add_comm, hexp]
    have hmul : d * 2 ^ (e0 - 1).toNat ≤ 2 ^ (Nat.log2 d + 1) * 2 ^ (e0 - 1).toNat :=
      Nat.mul_le_mul_right _ (by omega)
    omega

/-- ★Exact IEEE-754 `fl` lower bound: if `x ≥ c` (in ℚ), then `fl x ≥ min c (2^53)`. -/
theorem fl_ge_nat (c : Nat) (x : Q) (hx : QPos x) (hle : QLe (Q.nat c) x) :
    QPos (fl x) ∧ QLe (Q.nat (min c (2 ^ 53))) (fl x) := by
  have hle' : (c : Int) * (x.den : Int) ≤ x.num := by
    change (c : Int) * (x.den : Int) ≤ x.num * 1 at hle
    omega
  rcases Nat.eq_zero_or_pos c with rfl | hc
  · simp only [Nat.zero_min]
    have hnn : QNonneg x := ⟨hx, by simp only [Int.natCast_zero, Int.zero_mul] at hle'; exact hle'⟩
    have hf := fl_nonneg hnn
    refine ⟨hf.1, ?_⟩
    show ((0 : Nat) : Int) * ((fl x).den : Int) ≤ (fl x).num * 1
    have := hf.2
    omega
  · have hxpos : 0 < x.num := by
      have : (0 : Int) < (c : Int) * (x.den : Int) := Int.mul_pos (by omega) (by omega)
      omega
    have hnot : ¬ x.num ≤ 0 := by omega
    unfold fl
    simp only [hnot, ↓reduceIte]
    have hcd0 : c * x.den ≤ x.num.toNat := by
      have hcdi : ((c * x.den : Nat) : Int) ≤ (x.num.toNat : Int) := by
        rw [Int.natCast_mul]
        omega
      exact Int.ofNat_le.1 hcdi
    have hdx0 : 0 < x.den := hx
    generalize hndef : x.num.toNat = n at hcd0 ⊢
    generalize hddef : x.den = d at hdx0 hcd0 ⊢
    have hdn : d ≤ n := Nat.le_trans (Nat.le_mul_of_pos_left d hc) hcd0
    obtain ⟨he0, hpow⟩ := flog2_spec hdx0 hdn
    generalize hedef : flog2 n d = e at he0 hpow ⊢
    generalize hsdef : (52 : Int) - e = s
    have hpos : QPos (Q.norm (Q.nat (if 0 ≤ s then roundHE (n * 2 ^ s.toNat) d
        else roundHE n (d * 2 ^ (-s).toNat)) * pow2Q (-s))) :=
      QPos_norm _ (QPos_mul (QPos_nat _) (pow2Q_pos (-s)))
    refine ⟨hpos, ?_⟩
    apply QLe_norm_right (QPos_mul (QPos_nat _) (pow2Q_pos (-s)))
    by_cases hs : 0 ≤ s
    · -- Case A: e ≤ 52, exact integer preservation `c ≤ fl x`
      simp only [hs, ↓reduceIte]
      generalize hmdef : roundHE (n * 2 ^ s.toNat) d = m
      have hmin : min c (2 ^ 53) ≤ c := Nat.min_le_left _ _
      have hc2s : c * 2 ^ s.toNat ≤ m := by
        rw [← hmdef]
        have h1 : (c * 2 ^ s.toNat) * d ≤ n * 2 ^ s.toNat := by
          have : (c * 2 ^ s.toNat) * d = (c * d) * 2 ^ s.toNat := by ac_rfl
          rw [this]
          exact Nat.mul_le_mul_right _ hcd0
        have h2 : c * 2 ^ s.toNat ≤ (n * 2 ^ s.toNat) / d :=
          (Nat.le_div_iff_mul_le hdx0).2 h1
        exact Nat.le_trans h2 (roundHE_ge _ _)
      have hp2 : QEq (pow2Q (-s)) ⟨1, 2 ^ s.toNat⟩ := by
        unfold pow2Q
        by_cases hs0 : s = 0
        · subst hs0; rfl
        · have hneg : ¬ 0 ≤ -s := by omega
          simp only [hneg, ↓reduceIte, Int.neg_neg]
          exact QEq_frac 1 (2 ^ s.toNat) (Nat.two_pow_pos _)
      have hmul_eq : QEq (Q.nat m * pow2Q (-s)) ⟨m, 2 ^ s.toNat⟩ := by
        have hq1 : QEq (Q.nat m * pow2Q (-s)) ⟨(Q.nat m).num * (pow2Q (-s)).num, (Q.nat m).den * (pow2Q (-s)).den⟩ :=
          QEq_norm _ (Nat.mul_pos (QPos_nat m) (pow2Q_pos (-s)))
        have h2p : (0 : Int) < ((pow2Q (-s)).den : Int) := by have := pow2Q_pos (-s); omega
        have s1 : (Q.nat m * pow2Q (-s)).num * ((pow2Q (-s)).den : Int) =
            (m : Int) * (pow2Q (-s)).num * ((Q.nat m * pow2Q (-s)).den : Int) := by
          change (Q.nat m * pow2Q (-s)).num * ((1 * (pow2Q (-s)).den : Nat) : Int) =
              ((m : Int) * (pow2Q (-s)).num) * ((Q.nat m * pow2Q (-s)).den : Int) at hq1
          simpa [Nat.one_mul] using hq1
        have step : (Q.nat m * pow2Q (-s)).num * ((2 ^ s.toNat : Nat) : Int) * ((pow2Q (-s)).den : Int) =
            (m : Int) * ((Q.nat m * pow2Q (-s)).den : Int) * ((pow2Q (-s)).den : Int) := by
          calc
            (Q.nat m * pow2Q (-s)).num * ((2 ^ s.toNat : Nat) : Int) * ((pow2Q (-s)).den : Int)
                = ((Q.nat m * pow2Q (-s)).num * ((pow2Q (-s)).den : Int)) * ((2 ^ s.toNat : Nat) : Int) := by ac_rfl
            _ = (m : Int) * ((pow2Q (-s)).num * ((2 ^ s.toNat : Nat) : Int)) * ((Q.nat m * pow2Q (-s)).den : Int) := by
                  rw [s1]; ac_rfl
            _ = (m : Int) * (1 * ((pow2Q (-s)).den : Int)) * ((Q.nat m * pow2Q (-s)).den : Int) := by rw [hp2]
            _ = (m : Int) * ((Q.nat m * pow2Q (-s)).den : Int) * ((pow2Q (-s)).den : Int) := by rw [Int.one_mul]; ac_rfl
        exact Int.eq_of_mul_eq_mul_right (by omega) step
      have hle_m : QLe (Q.nat (min c (2 ^ 53))) ⟨m, 2 ^ s.toNat⟩ := by
        show ((min c (2 ^ 53) : Nat) : Int) * ((2 ^ s.toNat : Nat) : Int) ≤ (m : Int) * (1 : Int)
        rw [Int.mul_one, ← Int.natCast_mul]
        exact Int.ofNat_le.2 (Nat.le_trans (Nat.mul_le_mul_right _ hmin) hc2s)
      exact QLe_trans (b := ⟨m, 2 ^ s.toNat⟩) (Nat.two_pow_pos _) hle_m (QLe_of_QEq (QEq_symm hmul_eq))
    · -- Case B: s < 0, i.e., e ≥ 53, so `fl x ≥ 2^53 ≥ min c (2^53)`
      simp only [hs, ↓reduceIte]
      have hk1 : 1 ≤ (-s).toNat := by omega
      have he_eq : e.toNat = 52 + (-s).toNat := by omega
      generalize hkdef : (-s).toNat = k at hk1 he_eq ⊢
      generalize hmdef : roundHE n (d * 2 ^ k) = m
      have hm52 : 2 ^ 52 ≤ m := by
        rw [← hmdef]
        have h1 : 2 ^ 52 * (d * 2 ^ k) ≤ n := by
          have : 2 ^ 52 * (d * 2 ^ k) = d * 2 ^ e.toNat := by
            rw [he_eq, Nat.pow_add]; ac_rfl
          rw [this]; exact hpow
        have h2 : 2 ^ 52 ≤ n / (d * 2 ^ k) :=
          (Nat.le_div_iff_mul_le (Nat.mul_pos hdx0 (Nat.two_pow_pos k))).2 h1
        exact Nat.le_trans h2 (roundHE_ge _ _)
      have hns : 0 ≤ -s := by omega
      have hp2 : pow2Q (-s) = Q.nat (2 ^ k) := by
        unfold pow2Q; simp only [hns, ↓reduceIte, hkdef]
      rw [hp2]
      have hprod : Q.nat m * Q.nat (2 ^ k) = ⟨((m * 2 ^ k : Nat) : Int), 1⟩ := by
        show Q.norm ⟨(m : Int) * ((2 ^ k : Nat) : Int), 1 * 1⟩ = _
        simp [Q.norm, Int.natCast_mul]
      rw [hprod]
      show ((min c (2 ^ 53) : Nat) : Int) * (1 : Int) ≤ ((m * 2 ^ k : Nat) : Int) * (1 : Int)
      rw [Int.mul_one, Int.mul_one]
      have h53 : 2 ^ 53 ≤ m * 2 ^ k := by
        have h2k : 2 ^ 1 ≤ 2 ^ k := Nat.pow_le_pow_right (by decide) hk1
        calc
          2 ^ 53 = 2 ^ 52 * 2 ^ 1 := by decide
          _ ≤ m * 2 ^ k := Nat.mul_le_mul hm52 h2k
      exact Int.ofNat_le.2 (Nat.le_trans (Nat.min_le_right _ _) h53)

theorem pyRound_ge_nat {k : Nat} {q : Q} (hq : QPos q) (h : QLe (Q.nat k) q) : k ≤ pyRound q := by
  have h1 : (k : Int) * (q.den : Int) ≤ q.num := by
    change (k : Int) * (q.den : Int) ≤ q.num * 1 at h
    omega
  rcases Nat.eq_zero_or_pos k with rfl | hk
  · exact Nat.zero_le _
  · have hqpos : 0 < q.num := by
      have : (0 : Int) < (k : Int) * (q.den : Int) := Int.mul_pos (by omega) (by omega)
      omega
    have hnot : ¬ q.num ≤ 0 := by omega
    unfold pyRound
    simp only [hnot, ↓reduceIte]
    have hkd : k * q.den ≤ q.num.toNat := by
      have : ((k * q.den : Nat) : Int) ≤ (q.num.toNat : Int) := by
        rw [Int.natCast_mul]; omega
      exact Int.ofNat_le.1 this
    exact Nat.le_trans ((Nat.le_div_iff_mul_le hq).2 hkd) (roundHE_ge _ _)

/-- ★Universal IEEE-754 penalty bound: for ANY `y ≥ 1`, `min L (2^53) ≤ pyRound (fl (Q.nat c * y))` when `L ≤ c`. -/
theorem pyRound_fl_mul_ge {L c : Nat} {y : Q} (hLc : L ≤ c) (hy : QPos y) (hy1 : QLe (Q.nat 1) y) :
    min L (2 ^ 53) ≤ pyRound (fl (Q.nat c * y)) := by
  have hy1' : (y.den : Int) ≤ y.num := by
    change (1 : Int) * (y.den : Int) ≤ y.num * 1 at hy1
    omega
  have hy_nn : QNonneg y := ⟨hy, by omega⟩
  have hmul_le : QLe (Q.nat c) (Q.nat c * y) := by
    have h1 := QLe_mul_nonneg (QNonneg_nat c) (QNonneg_nat c) (QNonneg_nat 1) hy_nn (QLe_refl _) hy1
    have hc1 : QEq (Q.nat c) (Q.nat c * Q.nat 1) := by
      show QEq ⟨c, 1⟩ (Q.norm ⟨(c : Int) * 1, 1 * 1⟩)
      simp [Q.norm]
    exact QLe_trans (QPos_mul (QPos_nat c) (QPos_nat 1)) (QLe_of_QEq hc1) h1
  obtain ⟨hfp, hfl⟩ := fl_ge_nat c (Q.nat c * y) (QPos_mul (QPos_nat c) hy) hmul_le
  have hpr := pyRound_ge_nat hfp hfl
  omega

theorem fPen_nonneg : QNonneg fPen := by decide

/-- Helper: `1 + x ≥ 1` whenever `x ≥ 0`. -/
theorem QLe_one_add_nonneg {x : Q} (hx : QNonneg x) : QPos ((1 : Q) + x) ∧ QLe (Q.nat 1) ((1 : Q) + x) := by
  refine ⟨QPos_add (by decide) hx.1, ?_⟩
  apply QLe_norm_right (b := ⟨1 * (x.den : Int) + x.num * 1, 1 * x.den⟩) (Nat.mul_pos (by decide) hx.1)
  show (1 : Int) * ((1 * x.den : Nat) : Int) ≤ (1 * (x.den : Int) + x.num * 1) * 1
  have := hx.2
  simp only [Nat.one_mul, Int.one_mul, Int.mul_one]
  omega

/-! ## 3. Box Representation and `wtScale` Exact Upper Bounds -/

structure EngBox where
  tLo   : Nat
  tHi   : Nat
  tinLo : Nat
  tinHi : Nat
  bufLo : Nat
  bufHi : Nat
  gwLo  : Nat := 0
  gwHi  : Nat
  cwLo  : Nat := 256
  cwHi  : Nat
  deriving Repr, Inhabited, DecidableEq

abbrev EngBoxValid (b : EngBox) : Prop :=
  0 < b.tLo ∧ b.tLo ≤ b.tHi ∧ 0 < b.tinLo ∧ b.tinLo ≤ b.tinHi ∧
  0 < b.bufLo ∧ b.bufLo ≤ b.bufHi ∧ b.gwLo ≤ b.gwHi ∧ b.cwLo ≤ b.cwHi

abbrev InEngBox (b : EngBox) (t tin buf : Nat) (r : Rd) : Prop :=
  b.tLo ≤ t ∧ t ≤ b.tHi ∧ b.tinLo ≤ tin ∧ tin ≤ b.tinHi ∧
  b.bufLo ≤ buf ∧ buf ≤ b.bufHi ∧ b.gwLo ≤ r.gw ∧ r.gw ≤ b.gwHi ∧
  b.cwLo ≤ r.cw ∧ r.cw ≤ b.cwHi

abbrev BitsValid (bitsLo bitsHi : Nat) : Prop := 0 < bitsLo ∧ bitsLo ≤ bitsHi
abbrev InBits (bitsLo bitsHi bits : Nat) : Prop := bitsLo ≤ bits ∧ bits ≤ bitsHi

/-- Exact upper bound `(num, den)` on `bw = (43/2) * ws1` for `ddw = 256` and `eff ≤ effHi`. -/
def convBwUB (effHi : Nat) : Nat × Nat :=
  if effHi ≤ 256 then (43, 2) else (1376 * effHi, 11008 + 21 * effHi)

/-- Exact upper bound `(num, den)` on `bwr = (26 or 34) * ws2` for `ddw = 256`, `tinLo ≤ tin`, `eff ≤ effHi`. -/
def convBwrUB (tinLo effHi : Nat) : Nat × Nat :=
  if 64 ≤ tinLo then
    if effHi ≤ 256 then (26, 1) else (416 * effHi, 3328 + 3 * effHi)
  else
    (max 272 effHi, 8)

/-- Pick the larger of two positive rational pairs `(n1, d1)` and `(n2, d2)`. -/
def maxFrac (a b : Nat × Nat) : Nat × Nat :=
  if a.1 * b.2 ≤ b.1 * a.2 then b else a

theorem maxFrac_pos {a b : Nat × Nat} (ha : 0 < a.2) (hb : 0 < b.2) : 0 < (maxFrac a b).2 := by
  unfold maxFrac; split <;> assumption

theorem maxFrac_num_pos {a b : Nat × Nat} (ha : 0 < a.1) (hb : 0 < b.1) : 0 < (maxFrac a b).1 := by
  unfold maxFrac; split <;> assumption

theorem QLe_maxFrac_left {a b : Nat × Nat} (ha : 0 < a.2) (hb : 0 < b.2) :
    QLe (Q.frac a.1 a.2) (Q.frac (maxFrac a b).1 (maxFrac a b).2) := by
  unfold maxFrac
  split
  · rename_i h
    apply QLe_norm_left (a := ⟨a.1, a.2⟩) ha
    apply QLe_norm_right (b := ⟨b.1, b.2⟩) hb
    show (a.1 : Int) * (b.2 : Int) ≤ (b.1 : Int) * (a.2 : Int)
    rw [← Int.natCast_mul, ← Int.natCast_mul]
    exact Int.ofNat_le.2 h
  · exact QLe_refl _

theorem QLe_maxFrac_right {a b : Nat × Nat} (ha : 0 < a.2) (hb : 0 < b.2) :
    QLe (Q.frac b.1 b.2) (Q.frac (maxFrac a b).1 (maxFrac a b).2) := by
  unfold maxFrac
  split
  · exact QLe_refl _
  · rename_i h
    apply QLe_norm_left (a := ⟨b.1, b.2⟩) hb
    apply QLe_norm_right (b := ⟨a.1, a.2⟩) ha
    show (b.1 : Int) * (a.2 : Int) ≤ (a.1 : Int) * (b.2 : Int)
    rw [← Int.natCast_mul, ← Int.natCast_mul]
    exact Int.ofNat_le.2 (by omega)

/-- Upper bound on `max(bw, bwr)` at `ddw = 256` across the box (used in `convCal`). -/
def convBwMaxUB (tinLo effHi : Nat) : Nat × Nat :=
  maxFrac (convBwUB effHi) (convBwrUB tinLo effHi)

/-- Exact upper bound `(num, den)` on `(51/2) * wtScale r true t (51/2)` for `projRd`. -/
def projBwUB (bitsHi effHi : Nat) : Nat × Nat :=
  if bitsHi ≤ 256 then (51, 2)
  else if effHi ≤ 256 then (51 * 1013, 2000)
  else maxFrac (51 * 1013, 2000) (1632 * effHi, 13056 + 13 * effHi)

/-- Helper: `1 / (32 * Q.frac eff 256)` equals `⟨8, eff⟩` for `0 < eff`. -/
theorem inv_32k_eq (eff : Nat) (he : 0 < eff) :
    QPos ((1 : Q) / (32 * Q.frac eff 256)) ∧
    QEq ((1 : Q) / (32 * Q.frac eff 256)) ⟨8, eff⟩ := by
  have hfp : QPos (Q.frac eff 256) := QPos_frac eff 256 (by decide)
  have hk_pos : QPos (32 * Q.frac eff 256) := QPos_mul (by decide) hfp
  have hk_eq : QEq (32 * Q.frac eff 256) ⟨eff, 8⟩ := by
    have h1 : QEq (32 * Q.frac eff 256) ⟨(32 : Int) * (Q.frac eff 256).num, 1 * (Q.frac eff 256).den⟩ :=
      QEq_norm _ (Nat.mul_pos (by decide) hfp)
    have h2 := QEq_frac eff 256 (by decide)
    have s1 : (32 * Q.frac eff 256).num * ((Q.frac eff 256).den : Int) =
        32 * (Q.frac eff 256).num * ((32 * Q.frac eff 256).den : Int) := by
      simpa [Nat.one_mul] using h1
    have s2 : (Q.frac eff 256).num * 256 = (eff : Int) * ((Q.frac eff 256).den : Int) := h2
    have hstep : (32 * Q.frac eff 256).num * 8 * ((Q.frac eff 256).den : Int) =
        (eff : Int) * ((32 * Q.frac eff 256).den : Int) * ((Q.frac eff 256).den : Int) := by
      calc
        (32 * Q.frac eff 256).num * 8 * ((Q.frac eff 256).den : Int)
            = ((32 * Q.frac eff 256).num * ((Q.frac eff 256).den : Int)) * 8 := by ac_rfl
        _ = (32 * (Q.frac eff 256).num * ((32 * Q.frac eff 256).den : Int)) * 8 := by rw [s1]
        _ = ((Q.frac eff 256).num * (32 * 8)) * ((32 * Q.frac eff 256).den : Int) := by ac_rfl
        _ = ((eff : Int) * ((Q.frac eff 256).den : Int)) * ((32 * Q.frac eff 256).den : Int) := by
              change ((Q.frac eff 256).num * 256) * _ = _; rw [s2]
        _ = (eff : Int) * ((32 * Q.frac eff 256).den : Int) * ((Q.frac eff 256).den : Int) := by ac_rfl
    exact Int.eq_of_mul_eq_mul_right (by omega) hstep
  have hk_num_pos : 0 < (32 * Q.frac eff 256).num :=
    QEq_num_pos hk_pos he (by decide) hk_eq
  refine ⟨QPos_div (by decide) hk_num_pos, ?_⟩
  have h1 : QEq ((1 : Q) / (32 * Q.frac eff 256))
      ⟨1 * ((32 * Q.frac eff 256).den : Int) * (32 * Q.frac eff 256).num.sign,
       1 * (32 * Q.frac eff 256).num.natAbs⟩ :=
    QEq_norm _ (show 0 < 1 * (32 * Q.frac eff 256).num.natAbs by omega)
  have hs : (32 * Q.frac eff 256).num.sign = 1 := Int.sign_eq_one_of_pos hk_num_pos
  have ha : ((32 * Q.frac eff 256).num.natAbs : Int) = (32 * Q.frac eff 256).num :=
    Int.natAbs_of_nonneg (by omega)
  have h1' : ((1 : Q) / (32 * Q.frac eff 256)).num * (32 * Q.frac eff 256).num =
      ((32 * Q.frac eff 256).den : Int) * (((1 : Q) / (32 * Q.frac eff 256)).den : Int) := by
    change ((1 : Q) / (32 * Q.frac eff 256)).num * ((1 * (32 * Q.frac eff 256).num.natAbs : Nat) : Int) =
      (1 * ((32 * Q.frac eff 256).den : Int) * (32 * Q.frac eff 256).num.sign) *
        (((1 : Q) / (32 * Q.frac eff 256)).den : Int) at h1
    simpa [hs, Int.one_mul, Int.mul_one, Nat.one_mul, ha] using h1
  have hk_eq' : (32 * Q.frac eff 256).num * 8 = (eff : Int) * ((32 * Q.frac eff 256).den : Int) := hk_eq
  have hstep : ((1 : Q) / (32 * Q.frac eff 256)).num * (eff : Int) * (32 * Q.frac eff 256).num =
      8 * (((1 : Q) / (32 * Q.frac eff 256)).den : Int) * (32 * Q.frac eff 256).num := by
    calc
      ((1 : Q) / (32 * Q.frac eff 256)).num * (eff : Int) * (32 * Q.frac eff 256).num
          = (((1 : Q) / (32 * Q.frac eff 256)).num * (32 * Q.frac eff 256).num) * (eff : Int) := by ac_rfl
      _ = (((32 * Q.frac eff 256).den : Int) * (((1 : Q) / (32 * Q.frac eff 256)).den : Int)) * (eff : Int) := by rw [h1']
      _ = ((eff : Int) * ((32 * Q.frac eff 256).den : Int)) * (((1 : Q) / (32 * Q.frac eff 256)).den : Int) := by ac_rfl
      _ = ((32 * Q.frac eff 256).num * 8) * (((1 : Q) / (32 * Q.frac eff 256)).den : Int) := by rw [← hk_eq']
      _ = 8 * (((1 : Q) / (32 * Q.frac eff 256)).den : Int) * (32 * Q.frac eff 256).num := by ac_rfl
  exact Int.eq_of_mul_eq_mul_right (by omega) hstep

/-- Generic helper: for `cal` with `cal * t0 = 1` and `lat = ln / ld`,
    `cal * (t0 / (1/(32*k) + lat)) ≤ (ld * effHi) / (8 * ld + ln * effHi)`. -/
theorem cal_mul_wt_branch_le (cal t0 : Q) (ln ld eff effHi : Nat)
    (hcal_p : QNonneg cal) (ht0_p : QNonneg t0) (hinv : QEq (cal * t0) (Q.nat 1))
    (_hln : 0 < ln) (hld : 0 < ld) (he : 0 < eff) (heff : eff ≤ effHi) :
    let q := cal * (t0 / ((1 : Q) / (32 * Q.frac eff 256) + ⟨ln, ld⟩))
    QPos q ∧ QLe q (Q.frac (ld * effHi) (8 * ld + ln * effHi)) := by
  intro q
  obtain ⟨hinv_pos, hinv_eq⟩ := inv_32k_eq eff he
  generalize hden_def : ((1 : Q) / (32 * Q.frac eff 256) + ⟨ln, ld⟩) = denQ
  have hden_pos : QPos denQ := hden_def ▸ QPos_add hinv_pos hld
  have hden_eq : QEq denQ ⟨8 * ld + ln * eff, ld * eff⟩ := by
    rw [← hden_def]
    have h1 : QEq ((1 : Q) / (32 * Q.frac eff 256) + ⟨ln, ld⟩)
        ⟨((1 : Q) / (32 * Q.frac eff 256)).num * (ld : Int) + (ln : Int) * (((1 : Q) / (32 * Q.frac eff 256)).den : Int),
         ((1 : Q) / (32 * Q.frac eff 256)).den * ld⟩ :=
      QEq_norm _ (Nat.mul_pos hinv_pos hld)
    generalize hq1_def : (1 : Q) / (32 * Q.frac eff 256) = q1 at hinv_pos hinv_eq h1 ⊢
    have h1' : (q1 + ⟨ln, ld⟩).num * ((q1.den : Int) * (ld : Int)) =
        (q1.num * (ld : Int) + (ln : Int) * (q1.den : Int)) * ((q1 + ⟨ln, ld⟩).den : Int) := by
      change (q1 + ⟨ln, ld⟩).num * ((q1.den * ld : Nat) : Int) = _ at h1
      simpa [Int.natCast_mul] using h1
    have hinv_eq' : q1.num * (eff : Int) = 8 * (q1.den : Int) := hinv_eq
    have hstep : (q1 + ⟨ln, ld⟩).num * ((ld * eff : Nat) : Int) * (q1.den : Int) =
        ((8 * ld + ln * eff : Nat) : Int) * ((q1 + ⟨ln, ld⟩).den : Int) * (q1.den : Int) := by
      simp only [Int.natCast_mul, Int.natCast_add]
      have e_lhs : (q1 + ⟨ln, ld⟩).num * ((ld : Int) * (eff : Int)) * (q1.den : Int) =
          ((q1 + ⟨ln, ld⟩).num * ((q1.den : Int) * (ld : Int))) * (eff : Int) := by ac_rfl
      rw [e_lhs, h1']
      have e_mid : (q1.num * (ld : Int) + (ln : Int) * (q1.den : Int)) * ((q1 + ⟨ln, ld⟩).den : Int) * (eff : Int) =
          ((q1.num * (eff : Int)) * (ld : Int) + (ln : Int) * (eff : Int) * (q1.den : Int)) * ((q1 + ⟨ln, ld⟩).den : Int) := by
        rw [Int.add_mul, Int.add_mul, Int.add_mul]; congr 1 <;> ac_rfl
      rw [e_mid, hinv_eq']
      have e_fin : (8 * (q1.den : Int) * (ld : Int) + (ln : Int) * (eff : Int) * (q1.den : Int)) =
          (8 * (ld : Int) + (ln : Int) * (eff : Int)) * (q1.den : Int) := by
        rw [Int.add_mul]; congr 1 <;> ac_rfl
      rw [e_fin]; ac_rfl
    exact Int.eq_of_mul_eq_mul_right (by omega) hstep
  have hden_num_pos : 0 < denQ.num :=
    QEq_num_pos (n := 8 * ld + ln * eff) (d := ld * eff) hden_pos
      (Nat.add_pos_left (Nat.mul_pos (by decide) hld) _) (Nat.mul_pos hld he) hden_eq
  have hdiv_pos : QPos (t0 / denQ) := QPos_div ht0_p.1 hden_num_pos
  have hq_pos : QPos q := QPos_mul hcal_p.1 (hden_def ▸ hdiv_pos)
  refine ⟨hq_pos, ?_⟩
  have hq_eq : QEq q ⟨ld * eff, 8 * ld + ln * eff⟩ := by
    have hq_def : q = cal * (t0 / denQ) := by simp [q, hden_def]
    rw [hq_def]
    have hmul1 : QEq (cal * (t0 / denQ)) ⟨cal.num * (t0 / denQ).num, cal.den * (t0 / denQ).den⟩ :=
      QEq_norm _ (Nat.mul_pos hcal_p.1 hdiv_pos)
    have hdiv1 : QEq (t0 / denQ) ⟨t0.num * (denQ.den : Int) * denQ.num.sign, t0.den * denQ.num.natAbs⟩ :=
      QEq_norm _ (show 0 < t0.den * denQ.num.natAbs from Nat.mul_pos ht0_p.1 (by omega))
    have hct : QEq (cal * t0) ⟨cal.num * t0.num, cal.den * t0.den⟩ :=
      QEq_norm _ (Nat.mul_pos hcal_p.1 ht0_p.1)
    have hct1 : cal.num * t0.num = ((cal.den * t0.den : Nat) : Int) := by
      have hct_pos : QPos (cal * t0) := QPos_mul hcal_p.1 ht0_p.1
      have h1 : (cal * t0).num = ((cal * t0).den : Int) := by
        change (cal * t0).num * 1 = 1 * ((cal * t0).den : Int) at hinv
        omega
      have h2 : (cal * t0).num * ((cal.den * t0.den : Nat) : Int) = cal.num * t0.num * ((cal * t0).den : Int) := hct
      rw [h1] at h2
      have h3 : ((cal.den * t0.den : Nat) : Int) * ((cal * t0).den : Int) = cal.num * t0.num * ((cal * t0).den : Int) := by
        rw [Int.mul_comm]; exact h2
      exact (Int.eq_of_mul_eq_mul_right (by omega) h3).symm
    have hsign : denQ.num.sign = 1 := Int.sign_eq_one_of_pos hden_num_pos
    have habs : (denQ.num.natAbs : Int) = denQ.num := Int.natAbs_of_nonneg (by omega)
    have s_mul : (cal * (t0 / denQ)).num * ((cal.den : Int) * ((t0 / denQ).den : Int)) =
        cal.num * (t0 / denQ).num * ((cal * (t0 / denQ)).den : Int) := by
      change (cal * (t0 / denQ)).num * ((cal.den * (t0 / denQ).den : Nat) : Int) = _ at hmul1
      simpa [Int.natCast_mul] using hmul1
    have s_div : (t0 / denQ).num * ((t0.den : Int) * denQ.num) =
        t0.num * (denQ.den : Int) * ((t0 / denQ).den : Int) := by
      change (t0 / denQ).num * ((t0.den * denQ.num.natAbs : Nat) : Int) =
        (t0.num * (denQ.den : Int) * denQ.num.sign) * ((t0 / denQ).den : Int) at hdiv1
      simpa [hsign, Int.mul_one, Int.natCast_mul, habs] using hdiv1
    have hct1' : cal.num * t0.num = (cal.den : Int) * (t0.den : Int) := by
      simpa [Int.natCast_mul] using hct1
    have s_den : denQ.num * ((ld * eff : Nat) : Int) = ((8 * ld + ln * eff : Nat) : Int) * (denQ.den : Int) := hden_eq
    have hd_pos_i : (0 : Int) < ((t0 / denQ).den : Int) := by omega
    have hstep1 : (cal * (t0 / denQ)).num * ((8 * ld + ln * eff : Nat) : Int) *
        ((cal.den : Int) * ((t0 / denQ).den : Int) * ((t0.den : Int) * denQ.num) * ((ld * eff : Nat) : Int)) =
        ((ld * eff : Nat) : Int) * ((cal * (t0 / denQ)).den : Int) *
        ((cal.den : Int) * ((t0 / denQ).den : Int) * ((t0.den : Int) * denQ.num) * ((ld * eff : Nat) : Int)) := by
      calc
        (cal * (t0 / denQ)).num * ((8 * ld + ln * eff : Nat) : Int) *
            ((cal.den : Int) * ((t0 / denQ).den : Int) * ((t0.den : Int) * denQ.num) * ((ld * eff : Nat) : Int))
            = ((cal * (t0 / denQ)).num * ((cal.den : Int) * ((t0 / denQ).den : Int))) *
              ((t0.den : Int) * denQ.num) * (((8 * ld + ln * eff : Nat) : Int) * ((ld * eff : Nat) : Int)) := by ac_rfl
        _ = (cal.num * (t0 / denQ).num * ((cal * (t0 / denQ)).den : Int)) *
              ((t0.den : Int) * denQ.num) * (((8 * ld + ln * eff : Nat) : Int) * ((ld * eff : Nat) : Int)) := by rw [s_mul]
        _ = cal.num * ((t0 / denQ).num * ((t0.den : Int) * denQ.num)) *
              ((cal * (t0 / denQ)).den : Int) * (((8 * ld + ln * eff : Nat) : Int) * ((ld * eff : Nat) : Int)) := by ac_rfl
        _ = cal.num * (t0.num * (denQ.den : Int) * ((t0 / denQ).den : Int)) *
              ((cal * (t0 / denQ)).den : Int) * (((8 * ld + ln * eff : Nat) : Int) * ((ld * eff : Nat) : Int)) := by rw [s_div]
        _ = (cal.num * t0.num) * (((8 * ld + ln * eff : Nat) : Int) * (denQ.den : Int)) *
              ((t0 / denQ).den : Int) * ((cal * (t0 / denQ)).den : Int) * ((ld * eff : Nat) : Int) := by ac_rfl
        _ = ((cal.den : Int) * (t0.den : Int)) * (denQ.num * ((ld * eff : Nat) : Int)) *
              ((t0 / denQ).den : Int) * ((cal * (t0 / denQ)).den : Int) * ((ld * eff : Nat) : Int) := by rw [hct1', ← s_den]
        _ = ((ld * eff : Nat) : Int) * ((cal * (t0 / denQ)).den : Int) *
              ((cal.den : Int) * ((t0 / denQ).den : Int) * ((t0.den : Int) * denQ.num) * ((ld * eff : Nat) : Int)) := by ac_rfl
    have hfac_pos : (0 : Int) < (cal.den : Int) * ((t0 / denQ).den : Int) * ((t0.den : Int) * denQ.num) * ((ld * eff : Nat) : Int) := by
      have hcd1 : 0 < cal.den := hcal_p.1
      have htd1 : 0 < t0.den := ht0_p.1
      have hp1 : (0 : Int) < (cal.den : Int) * ((t0 / denQ).den : Int) := Int.mul_pos (by omega) hd_pos_i
      have hp2 : (0 : Int) < (t0.den : Int) * denQ.num := Int.mul_pos (by omega) hden_num_pos
      have hp3 : (0 : Int) < ((ld * eff : Nat) : Int) := by have := Nat.mul_pos hld he; omega
      exact Int.mul_pos (Int.mul_pos hp1 hp2) hp3
    exact Int.eq_of_mul_eq_mul_right (by omega) hstep1
  have hpos_m : 0 < 8 * ld + ln * eff := by have := Nat.mul_pos (by decide : 0 < 8) hld; omega
  have hpos_mhi : 0 < 8 * ld + ln * effHi := by have := Nat.mul_pos (by decide : 0 < 8) hld; omega
  have hmono : QLe ⟨ld * eff, 8 * ld + ln * eff⟩ (Q.frac (ld * effHi) (8 * ld + ln * effHi)) := by
    apply QLe_frac_right hpos_mhi
    show ((ld * eff : Nat) : Int) * ((8 * ld + ln * effHi : Nat) : Int) ≤
         ((ld * effHi : Nat) : Int) * ((8 * ld + ln * eff : Nat) : Int)
    rw [← Int.natCast_mul, ← Int.natCast_mul]
    apply Int.ofNat_le.2
    have h1 : ld * eff * (8 * ld) ≤ ld * effHi * (8 * ld) :=
      Nat.mul_le_mul_right _ (Nat.mul_le_mul_left _ heff)
    have e1 : ld * eff * (8 * ld + ln * effHi) = ld * eff * (8 * ld) + ld * ln * (eff * effHi) := by
      rw [Nat.mul_add]; congr 1; ac_rfl
    have e2 : ld * effHi * (8 * ld + ln * eff) = ld * effHi * (8 * ld) + ld * ln * (eff * effHi) := by
      rw [Nat.mul_add]; congr 1; ac_rfl
    omega
  exact QLe_trans (b := ⟨ld * eff, 8 * ld + ln * eff⟩) hpos_m (QLe_of_QEq hq_eq) hmono

theorem wtScale_conv1_le (r : Rd) (t effHi : Nat) (heff : min r.bits r.cw ≤ effHi) :
    QPos (Q.frac 43 2 * wtScale r false t (Q.frac 43 2)) ∧
    QLe (Q.frac 43 2 * wtScale r false t (Q.frac 43 2)) (Q.frac (convBwUB effHi).1 (convBwUB effHi).2) := by
  have hws : wtScale r false t (Q.frac 43 2) =
      if 256 < min r.bits r.cw then
        (⟨2, 43⟩ : Q) / ((1 : Q) / (32 * Q.frac (min r.bits r.cw) 256) + ⟨21, 1376⟩)
      else 1 := by
    unfold wtScale
    simp only [Bool.false_eq_true, ↓reduceIte, ite_self]
    have ht0 : (1 : Q) / Q.frac 43 2 = ⟨2, 43⟩ := rfl
    have hlat : Q.max 0 (⟨2, 43⟩ - Q.frac 1 32) = ⟨21, 1376⟩ := rfl
    split
    · rw [ht0, hlat]
    · rfl
  rw [hws]
  by_cases he : 256 < min r.bits r.cw
  · simp only [he, ↓reduceIte]
    have hhi : ¬ effHi ≤ 256 := by omega
    have hbr := cal_mul_wt_branch_le (Q.frac 43 2) ⟨2, 43⟩ 21 1376 (min r.bits r.cw) effHi
      (by decide) (by decide) (by decide) (by decide) (by decide) (by omega) heff
    unfold convBwUB
    simp only [hhi, ↓reduceIte]
    exact hbr
  · simp only [he, ↓reduceIte]
    have h215 : Q.frac 43 2 * 1 = ⟨43, 2⟩ := rfl
    rw [h215]
    refine ⟨by decide, ?_⟩
    unfold convBwUB
    split
    · apply QLe_frac_right (by decide); exact QLe_refl _
    · rename_i hgt
      apply QLe_frac_right (show 0 < 11008 + 21 * effHi by omega)
      show (43 : Int) * ((11008 + 21 * effHi : Nat) : Int) ≤ ((1376 * effHi : Nat) : Int) * 2
      have : 43 * (11008 + 21 * effHi) ≤ 1376 * effHi * 2 := by omega
      exact Int.ofNat_le.2 this

theorem wtScale_conv2_le (r : Rd) (t tin tinLo effHi : Nat) (htin : tinLo ≤ tin) (heff : min r.bits r.cw ≤ effHi) :
    let cal : Q := if 64 ≤ tin then 26 else 34
    QPos (cal * wtScale r false t cal) ∧
    QLe (cal * wtScale r false t cal) (Q.frac (convBwrUB tinLo effHi).1 (convBwrUB tinLo effHi).2) := by
  intro cal
  by_cases h64 : 64 ≤ tin
  · have hcal : cal = 26 := by simp [cal, h64]
    rw [hcal]
    have hws : wtScale r false t 26 =
        if 256 < min r.bits r.cw then
          (⟨1, 26⟩ : Q) / ((1 : Q) / (32 * Q.frac (min r.bits r.cw) 256) + ⟨3, 416⟩)
        else 1 := by
      unfold wtScale
      simp only [Bool.false_eq_true, ↓reduceIte, ite_self]
      have ht0 : (1 : Q) / (26 : Q) = ⟨1, 26⟩ := rfl
      have hlat : Q.max 0 (⟨1, 26⟩ - Q.frac 1 32) = ⟨3, 416⟩ := rfl
      split
      · rw [ht0, hlat]
      · rfl
    rw [hws]
    by_cases he : 256 < min r.bits r.cw
    · simp only [he, ↓reduceIte]
      have hbr := cal_mul_wt_branch_le (26 : Q) ⟨1, 26⟩ 3 416 (min r.bits r.cw) effHi
        (by decide) (by decide) (by decide) (by decide) (by decide) (by omega) heff
      refine ⟨hbr.1, ?_⟩
      unfold convBwrUB
      split
      · have hhi : ¬ effHi ≤ 256 := by omega
        simp only [hhi, ↓reduceIte]
        exact hbr.2
      · apply QLe_trans (QPos_frac (416 * effHi) (3328 + 3 * effHi) (by omega)) hbr.2
        apply QLe_frac_left (show 0 < 3328 + 3 * effHi by omega)
        apply QLe_frac_right (show 0 < 8 by decide)
        show ((416 * effHi : Nat) : Int) * ((8 : Nat) : Int) ≤ ((max 272 effHi : Nat) : Int) * ((3328 + 3 * effHi : Nat) : Int)
        have hnat : 416 * effHi * 8 ≤ max 272 effHi * (3328 + 3 * effHi) := by
          have hm : effHi ≤ max 272 effHi := Nat.le_max_right _ _
          calc
            416 * effHi * 8 = effHi * 3328 := by omega
            _ ≤ max 272 effHi * 3328 := Nat.mul_le_mul_right _ hm
            _ ≤ max 272 effHi * (3328 + 3 * effHi) := Nat.mul_le_mul_left _ (by omega)
        rw [← Int.natCast_mul, ← Int.natCast_mul]
        exact Int.ofNat_le.2 hnat
    · simp only [he, ↓reduceIte]
      have h26 : (26 : Q) * 1 = ⟨26, 1⟩ := rfl
      rw [h26]
      refine ⟨by decide, ?_⟩
      unfold convBwrUB
      split
      · split
        · apply QLe_frac_right (show 0 < 1 by decide); exact QLe_refl _
        · rename_i hgt
          apply QLe_frac_right (show 0 < 3328 + 3 * effHi by omega)
          show (26 : Int) * ((3328 + 3 * effHi : Nat) : Int) ≤ ((416 * effHi : Nat) : Int) * 1
          have : 26 * (3328 + 3 * effHi) ≤ 416 * effHi * 1 := by omega
          exact Int.ofNat_le.2 this
      · apply QLe_frac_right (show 0 < 8 by decide)
        show (26 : Int) * 8 ≤ ((max 272 effHi : Nat) : Int) * 1
        have : 26 * 8 ≤ max 272 effHi * 1 := by omega
        exact Int.ofNat_le.2 this
  · -- tin < 64, so tinLo < 64 as well, cal = 34, lat = 0!
    have htinLo : ¬ 64 ≤ tinLo := by omega
    have hcal : cal = 34 := by simp [cal, h64]
    rw [hcal]
    have hws : wtScale r false t 34 =
        if 256 < min r.bits r.cw then
          (⟨1, 34⟩ : Q) / ((1 : Q) / (32 * Q.frac (min r.bits r.cw) 256) + 0)
        else 1 := by
      unfold wtScale
      simp only [Bool.false_eq_true, ↓reduceIte, ite_self]
      have ht0 : (1 : Q) / (34 : Q) = ⟨1, 34⟩ := rfl
      have hlat : Q.max 0 (⟨1, 34⟩ - Q.frac 1 32) = 0 := rfl
      split
      · rw [ht0, hlat]
      · rfl
    rw [hws]
    unfold convBwrUB
    simp only [htinLo, ↓reduceIte]
    by_cases he : 256 < min r.bits r.cw
    · simp only [he, ↓reduceIte]
      obtain ⟨hinv_pos, hinv_eq⟩ := inv_32k_eq (min r.bits r.cw) (by omega)
      generalize hq1_def : (1 : Q) / (32 * Q.frac (min r.bits r.cw) 256) = q1 at hinv_pos hinv_eq ⊢
      have hadd_pos : QPos (q1 + 0) := QPos_add hinv_pos (by decide)
      have hadd_eq : QEq (q1 + 0) ⟨8, min r.bits r.cw⟩ := by
        have h1 : QEq (q1 + 0) ⟨q1.num * 1 + 0 * (q1.den : Int), q1.den * 1⟩ :=
          QEq_norm _ (Nat.mul_pos hinv_pos (by decide))
        have h1' : (q1 + 0).num * (q1.den : Int) = q1.num * ((q1 + 0).den : Int) := by
          change (q1 + 0).num * ((q1.den * 1 : Nat) : Int) = (q1.num * 1 + 0 * (q1.den : Int)) * ((q1 + 0).den : Int) at h1
          simpa [Int.mul_one, Int.zero_mul, Int.add_zero, Nat.mul_one] using h1
        have hinv_eq' : q1.num * ((min r.bits r.cw : Nat) : Int) = 8 * (q1.den : Int) := hinv_eq
        have hstep : (q1 + 0).num * ((min r.bits r.cw : Nat) : Int) * (q1.den : Int) =
            8 * ((q1 + 0).den : Int) * (q1.den : Int) := by
          calc
            (q1 + 0).num * ((min r.bits r.cw : Nat) : Int) * (q1.den : Int)
                = ((q1 + 0).num * (q1.den : Int)) * ((min r.bits r.cw : Nat) : Int) := by ac_rfl
            _ = (q1.num * ((q1 + 0).den : Int)) * ((min r.bits r.cw : Nat) : Int) := by rw [h1']
            _ = (q1.num * ((min r.bits r.cw : Nat) : Int)) * ((q1 + 0).den : Int) := by ac_rfl
            _ = (8 * (q1.den : Int)) * ((q1 + 0).den : Int) := by rw [hinv_eq']
            _ = 8 * ((q1 + 0).den : Int) * (q1.den : Int) := by ac_rfl
        exact Int.eq_of_mul_eq_mul_right (by omega) hstep
      have hadd_num_pos : 0 < (q1 + 0).num :=
        QEq_num_pos hadd_pos (by decide) (by omega) hadd_eq
      have hdiv_pos : QPos ((⟨1, 34⟩ : Q) / (q1 + 0)) := QPos_div (by decide) hadd_num_pos
      refine ⟨QPos_mul (by decide) hdiv_pos, ?_⟩
      have h8pos : (0 : Int) < (⟨8, min r.bits r.cw⟩ : Q).num := by show (0 : Int) < 8; omega
      have hdiv_le : QLe ((⟨1, 34⟩ : Q) / (q1 + 0)) ((⟨1, 34⟩ : Q) / ⟨8, min r.bits r.cw⟩) :=
        QLe_div_anti (by decide) (by decide) hadd_num_pos h8pos (QLe_refl _) (QLe_of_QEq (QEq_symm hadd_eq))
      have hmul_le : QLe ((34 : Q) * ((⟨1, 34⟩ : Q) / (q1 + 0))) ((34 : Q) * ((⟨1, 34⟩ : Q) / ⟨8, min r.bits r.cw⟩)) :=
        QLe_mul_nonneg (by decide) (by decide) (QNonneg_div (by decide) hadd_num_pos)
          (QNonneg_div (by decide) h8pos) (QLe_refl _) hdiv_le
      have hrhs : QLe ((34 : Q) * ((⟨1, 34⟩ : Q) / ⟨8, min r.bits r.cw⟩)) (Q.frac (max 272 effHi) 8) := by
        apply QLe_frac_right (by decide)
        have hd2 : QPos ((⟨1, 34⟩ : Q) / ⟨8, min r.bits r.cw⟩) := QPos_div (by decide) h8pos
        apply QLe_norm_left (Nat.mul_pos (by decide) hd2)
        have hq : QEq ((⟨1, 34⟩ : Q) / ⟨8, min r.bits r.cw⟩)
            ⟨1 * ((min r.bits r.cw : Nat) : Int) * (8 : Int).sign, 34 * (8 : Int).natAbs⟩ :=
          QEq_norm _ (show 0 < 34 * (8 : Int).natAbs by decide)
        generalize hqd_def : ((⟨1, 34⟩ : Q) / ⟨8, min r.bits r.cw⟩) = qd at hd2 hq ⊢
        have hq' : qd.num * (34 * 8) = ((min r.bits r.cw : Nat) : Int) * (qd.den : Int) := by
          have hs8 : (8 : Int).sign = 1 := rfl
          change qd.num * ((34 * (8 : Int).natAbs : Nat) : Int) =
            (1 * ((min r.bits r.cw : Nat) : Int) * (8 : Int).sign) * (qd.den : Int) at hq
          simpa [hs8] using hq
        show (34 * qd.num) * 8 ≤ ((max 272 effHi : Nat) : Int) * ((1 * qd.den : Nat) : Int)
        have e1 : 34 * qd.num * 8 = qd.num * (34 * 8) := by ac_rfl
        rw [e1, hq']
        simp only [Nat.one_mul]
        exact Int.mul_le_mul_of_nonneg_right (Int.ofNat_le.2 (by omega)) (Int.natCast_nonneg _)
      exact QLe_trans (QPos_mul (by decide) (QPos_div (by decide) h8pos)) hmul_le hrhs
    · simp only [he, ↓reduceIte]
      have h34 : (34 : Q) * 1 = ⟨34, 1⟩ := rfl
      rw [h34]
      refine ⟨by decide, ?_⟩
      apply QLe_frac_right (by decide)
      show (34 : Int) * 8 ≤ ((max 272 effHi : Nat) : Int) * 1
      have : 34 * 8 ≤ max 272 effHi * 1 := by omega
      exact Int.ofNat_le.2 this

theorem wtScale_proj_le (r : Rd) (t bitsHi effHi : Nat) (hbits : r.bits ≤ bitsHi)
    (heff : min r.bits (if r.gw = 0 then gemmNative t else r.gw) ≤ effHi) :
    QPos (Q.frac 51 2 * wtScale r true t (Q.frac 51 2)) ∧
    QLe (Q.frac 51 2 * wtScale r true t (Q.frac 51 2)) (Q.frac (projBwUB bitsHi effHi).1 (projBwUB bitsHi effHi).2) := by
  generalize heff_def : min r.bits (if r.gw = 0 then gemmNative t else r.gw) = eff at heff
  have hws : wtScale r true t (Q.frac 51 2) =
      if 256 < eff then
        (⟨2, 51⟩ : Q) / ((1 : Q) / (32 * Q.frac eff 256) + ⟨13, 1632⟩)
      else if 256 < r.bits then
        Q.frac 1013 1000
      else 1 := by
    unfold wtScale
    simp only [↓reduceIte, heff_def]
    have ht0 : (1 : Q) / Q.frac 51 2 = ⟨2, 51⟩ := rfl
    have hlat : Q.max 0 (⟨2, 51⟩ - Q.frac 1 32) = ⟨13, 1632⟩ := rfl
    have hpog : (1 : Q) * Q.frac (pogGemm.2 + pogGemm.1) pogGemm.2 = Q.frac 1013 1000 := rfl
    by_cases h1 : 256 < eff
    · have hnot : ¬ (256 < r.bits ∧ eff ≤ 256) := by omega
      simp [h1, hnot, ht0, hlat]
    · by_cases h2 : 256 < r.bits
      · have hboth : 256 < r.bits ∧ eff ≤ 256 := ⟨h2, by omega⟩
        simp [h1, h2, hboth, hpog]
      · simp [h1, h2]
  rw [hws]
  by_cases h1 : 256 < eff
  · simp only [h1, ↓reduceIte]
    have hbr := cal_mul_wt_branch_le (Q.frac 51 2) ⟨2, 51⟩ 13 1632 eff effHi
      (by decide) (by decide) (by decide) (by decide) (by decide) (by omega) heff
    refine ⟨hbr.1, ?_⟩
    have hb_gt : ¬ bitsHi ≤ 256 := by
      have : eff ≤ r.bits := heff_def ▸ Nat.min_le_left _ _
      omega
    have he_gt : ¬ effHi ≤ 256 := by omega
    unfold projBwUB
    simp only [hb_gt, he_gt, ↓reduceIte]
    exact QLe_trans (QPos_frac (1632 * effHi) (13056 + 13 * effHi) (by omega)) hbr.2
      (QLe_maxFrac_right (by decide) (by omega))
  · simp only [h1, ↓reduceIte]
    by_cases h2 : 256 < r.bits
    · simp only [h2, ↓reduceIte]
      have hmul : Q.frac 51 2 * Q.frac 1013 1000 = Q.frac (51 * 1013) 2000 := rfl
      rw [hmul]
      refine ⟨by decide, ?_⟩
      have hb_gt : ¬ bitsHi ≤ 256 := by omega
      unfold projBwUB
      simp only [hb_gt, ↓reduceIte]
      split
      · exact QLe_refl _
      · exact QLe_maxFrac_left (by decide) (by omega)
    · simp only [h2, ↓reduceIte]
      have h255 : Q.frac 51 2 * 1 = Q.frac 51 2 := rfl
      rw [h255]
      refine ⟨by decide, ?_⟩
      unfold projBwUB
      split
      · exact QLe_refl _
      · have hle_pog : QLe (Q.frac 51 2) (Q.frac (51 * 1013) 2000) := by decide
        split
        · exact hle_pog
        · exact QLe_trans (QPos_frac (51 * 1013) 2000 (by decide)) hle_pog
            (QLe_maxFrac_left (by decide) (by omega))

/-! ## 4. Compact `Q` Algebra Toolkit (`QEq`, positivity, monotonicity) -/

theorem QEq_trans {a b c : Q} (hb : QPos b) (h1 : QEq a b) (h2 : QEq b c) : QEq a c := by
  have l1 := QLe_trans hb (QLe_of_QEq h1) (QLe_of_QEq h2)
  have l2 := QLe_trans hb (QLe_of_QEq (QEq_symm h2)) (QLe_of_QEq (QEq_symm h1))
  omega

theorem QLe_sub {a a' b b' : Q} (ha : QPos a) (ha' : QPos a') (hb : QPos b) (hb' : QPos b')
    (h1 : QLe a a') (h2 : QLe b' b) : QLe (a - b) (a' - b') := by
  apply QLe_norm_left (Nat.mul_pos ha hb)
  apply QLe_norm_right (Nat.mul_pos ha' hb')
  show (a.num * (b.den : Int) - b.num * (a.den : Int)) * ((a'.den * b'.den : Nat) : Int) ≤
       (a'.num * (b'.den : Int) - b'.num * (a'.den : Int)) * ((a.den * b.den : Nat) : Int)
  simp only [Int.natCast_mul]
  have p1 : a.num * (a'.den : Int) * ((b.den : Int) * (b'.den : Int)) ≤
            a'.num * (a.den : Int) * ((b.den : Int) * (b'.den : Int)) :=
    Int.mul_le_mul_of_nonneg_right h1 (Int.mul_nonneg (Int.natCast_nonneg _) (Int.natCast_nonneg _))
  have p2 : b'.num * (b.den : Int) * ((a.den : Int) * (a'.den : Int)) ≤
            b.num * (b'.den : Int) * ((a.den : Int) * (a'.den : Int)) :=
    Int.mul_le_mul_of_nonneg_right h2 (Int.mul_nonneg (Int.natCast_nonneg _) (Int.natCast_nonneg _))
  have e1 : (a.num * (b.den : Int) - b.num * (a.den : Int)) * ((a'.den : Int) * (b'.den : Int)) =
      a.num * (a'.den : Int) * ((b.den : Int) * (b'.den : Int)) -
      b.num * (b'.den : Int) * ((a.den : Int) * (a'.den : Int)) := by
    rw [Int.sub_mul]; congr 1 <;> ac_rfl
  have e2 : (a'.num * (b'.den : Int) - b'.num * (a'.den : Int)) * ((a.den : Int) * (b.den : Int)) =
      a'.num * (a.den : Int) * ((b.den : Int) * (b'.den : Int)) -
      b'.num * (b.den : Int) * ((a.den : Int) * (a'.den : Int)) := by
    rw [Int.sub_mul]; congr 1 <;> ac_rfl
  omega

theorem QEq_add_raw {a b : Q} (ha : QPos a) (hb : QPos b) :
    QEq (a + b) ⟨a.num * (b.den : Int) + b.num * (a.den : Int), a.den * b.den⟩ :=
  QEq_norm _ (Nat.mul_pos ha hb)

theorem QEq_sub_raw {a b : Q} (ha : QPos a) (hb : QPos b) :
    QEq (a - b) ⟨a.num * (b.den : Int) - b.num * (a.den : Int), a.den * b.den⟩ :=
  QEq_norm _ (Nat.mul_pos ha hb)

theorem QEq_mul_raw {a b : Q} (ha : QPos a) (hb : QPos b) :
    QEq (a * b) ⟨a.num * b.num, a.den * b.den⟩ :=
  QEq_norm _ (Nat.mul_pos ha hb)

theorem QEq_div_raw {a b : Q} (ha : QPos a) (hbn : 0 < b.num) :
    QEq (a / b) ⟨a.num * (b.den : Int), a.den * b.num.natAbs⟩ := by
  have hs : b.num.sign = 1 := Int.sign_eq_one_of_pos hbn
  have h1 : QEq (a / b) ⟨a.num * (b.den : Int) * b.num.sign, a.den * b.num.natAbs⟩ :=
    QEq_norm _ (Nat.mul_pos ha (by omega))
  simpa [hs, Int.mul_one] using h1

theorem QEq_add_congr {a a' b b' : Q} (ha : QPos a) (ha' : QPos a') (hb : QPos b) (hb' : QPos b')
    (h1 : QEq a a') (h2 : QEq b b') : QEq (a + b) (a' + b') := by
  have l1 := QLe_add ha ha' hb hb' (QLe_of_QEq h1) (QLe_of_QEq h2)
  have l2 := QLe_add ha' ha hb' hb (QLe_of_QEq (QEq_symm h1)) (QLe_of_QEq (QEq_symm h2))
  omega

theorem QEq_sub_congr {a a' b b' : Q} (ha : QPos a) (ha' : QPos a') (hb : QPos b) (hb' : QPos b')
    (h1 : QEq a a') (h2 : QEq b b') : QEq (a - b) (a' - b') := by
  have l1 := QLe_sub ha ha' hb hb' (QLe_of_QEq h1) (QLe_of_QEq (QEq_symm h2))
  have l2 := QLe_sub ha' ha hb' hb (QLe_of_QEq (QEq_symm h1)) (QLe_of_QEq h2)
  omega

theorem QEq_mul_congr_nn {a a' b b' : Q} (ha : QNonneg a) (ha' : QNonneg a') (hb : QNonneg b) (hb' : QNonneg b')
    (h1 : QEq a a') (h2 : QEq b b') : QEq (a * b) (a' * b') := by
  have l1 := QLe_mul_nonneg ha ha' hb hb' (QLe_of_QEq h1) (QLe_of_QEq h2)
  have l2 := QLe_mul_nonneg ha' ha hb' hb (QLe_of_QEq (QEq_symm h1)) (QLe_of_QEq (QEq_symm h2))
  omega

theorem QEq_div_congr_nn {a a' b b' : Q} (ha : QNonneg a) (ha' : QNonneg a')
    (hbn : 0 < b.num) (hb'n : 0 < b'.num) (h1 : QEq a a') (h2 : QEq b b') : QEq (a / b) (a' / b') := by
  have l1 := QLe_div_anti ha ha' hbn hb'n (QLe_of_QEq h1) (QLe_of_QEq (QEq_symm h2))
  have l2 := QLe_div_anti ha' ha hb'n hbn (QLe_of_QEq (QEq_symm h1)) (QLe_of_QEq h2)
  omega

theorem QPos_num_of_raw_pos {a : Q} {n : Int} {d : Nat} (ha : QPos a) (hn : 0 < n) (hd : 0 < d)
    (he : QEq a ⟨n, d⟩) : 0 < a.num := by
  change a.num * (d : Int) = n * (a.den : Int) at he
  have hr : 0 < n * (a.den : Int) := Int.mul_pos hn (by omega)
  by_cases h : a.num ≤ 0
  · have : a.num * (d : Int) ≤ 0 := Int.mul_nonpos_of_nonpos_of_nonneg h (by omega)
    omega
  · omega

theorem QPos_num_add {a b : Q} (ha : QNonneg a) (hb : QPos b) (hbn : 0 < b.num) : 0 < (a + b).num := by
  have hraw := QEq_add_raw ha.1 hb
  have h1 : 0 ≤ a.num * (b.den : Int) := Int.mul_nonneg ha.2 (Int.natCast_nonneg _)
  have h2 : 0 < b.num * (a.den : Int) := Int.mul_pos hbn (by omega)
  exact QPos_num_of_raw_pos (QPos_add ha.1 hb) (by omega) (Nat.mul_pos ha.1 hb) hraw

theorem QPos_num_add_left {a b : Q} (ha : QPos a) (han : 0 < a.num) (hb : QNonneg b) : 0 < (a + b).num := by
  have hraw := QEq_add_raw ha hb.1
  have h1 : 0 < a.num * (b.den : Int) := Int.mul_pos han (by omega)
  have h2 : 0 ≤ b.num * (a.den : Int) := Int.mul_nonneg hb.2 (Int.natCast_nonneg _)
  exact QPos_num_of_raw_pos (QPos_add ha hb.1) (by omega) (Nat.mul_pos ha hb.1) hraw

theorem QPos_num_mul {a b : Q} (ha : QPos a) (han : 0 < a.num) (hb : QPos b) (hbn : 0 < b.num) :
    0 < (a * b).num :=
  QPos_num_of_raw_pos (QPos_mul ha hb) (Int.mul_pos han hbn) (Nat.mul_pos ha hb) (QEq_mul_raw ha hb)

theorem QPos_num_div {a b : Q} (ha : QPos a) (han : 0 < a.num) (hb : QPos b) (hbn : 0 < b.num) :
    0 < (a / b).num :=
  QPos_num_of_raw_pos (QPos_div ha hbn) (Int.mul_pos han (by omega)) (Nat.mul_pos ha (by omega)) (QEq_div_raw ha hbn)

theorem QLe_add_nonneg_right {a b : Q} (ha : QPos a) (hb : QNonneg b) : QLe a (a + b) := by
  apply QLe_norm_right (Nat.mul_pos ha hb.1)
  show a.num * ((a.den * b.den : Nat) : Int) ≤ (a.num * (b.den : Int) + b.num * (a.den : Int)) * (a.den : Int)
  simp only [Int.natCast_mul]
  have h1 : 0 ≤ b.num * (a.den : Int) * (a.den : Int) :=
    Int.mul_nonneg (Int.mul_nonneg hb.2 (Int.natCast_nonneg _)) (Int.natCast_nonneg _)
  have e1 : (a.num * (b.den : Int) + b.num * (a.den : Int)) * (a.den : Int) =
      a.num * ((a.den : Int) * (b.den : Int)) + b.num * (a.den : Int) * (a.den : Int) := by
    rw [Int.add_mul]; congr 1; ac_rfl
  omega

theorem QLe_add_nonneg_left {a b : Q} (ha : QNonneg a) (hb : QPos b) : QLe b (a + b) := by
  apply QLe_norm_right (Nat.mul_pos ha.1 hb)
  show b.num * ((a.den * b.den : Nat) : Int) ≤ (a.num * (b.den : Int) + b.num * (a.den : Int)) * (b.den : Int)
  simp only [Int.natCast_mul]
  have h1 : 0 ≤ a.num * (b.den : Int) * (b.den : Int) :=
    Int.mul_nonneg (Int.mul_nonneg ha.2 (Int.natCast_nonneg _)) (Int.natCast_nonneg _)
  have e1 : (a.num * (b.den : Int) + b.num * (a.den : Int)) * (b.den : Int) =
      a.num * (b.den : Int) * (b.den : Int) + b.num * ((a.den : Int) * (b.den : Int)) := by
    rw [Int.add_mul]; congr 1; ac_rfl
  omega

theorem QLe_max_mono {a a' b b' : Q} (ha' : QPos a') (hb' : QPos b') (h1 : QLe a a') (h2 : QLe b b') :
    QLe (Q.max a b) (Q.max a' b') :=
  QMax_le (QLe_trans ha' h1 (QLe_max_left a' b')) (QLe_trans hb' h2 (QLe_max_right a' b'))

theorem QLe_min_mono {a a' b b' : Q} (ha : QPos a) (hb : QPos b) (h1 : QLe a a') (h2 : QLe b b') :
    QLe (Q.min a b) (Q.min a' b') :=
  QLe_min (QLe_trans ha (QMin_le_left a b) h1) (QLe_trans hb (QMin_le_right a b) h2)

theorem QLe_add_sub_quarter {a b : Q} (ha : QPos a) (hb : QPos b) :
    QLe (Q.max a b + Q.frac 3 4 * Q.min a b) (b + a - Q.frac 1 4 * Q.min a b) := by
  have h34 : Q.frac 3 4 = ⟨3, 4⟩ := rfl
  have h14 : Q.frac 1 4 = ⟨1, 4⟩ := rfl
  rw [h34, h14]
  have haux : ∀ (x y : Q), QPos x → QPos y →
      QLe (y + ⟨3, 4⟩ * x) (y + x - ⟨1, 4⟩ * x) := by
    intro x y hx hy
    have hL1 : QEq (y + ⟨3, 4⟩ * x) (y + ⟨3 * x.num, 4 * x.den⟩) :=
      QEq_add_congr hy hy (QPos_mul (by decide) hx) (Nat.mul_pos (by decide) hx) rfl (QEq_mul_raw (by decide) hx)
    have hL2 := QEq_add_raw hy (show QPos ⟨3 * x.num, 4 * x.den⟩ from Nat.mul_pos (by decide) hx)
    have hL := QEq_trans (QPos_add hy (Nat.mul_pos (by decide) hx)) hL1 hL2
    have hR1 : QEq (y + x - ⟨1, 4⟩ * x) (⟨y.num * (x.den : Int) + x.num * (y.den : Int), y.den * x.den⟩ - ⟨1 * x.num, 4 * x.den⟩) :=
      QEq_sub_congr (QPos_add hy hx) (Nat.mul_pos hy hx) (QPos_mul (by decide) hx) (Nat.mul_pos (by decide) hx)
        (QEq_add_raw hy hx) (QEq_mul_raw (by decide) hx)
    have hR2 := QEq_sub_raw (show QPos ⟨y.num * (x.den : Int) + x.num * (y.den : Int), y.den * x.den⟩ from Nat.mul_pos hy hx)
      (show QPos ⟨1 * x.num, 4 * x.den⟩ from Nat.mul_pos (by decide) hx)
    have hR := QEq_trans (QPos_sub (Nat.mul_pos hy hx) (Nat.mul_pos (by decide) hx)) hR1 hR2
    have hmid : QLe ⟨y.num * ((4 * x.den : Nat) : Int) + 3 * x.num * (y.den : Int), y.den * (4 * x.den)⟩
        ⟨(y.num * (x.den : Int) + x.num * (y.den : Int)) * ((4 * x.den : Nat) : Int) -
         1 * x.num * ((y.den * x.den : Nat) : Int), (y.den * x.den) * (4 * x.den)⟩ := by
      show (y.num * ((4 * x.den : Nat) : Int) + 3 * x.num * (y.den : Int)) * (((y.den * x.den) * (4 * x.den) : Nat) : Int) ≤
           ((y.num * (x.den : Int) + x.num * (y.den : Int)) * ((4 * x.den : Nat) : Int) -
            1 * x.num * ((y.den * x.den : Nat) : Int)) * ((y.den * (4 * x.den) : Nat) : Int)
      simp only [Int.natCast_mul, Int.one_mul]
      have hlin : ∀ (A B C : Int), (A * 4 + 3 * B) * C = ((A + B) * 4 - B) * C := by
        intro A B C
        have : A * 4 + 3 * B = (A + B) * 4 - B := by rw [Int.add_mul]; omega
        rw [this]
      have eL : (y.num * ((4 : Nat) * (x.den : Int)) + 3 * x.num * (y.den : Int)) * ((y.den : Int) * (x.den : Int) * ((4 : Nat) * (x.den : Int))) =
          ((y.num * (x.den : Int)) * 4 + 3 * (x.num * (y.den : Int))) * ((y.den : Int) * (x.den : Int) * (4 * (x.den : Int))) := by
        show (y.num * (4 * (x.den : Int)) + 3 * x.num * (y.den : Int)) * ((y.den : Int) * (x.den : Int) * (4 * (x.den : Int))) = _
        congr 1; congr 1 <;> ac_rfl
      have eR : ((y.num * (x.den : Int) + x.num * (y.den : Int)) * ((4 : Nat) * (x.den : Int)) - x.num * ((y.den : Int) * (x.den : Int))) * ((y.den : Int) * ((4 : Nat) * (x.den : Int))) =
          (((y.num * (x.den : Int)) + (x.num * (y.den : Int))) * 4 - (x.num * (y.den : Int))) * ((y.den : Int) * (x.den : Int) * (4 * (x.den : Int))) := by
        show ((y.num * (x.den : Int) + x.num * (y.den : Int)) * (4 * (x.den : Int)) - x.num * ((y.den : Int) * (x.den : Int))) * ((y.den : Int) * (4 * (x.den : Int))) = _
        rw [Int.sub_mul, Int.sub_mul]; congr 1 <;> ac_rfl
      rw [eL, eR, hlin]
      exact Int.le_refl _
    exact QLe_trans (Nat.mul_pos (Nat.mul_pos hy hx) (Nat.mul_pos (Nat.zero_lt_succ 3) hx))
      (QLe_trans (Nat.mul_pos hy (Nat.mul_pos (Nat.zero_lt_succ 3) hx)) (QLe_of_QEq hL) hmid)
      (QLe_of_QEq (QEq_symm hR))
  unfold Q.max Q.min
  split
  · exact haux a b ha hb
  · have hcomm : QEq (a + b) (b + a) := by
      have h1 := QEq_add_raw ha hb
      have h2 := QEq_add_raw hb ha
      have h3 : QEq ⟨a.num * (b.den : Int) + b.num * (a.den : Int), a.den * b.den⟩
          ⟨b.num * (a.den : Int) + a.num * (b.den : Int), b.den * a.den⟩ := by
        show (a.num * (b.den : Int) + b.num * (a.den : Int)) * ((b.den * a.den : Nat) : Int) =
             (b.num * (a.den : Int) + a.num * (b.den : Int)) * ((a.den * b.den : Nat) : Int)
        rw [Int.add_comm (a.num * (b.den : Int)), Nat.mul_comm b.den a.den]
      exact QEq_trans (Nat.mul_pos hb ha) (QEq_trans (Nat.mul_pos ha hb) h1 h3) (QEq_symm h2)
    have hp14 : QPos (⟨1, 4⟩ : Q) := Nat.zero_lt_succ 3
    have hsub := QEq_sub_congr (QPos_add ha hb) (QPos_add hb ha) (QPos_mul hp14 hb) (QPos_mul hp14 hb) hcomm rfl
    exact QLe_trans (QPos_sub (QPos_add ha hb) (QPos_mul hp14 hb)) (haux b a hb ha) (QLe_of_QEq hsub)

theorem QLe_add_sub_of_le {b c d : Q} (hb : QPos b) (hc : QPos c) (hd : QPos d) (hdb : QLe d b) :
    QLe c (b + c - d) := by
  have h1 : QEq (b + c - d) (⟨b.num * (c.den : Int) + c.num * (b.den : Int), b.den * c.den⟩ - d) :=
    QEq_sub_congr (QPos_add hb hc) (Nat.mul_pos hb hc) hd hd (QEq_add_raw hb hc) rfl
  have h2 := QEq_sub_raw (show QPos ⟨b.num * (c.den : Int) + c.num * (b.den : Int), b.den * c.den⟩ from Nat.mul_pos hb hc) hd
  have hR := QEq_trans (QPos_sub (Nat.mul_pos hb hc) hd) h1 h2
  have hle : QLe c ⟨(b.num * (c.den : Int) + c.num * (b.den : Int)) * (d.den : Int) - d.num * ((b.den * c.den : Nat) : Int),
      (b.den * c.den) * d.den⟩ := by
    show c.num * (((b.den * c.den) * d.den : Nat) : Int) ≤
         ((b.num * (c.den : Int) + c.num * (b.den : Int)) * (d.den : Int) - d.num * ((b.den * c.den : Nat) : Int)) * (c.den : Int)
    simp only [Int.natCast_mul]
    have hm := Int.mul_le_mul_of_nonneg_right hdb (Int.mul_nonneg (Int.natCast_nonneg c.den) (Int.natCast_nonneg c.den))
    have eR : ((b.num * (c.den : Int) + c.num * (b.den : Int)) * (d.den : Int) - d.num * ((b.den : Int) * (c.den : Int))) * (c.den : Int) =
        c.num * ((b.den : Int) * (c.den : Int) * (d.den : Int)) +
        (b.num * (d.den : Int) * ((c.den : Int) * (c.den : Int)) - d.num * (b.den : Int) * ((c.den : Int) * (c.den : Int))) := by
      have p1 : b.num * (c.den : Int) * (d.den : Int) * (c.den : Int) = b.num * (d.den : Int) * ((c.den : Int) * (c.den : Int)) := by ac_rfl
      have p2 : c.num * (b.den : Int) * (d.den : Int) * (c.den : Int) = c.num * ((b.den : Int) * (c.den : Int) * (d.den : Int)) := by ac_rfl
      have p3 : d.num * ((b.den : Int) * (c.den : Int)) * (c.den : Int) = d.num * (b.den : Int) * ((c.den : Int) * (c.den : Int)) := by ac_rfl
      rw [Int.sub_mul, Int.add_mul, Int.add_mul, p1, p2, p3]; omega
    omega
  exact QLe_trans (Nat.mul_pos (Nat.mul_pos hb hc) hd) hle (QLe_of_QEq (QEq_symm hR))

theorem QLe_sub_quarter_right {a b c : Q} (ha : QNonneg a) (hb : QNonneg b) (hc : QPos c) (hle : QLe a b) :
    QLe c (b + c - Q.frac 1 4 * a) := by
  have h14 : Q.frac 1 4 = ⟨1, 4⟩ := rfl
  rw [h14]
  have h1 : QLe (⟨1, 4⟩ * a) b := by
    have hm := QLe_mul_nonneg (by decide : QNonneg ⟨1, 4⟩) (QNonneg_nat 1) ha hb (by decide) hle
    have h1b : QEq (Q.nat 1 * b) b := by
      have hq := QEq_mul_raw (QPos_nat 1) hb.1
      simpa [Q.nat, Int.one_mul, Nat.one_mul] using hq
    exact QLe_trans (QPos_mul (QPos_nat 1) hb.1) hm (QLe_of_QEq h1b)
  exact QLe_add_sub_of_le hb.1 hc (QPos_mul (by decide) ha.1) h1

theorem QLe_nat_mul_mono {n : Nat} {a b : Q} (ha : QPos a) (hb : QPos b) (h : QLe a b) :
    QLe (Q.nat n * a) (Q.nat n * b) := by
  apply QLe_norm_left (Nat.mul_pos (QPos_nat n) ha)
  apply QLe_norm_right (Nat.mul_pos (QPos_nat n) hb)
  show (n : Int) * a.num * ((1 * b.den : Nat) : Int) ≤ (n : Int) * b.num * ((1 * a.den : Nat) : Int)
  simp only [Nat.one_mul]
  have := Int.mul_le_mul_of_nonneg_left h (Int.natCast_nonneg n)
  have e1 : (n : Int) * a.num * (b.den : Int) = (n : Int) * (a.num * (b.den : Int)) := by ac_rfl
  have e2 : (n : Int) * b.num * (a.den : Int) = (n : Int) * (b.num * (a.den : Int)) := by ac_rfl
  omega

theorem QEq_nat_mul_add_left (n m : Nat) {c : Q} (hc : QPos c) :
    QEq (Q.nat (n + m) * c) (Q.nat n * c + Q.nat m * c) := by
  have hL : QEq (Q.nat (n + m) * c) ⟨((n + m : Nat) : Int) * c.num, c.den⟩ := by
    simpa [Q.nat, Nat.one_mul] using QEq_mul_raw (QPos_nat (n + m)) hc
  have h1n : QEq (Q.nat n * c) ⟨(n : Int) * c.num, c.den⟩ := by
    simpa [Q.nat, Nat.one_mul] using QEq_mul_raw (QPos_nat n) hc
  have h1m : QEq (Q.nat m * c) ⟨(m : Int) * c.num, c.den⟩ := by
    simpa [Q.nat, Nat.one_mul] using QEq_mul_raw (QPos_nat m) hc
  have hR1 := QEq_add_congr (QPos_mul (QPos_nat n) hc) (show QPos ⟨(n : Int) * c.num, c.den⟩ from hc)
    (QPos_mul (QPos_nat m) hc) (show QPos ⟨(m : Int) * c.num, c.den⟩ from hc) h1n h1m
  have hR2 := QEq_add_raw (show QPos ⟨(n : Int) * c.num, c.den⟩ from hc) (show QPos ⟨(m : Int) * c.num, c.den⟩ from hc)
  have hR3 : QEq ⟨(n : Int) * c.num * (c.den : Int) + (m : Int) * c.num * (c.den : Int), c.den * c.den⟩
      ⟨((n + m : Nat) : Int) * c.num, c.den⟩ := by
    show ((n : Int) * c.num * (c.den : Int) + (m : Int) * c.num * (c.den : Int)) * (c.den : Int) =
         ((n + m : Nat) : Int) * c.num * ((c.den * c.den : Nat) : Int)
    rw [Int.natCast_add, Int.natCast_mul, Int.add_mul, Int.add_mul, Int.add_mul]
    congr 1 <;> ac_rfl
  have hR := QEq_trans (Nat.mul_pos hc hc) (QEq_trans (QPos_add (show QPos ⟨(n : Int) * c.num, c.den⟩ from hc)
    (show QPos ⟨(m : Int) * c.num, c.den⟩ from hc)) hR1 hR2) hR3
  exact QEq_trans (show QPos ⟨((n + m : Nat) : Int) * c.num, c.den⟩ from hc) hL (QEq_symm hR)

theorem QLe_nat_mul_add_split {n m : Nat} {a b c : Q} (ha : QPos a) (hb : QPos b) (hc : QPos c)
    (h1 : QLe c a) (h2 : QLe c b) :
    QLe (Q.nat (n + m) * c) (Q.nat n * a + Q.nat m * b) := by
  have hsum := QLe_add (QPos_mul (QPos_nat n) hc) (QPos_mul (QPos_nat n) ha)
    (QPos_mul (QPos_nat m) hc) (QPos_mul (QPos_nat m) hb) (QLe_nat_mul_mono hc ha h1) (QLe_nat_mul_mono hc hb h2)
  exact QLe_trans (QPos_add (QPos_mul (QPos_nat n) hc) (QPos_mul (QPos_nat m) hc))
    (QLe_of_QEq (QEq_nat_mul_add_left n m hc)) hsum

theorem QEq_nat_mul_frac {C n : Nat} (hC : 0 < C) : QEq (Q.nat C * Q.frac n C) (Q.nat n) := by
  have h1 := QEq_mul_congr_nn (QNonneg_nat C) (QNonneg_nat C) (QNonneg_frac n C hC) ⟨hC, Int.natCast_nonneg n⟩
    rfl (QEq_frac n C hC)
  have h2 := QEq_mul_raw (QPos_nat C) (show QPos ⟨n, C⟩ from hC)
  have h3 : QEq ⟨(C : Int) * (n : Int), 1 * C⟩ (Q.nat n) := by
    show ((C : Int) * (n : Int)) * 1 = (n : Int) * ((1 * C : Nat) : Int)
    rw [Nat.one_mul, Int.mul_one, Int.mul_comm]
  exact QEq_trans (Nat.mul_pos (Nat.zero_lt_succ 0) hC) (QEq_trans (QPos_mul (QPos_nat C) (show QPos ⟨n, C⟩ from hC)) h1 h2) h3

theorem QLe_nat_mul_frac_div_frac {S B welem bwN bwD : Nat} (hB : 0 < B) (hbwN : 0 < bwN) (hbwD : 0 < bwD) :
    QLe (Q.nat ((S * welem * bwD) / bwN)) (Q.nat (S * B) * (Q.frac welem B / Q.frac bwN bwD)) := by
  have hbw_pos := QPos_frac bwN bwD hbwD
  have hbw_num : 0 < (Q.frac bwN bwD).num := QEq_num_pos hbw_pos hbwN hbwD (QEq_frac bwN bwD hbwD)
  have hbwN_i : (0 : Int) < (⟨(bwN : Int), bwD⟩ : Q).num := by show (0 : Int) < (bwN : Int); omega
  have hdiv1 := QEq_div_congr_nn (QNonneg_frac welem B hB) ⟨hB, Int.natCast_nonneg welem⟩ hbw_num hbwN_i
    (QEq_frac welem B hB) (QEq_frac bwN bwD hbwD)
  have hdiv2 := QEq_div_raw (a := ⟨welem, B⟩) (b := ⟨bwN, bwD⟩) hB hbwN_i
  have hdiv := QEq_trans (QPos_div (a := ⟨welem, B⟩) hB hbwN_i) hdiv1 hdiv2
  have hna : ((bwN : Int).natAbs) = bwN := Int.natAbs_natCast bwN
  have hba_pos : 0 < B * (bwN : Int).natAbs := Nat.mul_pos hB (by omega)
  have hmul1 := QEq_mul_congr_nn (QNonneg_nat (S * B)) (QNonneg_nat (S * B))
    (QNonneg_div (QNonneg_frac welem B hB) hbw_num) ⟨hba_pos, Int.mul_nonneg (Int.natCast_nonneg _) (Int.natCast_nonneg _)⟩
    rfl hdiv
  have hmul2 := QEq_mul_raw (QPos_nat (S * B)) (show QPos ⟨(welem : Int) * (bwD : Int), B * (bwN : Int).natAbs⟩ from hba_pos)
  have hmul3 : QEq ⟨((S * B : Nat) : Int) * ((welem : Int) * (bwD : Int)), 1 * (B * (bwN : Int).natAbs)⟩
      ⟨((S * welem * bwD : Nat) : Int), bwN⟩ := by
    show ((S * B : Nat) : Int) * ((welem : Int) * (bwD : Int)) * (bwN : Int) =
         ((S * welem * bwD : Nat) : Int) * ((1 * (B * (bwN : Int).natAbs) : Nat) : Int)
    rw [hna, Nat.one_mul]; simp only [Int.natCast_mul]; ac_rfl
  have hq := QEq_trans (Nat.mul_pos (Nat.zero_lt_succ 0) hba_pos)
    (QEq_trans (QPos_mul (QPos_nat (S * B)) (show QPos ⟨(welem : Int) * (bwD : Int), B * (bwN : Int).natAbs⟩ from hba_pos)) hmul1 hmul2) hmul3
  have hdiv_le : QLe (Q.nat ((S * welem * bwD) / bwN)) ⟨((S * welem * bwD : Nat) : Int), bwN⟩ := by
    show (((S * welem * bwD) / bwN : Nat) : Int) * (bwN : Int) ≤ ((S * welem * bwD : Nat) : Int) * 1
    rw [Int.mul_one, ← Int.natCast_mul]
    exact Int.ofNat_le.2 (Nat.div_mul_le_self _ _)
  exact QLe_trans (b := ⟨((S * welem * bwD : Nat) : Int), bwN⟩) hbwN hdiv_le (QLe_of_QEq (QEq_symm hq))

theorem QEq_nat_mul_add_right (C : Nat) {x y : Q} (hx : QPos x) (hy : QPos y) :
    QEq (Q.nat C * x + Q.nat C * y) (Q.nat C * (x + y)) := by
  have h1x : 0 < 1 * x.den := Nat.mul_pos (Nat.zero_lt_succ 0) hx
  have h1y : 0 < 1 * y.den := Nat.mul_pos (Nat.zero_lt_succ 0) hy
  have hL1 := QEq_add_congr (QPos_mul (QPos_nat C) hx) (show QPos ⟨(C : Int) * x.num, 1 * x.den⟩ from h1x)
    (QPos_mul (QPos_nat C) hy) (show QPos ⟨(C : Int) * y.num, 1 * y.den⟩ from h1y) (QEq_mul_raw (QPos_nat C) hx) (QEq_mul_raw (QPos_nat C) hy)
  have hL2 := QEq_add_raw (show QPos ⟨(C : Int) * x.num, 1 * x.den⟩ from h1x)
    (show QPos ⟨(C : Int) * y.num, 1 * y.den⟩ from h1y)
  have hR1 : QEq (Q.nat C * (x + y)) (Q.nat C * ⟨x.num * (y.den : Int) + y.num * (x.den : Int), x.den * y.den⟩) := by
    have h1 := QEq_mul_raw (QPos_nat C) (QPos_add hx hy)
    have h2 := QEq_add_raw hx hy
    have h3 := QEq_mul_raw (QPos_nat C) (show QPos ⟨x.num * (y.den : Int) + y.num * (x.den : Int), x.den * y.den⟩ from Nat.mul_pos hx hy)
    have hmid : QEq ⟨(C : Int) * (x + y).num, 1 * (x + y).den⟩
        ⟨(C : Int) * (x.num * (y.den : Int) + y.num * (x.den : Int)), 1 * (x.den * y.den)⟩ := by
      show (C : Int) * (x + y).num * ((1 * (x.den * y.den) : Nat) : Int) =
           (C : Int) * (x.num * (y.den : Int) + y.num * (x.den : Int)) * ((1 * (x + y).den : Nat) : Int)
      simp only [Nat.one_mul]
      have h2' : (x + y).num * ((x.den * y.den : Nat) : Int) = (x.num * (y.den : Int) + y.num * (x.den : Int)) * ((x + y).den : Int) := h2
      calc
        (C : Int) * (x + y).num * ((x.den * y.den : Nat) : Int)
            = (C : Int) * ((x + y).num * ((x.den * y.den : Nat) : Int)) := by ac_rfl
        _ = (C : Int) * ((x.num * (y.den : Int) + y.num * (x.den : Int)) * ((x + y).den : Int)) := by rw [h2']
        _ = (C : Int) * (x.num * (y.den : Int) + y.num * (x.den : Int)) * ((x + y).den : Int) := by ac_rfl
    exact QEq_trans (Nat.mul_pos (Nat.zero_lt_succ 0) (Nat.mul_pos hx hy))
      (QEq_trans (Nat.mul_pos (Nat.zero_lt_succ 0) (QPos_add hx hy)) h1 hmid) (QEq_symm h3)
  have hR2 := QEq_mul_raw (QPos_nat C) (show QPos ⟨x.num * (y.den : Int) + y.num * (x.den : Int), x.den * y.den⟩ from Nat.mul_pos hx hy)
  have hmid : QEq ⟨(C : Int) * x.num * ((1 * y.den : Nat) : Int) + (C : Int) * y.num * ((1 * x.den : Nat) : Int), (1 * x.den) * (1 * y.den)⟩
      ⟨(C : Int) * (x.num * (y.den : Int) + y.num * (x.den : Int)), 1 * (x.den * y.den)⟩ := by
    show ((C : Int) * x.num * ((1 * y.den : Nat) : Int) + (C : Int) * y.num * ((1 * x.den : Nat) : Int)) * ((1 * (x.den * y.den) : Nat) : Int) =
         (C : Int) * (x.num * (y.den : Int) + y.num * (x.den : Int)) * (((1 * x.den) * (1 * y.den) : Nat) : Int)
    simp only [Nat.one_mul]
    congr 1
    rw [Int.mul_add]; congr 1 <;> ac_rfl
  exact QEq_trans (Nat.mul_pos (Nat.zero_lt_succ 0) (Nat.mul_pos hx hy))
    (QEq_trans (Nat.mul_pos h1x h1y)
      (QEq_trans (QPos_add (show QPos ⟨(C : Int) * x.num, 1 * x.den⟩ from h1x)
        (show QPos ⟨(C : Int) * y.num, 1 * y.den⟩ from h1y)) hL1 hL2) hmid)
    (QEq_symm (QEq_trans (QPos_mul (QPos_nat C) (show QPos ⟨x.num * (y.den : Int) + y.num * (x.den : Int), x.den * y.den⟩ from Nat.mul_pos hx hy)) hR1 hR2))

theorem QLe_nat_mul_max_three_quarter {C F_lb W_lb : Nat} {flc w_lb : Q}
    (hflc : QPos flc) (hw : QPos w_lb)
    (hF : QLe (Q.nat F_lb) (Q.nat C * flc)) (hW : QLe (Q.nat W_lb) (Q.nat C * w_lb)) :
    QLe (Q.nat (max F_lb W_lb + (3 * min F_lb W_lb) / 4))
        (Q.nat C * (Q.max flc w_lb + Q.frac 3 4 * Q.min flc w_lb)) := by
  have hp34 : QPos (Q.frac 3 4) := by decide
  have hnn34 : QNonneg (⟨3, 4⟩ : Q) := by decide
  have hmul_max : QLe (Q.nat (max F_lb W_lb)) (Q.nat C * Q.max flc w_lb) := by
    by_cases h : F_lb ≤ W_lb
    · rw [Nat.max_eq_right h]
      exact QLe_trans (QPos_mul (QPos_nat C) hw) hW (QLe_nat_mul_mono hw (QPos_max hflc hw) (QLe_max_right flc w_lb))
    · rw [Nat.max_eq_left (by omega)]
      exact QLe_trans (QPos_mul (QPos_nat C) hflc) hF (QLe_nat_mul_mono hflc (QPos_max hflc hw) (QLe_max_left flc w_lb))
  have hmul_min : QLe (Q.nat (min F_lb W_lb)) (Q.nat C * Q.min flc w_lb) := by
    unfold Q.min; split
    · exact QLe_trans (QPos_nat F_lb) (by show ((min F_lb W_lb : Nat) : Int) * 1 ≤ (F_lb : Int) * 1; omega) hF
    · exact QLe_trans (QPos_nat W_lb) (by show ((min F_lb W_lb : Nat) : Int) * 1 ≤ (W_lb : Int) * 1; omega) hW
  have h34_min : QLe (Q.nat ((3 * min F_lb W_lb) / 4)) (Q.nat C * (Q.frac 3 4 * Q.min flc w_lb)) := by
    have h34 : Q.frac 3 4 = ⟨3, 4⟩ := rfl
    rw [h34]
    have hdiv : QLe (Q.nat ((3 * min F_lb W_lb) / 4)) (⟨3, 4⟩ * Q.nat (min F_lb W_lb)) := by
      have hq := QEq_mul_raw (a := ⟨3, 4⟩) (b := Q.nat (min F_lb W_lb)) hnn34.1 (QPos_nat _)
      have hle : QLe (Q.nat ((3 * min F_lb W_lb) / 4)) ⟨3 * ((min F_lb W_lb : Nat) : Int), 4 * 1⟩ := by
        show (((3 * min F_lb W_lb) / 4 : Nat) : Int) * ((4 * 1 : Nat) : Int) ≤ (3 * ((min F_lb W_lb : Nat) : Int)) * 1
        omega
      exact QLe_trans (b := ⟨3 * ((min F_lb W_lb : Nat) : Int), 4 * 1⟩) (Nat.zero_lt_succ 3) hle (QLe_of_QEq (QEq_symm hq))
    have hqm_pos := QPos_min hflc hw
    have hqm_nn : QNonneg (Q.nat C * Q.min flc w_lb) := by
      refine ⟨QPos_mul (QPos_nat C) hqm_pos, ?_⟩
      change ((min F_lb W_lb : Nat) : Int) * ((Q.nat C * Q.min flc w_lb).den : Int) ≤ (Q.nat C * Q.min flc w_lb).num * 1 at hmul_min
      have : (0 : Int) ≤ ((min F_lb W_lb : Nat) : Int) * ((Q.nat C * Q.min flc w_lb).den : Int) :=
        Int.mul_nonneg (Int.natCast_nonneg _) (Int.natCast_nonneg _)
      omega
    have hmul34 := QLe_mul_nonneg hnn34 hnn34 (QNonneg_nat _) hqm_nn (QLe_refl _) hmul_min
    have h1m : 0 < 1 * (Q.min flc w_lb).den := Nat.mul_pos (Nat.zero_lt_succ 0) hqm_pos
    have h4m : 0 < 4 * (Q.min flc w_lb).den := Nat.mul_pos (Nat.zero_lt_succ 3) hqm_pos
    have hassoc : QEq (⟨3, 4⟩ * (Q.nat C * Q.min flc w_lb)) (Q.nat C * (⟨3, 4⟩ * Q.min flc w_lb)) := by
      have hraw_nn : 0 ≤ (C : Int) * (Q.min flc w_lb).num := by
        have hq := QEq_mul_raw (QPos_nat C) hqm_pos
        have h1 : (Q.nat C * Q.min flc w_lb).num * ((1 * (Q.min flc w_lb).den : Nat) : Int) =
            ((C : Int) * (Q.min flc w_lb).num) * ((Q.nat C * Q.min flc w_lb).den : Int) := hq
        have h2 : 0 ≤ (Q.nat C * Q.min flc w_lb).num * ((1 * (Q.min flc w_lb).den : Nat) : Int) :=
          Int.mul_nonneg hqm_nn.2 (Int.natCast_nonneg _)
        have h3 : (0 : Int) < ((Q.nat C * Q.min flc w_lb).den : Int) := by have := hqm_nn.1; omega
        by_cases hneg : (C : Int) * (Q.min flc w_lb).num < 0
        · have := Int.mul_neg_of_neg_of_pos hneg h3; omega
        · omega
      have hL1 := QEq_mul_congr_nn hnn34 hnn34 hqm_nn ⟨h1m, hraw_nn⟩ rfl (QEq_mul_raw (QPos_nat C) hqm_pos)
      have hL2 := QEq_mul_raw (a := ⟨3, 4⟩) (b := ⟨(C : Int) * (Q.min flc w_lb).num, 1 * (Q.min flc w_lb).den⟩) hnn34.1 h1m
      have hR1 : QEq (Q.nat C * (⟨3, 4⟩ * Q.min flc w_lb)) ⟨(C : Int) * (3 * (Q.min flc w_lb).num), 1 * (4 * (Q.min flc w_lb).den)⟩ := by
        have r1 := QEq_mul_raw (QPos_nat C) (QPos_mul hnn34.1 hqm_pos)
        have r2 := QEq_mul_raw (a := ⟨3, 4⟩) hnn34.1 hqm_pos
        have hmid : QEq ⟨(C : Int) * (⟨3, 4⟩ * Q.min flc w_lb).num, 1 * (⟨3, 4⟩ * Q.min flc w_lb).den⟩
            ⟨(C : Int) * (3 * (Q.min flc w_lb).num), 1 * (4 * (Q.min flc w_lb).den)⟩ := by
          show (C : Int) * (⟨3, 4⟩ * Q.min flc w_lb).num * ((1 * (4 * (Q.min flc w_lb).den) : Nat) : Int) =
               (C : Int) * (3 * (Q.min flc w_lb).num) * ((1 * (⟨3, 4⟩ * Q.min flc w_lb).den : Nat) : Int)
          simp only [Nat.one_mul]
          have r2' : (⟨3, 4⟩ * Q.min flc w_lb).num * ((4 * (Q.min flc w_lb).den : Nat) : Int) =
              3 * (Q.min flc w_lb).num * ((⟨3, 4⟩ * Q.min flc w_lb).den : Int) := r2
          calc
            (C : Int) * (⟨3, 4⟩ * Q.min flc w_lb).num * ((4 * (Q.min flc w_lb).den : Nat) : Int)
                = (C : Int) * ((⟨3, 4⟩ * Q.min flc w_lb).num * ((4 * (Q.min flc w_lb).den : Nat) : Int)) := by ac_rfl
            _ = (C : Int) * (3 * (Q.min flc w_lb).num * ((⟨3, 4⟩ * Q.min flc w_lb).den : Int)) := by rw [r2']
            _ = (C : Int) * (3 * (Q.min flc w_lb).num) * ((⟨3, 4⟩ * Q.min flc w_lb).den : Int) := by ac_rfl
        exact QEq_trans (Nat.mul_pos (Nat.zero_lt_succ 0) (QPos_mul hnn34.1 hqm_pos)) r1 hmid
      have hmid : QEq ⟨3 * ((C : Int) * (Q.min flc w_lb).num), 4 * (1 * (Q.min flc w_lb).den)⟩
          ⟨(C : Int) * (3 * (Q.min flc w_lb).num), 1 * (4 * (Q.min flc w_lb).den)⟩ := by
        show (3 * ((C : Int) * (Q.min flc w_lb).num)) * ((1 * (4 * (Q.min flc w_lb).den) : Nat) : Int) =
             ((C : Int) * (3 * (Q.min flc w_lb).num)) * ((4 * (1 * (Q.min flc w_lb).den) : Nat) : Int)
        simp only [Nat.one_mul]; ac_rfl
      exact QEq_trans (Nat.mul_pos (Nat.zero_lt_succ 0) h4m)
        (QEq_trans (Nat.mul_pos (Nat.zero_lt_succ 3) h1m)
          (QEq_trans (QPos_mul hnn34.1 (show QPos ⟨(C : Int) * (Q.min flc w_lb).num, 1 * (Q.min flc w_lb).den⟩ from h1m)) hL1 hL2) hmid)
        (QEq_symm hR1)
    exact QLe_trans (QPos_mul hnn34.1 (QPos_mul (QPos_nat C) hqm_pos))
      (QLe_trans (QPos_mul hnn34.1 (QPos_nat _)) hdiv hmul34) (QLe_of_QEq hassoc)
  have hsum := QLe_add (QPos_nat _) (QPos_mul (QPos_nat C) (QPos_max hflc hw))
    (QPos_nat _) (QPos_mul (QPos_nat C) (QPos_mul hp34 (QPos_min hflc hw))) hmul_max h34_min
  have hnat_add : QEq (Q.nat (max F_lb W_lb + (3 * min F_lb W_lb) / 4))
      (Q.nat (max F_lb W_lb) + Q.nat ((3 * min F_lb W_lb) / 4)) := by
    have hq := QEq_add_raw (QPos_nat (max F_lb W_lb)) (QPos_nat ((3 * min F_lb W_lb) / 4))
    exact QEq_symm (by simpa [Q.nat, Int.mul_one, Nat.mul_one, Int.natCast_add] using hq)
  have hdist := QEq_nat_mul_add_right C (QPos_max hflc hw) (QPos_mul hp34 (QPos_min hflc hw))
  exact QLe_trans (QPos_add (QPos_mul (QPos_nat C) (QPos_max hflc hw))
      (QPos_mul (QPos_nat C) (QPos_mul hp34 (QPos_min hflc hw))))
    (QLe_trans (QPos_add (QPos_nat _) (QPos_nat _)) (QLe_of_QEq hnat_add) hsum) (QLe_of_QEq hdist)

/-! ## 5. Sound Box Bounds for `convStrips`, `nWtBatch`, `convCal`, `layerLat`, `tLat`, `projRd` -/

theorem convStrips_mono {c1 c2 h w ky stride hout : Nat} (hc : c1 ≤ c2) (hh : 0 < hout) :
    (convStrips c1 h w ky stride hout).1 ≤ (convStrips c2 h w ky stride hout).1 := by
  unfold convStrips
  split
  · split
    · exact Nat.le_refl 1
    · exact ceilDiv_pos hout _ hh (by omega)
  · rename_i hgt
    have hgt2 : ¬ c2 * h * w ≤ convDatBuf := by
      have : c1 * h * w ≤ c2 * h * w := Nat.mul_le_mul_right _ (Nat.mul_le_mul_right _ hc)
      omega
    simp only [hgt2, ↓reduceIte]
    have hdiv : convDatBuf / max 1 (c2 * w) ≤ convDatBuf / max 1 (c1 * w) := by
      apply Nat.div_le_div_left _ (by omega)
      have : c1 * w ≤ c2 * w := Nat.mul_le_mul_right _ hc
      omega
    have hrf : max ky (convDatBuf / max 1 (c2 * w)) ≤ max ky (convDatBuf / max 1 (c1 * w)) := by omega
    have hoh : max 1 ((max ky (convDatBuf / max 1 (c2 * w)) - ky) / max 1 stride + 1) ≤
        max 1 ((max ky (convDatBuf / max 1 (c1 * w)) - ky) / max 1 stride + 1) := by
      have hd := Nat.div_le_div_right (c := max 1 stride) (show max ky (convDatBuf / max 1 (c2 * w)) - ky ≤
        max ky (convDatBuf / max 1 (c1 * w)) - ky by omega)
      omega
    exact ceilDiv_anti_right (by omega) hoh

theorem nWtBatch_pos (convFc alt : Bool) (ky kx cinPad coutPad tout buf wb : Nat) (hbuf : 0 < buf) (ht : 0 < tout) :
    1 ≤ nWtBatch convFc alt ky kx cinPad coutPad tout buf wb := by
  unfold nWtBatch
  simp only
  split
  · rename_i hc
    simp only [Bool.and_eq_true, decide_eq_true_eq] at hc
    have hwt_pos : 0 < ceilDiv (ky * kx * coutPad * cinPad * wb) 8 := by omega
    have hcout_pos : 0 < coutPad := by
      by_cases h0 : coutPad = 0
      · subst h0; simp [ceilDiv] at hwt_pos
      · omega
    have hgr_pos : 0 < ceilDiv coutPad tout := ceilDiv_pos coutPad tout hcout_pos ht
    have hg0_pos : 1 ≤ max 1 ((buf - 1) * 8 / max 8 (ky * kx * cinPad * tout * wb)) := Nat.le_max_left _ _
    have hg_pos : 0 < (if alt then dropLone (ceilDiv coutPad tout) (max 1 ((buf - 1) * 8 / max 8 (ky * kx * cinPad * tout * wb)))
        else max 1 ((buf - 1) * 8 / max 8 (ky * kx * cinPad * tout * wb))) := by
      split
      · have := dropLone_pos (ceilDiv coutPad tout) _ hg0_pos; omega
      · omega
    exact ceilDiv_pos _ _ hgr_pos hg_pos
  · split <;> omega

/-- Sound box lower bound on `nWtBatch` capturing `bufHi` weight-batching sensitivity. -/
def boxNWtBatch (convFc : Bool) (ky kx cin cout wb : Nat) (b : EngBox) : Nat :=
  let cinPadLo := padLo cin b.tinLo b.tinHi
  let coutPadLo := padLo cout b.tLo b.tHi
  let wtTotalLo := ceilDiv (ky * kx * coutPadLo * cinPadLo * wb) 8
  if convFc && decide (b.bufHi ≤ wtTotalLo) then
    let perCog8Lo := ky * kx * cinPadLo * b.tLo * wb
    let groupsLo := ceilDiv cout b.tHi
    let g0Hi := max 1 ((b.bufHi - 1) * 8 / max 8 perCog8Lo)
    let b1 := ceilDiv groupsLo g0Hi
    let b2 := if 2 ≤ b.bufHi then min groupsLo (ceilDiv wtTotalLo (b.bufHi - 1)) else 1
    max 1 (max b1 b2)
  else
    max 1 (ceilDiv wtTotalLo b.bufHi)

theorem boxNWtBatch_le (convFc alt : Bool) (ky kx cin cout wb : Nat) (b : EngBox) (hb : EngBoxValid b)
    (t tin buf : Nat) (r : Rd) (hin : InEngBox b t tin buf r) :
    boxNWtBatch convFc ky kx cin cout wb b ≤
      nWtBatch convFc alt ky kx (ceilDiv cin tin * tin) (ceilDiv cout t * t) t buf wb := by
  obtain ⟨ht0, _, hti0, _, hbf0, _, _, _⟩ := hb
  obtain ⟨ht1, ht2, hti1, hti2, hbf1, hbf2, _, _⟩ := hin
  let cinPad := ceilDiv cin tin * tin
  let coutPad := ceilDiv cout t * t
  let cinPadLo := padLo cin b.tinLo b.tinHi
  let coutPadLo := padLo cout b.tLo b.tHi
  have hcp : cinPadLo ≤ cinPad := padLo_le hti0 hti1 hti2
  have hop : coutPadLo ≤ coutPad := padLo_le ht0 ht1 ht2
  let wtTotalLo := ceilDiv (ky * kx * coutPadLo * cinPadLo * wb) 8
  let wtTotal := ceilDiv (ky * kx * coutPad * cinPad * wb) 8
  have hwt : wtTotalLo ≤ wtTotal := by
    apply ceilDiv_mono_left
    exact Nat.mul_le_mul_right wb (Nat.mul_le_mul (Nat.mul_le_mul_left (ky * kx) hop) hcp)
  have hpos := nWtBatch_pos convFc alt ky kx cinPad coutPad t buf wb (by omega) (by omega)
  unfold boxNWtBatch
  simp only
  by_cases hcf : convFc && decide (b.bufHi ≤ wtTotalLo) = true
  · simp only [show (convFc && decide (b.bufHi ≤ ceilDiv (ky * kx * padLo cout b.tLo b.tHi * padLo cin b.tinLo b.tinHi * wb) 8)) = true from hcf, ↓reduceIte]
    simp only [Bool.and_eq_true, decide_eq_true_eq] at hcf
    obtain ⟨hcf1, hbuf_le⟩ := hcf
    have hwt_ge : wtTotal ≥ buf := by omega
    unfold nWtBatch
    simp only [hcf1, Bool.true_and, show decide (ceilDiv (ky * kx * (ceilDiv cout t * t) * (ceilDiv cin tin * tin) * wb) 8 ≥ buf) = true from decide_eq_true hwt_ge, ↓reduceIte]
    have hgr_eq : ceilDiv coutPad t = ceilDiv cout t := ceilDiv_mul_cancel (ceilDiv cout t) t (by omega)
    rw [show ceilDiv (ceilDiv cout t * t) t = ceilDiv cout t from hgr_eq]
    let groups := ceilDiv cout t
    let perCog8 := ky * kx * cinPad * t * wb
    let g0 := max 1 ((buf - 1) * 8 / max 8 perCog8)
    let g := if alt then dropLone groups g0 else g0
    have hg0_pos : 1 ≤ g0 := Nat.le_max_left _ _
    have hg_le : g ≤ g0 := by
      dsimp only [g]; split
      · exact dropLone_le groups g0
      · exact Nat.le_refl _
    have hg_pos : 1 ≤ g := by
      dsimp only [g]; split
      · exact dropLone_pos groups g0 hg0_pos
      · exact hg0_pos
    have hgr_lo : ceilDiv cout b.tHi ≤ groups := ceilDiv_anti_right (by omega) ht2
    have hgr_pos : 0 < groups := by
      have hwt_pos : 0 < wtTotal := by omega
      have hcout_pos : 0 < coutPad := by
        by_cases h0 : coutPad = 0
        · simp [wtTotal, h0, ceilDiv] at hwt_pos
        · omega
      have : 0 < ceilDiv coutPad t := ceilDiv_pos coutPad t hcout_pos (by omega)
      rwa [hgr_eq] at this
    have hb1 : ceilDiv (ceilDiv cout b.tHi) (max 1 ((b.bufHi - 1) * 8 / max 8 (ky * kx * cinPadLo * b.tLo * wb))) ≤
        ceilDiv groups g := by
      have hpc : ky * kx * cinPadLo * b.tLo * wb ≤ perCog8 :=
        Nat.mul_le_mul_right wb (Nat.mul_le_mul (Nat.mul_le_mul_left (ky * kx) hcp) ht1)
      have hg0_le : g0 ≤ max 1 ((b.bufHi - 1) * 8 / max 8 (ky * kx * cinPadLo * b.tLo * wb)) := by
        have hnum : (buf - 1) * 8 ≤ (b.bufHi - 1) * 8 := by omega
        have hden : max 8 (ky * kx * cinPadLo * b.tLo * wb) ≤ max 8 perCog8 := by omega
        have hd1 : (buf - 1) * 8 / max 8 perCog8 ≤ (b.bufHi - 1) * 8 / max 8 perCog8 := Nat.div_le_div_right hnum
        have hd2 : (b.bufHi - 1) * 8 / max 8 perCog8 ≤ (b.bufHi - 1) * 8 / max 8 (ky * kx * cinPadLo * b.tLo * wb) :=
          Nat.div_le_div_left hden (by omega)
        omega
      exact Nat.le_trans (ceilDiv_mono_left hgr_lo) (ceilDiv_anti_right hg_pos (Nat.le_trans hg_le hg0_le))
    have hb2 : (if 2 ≤ b.bufHi then min (ceilDiv cout b.tHi) (ceilDiv wtTotalLo (b.bufHi - 1)) else 1) ≤
        ceilDiv groups g := by
      split
      · rename_i hbuf2
        by_cases hdiv0 : (buf - 1) * 8 / max 8 perCog8 = 0
        · have hg0_1 : g0 = 1 := by simp [g0, hdiv0]
          have hg_1 : g = 1 := by omega
          rw [hg_1, ceilDiv_one]
          exact Nat.le_trans (Nat.min_le_left _ _) hgr_lo
        · have hg0_eq : g0 = (buf - 1) * 8 / max 8 perCog8 := Nat.max_eq_right (Nat.pos_of_ne_zero hdiv0)
          have hmul1 : g0 * max 8 perCog8 ≤ (buf - 1) * 8 := by
            rw [hg0_eq]; exact Nat.div_mul_le_self _ _
          have hmul2 : g * perCog8 ≤ (buf - 1) * 8 :=
            Nat.le_trans (Nat.mul_le_mul_right _ hg_le)
              (Nat.le_trans (Nat.mul_le_mul_left _ (Nat.le_max_right _ _)) hmul1)
          have hcov : groups ≤ ceilDiv groups g * g := le_ceilDiv_mul groups g hg_pos
          have hwt_prod : ky * kx * coutPad * cinPad * wb = groups * perCog8 := by
            dsimp only [coutPad, groups, perCog8]; ac_rfl
          have hwt_ub : ky * kx * coutPad * cinPad * wb ≤ (ceilDiv groups g * (buf - 1)) * 8 := by
            rw [hwt_prod]
            calc
              groups * perCog8 ≤ (ceilDiv groups g * g) * perCog8 := Nat.mul_le_mul_right _ hcov
              _ = ceilDiv groups g * (g * perCog8) := by ac_rfl
              _ ≤ ceilDiv groups g * ((buf - 1) * 8) := Nat.mul_le_mul_left _ hmul2
              _ = (ceilDiv groups g * (buf - 1)) * 8 := by ac_rfl
          have hwt_le : wtTotal ≤ ceilDiv groups g * (buf - 1) := ceilDiv_le_of_le_mul (by decide) hwt_ub
          have hwt_le2 : wtTotalLo ≤ ceilDiv groups g * (b.bufHi - 1) :=
            Nat.le_trans hwt (Nat.le_trans hwt_le (Nat.mul_le_mul_left _ (by omega)))
          exact Nat.le_trans (Nat.min_le_right _ _) (ceilDiv_le_of_le_mul (by omega) hwt_le2)
      · exact ceilDiv_pos groups g hgr_pos hg_pos
    exact Nat.max_le.2 ⟨ceilDiv_pos groups g hgr_pos hg_pos, Nat.max_le.2 ⟨hb1, hb2⟩⟩
  · simp only [show (convFc && decide (b.bufHi ≤ ceilDiv (ky * kx * padLo cout b.tLo b.tHi * padLo cin b.tinLo b.tinHi * wb) 8)) = false from Bool.eq_false_iff.2 hcf,
      Bool.false_eq_true, ↓reduceIte]
    by_cases hlt : wtTotalLo < b.bufHi
    · have hc1 : ceilDiv wtTotalLo b.bufHi ≤ 1 := ceilDiv_le_of_le_mul (by omega) (by omega)
      exact Nat.le_trans (by omega : max 1 (ceilDiv wtTotalLo b.bufHi) ≤ 1) hpos
    · have hcf0 : convFc = false := by
        cases convFc
        · rfl
        · simp only [Bool.true_and, decide_eq_true_eq] at hcf; omega
      unfold nWtBatch
      simp only [hcf0, Bool.false_and, Bool.false_eq_true, ↓reduceIte]
      split
      · rename_i h0
        have hwt0 : wtTotalLo = 0 := Nat.le_zero.1 (h0 ▸ hwt)
        simp [show ceilDiv (ky * kx * padLo cout b.tLo b.tHi * padLo cin b.tinLo b.tinHi * wb) 8 = 0 from hwt0,
          ceilDiv_zero_left b.bufHi (by omega)]
      · have hcd : ceilDiv wtTotalLo b.bufHi ≤ ceilDiv wtTotal buf :=
          Nat.le_trans (ceilDiv_mono_left hwt) (ceilDiv_anti_right (by omega) hbf2)
        exact Nat.max_le.2 ⟨Nat.le_max_left _ _, Nat.le_trans hcd (Nat.le_max_right _ _)⟩

/-- Core pure-Nat `convCal` lower bound theorem. -/
theorem convCal_lb_le (tout tin ddw ddwHi : Nat) (datReuse hasRes : Bool)
    (F F_lb S S_lb B B_lb rows welem welem_lb cinPad coutPad coutPadLo hout wout w : Nat)
    (ws : Option (Q × Q)) (bwN bwD : Nat)
    (hddw : 0 < ddw) (hddwHi : ddw ≤ ddwHi)
    (hS : 0 < S) (hB : 1 ≤ B)
    (hF : F_lb ≤ F) (hS_le : S_lb ≤ S) (hB_le : B_lb ≤ B) (hw_le : welem_lb ≤ welem) (ho_le : coutPadLo ≤ coutPad)
    (hbwN : 0 < bwN) (hbwD : 0 < bwD)
    (hbw1 : let s := Q.frac ddw 256
            let bw := match (generalizing := false) ws with | none => Q.frac 43 2 * s | some (a, _) => Q.frac 43 2 * s * a
            QPos bw ∧ 0 < bw.num ∧ QLe bw (Q.frac bwN bwD))
    (hbw2 : let s := Q.frac ddw 256
            let bwr := match (generalizing := false) ws with | none => (if 64 ≤ tin then 26 else 34) * s | some (_, b) => (if 64 ≤ tin then 26 else 34) * s * b
            QPos bwr ∧ 0 < bwr.num ∧ QLe bwr (Q.frac bwN bwD)) :
    let W_lb := (S_lb * welem_lb * bwD) / bwN
    let O_lb := (coutPadLo * hout * wout * (if hasRes then 2 else 1) * 256) / (27 * ddwHi)
    max (max F_lb W_lb + (3 * min F_lb W_lb) / 4) O_lb + 1500 * S_lb * B_lb ≤
      convCal tout tin ddw datReuse hasRes F S B rows welem cinPad coutPad hout wout w ws := by
  intro W_lb O_lb
  unfold convCal
  simp only
  let s : Q := Q.frac ddw 256
  let C := S * B
  let nr := S * (if datReuse then 1 else B)
  let flc : Q := Q.frac F C
  let wtc : Q := Q.frac welem B
  let seg := rows * (cinPad / max 1 tin) * (if datReuse then 1 else B)
  let g := max 1 (ceilDiv (ceilDiv coutPad tout) B)
  let outBytes := coutPad * hout * wout * (if hasRes then 2 else 1)
  let outc : Q := Q.frac outBytes C
  let actc : Q := Q.frac (cinPad * w * rows) S
  let bw : Q := match (generalizing := false) ws with | none => Q.frac 43 2 * s | some (a, _) => Q.frac 43 2 * s * a
  let bwa : Q := 18 * s
  let bwo : Q := 27 * s
  let bwr : Q := match (generalizing := false) ws with | none => (if 64 ≤ tin then 26 else 34) * s | some (_, b) => (if 64 ≤ tin then 26 else 34) * s * b
  let segWait := Q.max 0 (30 - Q.frac 13 10 * Q.nat w)
  let wn := wtc / bw
  let fa := flc + Q.max 0 (actc / bwa - flc / Q.nat g)
  let nrCall := wn + Q.max fa ((actc + outc) / bwo) - Q.frac 1 4 * Q.min flc wn
  let wr := wtc / bwr
  let rCall := Q.max (Q.max flc wr) (outc / bwo) + Q.frac 3 4 * Q.min flc wr
  have hC : 0 < C := Nat.mul_pos hS hB
  have hnr_le : nr ≤ C := by
    dsimp only [nr, C]; split
    · exact Nat.mul_le_mul_left S hB
    · exact Nat.le_refl _
  have hnr_sum : nr + (C - nr) = C := by omega
  have hs_pos : QPos s := QPos_frac ddw 256 (by decide)
  have hs_num : 0 < s.num := QEq_num_pos hs_pos hddw (by decide) (QEq_frac ddw 256 (by decide))
  have hs_nn : QNonneg s := ⟨hs_pos, by omega⟩
  have hflc_nn : QNonneg flc := QNonneg_frac F C hC
  have hwtc_nn : QNonneg wtc := QNonneg_frac welem B hB
  have houtc_nn : QNonneg outc := QNonneg_frac outBytes C hC
  have hactc_nn : QNonneg actc := QNonneg_frac _ S hS
  have hbwa_num : 0 < bwa.num := QPos_num_mul (by decide) (by decide) hs_pos hs_num
  have hbwo_num : 0 < bwo.num := QPos_num_mul (by decide) (by decide) hs_pos hs_num
  have hbwMax_pos : QPos (Q.frac bwN bwD) := QPos_frac bwN bwD hbwD
  have hbwMax_num : 0 < (Q.frac bwN bwD).num := QEq_num_pos hbwMax_pos hbwN hbwD (QEq_frac bwN bwD hbwD)
  have hbwoMax_pos : QPos (Q.frac (27 * ddwHi) 256) := QPos_frac (27 * ddwHi) 256 (by decide)
  have hbwoMax_num : 0 < (Q.frac (27 * ddwHi) 256).num :=
    QEq_num_pos hbwoMax_pos (by omega) (by decide) (QEq_frac (27 * ddwHi) 256 (by decide))
  have hbwo_le : QLe bwo (Q.frac (27 * ddwHi) 256) := by
    have h256p : QPos ⟨(ddw : Int), 256⟩ := Nat.zero_lt_succ 255
    have h1 := QEq_mul_congr_nn (by decide : QNonneg 27) (by decide) hs_nn ⟨h256p, Int.natCast_nonneg ddw⟩
      rfl (QEq_frac ddw 256 (by decide))
    have h2 := QEq_mul_raw (a := 27) (b := ⟨(ddw : Int), 256⟩) (by decide) h256p
    have h3 : QLe ⟨27 * (ddw : Int), 1 * 256⟩ (Q.frac (27 * ddwHi) 256) := by
      apply QLe_frac_right (by decide)
      show (27 * (ddw : Int)) * 256 ≤ ((27 * ddwHi : Nat) : Int) * ((1 * 256 : Nat) : Int)
      rw [Nat.one_mul, Int.natCast_mul]; omega
    exact QLe_trans (b := ⟨27 * (ddw : Int), 1 * 256⟩) (Nat.zero_lt_succ 255)
      (QLe_of_QEq (QEq_trans (QPos_mul (by decide) h256p) h1 h2)) h3
  have hbw1' : QPos bw ∧ 0 < bw.num ∧ QLe bw (Q.frac bwN bwD) := by
    cases hws : ws with
    | none => simpa only [bw, s, hws] using hbw1
    | some p => rcases p with ⟨a, b⟩; simpa only [bw, s, hws] using hbw1
  have hbw2' : QPos bwr ∧ 0 < bwr.num ∧ QLe bwr (Q.frac bwN bwD) := by
    cases hws : ws with
    | none => simpa only [bwr, s, hws] using hbw2
    | some p => rcases p with ⟨a, b⟩; simpa only [bwr, s, hws] using hbw2
  let w_lb : Q := wtc / Q.frac bwN bwD
  let o_lb : Q := outc / Q.frac (27 * ddwHi) 256
  let callLB : Q := Q.max (Q.max flc w_lb + Q.frac 3 4 * Q.min flc w_lb) o_lb
  have hwlb_nn : QNonneg w_lb := QNonneg_div hwtc_nn hbwMax_num
  have holb_nn : QNonneg o_lb := QNonneg_div houtc_nn hbwoMax_num
  have hwn_nn : QNonneg wn := QNonneg_div hwtc_nn hbw1'.2.1
  have hwr_nn : QNonneg wr := QNonneg_div hwtc_nn hbw2'.2.1
  have hwlb_wn : QLe w_lb wn := QLe_div_anti hwtc_nn hwtc_nn hbwMax_num hbw1'.2.1 (QLe_refl _) hbw1'.2.2
  have hwlb_wr : QLe w_lb wr := QLe_div_anti hwtc_nn hwtc_nn hbwMax_num hbw2'.2.1 (QLe_refl _) hbw2'.2.2
  have holb_o : QLe o_lb (outc / bwo) := QLe_div_anti houtc_nn houtc_nn hbwoMax_num hbwo_num (QLe_refl _) hbwo_le
  have hp34 : QPos (Q.frac 3 4) := by decide
  have hcallLB_pos : QPos callLB := QPos_max (QPos_add (QPos_max hflc_nn.1 hwlb_nn.1) (QPos_mul hp34 (QPos_min hflc_nn.1 hwlb_nn.1))) holb_nn.1
  have hg_num : 0 < (Q.nat g).num := by show (0 : Int) < (g : Int); dsimp only [g]; omega
  have hfa_pos : QPos fa := QPos_add hflc_nn.1 (QPos_max (by decide) (QPos_sub (QPos_div hactc_nn.1 hbwa_num) (QPos_div hflc_nn.1 hg_num)))
  have hfa_ge : QLe flc fa := by
    have hnn0 : QNonneg (Q.max 0 (actc / bwa - flc / Q.nat g)) :=
      ⟨QPos_max (by decide) (QPos_sub (QPos_div hactc_nn.1 hbwa_num) (QPos_div hflc_nn.1 hg_num)), by
        have h0 := QLe_max_left 0 (actc / bwa - flc / Q.nat g)
        change 0 * _ ≤ _ * 1 at h0; omega⟩
    exact QLe_add_nonneg_right hflc_nn.1 hnn0
  have hao_pos : QPos ((actc + outc) / bwo) := QPos_div (QPos_add hactc_nn.1 houtc_nn.1) hbwo_num
  have hnr_pos : QPos nrCall := QPos_sub (QPos_add hwn_nn.1 (QPos_max hfa_pos hao_pos)) (QPos_mul (by decide) (QPos_min hflc_nn.1 hwn_nn.1))
  have hr_pos : QPos rCall := QPos_add (QPos_max (QPos_max hflc_nn.1 hwr_nn.1) (QPos_div houtc_nn.1 hbwo_num))
    (QPos_mul (by decide) (QPos_min hflc_nn.1 hwr_nn.1))
  have hle_nr : QLe callLB nrCall := by
    apply QMax_le
    · have h1 : QLe (Q.max flc w_lb + Q.frac 3 4 * Q.min flc w_lb) (Q.max flc wn + Q.frac 3 4 * Q.min flc wn) :=
        QLe_add (QPos_max hflc_nn.1 hwlb_nn.1) (QPos_max hflc_nn.1 hwn_nn.1)
          (QPos_mul (by decide) (QPos_min hflc_nn.1 hwlb_nn.1)) (QPos_mul (by decide) (QPos_min hflc_nn.1 hwn_nn.1))
          (QLe_max_mono hflc_nn.1 hwn_nn.1 (QLe_refl _) hwlb_wn)
          (QLe_mul_nonneg (by decide) (by decide) (QNonneg_min hflc_nn hwlb_nn) (QNonneg_min hflc_nn hwn_nn)
            (QLe_refl _) (QLe_min_mono hflc_nn.1 hwlb_nn.1 (QLe_refl _) hwlb_wn))
      have h2 := QLe_add_sub_quarter hflc_nn.1 hwn_nn.1
      have h3 : QLe (wn + flc - Q.frac 1 4 * Q.min flc wn) nrCall :=
        QLe_sub (QPos_add hwn_nn.1 hflc_nn.1) (QPos_add hwn_nn.1 (QPos_max hfa_pos hao_pos))
          (QPos_mul (by decide) (QPos_min hflc_nn.1 hwn_nn.1)) (QPos_mul (by decide) (QPos_min hflc_nn.1 hwn_nn.1))
          (QLe_add hwn_nn.1 hwn_nn.1 hflc_nn.1 (QPos_max hfa_pos hao_pos) (QLe_refl _)
            (QLe_trans hfa_pos hfa_ge (QLe_max_left fa _)))
          (QLe_refl _)
      exact QLe_trans (QPos_sub (QPos_add hwn_nn.1 hflc_nn.1) (QPos_mul (by decide) (QPos_min hflc_nn.1 hwn_nn.1)))
        (QLe_trans (QPos_add (QPos_max hflc_nn.1 hwn_nn.1) (QPos_mul (by decide) (QPos_min hflc_nn.1 hwn_nn.1))) h1 h2) h3
    · have h1 : QLe (outc / bwo) ((actc + outc) / bwo) :=
        QLe_div_anti houtc_nn (QNonneg_add hactc_nn houtc_nn) hbwo_num hbwo_num (QLe_add_nonneg_left hactc_nn houtc_nn.1) (QLe_refl _)
      have h2 : QLe o_lb (Q.max fa ((actc + outc) / bwo)) :=
        QLe_trans hao_pos (QLe_trans (QPos_div houtc_nn.1 hbwo_num) holb_o h1) (QLe_max_right fa _)
      exact QLe_trans (QPos_max hfa_pos hao_pos) h2
        (QLe_sub_quarter_right (QNonneg_min hflc_nn hwn_nn) hwn_nn (QPos_max hfa_pos hao_pos) (QMin_le_right flc wn))
  have hle_r : QLe callLB rCall := by
    apply QMax_le
    · have h1 : QLe (Q.max flc w_lb) (Q.max (Q.max flc wr) (outc / bwo)) :=
        QLe_trans (QPos_max hflc_nn.1 hwr_nn.1) (QLe_max_mono hflc_nn.1 hwr_nn.1 (QLe_refl _) hwlb_wr) (QLe_max_left _ _)
      have h2 : QLe (Q.frac 3 4 * Q.min flc w_lb) (Q.frac 3 4 * Q.min flc wr) :=
        QLe_mul_nonneg (by decide) (by decide) (QNonneg_min hflc_nn hwlb_nn) (QNonneg_min hflc_nn hwr_nn)
          (QLe_refl _) (QLe_min_mono hflc_nn.1 hwlb_nn.1 (QLe_refl _) hwlb_wr)
      exact QLe_add (QPos_max hflc_nn.1 hwlb_nn.1) (QPos_max (QPos_max hflc_nn.1 hwr_nn.1) (QPos_div houtc_nn.1 hbwo_num))
        (QPos_mul (by decide) (QPos_min hflc_nn.1 hwlb_nn.1)) (QPos_mul (by decide) (QPos_min hflc_nn.1 hwr_nn.1)) h1 h2
    · exact QLe_trans (QPos_max (QPos_max hflc_nn.1 hwr_nn.1) (QPos_div houtc_nn.1 hbwo_num))
        (QLe_trans (QPos_div houtc_nn.1 hbwo_num) holb_o (QLe_max_right _ _))
        (QLe_add_nonneg_right (QPos_max (QPos_max hflc_nn.1 hwr_nn.1) (QPos_div houtc_nn.1 hbwo_num))
          (QNonneg_mul (by decide) (QNonneg_min hflc_nn hwr_nn)))
  have hcalls := QLe_nat_mul_add_split (n := nr) (m := C - nr) hnr_pos hr_pos hcallLB_pos hle_nr hle_r
  rw [hnr_sum] at hcalls
  have hCF : QLe (Q.nat F_lb) (Q.nat C * flc) :=
    QLe_trans (QPos_nat F) (by show (F_lb : Int) * 1 ≤ (F : Int) * 1; omega) (QLe_of_QEq (QEq_symm (QEq_nat_mul_frac hC)))
  have hCW : QLe (Q.nat W_lb) (Q.nat C * w_lb) := by
    have h1 : W_lb ≤ (S * welem * bwD) / bwN :=
      Nat.div_le_div_right (Nat.mul_le_mul_right bwD (Nat.mul_le_mul hS_le hw_le))
    exact QLe_trans (QPos_nat ((S * welem * bwD) / bwN))
      (by show (W_lb : Int) * 1 ≤ (((S * welem * bwD) / bwN : Nat) : Int) * 1; omega)
      (QLe_nat_mul_frac_div_frac hB hbwN hbwD)
  have hCO : QLe (Q.nat O_lb) (Q.nat C * o_lb) := by
    have h1 : O_lb ≤ (outBytes * 256) / (27 * ddwHi) :=
      Nat.div_le_div_right (Nat.mul_le_mul_right 256 (Nat.mul_le_mul_right _ (Nat.mul_le_mul_right _ (Nat.mul_le_mul_right _ ho_le))))
    have h2 := QLe_nat_mul_frac_div_frac (S := 1) (B := C) (welem := outBytes) (bwN := 27 * ddwHi) (bwD := 256) hC (by omega) (by decide)
    rw [Nat.one_mul, Nat.one_mul] at h2
    exact QLe_trans (QPos_nat ((outBytes * 256) / (27 * ddwHi)))
      (by show (O_lb : Int) * 1 ≤ (((outBytes * 256) / (27 * ddwHi) : Nat) : Int) * 1; omega) h2
  have hCcall : QLe (Q.nat (max (max F_lb W_lb + (3 * min F_lb W_lb) / 4) O_lb)) (Q.nat C * callLB) := by
    by_cases hm : max F_lb W_lb + (3 * min F_lb W_lb) / 4 ≤ O_lb
    · rw [Nat.max_eq_right hm]
      exact QLe_trans (QPos_mul (QPos_nat C) holb_nn.1) hCO (QLe_nat_mul_mono holb_nn.1 hcallLB_pos (QLe_max_right _ o_lb))
    · rw [Nat.max_eq_left (by omega)]
      have hp := QPos_add (QPos_max hflc_nn.1 hwlb_nn.1) (QPos_mul hp34 (QPos_min hflc_nn.1 hwlb_nn.1))
      exact QLe_trans (QPos_mul (QPos_nat C) hp) (QLe_nat_mul_max_three_quarter hflc_nn.1 hwlb_nn.1 hCF hCW)
        (QLe_nat_mul_mono hp hcallLB_pos (QLe_max_left _ o_lb))
  have hcalls_pos : QPos (Q.nat nr * nrCall + Q.nat (C - nr) * rCall) :=
    QPos_add (QPos_mul (QPos_nat nr) hnr_pos) (QPos_mul (QPos_nat (C - nr)) hr_pos)
  have hseg_nn : QNonneg (segWait * Q.nat seg) := by
    apply QNonneg_mul _ (QNonneg_nat seg)
    refine ⟨QPos_max (by decide) (QPos_sub (by decide) (QPos_mul (by decide) (QPos_nat w))), ?_⟩
    have h0 := QLe_max_left 0 (30 - Q.frac 13 10 * Q.nat w)
    change 0 * _ ≤ (Q.max 0 (30 - Q.frac 13 10 * Q.nat w)).num * 1 at h0
    rw [Int.zero_mul, Int.mul_one] at h0; exact h0
  have hstep1 := QLe_trans hcalls_pos (QLe_trans (QPos_mul (QPos_nat C) hcallLB_pos) hCcall hcalls)
    (QLe_add_nonneg_right hcalls_pos hseg_nn)
  have h1500 : QLe (Q.nat (1500 * S_lb * B_lb)) (1500 * Q.nat C) := by
    have hmul : 1500 * S_lb * B_lb ≤ 1500 * C := by
      have hsb : S_lb * B_lb ≤ S * B := Nat.mul_le_mul hS_le hB_le
      have h15 : 1500 * (S_lb * B_lb) ≤ 1500 * (S * B) := Nat.mul_le_mul_left 1500 hsb
      have e1 : 1500 * S_lb * B_lb = 1500 * (S_lb * B_lb) := by ac_rfl
      dsimp only [C]; rw [e1]; exact h15
    have hq : QEq (1500 * Q.nat C) (Q.nat (1500 * C)) := by
      have h1 := QEq_mul_raw (a := 1500) (by decide) (QPos_nat C)
      change (1500 * Q.nat C).num * ((1 * 1 : Nat) : Int) = (1500 * (C : Int)) * ((1500 * Q.nat C).den : Int) at h1
      show (1500 * Q.nat C).num * 1 = ((1500 * C : Nat) : Int) * ((1500 * Q.nat C).den : Int)
      simpa [Nat.mul_one, Int.natCast_mul] using h1
    exact QLe_trans (QPos_nat (1500 * C))
      (by show ((1500 * S_lb * B_lb : Nat) : Int) * 1 ≤ ((1500 * C : Nat) : Int) * 1; omega)
      (QLe_of_QEq (QEq_symm hq))
  let totQ : Q := Q.nat nr * nrCall + Q.nat (C - nr) * rCall + segWait * Q.nat seg + 1500 * Q.nat C
  have htot_pos : QPos totQ := QPos_add (QPos_add hcalls_pos hseg_nn.1) (QPos_mul (by decide) (QPos_nat C))
  have hsum_all : QLe (Q.nat (max (max F_lb W_lb + (3 * min F_lb W_lb) / 4) O_lb) + Q.nat (1500 * S_lb * B_lb)) totQ :=
    QLe_add (QPos_nat _) (QPos_add hcalls_pos hseg_nn.1)
      (QPos_nat _) (QPos_mul (by decide) (QPos_nat C)) hstep1 h1500
  have hnat_add : QEq (Q.nat (max (max F_lb W_lb + (3 * min F_lb W_lb) / 4) O_lb + 1500 * S_lb * B_lb))
      (Q.nat (max (max F_lb W_lb + (3 * min F_lb W_lb) / 4) O_lb) + Q.nat (1500 * S_lb * B_lb)) := by
    have h := QEq_add_raw (QPos_nat (max (max F_lb W_lb + (3 * min F_lb W_lb) / 4) O_lb)) (QPos_nat (1500 * S_lb * B_lb))
    exact QEq_symm (by simpa [Q.nat, Int.mul_one, Nat.mul_one, Int.natCast_add] using h)
  exact QFloor_ge_nat (a := totQ) htot_pos
    (QLe_trans (QPos_add (QPos_nat _) (QPos_nat _)) (QLe_of_QEq hnat_add) hsum_all)

/-! ### 5.1 CNN Layer Box Lower Bound (`boxCnnLat`) -/

def boxCnnLat (l0 : Layer) (b : EngBox) (ddwHi bwN bwD : Nat) : Nat :=
  let l := l0.dep
  let h := l.hE
  let w := l.wE
  let ky := l.kyE
  let kx := l.kxE
  let cin := l.cin
  let cout := if l.kind == .pool then l.cin else l.cout
  let hout := ceilDiv h l.stride
  let wout := ceilDiv w l.stride
  let cinPadLo := padLo cin b.tinLo b.tinHi
  let coutPadLo := padLo cout b.tLo b.tHi
  let conv := l.kind == .conv || l.kind == .convres
  let wb := if conv || l.isFc then l.wtBits else 8
  let B_lb := boxNWtBatch (conv || l.isFc) ky kx cin cout wb b
  let S_lb := if conv then (if hout = 0 then 0 else (convStrips cinPadLo h w ky l.stride hout).1)
              else max 1 (ceilDiv (cinPadLo * h * w) b.bufHi)
  let outPix := hout * wout
  let F_lb := if outPix ≤ 1 then coutPadLo * ceilDiv cin b.tinHi * ky * kx
              else outPix * (ceilDiv cout b.tHi * ceilDiv cin b.tinHi * ky * kx) + 7
  let compute_lb :=
    match l.kind with
    | .pool => poolCycles cin h w b.tHi
    | .dw =>
      let g_lb := ceilDiv cout b.tHi
      max (hout * wout * g_lb + 7)
          (((h * w + hout * wout) * coutPadLo + 9 * coutPadLo + 160 * g_lb) * 100 / 2233)
    | _ =>
      if S_lb = 0 then 0
      else
        let welem_lb := ky * kx * cinPadLo * coutPadLo * wb / 8
        let W_lb := (S_lb * welem_lb * bwD) / bwN
        let O_lb := (coutPadLo * hout * wout * (if l.kind == .convres then 2 else 1) * 256) / (27 * ddwHi)
        max (max F_lb W_lb + (3 * min F_lb W_lb) / 4) O_lb + 1500 * S_lb * B_lb
  let c_lb := max compute_lb (Nat.log2 b.tinLo + 9)
  if l0.pack > 1 then c_lb / l0.pack else c_lb

theorem boxCnnLat_le (l0 : Layer) (b : EngBox) (hb : EngBoxValid b)
    (t tin buf ddw ddwHi bwN bwD : Nat) (r : Rd) (dr : Bool) (ws : Option (Q × Q))
    (hin : InEngBox b t tin buf r) (hddw : 0 < ddw) (hddwHi : ddw ≤ ddwHi)
    (hbwN : 0 < bwN) (hbwD : 0 < bwD)
    (hbw1 : let s := Q.frac ddw 256
            let bw := match (generalizing := false) ws with | none => Q.frac 43 2 * s | some (a, _) => Q.frac 43 2 * s * a
            QPos bw ∧ 0 < bw.num ∧ QLe bw (Q.frac bwN bwD))
    (hbw2 : let s := Q.frac ddw 256
            let bwr := match (generalizing := false) ws with | none => (if 64 ≤ tin then 26 else 34) * s | some (_, b') => (if 64 ≤ tin then 26 else 34) * s * b'
            QPos bwr ∧ 0 < bwr.num ∧ QLe bwr (Q.frac bwN bwD)) :
    boxCnnLat l0 b ddwHi bwN bwD ≤ layerLat l0 t tin buf ddw dr ws := by
  have ⟨ht0, _, hti0, _, hbf0, _, _, _⟩ := hb
  have ⟨ht1, ht2, hti1, hti2, hbf1, hbf2, _, _⟩ := hin
  unfold boxCnnLat layerLat
  simp only
  let l := l0.dep
  let h := l.hE
  let w := l.wE
  let ky := l.kyE
  let kx := l.kxE
  let cin := l.cin
  let cout := if l.kind == .pool then l.cin else l.cout
  let hout := ceilDiv h l.stride
  let wout := ceilDiv w l.stride
  let cinPad := ceilDiv cin tin * tin
  let coutPad := ceilDiv cout t * t
  let cinPadLo := padLo cin b.tinLo b.tinHi
  let coutPadLo := padLo cout b.tLo b.tHi
  have hcp : cinPadLo ≤ cinPad := padLo_le hti0 hti1 hti2
  have hop : coutPadLo ≤ coutPad := padLo_le ht0 ht1 ht2
  have hlog : Nat.log2 b.tinLo + 9 ≤ Nat.log2 tin + 9 := Nat.add_le_add_right (log2_mono hti1) 9
  suffices hcomp : (match l.kind with
      | .pool => poolCycles cin h w b.tHi
      | .dw =>
        let g_lb := ceilDiv cout b.tHi
        max (hout * wout * g_lb + 7)
            (((h * w + hout * wout) * coutPadLo + 9 * coutPadLo + 160 * g_lb) * 100 / 2233)
      | _ =>
        let conv := l.kind == LKind.conv || l.kind == LKind.convres
        let wb := if conv || l.isFc then l.wtBits else 8
        let B_lb := boxNWtBatch (conv || l.isFc) ky kx cin cout wb b
        let S_lb := if conv then (if hout = 0 then 0 else (convStrips cinPadLo h w ky l.stride hout).1)
                    else max 1 (ceilDiv (cinPadLo * h * w) b.bufHi)
        let outPix := hout * wout
        let F_lb := if outPix ≤ 1 then coutPadLo * ceilDiv cin b.tinHi * ky * kx
                    else outPix * (ceilDiv cout b.tHi * ceilDiv cin b.tinHi * ky * kx) + 7
        if S_lb = 0 then 0
        else
          let welem_lb := ky * kx * cinPadLo * coutPadLo * wb / 8
          let W_lb := (S_lb * welem_lb * bwD) / bwN
          let O_lb := (coutPadLo * hout * wout * (if l.kind == LKind.convres then 2 else 1) * 256) / (27 * ddwHi)
          max (max F_lb W_lb + (3 * min F_lb W_lb) / 4) O_lb + 1500 * S_lb * B_lb) ≤
      (match l.kind with
      | .pool => poolCycles cin h w t
      | .dw => dwCycles h w hout wout coutPad t
      | _ =>
        let conv := l.kind == LKind.conv || l.kind == LKind.convres
        let wb := if conv || l.isFc then l.wtBits else 8
        let B := nWtBatch (conv || l.isFc) l.avoidLoneTail ky kx cinPad coutPad t buf wb
        let SR := if conv then convStrips cinPad h w ky l.stride hout
                  else (max 1 (ceilDiv (cinPad * h * w) buf), h)
        let outPix := hout * wout
        let nTiles := ceilDiv coutPad t * ceilDiv cinPad tin * ky * kx
        let F := if outPix ≤ 1 then nTiles * t else outPix * nTiles + 7
        convCal t tin ddw dr (l.kind == LKind.convres) F SR.1 B SR.2 (ky * kx * cinPad * coutPad * wb / 8)
          cinPad coutPad hout wout w ws) by
    have hmax : max _ (Nat.log2 b.tinLo + 9) ≤ max _ (Nat.log2 tin + 9) := Nat.max_le.2
      ⟨Nat.le_trans hcomp (Nat.le_max_left _ _), Nat.le_trans hlog (Nat.le_max_right _ _)⟩
    split
    · exact Nat.div_le_div_right hmax
    · exact hmax
  have hkind_other :
      (let conv := l.kind == LKind.conv || l.kind == LKind.convres
       let wb := if conv || l.isFc then l.wtBits else 8
       let B_lb := boxNWtBatch (conv || l.isFc) ky kx cin cout wb b
       let S_lb := if conv then (if hout = 0 then 0 else (convStrips cinPadLo h w ky l.stride hout).1)
                   else max 1 (ceilDiv (cinPadLo * h * w) b.bufHi)
       let outPix := hout * wout
       let F_lb := if outPix ≤ 1 then coutPadLo * ceilDiv cin b.tinHi * ky * kx
                   else outPix * (ceilDiv cout b.tHi * ceilDiv cin b.tinHi * ky * kx) + 7
       if S_lb = 0 then 0
       else
         let welem_lb := ky * kx * cinPadLo * coutPadLo * wb / 8
         let W_lb := (S_lb * welem_lb * bwD) / bwN
         let O_lb := (coutPadLo * hout * wout * (if l.kind == LKind.convres then 2 else 1) * 256) / (27 * ddwHi)
         max (max F_lb W_lb + (3 * min F_lb W_lb) / 4) O_lb + 1500 * S_lb * B_lb) ≤
      (let conv := l.kind == LKind.conv || l.kind == LKind.convres
       let wb := if conv || l.isFc then l.wtBits else 8
       let B := nWtBatch (conv || l.isFc) l.avoidLoneTail ky kx cinPad coutPad t buf wb
       let SR := if conv then convStrips cinPad h w ky l.stride hout
                 else (max 1 (ceilDiv (cinPad * h * w) buf), h)
       let outPix := hout * wout
       let nTiles := ceilDiv coutPad t * ceilDiv cinPad tin * ky * kx
       let F := if outPix ≤ 1 then nTiles * t else outPix * nTiles + 7
       convCal t tin ddw dr (l.kind == LKind.convres) F SR.1 B SR.2 (ky * kx * cinPad * coutPad * wb / 8)
         cinPad coutPad hout wout w ws) := by
    dsimp only
    let conv := (l.kind == LKind.conv || l.kind == LKind.convres)
    let wb := if conv || l.isFc then l.wtBits else 8
    let B_lb := boxNWtBatch (conv || l.isFc) ky kx cin cout wb b
    let B := nWtBatch (conv || l.isFc) l.avoidLoneTail ky kx cinPad coutPad t buf wb
    let S_lb := if conv then (if hout = 0 then 0 else (convStrips cinPadLo h w ky l.stride hout).1)
                else max 1 (ceilDiv (cinPadLo * h * w) b.bufHi)
    let SR := if conv then convStrips cinPad h w ky l.stride hout
              else (max 1 (ceilDiv (cinPad * h * w) buf), h)
    by_cases hS0 : S_lb = 0
    · change (if S_lb = 0 then 0 else _) ≤ _; rw [ite_eq_left hS0]; exact Nat.zero_le _
    · change (if S_lb = 0 then 0 else _) ≤ _
      rw [ite_eq_right hS0]
      have hB_le : B_lb ≤ B := boxNWtBatch_le (conv || l.isFc) l.avoidLoneTail ky kx cin cout wb b hb t tin buf r hin
      have hB_pos : 1 ≤ B := nWtBatch_pos (conv || l.isFc) l.avoidLoneTail ky kx cinPad coutPad t buf wb (by omega) (by omega)
      have hS_le : S_lb ≤ SR.1 := by
        dsimp only [S_lb, SR]
        cases hcv : conv
        · simp only [Bool.false_eq_true, ↓reduceIte]
          have h1 : ceilDiv (cinPadLo * h * w) b.bufHi ≤ ceilDiv (cinPad * h * w) buf :=
            Nat.le_trans (ceilDiv_mono_left (Nat.mul_le_mul_right w (Nat.mul_le_mul_right h hcp)))
              (ceilDiv_anti_right (by omega) hbf2)
          omega
        · simp only [↓reduceIte]
          split
          · exact Nat.zero_le _
          · rename_i hne; exact convStrips_mono hcp (by omega)
      have hS_pos : 0 < SR.1 := by omega
      have hF_le : (if hout * wout ≤ 1 then coutPadLo * ceilDiv cin b.tinHi * ky * kx
                    else hout * wout * (ceilDiv cout b.tHi * ceilDiv cin b.tinHi * ky * kx) + 7) ≤
                   (if hout * wout ≤ 1 then (ceilDiv coutPad t * ceilDiv cinPad tin * ky * kx) * t
                    else hout * wout * (ceilDiv coutPad t * ceilDiv cinPad tin * ky * kx) + 7) := by
        have hco : ceilDiv coutPad t = ceilDiv cout t := ceilDiv_mul_cancel _ _ (by omega)
        have hci : ceilDiv cinPad tin = ceilDiv cin tin := ceilDiv_mul_cancel _ _ (by omega)
        rw [hco, hci]
        have h1 : ceilDiv cout b.tHi ≤ ceilDiv cout t := ceilDiv_anti_right (by omega) ht2
        have h2 : ceilDiv cin b.tinHi ≤ ceilDiv cin tin := ceilDiv_anti_right (by omega) hti2
        split
        · have e : (ceilDiv cout t * ceilDiv cin tin * ky * kx) * t = coutPad * ceilDiv cin tin * ky * kx := by
            dsimp only [coutPad]; ac_rfl
          rw [e]
          exact Nat.mul_le_mul_right kx (Nat.mul_le_mul_right ky (Nat.mul_le_mul hop h2))
        · have hm := Nat.mul_le_mul_right kx (Nat.mul_le_mul_right ky (Nat.mul_le_mul h1 h2))
          have := Nat.mul_le_mul_left (hout * wout) hm
          omega
      have hwelem_le : ky * kx * cinPadLo * coutPadLo * wb / 8 ≤ ky * kx * cinPad * coutPad * wb / 8 :=
        Nat.div_le_div_right (Nat.mul_le_mul_right wb (Nat.mul_le_mul (Nat.mul_le_mul_left (ky * kx) hcp) hop))
      have hcal := convCal_lb_le t tin ddw ddwHi dr (l.kind == LKind.convres)
        (if hout * wout ≤ 1 then (ceilDiv coutPad t * ceilDiv cinPad tin * ky * kx) * t
         else hout * wout * (ceilDiv coutPad t * ceilDiv cinPad tin * ky * kx) + 7)
        (if hout * wout ≤ 1 then coutPadLo * ceilDiv cin b.tinHi * ky * kx
         else hout * wout * (ceilDiv cout b.tHi * ceilDiv cin b.tinHi * ky * kx) + 7)
        SR.1 S_lb B B_lb SR.2 (ky * kx * cinPad * coutPad * wb / 8) (ky * kx * cinPadLo * coutPadLo * wb / 8)
        cinPad coutPad coutPadLo hout wout w ws bwN bwD hddw hddwHi hS_pos hB_pos hF_le hS_le hB_le hwelem_le hop
        hbwN hbwD hbw1 hbw2
      exact hcal
  cases hk : l.kind with
  | pool =>
    unfold poolCycles
    have hcig : ceilDiv cin b.tHi ≤ ceilDiv cin t := ceilDiv_anti_right (by omega) ht2
    apply Nat.div_le_div_right
    apply Nat.mul_le_mul_right 198
    have h1 : ceilDiv cin b.tHi * h * w ≤ ceilDiv cin t * h * w :=
      Nat.mul_le_mul_right w (Nat.mul_le_mul_right h hcig)
    have h2 : ceilDiv cin b.tHi * ceilDiv h 2 * ceilDiv w 2 ≤ ceilDiv cin t * ceilDiv h 2 * ceilDiv w 2 :=
      Nat.mul_le_mul_right _ (Nat.mul_le_mul_right _ hcig)
    omega
  | dw =>
    unfold dwCycles
    have hg_eq : ceilDiv coutPad t = ceilDiv cout t := ceilDiv_mul_cancel (ceilDiv cout t) t (by omega)
    rw [show ceilDiv (ceilDiv cout t * t) t = ceilDiv cout t from hg_eq]
    have hg_le : ceilDiv cout b.tHi ≤ ceilDiv cout t := ceilDiv_anti_right (by omega) ht2
    apply Nat.max_le.2
    refine ⟨Nat.le_trans ?_ (Nat.le_max_left _ _), Nat.le_trans ?_ (Nat.le_max_right _ _)⟩
    · have := Nat.mul_le_mul_left (hout * wout) hg_le; omega
    · apply Nat.div_le_div_right
      apply Nat.mul_le_mul_right 100
      have hterm1 : (h * w + hout * wout) * coutPadLo ≤ (h * w + hout * wout) * (ceilDiv cout t * t) :=
        Nat.mul_le_mul_left _ hop
      have hterm2 : 9 * coutPadLo + 160 * ceilDiv cout b.tHi ≤ ceilDiv cout t * (9 * t + 160) := by
        have e : ceilDiv cout t * (9 * t + 160) = 9 * coutPad + 160 * ceilDiv cout t := by
          rw [Nat.mul_add]; congr 1
          · show ceilDiv cout t * (9 * t) = 9 * (ceilDiv cout t * t); ac_rfl
          · ac_rfl
        rw [e]; omega
      have e_rhs : (h * w + hout * wout) * ceilDiv cout t * t = (h * w + hout * wout) * (ceilDiv cout t * t) := by ac_rfl
      rw [e_rhs]; omega
  | conv | convres | fc =>
    simpa only [hk] using hkind_other

/-! ### 5.2 Transformer Layer Box Lower Bounds (`boxTfLat`, `boxProjRd`) -/

theorem elemCall_anti (cin tokens : Nat) (lut : Bool) {t1 t2 : Nat} (ht1 : 0 < t1) (h : t1 ≤ t2) :
    elemCall cin tokens t2 lut ≤ elemCall cin tokens t1 lut := by
  unfold elemCall
  have hc : ceilDiv cin t2 ≤ ceilDiv cin t1 := ceilDiv_anti_right ht1 h
  apply Nat.div_le_div_right
  have h1 : ceilDiv cin t2 * tokens ≤ ceilDiv cin t1 * tokens := Nat.mul_le_mul_right tokens hc
  have h2 : (if tokens ≤ 1 then 1 else ceilDiv cin t2) ≤ (if tokens ≤ 1 then 1 else ceilDiv cin t1) := by
    split <;> omega
  have h3 : (if lut then 295 else 200) * (ceilDiv cin t2 * tokens) ≤ (if lut then 295 else 200) * (ceilDiv cin t1 * tokens) :=
    Nat.mul_le_mul_left _ h1
  omega

theorem splitAdd_anti (l : TLayer) {t1 t2 : Nat} (ht1 : 0 < t1) (h : t1 ≤ t2) :
    splitAdd l t2 ≤ splitAdd l t1 := by
  cases l with
  | proj cin cout tok rm =>
    unfold splitAdd; simp only; split
    · exact Nat.mul_le_mul_left _ (elemCall_anti cout tok false ht1 h)
    · exact Nat.le_refl 0
  | _ => exact Nat.le_refl 0

def boxTfLat (l : TLayer) (b : EngBox) (ddwLo ddwHi : Nat) : Nat :=
  match l with
  | .skip => 0
  | _ =>
    let comp := match l with
      | .proj cin cout tok _ =>
        let cpLo := padLo cin b.tinLo b.tinHi
        let opLo := padLo cout b.tLo b.tHi
        let bytLo := 2 * (cpLo * opLo + tok * (cpLo + opLo))
        let macLB := (tok * ceilDiv cin b.tinHi * ceilDiv cout b.tHi * 100) / 87
        let bwLB := bytLo * 2560 / (255 * ddwHi)
        let upLB := if 16 * b.tHi < ddwLo then
                      let beats := ceilDiv bytLo (2 * b.tHi)
                      beats + ceilDiv beats 128 * 36
                    else 0
        max (max macLB bwLB) upLB
      | .mvm tok wi wo f2w heads hd0 q0 cph =>
        if heads = 0 then
          let dat := tok * ceilDiv (max wi wo) b.tHi
          let nt := ceilDiv tok b.tHi
          if f2w then (1000 * (17 + (b.tLo + 1) + 64) + 3043 * dat + 380 * nt) / 1000
          else (1000 * (17 + (b.tLo + 1) + 32) + 2057 * dat + 29540 * nt) / 1000
        else
          tCompute (.mvm tok wi wo f2w heads hd0 q0 cph) b.tHi b.tinHi ddwHi
      | .softmax .. => tCompute l b.tHi b.tinHi ddwHi
      | .ln .. => tCompute l b.tHi b.tinHi ddwHi
      | .elem .. => tCompute l b.tHi b.tinHi ddwHi
      | .skip => 0
    max comp (Nat.log2 b.tinLo + 9) + splitAdd l b.tHi

theorem boxTfLat_le (l : TLayer) (b : EngBox) (hb : EngBoxValid b) (t tin ddw ddwLo ddwHi : Nat) (r : Rd)
    (hin : InEngBox b t tin b.bufLo r) (hddw0 : 0 < ddwLo) (hddw1 : ddwLo ≤ ddw) (hddw2 : ddw ≤ ddwHi) :
    boxTfLat l b ddwLo ddwHi ≤ tLat l t tin ddw := by
  obtain ⟨ht0, _, hti0, _, _, _, _, _⟩ := hb
  obtain ⟨ht1, ht2, hti1, hti2, _, _, _, _⟩ := hin
  cases l with
  | skip => exact Nat.le_refl 0
  | proj cin cout tok rm =>
    unfold boxTfLat tLat tCompute
    simp only
    have hlog : Nat.log2 b.tinLo + 9 ≤ Nat.log2 tin + 9 := Nat.add_le_add_right (log2_mono hti1) 9
    have hsa := splitAdd_anti (.proj cin cout tok rm) (by omega) ht2
    have hcp : padLo cin b.tinLo b.tinHi ≤ ceilDiv cin tin * tin := padLo_le hti0 hti1 hti2
    have hop : padLo cout b.tLo b.tHi ≤ ceilDiv cout t * t := padLo_le ht0 ht1 ht2
    have hbyt : 2 * (padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi + tok * (padLo cin b.tinLo b.tinHi + padLo cout b.tLo b.tHi)) ≤
        2 * (ceilDiv cin tin * tin * (ceilDiv cout t * t) + tok * (ceilDiv cin tin * tin + ceilDiv cout t * t)) := by
      have h1 := Nat.mul_le_mul hcp hop
      have h2 := Nat.mul_le_mul_left tok (Nat.add_le_add hcp hop)
      omega
    have hmac : tok * ceilDiv cin b.tinHi * ceilDiv cout b.tHi * 100 / 87 ≤
        tok * (ceilDiv cin tin * tin) * (ceilDiv cout t * t) * 100 / (t * tin * 87) := by
      have hcancel : tok * (ceilDiv cin tin * tin) * (ceilDiv cout t * t) * 100 / (t * tin * 87) =
          tok * ceilDiv cin tin * ceilDiv cout t * 100 / 87 := by
        have e1 : tok * (ceilDiv cin tin * tin) * (ceilDiv cout t * t) * 100 =
            (t * tin) * (tok * ceilDiv cin tin * ceilDiv cout t * 100) := by ac_rfl
        rw [e1, Nat.mul_div_mul_left _ _ (Nat.mul_pos (by omega) (by omega))]
      rw [hcancel]
      exact Nat.div_le_div_right (Nat.mul_le_mul_right 100
        (Nat.mul_le_mul (Nat.mul_le_mul_left tok (ceilDiv_anti_right (by omega) hti2)) (ceilDiv_anti_right (by omega) ht2)))
    have hbw : 2 * (padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi + tok * (padLo cin b.tinLo b.tinHi + padLo cout b.tLo b.tHi)) * 2560 / (255 * ddwHi) ≤
        2 * (ceilDiv cin tin * tin * (ceilDiv cout t * t) + tok * (ceilDiv cin tin * tin + ceilDiv cout t * t)) * 2560 / (255 * ddw) :=
      Nat.le_trans (Nat.div_le_div_right (Nat.mul_le_mul_right 2560 hbyt))
        (Nat.div_le_div_left (Nat.mul_le_mul_left 255 hddw2) (by omega))
    have hup : (if 16 * b.tHi < ddwLo then
          ceilDiv (2 * (padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi + tok * (padLo cin b.tinLo b.tinHi + padLo cout b.tLo b.tHi))) (2 * b.tHi) +
          ceilDiv (ceilDiv (2 * (padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi + tok * (padLo cin b.tinLo b.tinHi + padLo cout b.tLo b.tHi))) (2 * b.tHi)) 128 * 36
         else 0) ≤ upsize (2 * (ceilDiv cin tin * tin * (ceilDiv cout t * t) + tok * (ceilDiv cin tin * tin + ceilDiv cout t * t))) t ddw := by
      split
      · rename_i hlt
        unfold upsize
        have hnot : ¬ ddw ≤ 16 * t := by omega
        simp only [hnot, ↓reduceIte]
        have hport : 16 * t / 8 = 2 * t := by omega
        rw [hport]
        have hb_le : ceilDiv (2 * (padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi + tok * (padLo cin b.tinLo b.tinHi + padLo cout b.tLo b.tHi))) (2 * b.tHi) ≤
            ceilDiv (2 * (ceilDiv cin tin * tin * (ceilDiv cout t * t) + tok * (ceilDiv cin tin * tin + ceilDiv cout t * t))) (2 * t) :=
          Nat.le_trans (ceilDiv_mono_left hbyt) (ceilDiv_anti_right (by omega) (by omega))
        have hc_le := ceilDiv_mono_left (b := 128) hb_le
        omega
      · exact Nat.zero_le _
    have hcomp := Nat.max_le.2 ⟨Nat.le_trans (Nat.max_le.2 ⟨Nat.le_trans hmac (Nat.le_max_left _ _), Nat.le_trans hbw (Nat.le_max_right _ _)⟩) (Nat.le_max_left _ _),
      Nat.le_trans hup (Nat.le_max_right _ _)⟩
    have hm : max _ (Nat.log2 b.tinLo + 9) ≤ max _ (Nat.log2 tin + 9) := Nat.max_le.2
      ⟨Nat.le_trans hcomp (Nat.le_max_left _ _), Nat.le_trans hlog (Nat.le_max_right _ _)⟩
    omega
  | mvm tok wi wo f2w heads hd0 q0 cph =>
    unfold boxTfLat tLat; simp only
    have hlog : Nat.log2 b.tinLo + 9 ≤ Nat.log2 tin + 9 := Nat.add_le_add_right (log2_mono hti1) 9
    suffices hcomp : (if heads = 0 then
        let dat := tok * ceilDiv (max wi wo) b.tHi
        let nt := ceilDiv tok b.tHi
        if f2w then (1000 * (17 + (b.tLo + 1) + 64) + 3043 * dat + 380 * nt) / 1000
        else (1000 * (17 + (b.tLo + 1) + 32) + 2057 * dat + 29540 * nt) / 1000
      else tCompute (.mvm tok wi wo f2w heads hd0 q0 cph) b.tHi b.tinHi ddwHi) ≤
      tCompute (.mvm tok wi wo f2w heads hd0 q0 cph) t tin ddw by
      have hm : max _ (Nat.log2 b.tinLo + 9) ≤ max _ (Nat.log2 tin + 9) := Nat.max_le.2
        ⟨Nat.le_trans hcomp (Nat.le_max_left _ _), Nat.le_trans hlog (Nat.le_max_right _ _)⟩
      exact Nat.add_le_add_right hm _
    unfold tCompute; simp only
    by_cases hhd : heads = 0
    · simp only [hhd, ↓reduceIte]
      have hdat : tok * ceilDiv (max wi wo) b.tHi ≤ tok * ceilDiv (max wi wo) t :=
        Nat.mul_le_mul_left tok (ceilDiv_anti_right (by omega) ht2)
      have hnt : ceilDiv tok b.tHi ≤ ceilDiv tok t := ceilDiv_anti_right (by omega) ht2
      cases f2w <;> simp only [Bool.false_eq_true, ↓reduceIte] <;> apply Nat.div_le_div_right <;> omega
    · simp only [hhd, ↓reduceIte]
      have h1 : heads * (if q0 = 0 then tok else q0) * tok * (if hd0 = 0 then max wi wo else hd0) * 100 / (b.tHi * b.tinHi * 44) ≤
          heads * (if q0 = 0 then tok else q0) * tok * (if hd0 = 0 then max wi wo else hd0) * 100 / (t * tin * 44) :=
        Nat.div_le_div_left (Nat.mul_le_mul_right 44 (Nat.mul_le_mul ht2 hti2)) (Nat.mul_pos (Nat.mul_pos (by omega) (by omega)) (by decide))
      have h2 : heads * 2 * ((if q0 = 0 then tok else q0) * (if hd0 = 0 then max wi wo else hd0) + tok * (if hd0 = 0 then max wi wo else hd0) + (if q0 = 0 then tok else q0) * tok) * 2560 / (255 * ddwHi) ≤
          heads * 2 * ((if q0 = 0 then tok else q0) * (if hd0 = 0 then max wi wo else hd0) + tok * (if hd0 = 0 then max wi wo else hd0) + (if q0 = 0 then tok else q0) * tok) * 2560 / (255 * ddw) :=
        Nat.div_le_div_left (Nat.mul_le_mul_left 255 hddw2) (by omega)
      have hm : max (heads * (if q0 = 0 then tok else q0) * tok * (if hd0 = 0 then max wi wo else hd0) * 100 / (b.tHi * b.tinHi * 44))
          (heads * 2 * ((if q0 = 0 then tok else q0) * (if hd0 = 0 then max wi wo else hd0) + tok * (if hd0 = 0 then max wi wo else hd0) + (if q0 = 0 then tok else q0) * tok) * 2560 / (255 * ddwHi)) ≤
          max (heads * (if q0 = 0 then tok else q0) * tok * (if hd0 = 0 then max wi wo else hd0) * 100 / (t * tin * 44))
          (heads * 2 * ((if q0 = 0 then tok else q0) * (if hd0 = 0 then max wi wo else hd0) + tok * (if hd0 = 0 then max wi wo else hd0) + (if q0 = 0 then tok else q0) * tok) * 2560 / (255 * ddw)) :=
        Nat.max_le.2 ⟨Nat.le_trans h1 (Nat.le_max_left _ _), Nat.le_trans h2 (Nat.le_max_right _ _)⟩
      by_cases hq : (if q0 = 0 then tok else q0) = 1
      · rw [ite_eq_left hq, ite_eq_left hq]; exact Nat.add_le_add_right hm _
      · rw [ite_eq_right hq, ite_eq_right hq]; exact hm
  | softmax tok heads0 q0 =>
    unfold boxTfLat tLat tCompute; simp only
    have hlog : Nat.log2 b.tinLo + 9 ≤ Nat.log2 tin + 9 := Nat.add_le_add_right (log2_mono hti1) 9
    have hc : ceilDiv tok b.tHi ≤ ceilDiv tok t := ceilDiv_anti_right (by omega) ht2
    have hcomp : 583 * (if heads0 = 0 then 1 else heads0) * (6 * ((if q0 = 0 then tok else q0) * ceilDiv tok b.tHi) + 3 * ceilDiv tok 32 * 35) / 1000 ≤
        583 * (if heads0 = 0 then 1 else heads0) * (6 * ((if q0 = 0 then tok else q0) * ceilDiv tok t) + 3 * ceilDiv tok 32 * 35) / 1000 := by
      apply Nat.div_le_div_right; apply Nat.mul_le_mul_left
      have := Nat.mul_le_mul_left (if q0 = 0 then tok else q0) hc; omega
    exact Nat.add_le_add_right (Nat.max_le.2 ⟨Nat.le_trans hcomp (Nat.le_max_left _ _), Nat.le_trans hlog (Nat.le_max_right _ _)⟩) _
  | ln tok ch =>
    unfold boxTfLat tLat tCompute; simp only
    have hlog : Nat.log2 b.tinLo + 9 ≤ Nat.log2 tin + 9 := Nat.add_le_add_right (log2_mono hti1) 9
    have hc : ceilDiv ch b.tHi ≤ ceilDiv ch t := ceilDiv_anti_right (by omega) ht2
    have hcomp : (22270 * tok * ceilDiv ch b.tHi + ceilDiv ch b.tHi * (271000 * ceilDiv tok 128 + 105700 * (if tok - 128 * (ceilDiv tok 128 - 1) = 1 then ceilDiv tok 128 - 1 else ceilDiv tok 128)) + 1009000 * ceilDiv tok 128) / 10000 ≤
        (22270 * tok * ceilDiv ch t + ceilDiv ch t * (271000 * ceilDiv tok 128 + 105700 * (if tok - 128 * (ceilDiv tok 128 - 1) = 1 then ceilDiv tok 128 - 1 else ceilDiv tok 128)) + 1009000 * ceilDiv tok 128) / 10000 := by
      apply Nat.div_le_div_right
      have h1 := Nat.mul_le_mul_left (22270 * tok) hc
      have h2 := Nat.mul_le_mul_right (271000 * ceilDiv tok 128 + 105700 * (if tok - 128 * (ceilDiv tok 128 - 1) = 1 then ceilDiv tok 128 - 1 else ceilDiv tok 128)) hc
      omega
    exact Nat.add_le_add_right (Nat.max_le.2 ⟨Nat.le_trans hcomp (Nat.le_max_left _ _), Nat.le_trans hlog (Nat.le_max_right _ _)⟩) _
  | elem cin h w op name =>
    unfold boxTfLat tLat tCompute; simp only
    have hlog : Nat.log2 b.tinLo + 9 ≤ Nat.log2 tin + 9 := Nat.add_le_add_right (log2_mono hti1) 9
    have hcomp := elemCall_anti cin (h * w) (elemLut op name) (by omega) ht2
    exact Nat.add_le_add_right (Nat.max_le.2 ⟨Nat.le_trans hcomp (Nat.le_max_left _ _), Nat.le_trans hlog (Nat.le_max_right _ _)⟩) _

/-- Helper: `wtScale` is always strictly positive (`QPos` and `0 < num`) for positive `cal`. -/
theorem wtScale_pos_of_cal (r : Rd) (gemmOp : Bool) (t : Nat) (cal : Q) (hcal : QPos cal) (hcaln : 0 < cal.num) :
    QPos (wtScale r gemmOp t cal) ∧ 0 < (wtScale r gemmOp t cal).num := by
  unfold wtScale
  simp only
  let eff := min r.bits (if gemmOp then if r.gw = 0 then gemmNative t else r.gw else r.cw)
  let s : Q := if 256 < eff then
      1 / cal / (1 / (32 * Q.frac eff 256) + Q.max 0 (1 / cal - Q.frac 1 32)) else 1
  have hs_pos : QPos s ∧ 0 < s.num := by
    dsimp only [s]
    split
    · rename_i he
      obtain ⟨hi_p, hi_eq⟩ := inv_32k_eq eff (by omega)
      have hi_n := QEq_num_pos hi_p (by decide) (by omega) hi_eq
      have ht0_p := QPos_div (a := 1) (by decide) hcaln
      have ht0_n := QPos_num_div (a := 1) (by decide) (by decide) hcal hcaln
      have hlat_nn : QNonneg (Q.max 0 (1 / cal - Q.frac 1 32)) :=
        ⟨QPos_max (by decide) (QPos_sub ht0_p (by decide)), by
          have h0 := QLe_max_left 0 (1 / cal - Q.frac 1 32); change 0 * _ ≤ _ * 1 at h0; omega⟩
      have hd_p := QPos_add hi_p hlat_nn.1
      have hd_n := QPos_num_add_left hi_p hi_n hlat_nn
      exact ⟨QPos_div ht0_p hd_n, QPos_num_div ht0_p ht0_n hd_p hd_n⟩
    · exact ⟨by decide, by decide⟩
  have hpog_p : QPos (Q.frac (pogGemm.2 + pogGemm.1) pogGemm.2) := by decide
  have hpog_n : 0 < (Q.frac (pogGemm.2 + pogGemm.1) pogGemm.2).num := by decide
  by_cases h1 : 256 < r.bits ∧ eff ≤ 256
  · rw [ite_eq_left h1]
    cases gemmOp
    · simp only [Bool.false_eq_true, ↓reduceIte]; exact hs_pos
    · simp only [↓reduceIte]; exact ⟨QPos_mul hs_pos.1 hpog_p, QPos_num_mul hs_pos.1 hs_pos.2 hpog_p hpog_n⟩
  · rw [ite_eq_right h1]
    exact hs_pos

def boxProjRd (cin cout tok : Nat) (b : EngBox) (bitsHi : Nat) : Nat :=
  let cpLo := padLo cin b.tinLo b.tinHi
  let opLo := padLo cout b.tLo b.tHi
  let wbLo := 2 * cpLo * opLo
  let aoLo := 2 * tok * (cpLo + opLo)
  let macLB := (tok * ceilDiv cin b.tinHi * ceilDiv cout b.tHi * 100) / 87
  let effHi := min bitsHi (max (16 * b.tHi) b.gwHi)
  let (wN, wD) := projBwUB bitsHi effHi
  let bwLB := (wbLo * wD * 51 + aoLo * 2 * wN) / (wN * 51)
  max macLB bwLB

theorem boxProjRd_le (cin cout tok : Nat) (b : EngBox) (hb : EngBoxValid b) (t tin bitsHi : Nat) (r : Rd)
    (hin : InEngBox b t tin b.bufLo r) (hbits : r.bits ≤ bitsHi) :
    boxProjRd cin cout tok b bitsHi ≤ projRd cin cout tok t tin r := by
  obtain ⟨ht0, _, hti0, _, _, _, _, _⟩ := hb
  obtain ⟨ht1, ht2, hti1, hti2, _, _, _, hgw2, _, _⟩ := hin
  unfold boxProjRd projRd
  simp only
  let cp := ceilDiv cin tin * tin
  let op := ceilDiv cout t * t
  let mac := tok * cp * op
  let byt := 2 * (cp * op + tok * (cp + op))
  let wb := 2 * cp * op
  let ws := wtScale r true t (Q.frac 51 2)
  let bwc : Q := Q.nat wb / (Q.frac 51 2 * ws) + Q.nat (byt - wb) / Q.frac 51 2
  let effHi := min bitsHi (max (16 * b.tHi) b.gwHi)
  let wUB := projBwUB bitsHi effHi
  have heff : min r.bits (if r.gw = 0 then gemmNative t else r.gw) ≤ effHi := by
    have h1 : (if r.gw = 0 then gemmNative t else r.gw) ≤ max (16 * b.tHi) b.gwHi := by
      unfold gemmNative; split <;> omega
    omega
  obtain ⟨hws_pos, hws_le⟩ := wtScale_proj_le r t bitsHi effHi hbits heff
  obtain ⟨hws_d, hws_n⟩ := wtScale_pos_of_cal r true t (Q.frac 51 2) (by decide) (by decide)
  have hws_num : 0 < (Q.frac 51 2 * ws).num := QPos_num_mul (by decide) (by decide) hws_d hws_n
  have hwUB_den : 0 < wUB.2 := by
    dsimp only [wUB]; unfold projBwUB; split
    · decide
    · split
      · decide
      · exact maxFrac_pos (by decide) (by omega)
  have hwUB_num : 0 < wUB.1 := by
    dsimp only [wUB]; unfold projBwUB; split
    · decide
    · split
      · decide
      · exact maxFrac_num_pos (by decide) (by omega)
  have hbwc_pos : QPos bwc := QPos_add (QPos_div (QPos_nat wb) hws_num) (QPos_div (QPos_nat (byt - wb)) (by decide))
  have hmac_pos : QPos (Q.frac (mac * 100) (t * tin * 87)) := QPos_frac _ _ (Nat.mul_pos (Nat.mul_pos (by omega) (by omega)) (by decide))
  have hres_pos : QPos (Q.max (Q.max (Q.frac (mac * 100) (t * tin * 87)) bwc)
      (Q.nat (if min r.bits (if r.gw = 0 then gemmNative t else r.gw) < 256 then upsize byt (min r.bits (if r.gw = 0 then gemmNative t else r.gw) / 16) 256 else 0))) :=
    QPos_max (QPos_max hmac_pos hbwc_pos) (QPos_nat _)
  apply QFloor_ge_nat hres_pos
  apply QLe_trans (QPos_max hmac_pos hbwc_pos) _ (QLe_max_left _ _)
  let wbLo := 2 * padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi
  let aoLo := 2 * tok * (padLo cin b.tinLo b.tinHi + padLo cout b.tLo b.tHi)
  by_cases hm : tok * ceilDiv cin b.tinHi * ceilDiv cout b.tHi * 100 / 87 ≤
      (wbLo * wUB.2 * 51 + aoLo * 2 * wUB.1) / (wUB.1 * 51)
  · rw [show max (tok * ceilDiv cin b.tinHi * ceilDiv cout b.tHi * 100 / 87)
        ((wbLo * wUB.2 * 51 + aoLo * 2 * wUB.1) / (wUB.1 * 51)) =
        (wbLo * wUB.2 * 51 + aoLo * 2 * wUB.1) / (wUB.1 * 51) from Nat.max_eq_right hm]
    apply QLe_trans hbwc_pos _ (QLe_max_right _ _)
    have hcp : padLo cin b.tinLo b.tinHi ≤ cp := padLo_le hti0 hti1 hti2
    have hop : padLo cout b.tLo b.tHi ≤ op := padLo_le ht0 ht1 ht2
    have hwb : wbLo ≤ wb := by
      have hm := Nat.mul_le_mul hcp hop
      have e1 : wbLo = 2 * (padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi) := by dsimp only [wbLo]; ac_rfl
      have e2 : wb = 2 * (cp * op) := by dsimp only [wb]; ac_rfl
      omega
    have hao : aoLo ≤ byt - wb := by
      have hsub : byt - wb = 2 * tok * (cp + op) := by
        dsimp only [byt, wb]
        have : 2 * (cp * op + tok * (cp + op)) = 2 * cp * op + 2 * tok * (cp + op) := by
          rw [Nat.mul_add]; congr 1 <;> ac_rfl
        omega
      rw [hsub]; exact Nat.mul_le_mul_left (2 * tok) (Nat.add_le_add hcp hop)
    have hfb_num := QEq_num_pos (QPos_frac wUB.1 wUB.2 hwUB_den) hwUB_num hwUB_den (QEq_frac wUB.1 wUB.2 hwUB_den)
    have h1 := QLe_div_anti (QNonneg_nat wbLo) (QNonneg_nat wb) hfb_num hws_num
      (by show (wbLo : Int) * 1 ≤ (wb : Int) * 1; omega) hws_le
    have h51n : 0 < (Q.frac 51 2).num := by decide
    have h2 := QLe_div_anti (QNonneg_nat aoLo) (QNonneg_nat (byt - wb)) h51n h51n
      (by show (aoLo : Int) * 1 ≤ ((byt - wb : Nat) : Int) * 1; omega) (QLe_refl _)
    have hsum := QLe_add (QPos_div (QPos_nat wbLo) hfb_num) (QPos_div (QPos_nat wb) hws_num)
      (QPos_div (QPos_nat aoLo) (by decide)) (QPos_div (QPos_nat (byt - wb)) (by decide)) h1 h2
    have hq1 : QEq (Q.nat wbLo / Q.frac wUB.1 wUB.2) ⟨((wbLo * wUB.2 : Nat) : Int), wUB.1⟩ := by
      have hwUB1_pos : (0 : Int) < (⟨(wUB.1 : Int), wUB.2⟩ : Q).num := by show (0 : Int) < (wUB.1 : Int); omega
      have ha1 := QEq_div_congr_nn (QNonneg_nat wbLo) (QNonneg_nat wbLo) hfb_num hwUB1_pos rfl (QEq_frac wUB.1 wUB.2 hwUB_den)
      have ha2 := QEq_div_raw (a := Q.nat wbLo) (b := ⟨(wUB.1 : Int), wUB.2⟩) (QPos_nat wbLo) hwUB1_pos
      have hna : (wUB.1 : Int).natAbs = wUB.1 := Int.natAbs_natCast wUB.1
      have h1a : 0 < 1 * (wUB.1 : Int).natAbs := by rw [hna, Nat.one_mul]; exact hwUB_num
      have ha3 : QEq ⟨(wbLo : Int) * (wUB.2 : Int), 1 * (wUB.1 : Int).natAbs⟩ ⟨((wbLo * wUB.2 : Nat) : Int), wUB.1⟩ := by
        show ((wbLo : Int) * (wUB.2 : Int)) * (wUB.1 : Int) = ((wbLo * wUB.2 : Nat) : Int) * ((1 * (wUB.1 : Int).natAbs : Nat) : Int)
        rw [hna, Nat.one_mul]
        simp only [wbLo, Int.natCast_mul]
      exact QEq_trans (b := ⟨(wbLo : Int) * (wUB.2 : Int), 1 * (wUB.1 : Int).natAbs⟩) h1a
        (QEq_trans (QPos_div (QPos_nat wbLo) hwUB1_pos) ha1 ha2) ha3
    have hq2 : QEq (Q.nat aoLo / Q.frac 51 2) ⟨((aoLo * 2 : Nat) : Int), 51⟩ := by
      have h51 : Q.frac 51 2 = ⟨51, 2⟩ := rfl
      rw [h51]
      have ha := QEq_div_raw (a := Q.nat aoLo) (b := ⟨51, 2⟩) (QPos_nat aoLo) (by decide)
      show (Q.nat aoLo / ⟨51, 2⟩).num * 51 = ((aoLo * 2 : Nat) : Int) * ((Q.nat aoLo / ⟨51, 2⟩).den : Int)
      change (Q.nat aoLo / ⟨51, 2⟩).num * ((1 * (51 : Int).natAbs : Nat) : Int) =
        ((aoLo : Int) * 2) * ((Q.nat aoLo / ⟨51, 2⟩).den : Int) at ha
      simpa [Int.natCast_mul] using ha
    have hadd := QLe_add (show QPos ⟨((wbLo * wUB.2 : Nat) : Int), wUB.1⟩ from hwUB_num) (QPos_div (QPos_nat wbLo) hfb_num)
      (show QPos ⟨((aoLo * 2 : Nat) : Int), 51⟩ from Nat.zero_lt_succ 50) (QPos_div (QPos_nat aoLo) h51n)
      (QLe_of_QEq (QEq_symm hq1)) (QLe_of_QEq (QEq_symm hq2))
    have hdiv_le : QLe (Q.nat ((wbLo * wUB.2 * 51 + aoLo * 2 * wUB.1) / (wUB.1 * 51)))
        ((⟨((wbLo * wUB.2 : Nat) : Int), wUB.1⟩ : Q) + ⟨((aoLo * 2 : Nat) : Int), 51⟩) := by
      apply QLe_norm_right (Nat.mul_pos hwUB_num (Nat.zero_lt_succ 50))
      show (((wbLo * wUB.2 * 51 + aoLo * 2 * wUB.1) / (wUB.1 * 51) : Nat) : Int) * ((wUB.1 * 51 : Nat) : Int) ≤
           (((wbLo * wUB.2 : Nat) : Int) * 51 + ((aoLo * 2 : Nat) : Int) * (wUB.1 : Int)) * 1
      rw [Int.mul_one, ← Int.natCast_mul]
      have hrhs : (((wbLo * wUB.2 : Nat) : Int) * 51 + ((aoLo * 2 : Nat) : Int) * (wUB.1 : Int)) =
          ((wbLo * wUB.2 * 51 + aoLo * 2 * wUB.1 : Nat) : Int) := by
        simp only [Int.natCast_add, Int.natCast_mul]; rfl
      rw [hrhs]
      exact Int.ofNat_le.2 (Nat.div_mul_le_self _ _)
    have hcomb := QLe_trans (QPos_add (show QPos ⟨((wbLo * wUB.2 : Nat) : Int), wUB.1⟩ from hwUB_num)
      (show QPos ⟨((aoLo * 2 : Nat) : Int), 51⟩ from Nat.zero_lt_succ 50)) hdiv_le hadd
    exact QLe_trans (QPos_add (QPos_div (QPos_nat wbLo) hfb_num) (QPos_div (QPos_nat aoLo) h51n)) hcomb hsum
  · rw [show max (tok * ceilDiv cin b.tinHi * ceilDiv cout b.tHi * 100 / 87)
        ((wbLo * wUB.2 * 51 + aoLo * 2 * wUB.1) / (wUB.1 * 51)) =
        tok * ceilDiv cin b.tinHi * ceilDiv cout b.tHi * 100 / 87 from Nat.max_eq_left (by omega)]
    apply QLe_trans hmac_pos _ (QLe_max_left _ _)
    have hcancel : mac * 100 / (t * tin * 87) = tok * ceilDiv cin tin * ceilDiv cout t * 100 / 87 := by
      have e1 : mac * 100 = (t * tin) * (tok * ceilDiv cin tin * ceilDiv cout t * 100) := by
        dsimp only [mac, cp, op]; ac_rfl
      rw [e1, Nat.mul_div_mul_left _ _ (Nat.mul_pos (by omega) (by omega))]
    have hmac : tok * ceilDiv cin b.tinHi * ceilDiv cout b.tHi * 100 / 87 ≤ mac * 100 / (t * tin * 87) := by
      rw [hcancel]
      exact Nat.div_le_div_right (Nat.mul_le_mul_right 100
        (Nat.mul_le_mul (Nat.mul_le_mul_left tok (ceilDiv_anti_right (by omega) hti2)) (ceilDiv_anti_right (by omega) ht2)))
    apply QLe_frac_right (Nat.mul_pos (Nat.mul_pos (by omega) (by omega)) (by decide))
    show ((tok * ceilDiv cin b.tinHi * ceilDiv cout b.tHi * 100 / 87 : Nat) : Int) * ((t * tin * 87 : Nat) : Int) ≤
         ((mac * 100 : Nat) : Int) * 1
    rw [Int.mul_one, ← Int.natCast_mul]
    exact Int.ofNat_le.2 (Nat.le_trans (Nat.mul_le_mul_right _ hmac) (Nat.div_mul_le_self _ _))

/-! ## 6. Complete `boxLayerLB` & `boxPrefixLB` Over Unmodified `DseRd.layerBestRd` -/

def boxAnyLat (l : AnyLayer) (b : EngBox) (ddwLo ddwHi : Nat) : Nat :=
  match l with
  | .cnn c =>
    let bwN := (if 64 ≤ b.tinLo then 26 else 34) * ddwHi
    boxCnnLat c b ddwHi bwN 256
  | .tf x => boxTfLat x b ddwLo ddwHi

theorem boxAnyLat_le (l : AnyLayer) (b : EngBox) (hb : EngBoxValid b) (t tin buf ddw ddwLo ddwHi : Nat)
    (r : Rd) (dr : Bool) (hin : InEngBox b t tin buf r)
    (hddw0 : 0 < ddwLo) (hddw1 : ddwLo ≤ ddw) (hddw2 : ddw ≤ ddwHi) :
    boxAnyLat l b ddwLo ddwHi ≤ anyLat l t tin buf ddw dr := by
  have ⟨_, _, _, _, _, _, _, _⟩ := hb
  have ⟨_, _, hti1, _, _, _, _, _, _, _⟩ := hin
  cases l with
  | cnn c =>
    unfold boxAnyLat anyLat
    let bwN := (if 64 ≤ b.tinLo then 26 else 34) * ddwHi
    have hbwN : 0 < bwN := by dsimp only [bwN]; split <;> omega
    have hs_pos : QPos (Q.frac ddw 256) := QPos_frac ddw 256 (by decide)
    have hs_num : 0 < (Q.frac ddw 256).num := QEq_num_pos hs_pos (by omega) (by decide) (QEq_frac ddw 256 (by decide))
    have h256p : QPos ⟨(ddw : Int), 256⟩ := Nat.zero_lt_succ 255
    have hbw1 : QPos (Q.frac 43 2 * Q.frac ddw 256) ∧ 0 < (Q.frac 43 2 * Q.frac ddw 256).num ∧
        QLe (Q.frac 43 2 * Q.frac ddw 256) (Q.frac bwN 256) := by
      have hp := QPos_mul (by decide : QPos (Q.frac 43 2)) hs_pos
      have hn := QPos_num_mul (by decide : QPos (Q.frac 43 2)) (by decide) hs_pos hs_num
      have h1 := QEq_mul_congr_nn (by decide : QNonneg (Q.frac 43 2)) (by decide) ⟨hs_pos, by omega⟩
        ⟨h256p, Int.natCast_nonneg ddw⟩ rfl (QEq_frac ddw 256 (by decide))
      have h2 := QEq_mul_raw (a := Q.frac 43 2) (b := ⟨(ddw : Int), 256⟩) (by decide) h256p
      have h3 : QLe ⟨43 * (ddw : Int), 2 * 256⟩ (Q.frac bwN 256) := by
        apply QLe_frac_right (by decide)
        show (43 * (ddw : Int)) * 256 ≤ (bwN : Int) * ((2 * 256 : Nat) : Int)
        have : 43 * ddw * 256 ≤ bwN * (2 * 256) := by dsimp only [bwN]; split <;> omega
        omega
      refine ⟨hp, hn, QLe_trans (b := ⟨43 * (ddw : Int), 2 * 256⟩) (Nat.zero_lt_succ 511)
        (QLe_of_QEq (QEq_trans (QPos_mul (by decide) h256p) h1 h2)) h3⟩
    have hbw2 : QPos ((if 64 ≤ tin then 26 else 34) * Q.frac ddw 256) ∧
        0 < ((if 64 ≤ tin then 26 else 34) * Q.frac ddw 256).num ∧
        QLe ((if 64 ≤ tin then 26 else 34) * Q.frac ddw 256) (Q.frac bwN 256) := by
      have hcoef : (if 64 ≤ tin then (26 : Nat) else 34) ≤ (if 64 ≤ b.tinLo then 26 else 34) := by
        split <;> split <;> omega
      let k : Nat := if 64 ≤ tin then 26 else 34
      have hk_eq : (if 64 ≤ tin then (26 : Q) else 34) = Q.nat k := by dsimp only [k]; split <;> rfl
      rw [hk_eq]
      have hk_pos : 0 < k := by dsimp only [k]; split <;> decide
      have hp := QPos_mul (QPos_nat k) hs_pos
      have hn := QPos_num_mul (QPos_nat k) (by show (0 : Int) < (k : Int); omega) hs_pos hs_num
      have h1 := QEq_mul_congr_nn (QNonneg_nat k) (QNonneg_nat k) ⟨hs_pos, by omega⟩
        ⟨h256p, Int.natCast_nonneg ddw⟩ rfl (QEq_frac ddw 256 (by decide))
      have h2 := QEq_mul_raw (a := Q.nat k) (b := ⟨(ddw : Int), 256⟩) (QPos_nat k) h256p
      have h3 : QLe ⟨(k : Int) * (ddw : Int), 1 * 256⟩ (Q.frac bwN 256) := by
        apply QLe_frac_right (by decide)
        show ((k : Int) * (ddw : Int)) * 256 ≤ (bwN : Int) * ((1 * 256 : Nat) : Int)
        have : k * ddw ≤ bwN := Nat.mul_le_mul hcoef hddw2
        rw [Nat.one_mul, ← Int.natCast_mul]
        exact Int.mul_le_mul_of_nonneg_right (Int.ofNat_le.2 this) (by decide)
      refine ⟨hp, hn, QLe_trans (b := ⟨(k : Int) * (ddw : Int), 1 * 256⟩) (Nat.zero_lt_succ 255)
        (QLe_of_QEq (QEq_trans (QPos_mul (QPos_nat k) h256p) h1 h2)) h3⟩
    exact boxCnnLat_le c b hb t tin buf ddw ddwHi bwN 256 r dr none hin (by omega) hddw2 hbwN (by decide) hbw1 hbw2
  | tf x =>
    unfold boxAnyLat anyLat
    exact boxTfLat_le x b hb t tin ddw ddwLo ddwHi r ⟨hin.1, hin.2.1, hin.2.2.1, hin.2.2.2.1, Nat.le_refl _, hb.2.2.2.2.2.1, hin.2.2.2.2.2.2⟩
      hddw0 hddw1 hddw2

def boxLatWide (l : AnyLayer) (b : EngBox) (bitsHi : Nat) : Nat :=
  match l with
  | .cnn c =>
    let effHi := min bitsHi b.cwHi
    let (bwN, bwD) := convBwMaxUB b.tinLo effHi
    boxCnnLat c b 256 bwN bwD
  | .tf (.proj cin cout tok rm) =>
    max (boxProjRd cin cout tok b bitsHi) (Nat.log2 b.tinLo + 9) + splitAdd (.proj cin cout tok rm) b.tHi
  | .tf x => boxTfLat x b 256 256

theorem boxLatWide_le (l : AnyLayer) (b : EngBox) (hb : EngBoxValid b) (t tin buf bitsHi : Nat) (r : Rd) (dr : Bool)
    (hin : InEngBox b t tin buf r) (hbits : r.bits ≤ bitsHi) :
    boxLatWide l b bitsHi ≤ latWide l t tin buf r dr := by
  have ⟨ht0, _, hti0, _, _, _, _, _⟩ := hb
  have ⟨ht1, ht2, hti1, hti2, _, _, _, _, _, hcw2⟩ := hin
  unfold latWide
  cases l with
  | cnn c =>
    dsimp only [boxLatWide]
    let effHi := min bitsHi b.cwHi
    let bwUB := convBwMaxUB b.tinLo effHi
    have hbw1_p : 0 < (convBwUB effHi).2 := by unfold convBwUB; split <;> omega
    have hbw2_p : 0 < (convBwrUB b.tinLo effHi).2 := by unfold convBwrUB; split <;> (try split) <;> omega
    have hbw1_n : 0 < (convBwUB effHi).1 := by unfold convBwUB; split <;> omega
    have hbw2_n : 0 < (convBwrUB b.tinLo effHi).1 := by unfold convBwrUB; split <;> (try split) <;> omega
    have hbwN : 0 < bwUB.1 := maxFrac_num_pos hbw1_n hbw2_n
    have hbwD : 0 < bwUB.2 := maxFrac_pos hbw1_p hbw2_p
    have heff : min r.bits r.cw ≤ effHi := by omega
    by_cases hdef : r = rdDefault
    · simp only [hdef, ↓reduceIte, anyLat]
      have h1 : QPos (Q.frac 43 2 * Q.frac 256 256) ∧ 0 < (Q.frac 43 2 * Q.frac 256 256).num ∧
          QLe (Q.frac 43 2 * Q.frac 256 256) (Q.frac bwUB.1 bwUB.2) := by
        have h215 : Q.frac 43 2 * Q.frac 256 256 = Q.frac 43 2 := rfl
        rw [h215]
        refine ⟨by decide, by decide, ?_⟩
        have hle1 : QLe (Q.frac 43 2) (Q.frac (convBwUB effHi).1 (convBwUB effHi).2) := by
          unfold convBwUB; split
          · exact QLe_refl _
          · apply QLe_frac_left (by decide); apply QLe_frac_right (by omega)
            show ((43 : Nat) : Int) * ((11008 + 21 * effHi : Nat) : Int) ≤ ((1376 * effHi : Nat) : Int) * ((2 : Nat) : Int)
            rw [← Int.natCast_mul, ← Int.natCast_mul]
            exact Int.ofNat_le.2 (by omega)
        exact QLe_trans (QPos_frac _ _ hbw1_p) hle1 (QLe_maxFrac_left hbw1_p hbw2_p)
      have h2 : QPos ((if 64 ≤ tin then 26 else 34) * Q.frac 256 256) ∧
          0 < ((if 64 ≤ tin then 26 else 34) * Q.frac 256 256).num ∧
          QLe ((if 64 ≤ tin then 26 else 34) * Q.frac 256 256) (Q.frac bwUB.1 bwUB.2) := by
        have hle2 : QPos ((if 64 ≤ tin then (26 : Q) else 34) * Q.frac 256 256) ∧
            0 < ((if 64 ≤ tin then (26 : Q) else 34) * Q.frac 256 256).num ∧
            QLe ((if 64 ≤ tin then (26 : Q) else 34) * Q.frac 256 256) (Q.frac (convBwrUB b.tinLo effHi).1 (convBwrUB b.tinLo effHi).2) := by
          by_cases h64 : 64 ≤ tin
          · simp only [h64, ↓reduceIte]
            have h26 : (26 : Q) * Q.frac 256 256 = ⟨26, 1⟩ := rfl
            rw [h26]; refine ⟨by decide, by decide, ?_⟩
            unfold convBwrUB; split
            · split
              · exact QLe_frac_right (by decide) (QLe_refl _)
              · apply QLe_frac_right (by omega)
                show ((26 : Nat) : Int) * ((3328 + 3 * effHi : Nat) : Int) ≤ ((416 * effHi : Nat) : Int) * ((1 : Nat) : Int)
                rw [← Int.natCast_mul, ← Int.natCast_mul]
                exact Int.ofNat_le.2 (by omega)
            · apply QLe_frac_right (show 0 < 8 by decide)
              show ((26 : Nat) : Int) * ((8 : Nat) : Int) ≤ ((max 272 effHi : Nat) : Int) * ((1 : Nat) : Int)
              rw [← Int.natCast_mul, ← Int.natCast_mul]
              exact Int.ofNat_le.2 (by omega)
          · have htinLo : ¬ 64 ≤ b.tinLo := by omega
            simp only [h64, ↓reduceIte]
            have h34 : (34 : Q) * Q.frac 256 256 = ⟨34, 1⟩ := rfl
            rw [h34]; refine ⟨by decide, by decide, ?_⟩
            unfold convBwrUB; simp only [htinLo, ↓reduceIte]
            apply QLe_frac_right (show 0 < 8 by decide)
            show ((34 : Nat) : Int) * ((8 : Nat) : Int) ≤ ((max 272 effHi : Nat) : Int) * ((1 : Nat) : Int)
            rw [← Int.natCast_mul, ← Int.natCast_mul]
            exact Int.ofNat_le.2 (by omega)
        exact ⟨hle2.1, hle2.2.1, QLe_trans (QPos_frac _ _ hbw2_p) hle2.2.2 (QLe_maxFrac_right hbw1_p hbw2_p)⟩
      exact boxCnnLat_le c b hb t tin buf 256 256 bwUB.1 bwUB.2 r dr none hin (by decide) (Nat.le_refl _) hbwN hbwD h1 h2
    · simp only [hdef, ↓reduceIte]
      have hmul_id1 : Q.frac 43 2 * Q.frac 256 256 = Q.frac 43 2 := rfl
      have hmul_id2 : (if 64 ≤ tin then (26 : Q) else 34) * Q.frac 256 256 = (if 64 ≤ tin then 26 else 34) := by split <;> rfl
      obtain ⟨hw1_p, hw1_le⟩ := wtScale_conv1_le r t effHi heff
      obtain ⟨hw2_p, hw2_le⟩ := wtScale_conv2_le r t tin b.tinLo effHi hti1 heff
      obtain ⟨ws1_p, ws1_n⟩ := wtScale_pos_of_cal r false t (Q.frac 43 2) (by decide) (by decide)
      have h1 : QPos (Q.frac 43 2 * Q.frac 256 256 * (wsConv r t tin).1) ∧
          0 < (Q.frac 43 2 * Q.frac 256 256 * (wsConv r t tin).1).num ∧
          QLe (Q.frac 43 2 * Q.frac 256 256 * (wsConv r t tin).1) (Q.frac bwUB.1 bwUB.2) := by
        rw [hmul_id1]; unfold wsConv
        exact ⟨hw1_p, QPos_num_mul (by decide) (by decide) ws1_p ws1_n,
          QLe_trans (QPos_frac _ _ hbw1_p) hw1_le (QLe_maxFrac_left hbw1_p hbw2_p)⟩
      have h2 : QPos ((if 64 ≤ tin then 26 else 34) * Q.frac 256 256 * (wsConv r t tin).2) ∧
          0 < ((if 64 ≤ tin then 26 else 34) * Q.frac 256 256 * (wsConv r t tin).2).num ∧
          QLe ((if 64 ≤ tin then 26 else 34) * Q.frac 256 256 * (wsConv r t tin).2) (Q.frac bwUB.1 bwUB.2) := by
        rw [hmul_id2]; unfold wsConv
        have hcal_p : QPos (if 64 ≤ tin then (26 : Q) else 34) := by split <;> decide
        have hcal_n : 0 < (if 64 ≤ tin then (26 : Q) else 34).num := by split <;> decide
        obtain ⟨ws2_p, ws2_n⟩ := wtScale_pos_of_cal r false t (if 64 ≤ tin then 26 else 34) hcal_p hcal_n
        exact ⟨hw2_p, QPos_num_mul hcal_p hcal_n ws2_p ws2_n,
          QLe_trans (QPos_frac _ _ hbw2_p) hw2_le (QLe_maxFrac_right hbw1_p hbw2_p)⟩
      exact boxCnnLat_le c b hb t tin buf 256 256 bwUB.1 bwUB.2 r dr (some (wsConv r t tin)) hin (by decide) (Nat.le_refl _) hbwN hbwD h1 h2
  | tf x =>
    cases x with
    | proj cin cout tok rm =>
      dsimp only [boxLatWide]
      by_cases hdef : r = rdDefault
      · simp only [hdef, ↓reduceIte, anyLat, tLat, tCompute]
        have hlog : Nat.log2 b.tinLo + 9 ≤ Nat.log2 tin + 9 := Nat.add_le_add_right (log2_mono hti1) 9
        have hsa := splitAdd_anti (.proj cin cout tok rm) (by omega) ht2
        have hpr : boxProjRd cin cout tok b bitsHi ≤
            max (max (tok * (ceilDiv cin tin * tin) * (ceilDiv cout t * t) * 100 / (t * tin * 87))
              (2 * (ceilDiv cin tin * tin * (ceilDiv cout t * t) + tok * (ceilDiv cin tin * tin + ceilDiv cout t * t)) * 2560 / (255 * 256)))
              (upsize (2 * (ceilDiv cin tin * tin * (ceilDiv cout t * t) + tok * (ceilDiv cin tin * tin + ceilDiv cout t * t))) t 256) := by
          unfold boxProjRd; simp only
          have hcp : padLo cin b.tinLo b.tinHi ≤ ceilDiv cin tin * tin := padLo_le hti0 hti1 hti2
          have hop : padLo cout b.tLo b.tHi ≤ ceilDiv cout t * t := padLo_le ht0 ht1 ht2
          have hmac : tok * ceilDiv cin b.tinHi * ceilDiv cout b.tHi * 100 / 87 ≤
              tok * (ceilDiv cin tin * tin) * (ceilDiv cout t * t) * 100 / (t * tin * 87) := by
            have hcancel : tok * (ceilDiv cin tin * tin) * (ceilDiv cout t * t) * 100 / (t * tin * 87) =
                tok * ceilDiv cin tin * ceilDiv cout t * 100 / 87 := by
              have e1 : tok * (ceilDiv cin tin * tin) * (ceilDiv cout t * t) * 100 =
                  (t * tin) * (tok * ceilDiv cin tin * ceilDiv cout t * 100) := by ac_rfl
              rw [e1, Nat.mul_div_mul_left _ _ (Nat.mul_pos (by omega) (by omega))]
            rw [hcancel]
            exact Nat.div_le_div_right (Nat.mul_le_mul_right 100
              (Nat.mul_le_mul (Nat.mul_le_mul_left tok (ceilDiv_anti_right (by omega) hti2)) (ceilDiv_anti_right (by omega) ht2)))
          let effHi := min bitsHi (max (16 * b.tHi) b.gwHi)
          let wUB := projBwUB bitsHi effHi
          have hwUB_d : 0 < wUB.2 := by
            dsimp only [wUB]; unfold projBwUB; split
            · decide
            · split
              · decide
              · exact maxFrac_pos (by decide) (by omega)
          have hwUB_n : 0 < wUB.1 := by
            dsimp only [wUB]; unfold projBwUB; split
            · decide
            · split
              · decide
              · exact maxFrac_num_pos (by decide) (by omega)
          have hwUB_ge : 51 * wUB.2 ≤ 2 * wUB.1 := by
            have h256 : 256 ≤ bitsHi := by rw [hdef] at hbits; exact hbits
            have h1 := (wtScale_proj_le rdDefault t bitsHi effHi h256 (by
              have : min rdDefault.bits (if rdDefault.gw = 0 then gemmNative t else rdDefault.gw) ≤ effHi := by
                unfold rdDefault gemmNative; simp only [↓reduceIte]; omega
              exact this)).2
            have hws_def : Q.frac 51 2 * wtScale rdDefault true t (Q.frac 51 2) = ⟨51, 2⟩ := by
              unfold wtScale rdDefault; simp only [↓reduceIte]
              have hnot1 : ¬ 256 < min 256 (gemmNative t) := by omega
              simp [hnot1]; rfl
            rw [hws_def] at h1
            have h2 := QLe_trans (QPos_frac wUB.1 wUB.2 hwUB_d) h1 (QLe_of_QEq (QEq_frac wUB.1 wUB.2 hwUB_d))
            change (51 : Int) * (wUB.2 : Int) ≤ (wUB.1 : Int) * 2 at h2
            omega
          have hbw : (2 * padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi * wUB.2 * 51 +
                2 * tok * (padLo cin b.tinLo b.tinHi + padLo cout b.tLo b.tHi) * 2 * wUB.1) / (wUB.1 * 51) ≤
              2 * (ceilDiv cin tin * tin * (ceilDiv cout t * t) + tok * (ceilDiv cin tin * tin + ceilDiv cout t * t)) * 2560 / (255 * 256) := by
            have h51_simp : 2 * (ceilDiv cin tin * tin * (ceilDiv cout t * t) + tok * (ceilDiv cin tin * tin + ceilDiv cout t * t)) * 2560 / (255 * 256) =
                (2 * (ceilDiv cin tin * tin * (ceilDiv cout t * t) + tok * (ceilDiv cin tin * tin + ceilDiv cout t * t)) * 2) / 51 := by
              let M := 2 * (ceilDiv cin tin * tin * (ceilDiv cout t * t) + tok * (ceilDiv cin tin * tin + ceilDiv cout t * t))
              have e1 : M * 2560 = 1280 * (M * 2) := by omega
              have e2 : 255 * 256 = 1280 * 51 := by decide
              exact Eq.trans (by rw [e1, e2]) (Nat.mul_div_mul_left _ _ (by decide))
            rw [h51_simp]
            have hnum : 2 * padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi * wUB.2 * 51 +
                2 * tok * (padLo cin b.tinLo b.tinHi + padLo cout b.tLo b.tHi) * 2 * wUB.1 ≤
                wUB.1 * (2 * (ceilDiv cin tin * tin * (ceilDiv cout t * t) + tok * (ceilDiv cin tin * tin + ceilDiv cout t * t)) * 2) := by
              have hp1 := Nat.mul_le_mul_left (2 * padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi) hwUB_ge
              have hp2 := Nat.mul_le_mul hcp hop
              have hp3 := Nat.mul_le_mul_left tok (Nat.add_le_add hcp hop)
              have e1 : 2 * padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi * wUB.2 * 51 =
                  2 * padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi * (51 * wUB.2) := by ac_rfl
              have e2 : 2 * padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi * (2 * wUB.1) +
                  2 * tok * (padLo cin b.tinLo b.tinHi + padLo cout b.tLo b.tHi) * 2 * wUB.1 =
                  wUB.1 * (2 * (padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi + tok * (padLo cin b.tinLo b.tinHi + padLo cout b.tLo b.tHi)) * 2) := by
                have ea : 2 * padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi * (2 * wUB.1) =
                    wUB.1 * (2 * (padLo cin b.tinLo b.tinHi * padLo cout b.tLo b.tHi) * 2) := by ac_rfl
                have eb : 2 * tok * (padLo cin b.tinLo b.tinHi + padLo cout b.tLo b.tHi) * 2 * wUB.1 =
                    wUB.1 * (2 * (tok * (padLo cin b.tinLo b.tinHi + padLo cout b.tLo b.tHi)) * 2) := by ac_rfl
                rw [ea, eb, ← Nat.mul_add, ← Nat.add_mul, ← Nat.mul_add]
              have hp4 := Nat.mul_le_mul_left wUB.1 (Nat.mul_le_mul_right 2 (Nat.mul_le_mul_left 2 (Nat.add_le_add hp2 hp3)))
              omega
            have hdiv1 := Nat.div_le_div_right (c := wUB.1 * 51) hnum
            rwa [Nat.mul_div_mul_left _ _ hwUB_n] at hdiv1
          exact Nat.le_trans (Nat.max_le.2 ⟨Nat.le_trans hmac (Nat.le_max_left _ _), Nat.le_trans hbw (Nat.le_max_right _ _)⟩) (Nat.le_max_left _ _)
        have hm : max (boxProjRd cin cout tok b bitsHi) (Nat.log2 b.tinLo + 9) ≤ max _ (Nat.log2 tin + 9) :=
          Nat.max_le.2 ⟨Nat.le_trans hpr (Nat.le_max_left _ _), Nat.le_trans hlog (Nat.le_max_right _ _)⟩
        exact Nat.add_le_add hm hsa
      · simp only [hdef, ↓reduceIte]
        have hpr := boxProjRd_le cin cout tok b hb t tin bitsHi r
          ⟨hin.1, hin.2.1, hin.2.2.1, hin.2.2.2.1, Nat.le_refl _, hb.2.2.2.2.2.1, hin.2.2.2.2.2.2⟩ hbits
        have hlog : Nat.log2 b.tinLo + 9 ≤ Nat.log2 tin + 9 := Nat.add_le_add_right (log2_mono hti1) 9
        have hsa := splitAdd_anti (.proj cin cout tok rm) (by omega) ht2
        exact Nat.add_le_add (Nat.max_le.2 ⟨Nat.le_trans hpr (Nat.le_max_left _ _), Nat.le_trans hlog (Nat.le_max_right _ _)⟩) hsa
    | mvm _ _ _ _ _ _ _ _ | softmax _ _ _ | ln _ _ | elem _ _ _ _ _ | skip =>
      dsimp only [boxLatWide]
      by_cases hdef : r = rdDefault <;> simp only [hdef, ↓reduceIte, anyLat] <;>
        exact boxTfLat_le _ b hb t tin 256 256 256 r ⟨hin.1, hin.2.1, hin.2.2.1, hin.2.2.2.1, Nat.le_refl _, hb.2.2.2.2.2.1, hin.2.2.2.2.2.2⟩ (by decide) (Nat.le_refl _) (Nat.le_refl _)

def boxLatNarrow (l : AnyLayer) (b : EngBox) (bitsLo bitsHi : Nat) : Nat :=
  let portLo := portBits l b.tLo
  if bitsHi < portLo then
    boxAnyLat l b bitsLo bitsHi
  else
    min (boxAnyLat l b bitsLo 256) (2 ^ 53)

/-- ★Sound box/interval lower bound over the REAL non-monotonic `DseRd.layerBestRd`.
    Covers ALL 11 `AnyLayer` constructors and BOTH `r.bits < 256` and `r.bits ≥ 256`. -/
def boxLayerLB (l : AnyLayer) (b : EngBox) (bitsLo bitsHi : Nat) : Nat :=
  if bitsHi < 256 then
    boxLatNarrow l b bitsLo bitsHi
  else if 256 ≤ bitsLo then
    boxLatWide l b bitsHi
  else
    min (boxLatNarrow l b bitsLo 255) (boxLatWide l b bitsHi)

theorem portBits_mono (l : AnyLayer) {t1 t2 : Nat} (h : t1 ≤ t2) : portBits l t1 ≤ portBits l t2 := by
  cases l <;> simp only [portBits] <;> omega

theorem boxLatNarrow_le (l : AnyLayer) (b : EngBox) (hb : EngBoxValid b) (t tin buf bitsLo bitsHi : Nat)
    (r : Rd) (dr : Bool) (hin : InEngBox b t tin buf r)
    (hbv : BitsValid bitsLo bitsHi) (hbi : InBits bitsLo bitsHi r.bits) (h256 : r.bits < 256) :
    boxLatNarrow l b bitsLo bitsHi ≤ latRd l t tin buf r dr := by
  unfold latRd
  simp only [h256, ↓reduceIte]
  have hport_le : portBits l b.tLo ≤ portBits l t := portBits_mono l hin.1
  unfold boxLatNarrow
  simp only
  by_cases hlt_p : bitsHi < portBits l b.tLo
  · simp only [hlt_p, ↓reduceIte]
    have hlt_r : r.bits < portBits l t := by omega
    simp only [hlt_r, ↓reduceIte]
    have hcn := boxAnyLat_le l b hb t tin buf r.bits bitsLo bitsHi r dr hin hbv.1 hbi.1 hbi.2
    split
    · split
      · exact Nat.le_trans hcn (Nat.le_max_left _ _)
      · exact Nat.le_trans hcn (Nat.le_max_left _ _)
    · exact hcn
  · simp only [hlt_p, ↓reduceIte]
    by_cases hlt_r : r.bits < portBits l t
    · simp only [hlt_r, ↓reduceIte]
      have hcn := boxAnyLat_le l b hb t tin buf r.bits bitsLo 256 r dr hin hbv.1 hbi.1 (by omega)
      have hmin : min (boxAnyLat l b bitsLo 256) (2 ^ 53) ≤ anyLat l t tin buf r.bits dr :=
        Nat.le_trans (Nat.min_le_left _ _) hcn
      split
      · split
        · exact Nat.le_trans hmin (Nat.le_max_left _ _)
        · exact Nat.le_trans hmin (Nat.le_max_left _ _)
      · exact hmin
    · simp only [hlt_r, ↓reduceIte]
      have hc := boxAnyLat_le l b hb t tin buf 256 bitsLo 256 r dr hin hbv.1 (by omega) (Nat.le_refl 256)
      split
      · rename_i hcond
        split
        · let c := anyLat l t tin buf 256 dr
          let d := dmaTot l t tin buf 256 dr
          let fr := Q.min 1 (fl (Q.frac d c))
          have hfr_nn : QNonneg fr := QNonneg_min (by decide) (fl_nonneg (QNonneg_frac d c hcond.2))
          have hpen_nn : QNonneg (fl (fPen * fr)) := fl_nonneg (QNonneg_mul fPen_nonneg hfr_nn)
          obtain ⟨h1p, h1le⟩ := QLe_one_add_nonneg hpen_nn
          obtain ⟨hyp, hyle⟩ := fl_ge_nat 1 (1 + fl (fPen * fr)) h1p h1le
          have hmin1 : min 1 (2 ^ 53) = 1 := by decide
          rw [hmin1] at hyle
          exact pyRound_fl_mul_ge hc hyp hyle
        · exact Nat.le_trans (Nat.min_le_left _ _) hc
      · exact Nat.le_trans (Nat.min_le_left _ _) hc

/-- ★★MAIN LAYER BOUND THEOREM: `boxLayerLB` is a sound lower bound on `DseRd.layerBestRd`
    for EVERY point `(c, r)` in the box `(b, bitsLo, bitsHi)`! -/
theorem boxLayerLB_le (l : AnyLayer) (b : EngBox) (bitsLo bitsHi : Nat)
    (hb : EngBoxValid b) (hbv : BitsValid bitsLo bitsHi)
    (c : Cand) (r : Rd) (hin : InEngBox b c.1 c.2.1 c.2.2 r) (hbi : InBits bitsLo bitsHi r.bits) :
    boxLayerLB l b bitsLo bitsHi ≤ layerBestRd l c.1 c.2.1 c.2.2 r := by
  unfold layerBestRd
  suffices h : ∀ dr : Bool, boxLayerLB l b bitsLo bitsHi ≤ latRd l c.1 c.2.1 c.2.2 r dr by
    exact Nat.le_min.2 ⟨h false, h true⟩
  intro dr
  unfold boxLayerLB
  by_cases h1 : bitsHi < 256
  · simp only [h1, ↓reduceIte]
    exact boxLatNarrow_le l b hb c.1 c.2.1 c.2.2 bitsLo bitsHi r dr hin hbv hbi (by omega)
  · simp only [h1, ↓reduceIte]
    by_cases h2 : 256 ≤ bitsLo
    · simp only [h2, ↓reduceIte]
      have hge : ¬ r.bits < 256 := by omega
      unfold latRd; simp only [hge, ↓reduceIte]
      exact boxLatWide_le l b hb c.1 c.2.1 c.2.2 bitsHi r dr hin hbi.2
    · simp only [h2, ↓reduceIte]
      by_cases hrb : r.bits < 256
      · have hnar := boxLatNarrow_le l b hb c.1 c.2.1 c.2.2 bitsLo 255 r dr hin ⟨hbv.1, by omega⟩ ⟨hbi.1, by omega⟩ hrb
        exact Nat.le_trans (Nat.min_le_left _ _) hnar
      · unfold latRd; simp only [hrb, ↓reduceIte]
        have hwid := boxLatWide_le l b hb c.1 c.2.1 c.2.2 bitsHi r dr hin hbi.2
        exact Nat.le_trans (Nat.min_le_right _ _) hwid

/-- Prefix box lower bound: sum `boxLayerLB` over top-`k` ranked layers (`rank[i] < k`). -/
def boxPrefixLB (rank : List Nat) (k : Nat) (ls : List AnyLayer) (b : EngBox) (bitsLo bitsHi : Nat) : Nat :=
  (ls.zip rank).foldl (fun acc p => acc + if p.2 < k then boxLayerLB p.1 b bitsLo bitsHi else 0) 0

theorem foldl_add_ge_init {α : Type} (f : α → Nat) : ∀ (l : List α) (b : Nat), b ≤ l.foldl (fun acc x => acc + f x) b
  | [], _ => Nat.le_refl _
  | x :: xs, b => by
    simp only [List.foldl_cons]
    exact Nat.le_trans (Nat.le_add_right _ _) (foldl_add_ge_init f xs _)

theorem boxPrefixLB_le_aux (b : EngBox) (bitsLo bitsHi k : Nat) (hb : EngBoxValid b) (hbv : BitsValid bitsLo bitsHi)
    (x : Cand × Rd) (hin : InEngBox b x.1.1 x.1.2.1 x.1.2.2 x.2) (hbi : InBits bitsLo bitsHi x.2.bits) :
    ∀ (ls : List AnyLayer) (rank : List Nat) (a c : Nat), a ≤ c →
      (ls.zip rank).foldl (fun acc p => acc + if p.2 < k then boxLayerLB p.1 b bitsLo bitsHi else 0) a ≤
      ls.foldl (fun acc l => acc + layerBestRd l x.1.1 x.1.2.1 x.1.2.2 x.2) c
  | [], _, _, _, h => by simpa using h
  | l :: ls, [], a, c, h => by
    simp only [List.zip_nil_right, List.foldl_nil, List.foldl_cons]
    exact Nat.le_trans h (Nat.le_trans (Nat.le_add_right _ _) (foldl_add_ge_init _ ls _))
  | l :: ls, q :: rank, a, c, h => by
    simp only [List.zip_cons_cons, List.foldl_cons]
    apply boxPrefixLB_le_aux b bitsLo bitsHi k hb hbv x hin hbi ls rank
    split
    · exact Nat.add_le_add h (boxLayerLB_le l b bitsLo bitsHi hb hbv x.1 x.2 hin hbi)
    · omega

/-- ★★PREFIX BOX LOWER BOUND THEOREM: summing `boxLayerLB` over top-`k` ranked layers
    is `≤ DseRd.netCostRd ls x` for EVERY point `x` in the box! -/
theorem boxPrefixLB_le (rank : List Nat) (k : Nat) (ls : List AnyLayer) (b : EngBox) (bitsLo bitsHi : Nat)
    (hb : EngBoxValid b) (hbv : BitsValid bitsLo bitsHi)
    (x : Cand × Rd) (hin : InEngBox b x.1.1 x.1.2.1 x.1.2.2 x.2) (hbi : InBits bitsLo bitsHi x.2.bits) :
    boxPrefixLB rank k ls b bitsLo bitsHi ≤ netCostRd ls x :=
  boxPrefixLB_le_aux b bitsLo bitsHi k hb hbv x hin hbi ls rank 0 0 (Nat.le_refl 0)

/-! ## 6. Sound Box-Level Resource Lower Bounds (`engLutLB`, `engDspLB`, `rdLut256LB`) -/

theorem roundHE_le_div_succ (n d : Nat) : roundHE n d ≤ n / d + 1 := by
  unfold roundHE; simp only
  split
  · omega
  · split
    · omega
    · split <;> omega

theorem roundHE_mono {a b d : Nat} (_hd : 0 < d) (h : a ≤ b) : roundHE a d ≤ roundHE b d := by
  have hdiv : a / d ≤ b / d := Nat.div_le_div_right h
  by_cases hlt : a / d < b / d
  · exact Nat.le_trans (roundHE_le_div_succ a d) (Nat.le_trans hlt (roundHE_ge b d))
  · have heq : a / d = b / d := by omega
    have ha := Nat.div_add_mod a d
    have hb := Nat.div_add_mod b d
    have hrem : a % d ≤ b % d := by rw [heq] at ha; omega
    unfold roundHE; simp only [heq]
    split <;> split <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> omega

def minList (init : Nat) (xs : List Nat) : Nat := xs.foldl min init

theorem minList_le_init : ∀ (xs : List Nat) (init : Nat), minList init xs ≤ init
  | [], _ => Nat.le_refl _
  | x :: xs, init => Nat.le_trans (minList_le_init xs (min init x)) (Nat.min_le_left init x)

theorem minList_le_mem : ∀ (xs : List Nat) (init x : Nat), x ∈ xs → minList init xs ≤ x
  | [], _, _, hx => by simp at hx
  | y :: xs, init, x, hx => by
    rcases List.mem_cons.1 hx with rfl | hmem
    · exact Nat.le_trans (minList_le_init xs (min init x)) (Nat.min_le_right init x)
    · exact minList_le_mem xs (min init y) x hmem

def engLutCands (p : Prec) (dw : Bool) (tLo tHi tinLo tinHi : Nat) : List Nat :=
  (if p = .int8 ∧ dw = true ∧ tLo ≤ 32 ∧ 32 ≤ tHi ∧ tinLo ≤ 32 ∧ 32 ≤ tinHi then [calSocBase .int8 + 125897] else []) ++
  (if p = .int8 ∧ tLo ≤ 32 ∧ 32 ≤ tHi ∧ tinLo ≤ 32 ∧ 32 ≤ tinHi then [calSocBase .int8 + 91406 + dwLut dw] else []) ++
  (if p = .int8 ∧ tLo ≤ 32 ∧ 32 ≤ tHi ∧ tinLo ≤ 64 ∧ 64 ≤ tinHi then [calSocBase .int8 + 112287 + dwLut dw] else []) ++
  (if p = .fp16 ∧ tLo ≤ 16 ∧ 16 ≤ tHi ∧ tinLo ≤ 16 ∧ 16 ≤ tinHi then [calSocBase .fp16 + 157330 + dwLut dw] else []) ++
  (if p = .fp16 ∧ tLo ≤ 8 ∧ 8 ≤ tHi ∧ tinLo ≤ 8 ∧ 8 ≤ tinHi then [calSocBase .fp16 + 89727 + dwLut dw] else []) ++
  (if p = .int8 ∧ tLo * tinLo ≤ 2048 ∧ 1024 ≤ tHi * tinHi then
    [(100 * calSocBase .int8 + 2039 * max 1024 (tLo * tinLo) + 7052700 + 100 * dwLut dw) / 100] else [])

/-- Sound box lower bound on non-monotonic `Dse.socLut p dw t tin` over `[tLo, tHi] × [tinLo, tinHi]`. -/
def engLutLB (p : Prec) (dw : Bool) (tLo tHi tinLo tinHi : Nat) : Nat :=
  if tLo = tHi ∧ tinLo = tinHi then socLut p dw tLo tinLo
  else minList (legacyLut p tLo) (engLutCands p dw tLo tHi tinLo tinHi)

theorem mem_if_singleton {P : Prop} [Decidable P] {x : Nat} (h : P) : x ∈ (if P then [x] else []) := by
  rw [ite_eq_left h]; exact List.mem_cons_self

theorem opt_getD_some {α : Type} (a b : α) : (some a).getD b = a := rfl
theorem opt_getD_none {α : Type} (b : α) : (none : Option α).getD b = b := rfl

theorem calLut_cases (p : Prec) (dw : Bool) (t tin : Nat) :
    socLut p dw t tin = legacyLut p t ∨
    (p = .int8 ∧ dw = true ∧ t = 32 ∧ tin = 32 ∧ socLut p dw t tin = calSocBase .int8 + 125897) ∨
    (p = .int8 ∧ t = 32 ∧ tin = 32 ∧ socLut p dw t tin = calSocBase .int8 + 91406 + dwLut dw) ∨
    (p = .int8 ∧ t = 32 ∧ tin = 64 ∧ socLut p dw t tin = calSocBase .int8 + 112287 + dwLut dw) ∨
    (p = .fp16 ∧ t = 16 ∧ tin = 16 ∧ socLut p dw t tin = calSocBase .fp16 + 157330 + dwLut dw) ∨
    (p = .fp16 ∧ t = 8 ∧ tin = 8 ∧ socLut p dw t tin = calSocBase .fp16 + 89727 + dwLut dw) ∨
    (p = .int8 ∧ 1024 ≤ t * tin ∧ t * tin ≤ 2048 ∧
      socLut p dw t tin = (100 * calSocBase .int8 + 2039 * (t * tin) + 7052700 + 100 * dwLut dw) / 100) := by
  by_cases h0 : p = .int8 ∧ dw = true ∧ t = 32 ∧ tin = 32
  · have hcl : calLut p dw t tin = some (calSocBase p + 125897) := by unfold calLut; rw [ite_eq_left h0]
    right; left; refine ⟨h0.1, h0.2.1, h0.2.2.1, h0.2.2.2, ?_⟩
    unfold socLut; rw [hcl, opt_getD_some, h0.1]
  · cases hca : calAcc p t tin with
    | some b =>
      have hcl : calLut p dw t tin = some (calSocBase p + b + dwLut dw) := by
        unfold calLut; rw [ite_eq_right h0, hca]
      have hsoc : socLut p dw t tin = calSocBase p + b + dwLut dw := by
        unfold socLut; rw [hcl, opt_getD_some]
      unfold calAcc at hca
      split at hca
      · rename_i h1; cases hca
        right; right; left; refine ⟨h1.1, h1.2.1, h1.2.2, ?_⟩; rw [hsoc, h1.1]
      · split at hca
        · rename_i h2; cases hca
          right; right; right; left; refine ⟨h2.1, h2.2.1, h2.2.2, ?_⟩; rw [hsoc, h2.1]
        · split at hca
          · rename_i h3; cases hca
            right; right; right; right; left; refine ⟨h3.1, h3.2.1, h3.2.2, ?_⟩; rw [hsoc, h3.1]
          · split at hca
            · rename_i h4; cases hca
              right; right; right; right; right; left; refine ⟨h4.1, h4.2.1, h4.2.2, ?_⟩; rw [hsoc, h4.1]
            · cases hca
    | none =>
      by_cases h5 : p = .int8 ∧ 1024 ≤ t * tin ∧ t * tin ≤ 2048
      · have hcl : calLut p dw t tin = some ((100 * calSocBase p + 2039 * (t * tin) + 7052700 + 100 * dwLut dw) / 100) := by
          unfold calLut; rw [ite_eq_right h0, hca]; dsimp only; rw [ite_eq_left h5]
        right; right; right; right; right; right
        refine ⟨h5.1, h5.2.1, h5.2.2, ?_⟩
        unfold socLut; rw [hcl, opt_getD_some, h5.1]
      · have hcl : calLut p dw t tin = none := by
          unfold calLut; rw [ite_eq_right h0, hca]; dsimp only; rw [ite_eq_right h5]
        left; unfold socLut; rw [hcl, opt_getD_none]

theorem engLutLB_le (p : Prec) (dw : Bool) (tLo tHi tinLo tinHi t tin : Nat)
    (ht1 : tLo ≤ t) (ht2 : t ≤ tHi) (hti1 : tinLo ≤ tin) (hti2 : tin ≤ tinHi) :
    engLutLB p dw tLo tHi tinLo tinHi ≤ socLut p dw t tin := by
  unfold engLutLB
  split
  · rename_i hsing
    have : t = tLo := by omega
    have : tin = tinLo := by omega
    subst_vars; exact Nat.le_refl _
  · rcases calLut_cases p dw t tin with hleg | ⟨rfl, rfl, rfl, rfl, heq⟩ | ⟨rfl, rfl, rfl, heq⟩ |
        ⟨rfl, rfl, rfl, heq⟩ | ⟨rfl, rfl, rfl, heq⟩ | ⟨rfl, rfl, rfl, heq⟩ | ⟨rfl, hpe1, hpe2, heq⟩
    · rw [hleg]; exact Nat.le_trans (minList_le_init _ _) (legacy_mono p ht1)
    · rw [heq]
      exact minList_le_mem _ _ _ (List.mem_append_left _ (List.mem_append_left _ (List.mem_append_left _
        (List.mem_append_left _ (List.mem_append_left _ (mem_if_singleton ⟨rfl, rfl, ht1, ht2, hti1, hti2⟩))))))
    · rw [heq]
      exact minList_le_mem _ _ _ (List.mem_append_left _ (List.mem_append_left _ (List.mem_append_left _
        (List.mem_append_left _ (List.mem_append_right _ (mem_if_singleton ⟨rfl, ht1, ht2, hti1, hti2⟩))))))
    · rw [heq]
      exact minList_le_mem _ _ _ (List.mem_append_left _ (List.mem_append_left _ (List.mem_append_left _
        (List.mem_append_right _ (mem_if_singleton ⟨rfl, ht1, ht2, hti1, hti2⟩)))))
    · rw [heq]
      exact minList_le_mem _ _ _ (List.mem_append_left _ (List.mem_append_left _
        (List.mem_append_right _ (mem_if_singleton ⟨rfl, ht1, ht2, hti1, hti2⟩))))
    · rw [heq]
      exact minList_le_mem _ _ _ (List.mem_append_left _
        (List.mem_append_right _ (mem_if_singleton ⟨rfl, ht1, ht2, hti1, hti2⟩)))
    · rw [heq]
      have hlo : tLo * tinLo ≤ t * tin := Nat.mul_le_mul ht1 hti1
      have hhi : t * tin ≤ tHi * tinHi := Nat.mul_le_mul ht2 hti2
      have hmem : (100 * calSocBase .int8 + 2039 * max 1024 (tLo * tinLo) + 7052700 + 100 * dwLut dw) / 100 ∈
          engLutCands .int8 dw tLo tHi tinLo tinHi :=
        List.mem_append_right _ (mem_if_singleton ⟨rfl, Nat.le_trans hlo hpe2, Nat.le_trans hpe1 hhi⟩)
      have hm : 2039 * max 1024 (tLo * tinLo) ≤ 2039 * (t * tin) :=
        Nat.mul_le_mul_left 2039 (Nat.max_le.2 ⟨hpe1, hlo⟩)
      have hdiv : (100 * calSocBase .int8 + 2039 * max 1024 (tLo * tinLo) + 7052700 + 100 * dwLut dw) / 100 ≤
          (100 * calSocBase .int8 + 2039 * (t * tin) + 7052700 + 100 * dwLut dw) / 100 :=
        Nat.div_le_div_right
          (Nat.add_le_add_right (Nat.add_le_add_right (Nat.add_le_add_left hm (100 * calSocBase .int8)) 7052700) (100 * dwLut dw))
      exact Nat.le_trans (minList_le_mem _ _ _ hmem) hdiv

def engDspCands (tLo tHi tinLo tinHi : Nat) : List Nat :=
  (if tLo ≤ 8 ∧ 8 ≤ tHi ∧ tinLo ≤ 8 ∧ 8 ≤ tinHi then [238] else []) ++
  (if tLo ≤ 16 ∧ 16 ≤ tHi ∧ tinLo ≤ 16 ∧ 16 ≤ tinHi then [542] else []) ++
  (if tLo ≤ 32 ∧ 32 ≤ tHi ∧ tinLo ≤ 32 ∧ 32 ≤ tinHi then [1534] else [])

/-- Sound box lower bound on `Dse.socDsp p t tin` over `[tLo, tHi] × [tinLo, tinHi]`. -/
def engDspLB (p : Prec) (tLo tHi tinLo tinHi : Nat) : Nat :=
  if tLo = tHi ∧ tinLo = tinHi then socDsp p tLo tinLo
  else match p with
    | .int8 => socDsp .int8 tLo tinLo
    | .fp16 => minList (roundHE (542 * (tLo * tinLo)) 256) (engDspCands tLo tHi tinLo tinHi)

theorem engDspLB_le (p : Prec) (tLo tHi tinLo tinHi t tin : Nat)
    (ht1 : tLo ≤ t) (ht2 : t ≤ tHi) (hti1 : tinLo ≤ tin) (hti2 : tin ≤ tinHi) :
    engDspLB p tLo tHi tinLo tinHi ≤ socDsp p t tin := by
  unfold engDspLB
  split
  · rename_i hsing
    have : t = tLo := by omega
    have : tin = tinLo := by omega
    subst_vars; exact Nat.le_refl _
  · cases p with
    | int8 => exact socDsp_int8_mono ht1 hti1
    | fp16 =>
      unfold socDsp; dsimp only
      split
      · rename_i h8
        have ht : t = 8 := h8.2; have hti : tin = 8 := h8.1.symm.trans h8.2
        have hc : tLo ≤ 8 ∧ 8 ≤ tHi ∧ tinLo ≤ 8 ∧ 8 ≤ tinHi := ⟨ht ▸ ht1, ht ▸ ht2, hti ▸ hti1, hti ▸ hti2⟩
        exact minList_le_mem _ _ 238 (List.mem_append_left _ (List.mem_append_left _ (mem_if_singleton hc)))
      · split
        · rename_i h16
          have ht : t = 16 := h16.2; have hti : tin = 16 := h16.1.symm.trans h16.2
          have hc : tLo ≤ 16 ∧ 16 ≤ tHi ∧ tinLo ≤ 16 ∧ 16 ≤ tinHi := ⟨ht ▸ ht1, ht ▸ ht2, hti ▸ hti1, hti ▸ hti2⟩
          exact minList_le_mem _ _ 542 (List.mem_append_left _ (List.mem_append_right _ (mem_if_singleton hc)))
        · split
          · rename_i h32
            have ht : t = 32 := h32.2; have hti : tin = 32 := h32.1.symm.trans h32.2
            have hc : tLo ≤ 32 ∧ 32 ≤ tHi ∧ tinLo ≤ 32 ∧ 32 ≤ tinHi := ⟨ht ▸ ht1, ht ▸ ht2, hti ▸ hti1, hti ▸ hti2⟩
            exact minList_le_mem _ _ 1534 (List.mem_append_right _ (mem_if_singleton hc))
          · exact Nat.le_trans (minList_le_init _ _)
              (roundHE_mono (d := 256) (by decide) (Nat.mul_le_mul_left 542 (Nat.mul_le_mul ht1 hti1)))

def narrowLut256LB (bitsLo bitsHi : Nat) : Int :=
  if bitsLo = bitsHi then 256 * (areaNarrow bitsLo).lut
  else if bitsLo ≤ 128 ∧ 128 ≤ bitsHi then 256 * (-1247)
  else if bitsLo ≤ 64 ∧ 64 ≤ bitsHi then 256 * (-1148)
  else 0

theorem narrowLut256LB_le (bitsLo bitsHi bits : Nat) (h1 : bitsLo ≤ bits) (h2 : bits ≤ bitsHi) :
    narrowLut256LB bitsLo bitsHi ≤ 256 * (areaNarrow bits).lut := by
  unfold narrowLut256LB
  split
  · rename_i heq; have hb : bits = bitsLo := by omega
    rw [hb]; exact Int.le_refl _
  · by_cases h128 : bits = 128
    · subst h128
      have hc : bitsLo ≤ 128 ∧ 128 ≤ bitsHi := ⟨h1, h2⟩
      rw [ite_eq_left hc]; decide
    · by_cases h64 : bits = 64
      · subst h64
        split
        · decide
        · have hc : bitsLo ≤ 64 ∧ 64 ≤ bitsHi := ⟨h1, h2⟩
          rw [ite_eq_left hc]; decide
      · have han : (areaNarrow bits).lut = 0 := by
          unfold areaNarrow; split
          · omega
          · omega
          · rfl
        rw [han]
        split
        · decide
        · split <;> decide

def wideLut256LB (bitsLo tLo gmLo cwLo : Nat) : Int :=
  (if 256 < bitsLo then 256 * 3700 else 0) +
  (if 0 < gmLo then 1706 * (16 * (tLo : Int)) else 0) +
  320 * ((cwLo : Int) - 256)

def rdLut256LB (bitsLo bitsHi tLo gmLo cwLo : Nat) : Int :=
  if bitsHi < 256 then narrowLut256LB bitsLo bitsHi
  else if 256 ≤ bitsLo then wideLut256LB bitsLo tLo gmLo cwLo
  else min (narrowLut256LB bitsLo 255) (wideLut256LB 256 tLo gmLo cwLo)

theorem rdLut256LB_le (bitsLo bitsHi tLo gmLo cwLo bits t gm cw : Nat)
    (hb1 : bitsLo ≤ bits) (hb2 : bits ≤ bitsHi) (ht1 : tLo ≤ t) (hg1 : gmLo ≤ gm) (hc1 : cwLo ≤ cw) :
    rdLut256LB bitsLo bitsHi tLo gmLo cwLo ≤
      (rdArea256 ⟨bits, if gm == 0 then 0 else 32 * t, cw⟩ t false).lut := by
  have hwide : ∀ bl, bl ≤ bits → 256 ≤ bits →
      wideLut256LB bl tLo gmLo cwLo ≤ (rdArea256 ⟨bits, if gm == 0 then 0 else 32 * t, cw⟩ t false).lut := by
    intro bl hbl h256
    have hnot : ¬ bits < 256 := by omega
    unfold rdArea256 wideLut256LB Area.add Area.scale area512 areaGemm256 areaConv256 gemmNative
    simp only [hnot, ↓reduceIte, Bool.not_false, Bool.and_true]
    have h0 : (if 256 < bl then (256 : Int) * 3700 else 0) ≤
        (if (decide (256 < bits)) = true then ({ lut := 256 * 3700, ff := 256 * 4000, dsp := 256 * 0, bram := 256 * 16 } : Area)
         else ⟨0, 0, 0, 0⟩).lut := by
      by_cases hb : 256 < bits
      · simp only [hb, decide_true, ↓reduceIte]; split <;> decide
      · have hbl' : ¬ 256 < bl := by omega
        simp only [hb, hbl', decide_false, Bool.false_eq_true, ↓reduceIte]; decide
    have hg : (if 0 < gmLo then (1706 : Int) * (16 * (tLo : Int)) else 0) ≤
        (if (if (gm == 0) = true then 0 else 32 * t) = 0 then ({ lut := 0, ff := 0, dsp := 0, bram := 0 } : Area)
         else { lut := (((if (gm == 0) = true then 0 else 32 * t : Nat) : Int) - ((16 * t : Nat) : Int)) * 1706,
                ff := (((if (gm == 0) = true then 0 else 32 * t : Nat) : Int) - ((16 * t : Nat) : Int)) * 315,
                dsp := (((if (gm == 0) = true then 0 else 32 * t : Nat) : Int) - ((16 * t : Nat) : Int)) * 0,
                bram := (((if (gm == 0) = true then 0 else 32 * t : Nat) : Int) - ((16 * t : Nat) : Int)) * 0 }).lut := by
      cases gm with
      | zero =>
        have hgm0 : ¬ 0 < gmLo := by omega
        simp only [hgm0, beq_self_eq_true, ↓reduceIte]; exact Int.le_refl _
      | succ k =>
        have hne_b : (k + 1 == 0) = false := by simp
        simp only [hne_b, Bool.false_eq_true, ↓reduceIte]
        by_cases ht0 : t = 0
        · subst ht0
          have htlo0 : tLo = 0 := by omega
          rw [htlo0]; simp
        · have hne : 32 * t ≠ 0 := by omega
          rw [ite_eq_right hne]
          simp only [Int.natCast_mul]
          split <;> omega
    omega
  unfold rdLut256LB
  split
  · rename_i hlt
    have hblt : bits < 256 := by omega
    unfold rdArea256 Area.scale; simp only [hblt, ↓reduceIte]
    exact narrowLut256LB_le bitsLo bitsHi bits hb1 hb2
  · split
    · rename_i hge
      exact hwide bitsLo hb1 (by omega)
    · by_cases hblt : bits < 256
      · unfold rdArea256 Area.scale; simp only [hblt, ↓reduceIte]
        exact Int.le_trans (Int.min_le_left _ _) (narrowLut256LB_le bitsLo 255 bits hb1 (by omega))
      · exact Int.le_trans (Int.min_le_right _ _) (hwide 256 (by omega) (by omega))

theorem rdArea256_dsp_zero (r : Rd) (t : Nat) (mx : Bool) : (rdArea256 r t mx).dsp = 0 := by
  unfold rdArea256 Area.add Area.scale area512 areaGemm256 areaConv256 areaNarrow
  split
  · split <;> simp
  · split <;> split <;> simp

/-! ## 7. Heterogeneous Multi-Engine SoC Cartesian Grid & Whole-Box Infeasibility -/

/-- Specification of one accelerator engine inside a heterogeneous multi-engine AI SoC. -/
structure EngSpec where
  prec : Prec
  dw : Bool
  tun : Bool
  mi : MInfo
  layers : List AnyLayer
  deriving Repr, Inhabited

/-- Discrete axis-index point in a `D`-dimensional Cartesian grid (`D = 1 + 5 * E`). -/
abbrev IdxPt := List Nat

/-- Closed axis-aligned box `[lo, hi]` in index coordinates. -/
abbrev IdxBox := List (Nat × Nat)

/-- Static user rule or learned conflict cut expressed as a forbidden index box. -/
abbrev ForbidBox := IdxBox

/-- A heterogeneous multi-engine AI SoC DSE instance sharing platform bus `axes[0]` and board budget.
    Stored in `O(E + ∑|layers|)` space regardless of Cartesian product size `|D|` (even `> 10^6`). -/
structure SocInst where
  board : Board
  axes : List (List Nat)
  specs : List EngSpec
  rules : List ForbidBox
  cuts : List ForbidBox
  deriving Repr, Inhabited

/-- Evaluated record of a single SoC configuration. -/
structure SocRec where
  pt : IdxPt
  idx : Nat
  bits : Nat
  val : Nat
  luteq4 : Option Nat
  deriving Repr, DecidableEq, Inhabited

def keyS (r : SocRec) : Dse.Key := (r.val, r.luteq4)

/-- Closed interval membership in index coordinates. -/
def inIdxBox : IdxBox → IdxPt → Bool
  | [], [] => true
  | (lo, hi) :: bs, x :: xs => decide (lo ≤ x && x ≤ hi) && inIdxBox bs xs
  | _, _ => false

/-- Box containment `box1 ⊆ box2` in index coordinates. -/
def boxSub : IdxBox → IdxBox → Bool
  | [], [] => true
  | (a, b) :: xs, (c, d) :: ys => decide (c ≤ a && b ≤ d) && boxSub xs ys
  | _, _ => false

theorem inIdxBox_of_boxSub : ∀ {b1 b2 : IdxBox} {pt : IdxPt},
    boxSub b1 b2 = true → inIdxBox b1 pt = true → inIdxBox b2 pt = true
  | [], [], [], _, _ => rfl
  | (a, b) :: xs, (c, d) :: ys, x :: ps, hsub, hin => by
    simp only [boxSub, inIdxBox, Bool.and_eq_true, decide_eq_true_eq] at hsub hin ⊢
    exact ⟨⟨by omega, by omega⟩, inIdxBox_of_boxSub hsub.2 hin.2⟩
  | [], _ :: _, _, hsub, _ => by simp [boxSub] at hsub
  | _ :: _, [], _, hsub, _ => by simp [boxSub] at hsub
  | _ :: _, _ :: _, [], _, hin => by simp [inIdxBox] at hin
  | [], [], _ :: _, _, hin => by simp [inIdxBox] at hin

theorem boxSub_refl : ∀ (b : IdxBox), boxSub b b = true
  | [] => rfl
  | (a, c) :: xs => by
    simp only [boxSub, Bool.and_eq_true, decide_eq_true_eq]
    exact ⟨⟨Nat.le_refl _, Nat.le_refl _⟩, boxSub_refl xs⟩

theorem boxSub_trans : ∀ {b1 b2 b3 : IdxBox}, boxSub b1 b2 = true → boxSub b2 b3 = true → boxSub b1 b3 = true
  | [], [], [], _, _ => rfl
  | (a1, c1) :: xs, (a2, c2) :: ys, (a3, c3) :: zs, h12, h23 => by
    simp only [boxSub, Bool.and_eq_true, decide_eq_true_eq] at h12 h23 ⊢
    exact ⟨⟨by omega, by omega⟩, boxSub_trans h12.2 h23.2⟩
  | [], _ :: _, _, h12, _ => by simp [boxSub] at h12
  | _ :: _, [], _, h12, _ => by simp [boxSub] at h12
  | _ :: _, _ :: _, [], _, h23 => by simp [boxSub] at h23
  | [], [], _ :: _, _, h23 => by simp [boxSub] at h23

def isSingleton : IdxBox → Bool
  | [] => true
  | (lo, hi) :: bs => (lo == hi) && isSingleton bs

def boxLoPt (b : IdxBox) : IdxPt := b.map Prod.fst

def singletonBox (pt : IdxPt) : IdxBox := pt.map (fun x => (x, x))

theorem inIdxBox_singleton_iff : ∀ (b : IdxBox) (pt : IdxPt),
    isSingleton b = true → (inIdxBox b pt = true ↔ pt = boxLoPt b)
  | [], [], _ => by simp [inIdxBox, boxLoPt]
  | [], _ :: _, _ => by simp [inIdxBox, boxLoPt]
  | _ :: _, [], _ => by simp [inIdxBox, boxLoPt]
  | (lo, hi) :: bs, x :: xs, hs => by
    simp only [isSingleton, Bool.and_eq_true, beq_iff_eq] at hs
    simp only [inIdxBox, boxLoPt, List.map_cons, Bool.and_eq_true, decide_eq_true_eq, List.cons.injEq]
    rw [inIdxBox_singleton_iff bs xs hs.2]
    constructor
    · intro ⟨⟨h1, h2⟩, htl⟩; exact ⟨by omega, htl⟩
    · intro ⟨hx, htl⟩; exact ⟨⟨by omega, by omega⟩, htl⟩

theorem inIdxBox_singletonBox_self : ∀ (pt : IdxPt), inIdxBox (singletonBox pt) pt = true
  | [] => rfl
  | x :: xs => by
    simp only [singletonBox, List.map_cons, inIdxBox, Bool.and_eq_true, decide_eq_true_eq]
    exact ⟨⟨Nat.le_refl x, Nat.le_refl x⟩, inIdxBox_singletonBox_self xs⟩

theorem isSingleton_singletonBox : ∀ (pt : IdxPt), isSingleton (singletonBox pt) = true
  | [] => rfl
  | x :: xs => by
    simp only [singletonBox, List.map_cons, isSingleton, beq_self_eq_true, Bool.true_and]
    exact isSingleton_singletonBox xs

theorem boxLoPt_singletonBox : ∀ (pt : IdxPt), boxLoPt (singletonBox pt) = pt
  | [] => rfl
  | x :: xs => by
    show x :: boxLoPt (singletonBox xs) = x :: xs
    rw [boxLoPt_singletonBox xs]

/-- Root index box covering the entire Cartesian grid. -/
def rootBox (axes : List (List Nat)) : IdxBox := axes.map (fun ax => (0, ax.length - 1))

/-- Point belongs to the Cartesian grid of `axes`. -/
def ptInGrid : List (List Nat) → IdxPt → Bool
  | [], [] => true
  | ax :: rest, i :: ps => decide (i < ax.length) && ptInGrid rest ps
  | _, _ => false

/-- Total number of configurations in the Cartesian grid. -/
def gridSize : List (List Nat) → Nat
  | [] => 1
  | ax :: rest => ax.length * gridSize rest

/-- `O(D)` mixed-radix index of `pt` in lexicographic Cartesian enumeration. -/
def idxOf : List (List Nat) → IdxPt → Nat
  | [], [] => 0
  | _ :: rest, i :: ps => i * gridSize rest + idxOf rest ps
  | _, _ => 0

/-- Specification-only exhaustive grid enumeration (NEVER called by `verifyRegion`!). -/
def enumGrid : List (List Nat) → List IdxPt
  | [] => [[]]
  | ax :: rest =>
    (List.range ax.length).flatMap (fun i => (enumGrid rest).map (fun pt => i :: pt))

theorem mem_enumGrid_iff : ∀ (axes : List (List Nat)) (pt : IdxPt),
    pt ∈ enumGrid axes ↔ ptInGrid axes pt = true
  | [], [] => by simp [enumGrid, ptInGrid]
  | [], _ :: _ => by simp [enumGrid, ptInGrid]
  | ax :: rest, [] => by simp [enumGrid, ptInGrid]
  | ax :: rest, i :: ps => by
    simp only [enumGrid, ptInGrid, List.mem_flatMap, List.mem_range, List.mem_map,
      List.cons.injEq, Bool.and_eq_true, decide_eq_true_eq]
    constructor
    · rintro ⟨j, hj, q, hq, rfl, rfl⟩
      exact ⟨hj, (mem_enumGrid_iff rest q).1 hq⟩
    · rintro ⟨hi, hp⟩
      exact ⟨i, hi, ps, (mem_enumGrid_iff rest ps).2 hp, rfl, rfl⟩

theorem idxOf_lt_gridSize : ∀ (axes : List (List Nat)) (pt : IdxPt),
    ptInGrid axes pt = true → idxOf axes pt < gridSize axes
  | [], [], _ => by simp [idxOf, gridSize]
  | [], _ :: _, h => by simp [ptInGrid] at h
  | _ :: _, [], h => by simp [ptInGrid] at h
  | ax :: rest, i :: ps, h => by
    simp only [ptInGrid, Bool.and_eq_true, decide_eq_true_eq] at h
    simp only [idxOf, gridSize]
    have hrec := idxOf_lt_gridSize rest ps h.2
    have h1 : (i + 1) * gridSize rest ≤ ax.length * gridSize rest := Nat.mul_le_mul_right _ h.1
    rw [Nat.add_mul, Nat.one_mul] at h1
    omega

theorem idxOf_injective : ∀ (axes : List (List Nat)) (p1 p2 : IdxPt),
    ptInGrid axes p1 = true → ptInGrid axes p2 = true → idxOf axes p1 = idxOf axes p2 → p1 = p2
  | [], [], [], _, _, _ => rfl
  | ax :: rest, i1 :: ps1, i2 :: ps2, h1, h2, heq => by
    simp only [ptInGrid, Bool.and_eq_true, decide_eq_true_eq] at h1 h2
    simp only [idxOf] at heq
    have hl1 := idxOf_lt_gridSize rest ps1 h1.2
    have hl2 := idxOf_lt_gridSize rest ps2 h2.2
    have hi : i1 = i2 := by
      by_cases hlt : i1 < i2
      · have : (i1 + 1) * gridSize rest ≤ i2 * gridSize rest := Nat.mul_le_mul_right _ hlt
        rw [Nat.add_mul, Nat.one_mul] at this; omega
      · by_cases hgt : i2 < i1
        · have : (i2 + 1) * gridSize rest ≤ i1 * gridSize rest := Nat.mul_le_mul_right _ hgt
          rw [Nat.add_mul, Nat.one_mul] at this; omega
        · omega
    subst hi
    have hps : idxOf rest ps1 = idxOf rest ps2 := by omega
    rw [idxOf_injective rest ps1 ps2 h1.2 h2.2 hps]
  | [], _ :: _, _, h1, _, _ => by simp [ptInGrid] at h1
  | [], [], _ :: _, _, h2, _ => by simp [ptInGrid] at h2
  | _ :: _, [], _, h1, _, _ => by simp [ptInGrid] at h1
  | _ :: _, _ :: _, [], _, h2, _ => by simp [ptInGrid] at h2

/-- Strictly ascending check for an axis list. -/
def isStrictlyAsc : List Nat → Bool
  | [] => true
  | [_] => true
  | a :: b :: rest => decide (a < b) && isStrictlyAsc (b :: rest)

theorem isStrictlyAsc_mono : ∀ (l : List Nat) (i j : Nat),
    isStrictlyAsc l = true → i ≤ j → j < l.length → l.getD i 0 ≤ l.getD j 0
  | [], _, _, _, _, hj => by simp at hj
  | [x], i, j, _, hij, hj => by
    have : i = 0 := by simp at hj; omega
    have : j = 0 := by simp at hj; omega
    subst_vars; exact Nat.le_refl _
  | a :: b :: rest, 0, 0, _, _, _ => Nat.le_refl _
  | a :: b :: rest, 0, j + 1, h, _, hj => by
    simp only [isStrictlyAsc, Bool.and_eq_true, decide_eq_true_eq] at h
    have hrec := isStrictlyAsc_mono (b :: rest) 0 j h.2 (Nat.zero_le j) (by simpa using hj)
    simp only [List.getD_cons_zero] at hrec
    simp only [List.getD_cons_zero, List.getD_cons_succ]
    omega
  | a :: b :: rest, i + 1, j + 1, h, hij, hj => by
    simp only [isStrictlyAsc, Bool.and_eq_true] at h
    exact isStrictlyAsc_mono (b :: rest) i j h.2 (by omega) (by simpa using hj)
  | _ :: _ :: _, _ + 1, 0, _, hij, _ => by omega

theorem getD_mem_of_lt : ∀ (l : List Nat) (i : Nat), i < l.length → l.getD i 0 ∈ l
  | [], _, h => by simp at h
  | x :: _, 0, _ => by simp
  | _ :: xs, i + 1, h => by
    simp only [List.getD_cons_succ]
    exact List.mem_cons_of_mem _ (getD_mem_of_lt xs i (by simpa using h))

/-- Axis well-formedness check for an `E`-engine SoC (runs once at root in `O(∑|axes|)`). -/
def engAxesValidBool (axes : List (List Nat)) (e : Nat) : Bool :=
  let axT := axes.getD (1 + 5 * e) []
  let axTin := axes.getD (1 + 5 * e + 1) []
  let axBuf := axes.getD (1 + 5 * e + 2) []
  let axGm := axes.getD (1 + 5 * e + 3) []
  let axCw := axes.getD (1 + 5 * e + 4) []
  decide (0 < axT.length) && isStrictlyAsc axT && axT.all (fun v => decide (0 < v)) &&
  decide (0 < axTin.length) && isStrictlyAsc axTin && axTin.all (fun v => decide (0 < v)) &&
  decide (0 < axBuf.length) && isStrictlyAsc axBuf && axBuf.all (fun v => decide (0 < v)) &&
  decide (0 < axGm.length) && isStrictlyAsc axGm && axGm.all (fun v => decide (v ≤ 1)) &&
  decide (0 < axCw.length) && isStrictlyAsc axCw && axCw.all (fun v => decide (256 ≤ v))

def axesValidBool (axes : List (List Nat)) (specs : List EngSpec) : Bool :=
  let ax0 := axes.getD 0 []
  decide (0 < specs.length) &&
  decide (axes.length = 1 + 5 * specs.length) &&
  decide (0 < ax0.length) && isStrictlyAsc ax0 &&
  ax0.all (fun v => decide (0 < v && v ∈ platWidths)) &&
  (List.range specs.length).all (fun e => engAxesValidBool axes e)

/-- Helper: axis value at axis `a` and index `i`. -/
def axisVal (axes : List (List Nat)) (a i : Nat) : Nat := (axes.getD a []).getD i 0

/-- Box interval `[lo, hi]` valid against `axes`: same length, every `lo ≤ hi < ax.length`. -/
def boxValid : List (List Nat) → IdxBox → Bool
  | [], [] => true
  | ax :: rest, (lo, hi) :: bs => decide (lo ≤ hi && hi < ax.length) && boxValid rest bs
  | _, _ => false

theorem rootBox_valid : ∀ (axes : List (List Nat)),
    (∀ ax ∈ axes, 0 < ax.length) → boxValid axes (rootBox axes) = true
  | [], _ => rfl
  | ax :: rest, h => by
    have h0 : 0 < ax.length := h ax List.mem_cons_self
    simp only [rootBox, List.map_cons, boxValid, Bool.and_eq_true, decide_eq_true_eq]
    exact ⟨⟨Nat.zero_le _, by omega⟩, rootBox_valid rest (fun a ha => h a (List.mem_cons_of_mem _ ha))⟩

theorem inIdxBox_rootBox : ∀ (axes : List (List Nat)) (pt : IdxPt),
    ptInGrid axes pt = true → inIdxBox (rootBox axes) pt = true
  | [], [], _ => rfl
  | ax :: rest, i :: ps, h => by
    simp only [ptInGrid, Bool.and_eq_true, decide_eq_true_eq] at h
    simp only [rootBox, List.map_cons, inIdxBox, Bool.and_eq_true, decide_eq_true_eq]
    exact ⟨⟨Nat.zero_le _, by omega⟩, inIdxBox_rootBox rest ps h.2⟩
  | [], _ :: _, h => by simp [ptInGrid] at h
  | _ :: _, [], h => by simp [ptInGrid] at h

theorem ptInGrid_of_inIdxBox : ∀ {axes : List (List Nat)} {box : IdxBox} {pt : IdxPt},
    boxValid axes box = true → inIdxBox box pt = true → ptInGrid axes pt = true
  | [], [], [], _, _ => rfl
  | ax :: rest, (lo, hi) :: bs, i :: ps, hv, hin => by
    simp only [boxValid, inIdxBox, ptInGrid, Bool.and_eq_true, decide_eq_true_eq] at hv hin ⊢
    exact ⟨by omega, ptInGrid_of_inIdxBox hv.2 hin.2⟩
  | [], _ :: _, _, hv, _ => by simp [boxValid] at hv
  | _ :: _, [], _, hv, _ => by simp [boxValid] at hv
  | _ :: _, _ :: _, [], _, hin => by simp [inIdxBox] at hin
  | [], [], _ :: _, _, hin => by simp [inIdxBox] at hin

theorem getD_boxValid : ∀ (axes : List (List Nat)) (box : IdxBox) (a : Nat),
    boxValid axes box = true → a < axes.length →
    (box.getD a (0, 0)).1 ≤ (box.getD a (0, 0)).2 ∧ (box.getD a (0, 0)).2 < (axes.getD a []).length
  | [], _, _, _, ha => by simp at ha
  | _ :: _, [], _, hv, _ => by simp [boxValid] at hv
  | ax :: rest, (lo, hi) :: bs, 0, hv, _ => by
    simp only [boxValid, Bool.and_eq_true, decide_eq_true_eq] at hv
    simpa only [List.getD_cons_zero] using hv.1
  | ax :: rest, (lo, hi) :: bs, a + 1, hv, ha => by
    simp only [boxValid, Bool.and_eq_true] at hv
    simpa only [List.getD_cons_succ] using getD_boxValid rest bs a hv.2 (by simpa using ha)

theorem getD_inIdxBox : ∀ (box : IdxBox) (pt : IdxPt) (a : Nat),
    inIdxBox box pt = true → a < box.length →
    (box.getD a (0, 0)).1 ≤ pt.getD a 0 ∧ pt.getD a 0 ≤ (box.getD a (0, 0)).2
  | [], _, _, _, ha => by simp at ha
  | _ :: _, [], _, hin, _ => by simp [inIdxBox] at hin
  | (lo, hi) :: bs, i :: ps, 0, hin, _ => by
    simp only [inIdxBox, Bool.and_eq_true, decide_eq_true_eq] at hin
    simpa only [List.getD_cons_zero] using hin.1
  | (lo, hi) :: bs, i :: ps, a + 1, hin, ha => by
    simp only [inIdxBox, Bool.and_eq_true] at hin
    simpa only [List.getD_cons_succ] using getD_inIdxBox bs ps a hin.2 (by simpa using ha)

theorem boxValid_len : ∀ {axes : List (List Nat)} {box : IdxBox},
    boxValid axes box = true → box.length = axes.length
  | [], [], _ => rfl
  | _ :: rest, _ :: bs, hv => by
    simp only [boxValid, Bool.and_eq_true] at hv
    simp only [List.length_cons, boxValid_len hv.2]
  | [], _ :: _, hv => by simp [boxValid] at hv
  | _ :: _, [], hv => by simp [boxValid] at hv

theorem axesValid_all_nonempty (axes : List (List Nat)) (specs : List EngSpec)
    (hv : axesValidBool axes specs = true) : ∀ ax ∈ axes, 0 < ax.length := by
  simp only [axesValidBool, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true, List.mem_range] at hv
  obtain ⟨⟨⟨⟨⟨hsp, hlen⟩, hax0⟩, _⟩, _⟩, heng⟩ := hv
  intro ax hax
  obtain ⟨a, ha, rfl⟩ := List.getElem_of_mem hax
  have ha' : a < axes.length := ha
  have hgd : axes.getD a [] = axes[a] := by simp [List.getD_eq_getElem?_getD, ha]
  rw [← hgd]
  by_cases ha0 : a = 0
  · subst ha0; exact hax0
  · have he : (a - 1) / 5 < specs.length := by omega
    have hcur := heng ((a - 1) / 5) he
    simp only [engAxesValidBool, Bool.and_eq_true, decide_eq_true_eq] at hcur
    have hrem : (a - 1) % 5 = 0 ∨ (a - 1) % 5 = 1 ∨ (a - 1) % 5 = 2 ∨ (a - 1) % 5 = 3 ∨ (a - 1) % 5 = 4 := by omega
    rcases hrem with h0 | h1 | h2 | h3 | h4
    · have : a = 1 + 5 * ((a - 1) / 5) := by omega
      rw [this]; exact hcur.1.1.1.1.1.1.1.1.1.1.1.1.1.1
    · have : a = 1 + 5 * ((a - 1) / 5) + 1 := by omega
      rw [this]; exact hcur.1.1.1.1.1.1.1.1.1.1.1.2
    · have : a = 1 + 5 * ((a - 1) / 5) + 2 := by omega
      rw [this]; exact hcur.1.1.1.1.1.1.1.1.2
    · have : a = 1 + 5 * ((a - 1) / 5) + 3 := by omega
      rw [this]; exact hcur.1.1.1.1.1.2
    · have : a = 1 + 5 * ((a - 1) / 5) + 4 := by omega
      rw [this]; exact hcur.1.1.2

/-- Extract platform bus interval `(bitsLo, bitsHi)` from `box` in `O(1)`. -/
def boxBitsRange (axes : List (List Nat)) (box : IdxBox) : Nat × Nat :=
  let iv := box.getD 0 (0, 0)
  (axisVal axes 0 iv.1, axisVal axes 0 iv.2)

/-- Extract engine `e` value intervals `(tLo,tHi,tinLo,tinHi,bufLo,bufHi,gmLo,gmHi,cwLo,cwHi)`. -/
def engBoxOf (axes : List (List Nat)) (box : IdxBox) (e : Nat) : EngBox :=
  let base := 1 + 5 * e
  let ivT := box.getD base (0, 0)
  let ivTin := box.getD (base + 1) (0, 0)
  let ivBuf := box.getD (base + 2) (0, 0)
  let ivGm := box.getD (base + 3) (0, 0)
  let ivCw := box.getD (base + 4) (0, 0)
  let tLo := axisVal axes base ivT.1
  let tHi := axisVal axes base ivT.2
  let gmHi := axisVal axes (base + 3) ivGm.2
  { tLo := tLo, tHi := tHi,
    tinLo := axisVal axes (base + 1) ivTin.1, tinHi := axisVal axes (base + 1) ivTin.2,
    bufLo := axisVal axes (base + 2) ivBuf.1, bufHi := axisVal axes (base + 2) ivBuf.2,
    gwHi := if gmHi == 0 then 0 else 32 * tHi,
    cwHi := axisVal axes (base + 4) ivCw.2 }

/-- Extract point coordinates for engine `e`. -/
def engPtVals (axes : List (List Nat)) (pt : IdxPt) (e : Nat) : Nat × Nat × Nat × Nat × Nat :=
  let base := 1 + 5 * e
  (axisVal axes base (pt.getD base 0),
   axisVal axes (base + 1) (pt.getD (base + 1) 0),
   axisVal axes (base + 2) (pt.getD (base + 2) 0),
   axisVal axes (base + 3) (pt.getD (base + 3) 0),
   axisVal axes (base + 4) (pt.getD (base + 4) 0))

def engRdOf (bits t gm cw : Nat) : Rd := ⟨bits, if gm == 0 then 0 else 32 * t, cw⟩

theorem boxBitsRange_spec (axes : List (List Nat)) (specs : List EngSpec) (box : IdxBox) (pt : IdxPt)
    (hav : axesValidBool axes specs = true) (hbv : boxValid axes box = true) (hin : inIdxBox box pt = true) :
    let (bLo, bHi) := boxBitsRange axes box
    let bits := axisVal axes 0 (pt.getD 0 0)
    BitsValid bLo bHi ∧ InBits bLo bHi bits ∧ bits ∈ platWidths := by
  simp only [axesValidBool, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at hav
  obtain ⟨⟨⟨⟨⟨hsp, hlen⟩, hax0len⟩, hasc0⟩, hall0⟩, _⟩ := hav
  have hblen := boxValid_len hbv
  have h0lt : 0 < axes.length := by omega
  have hiv := getD_boxValid axes box 0 hbv h0lt
  have hpt := getD_inIdxBox box pt 0 hin (by omega)
  have hmemLo := getD_mem_of_lt (axes.getD 0 []) (box.getD 0 (0, 0)).1 (by omega)
  have hmemPt := getD_mem_of_lt (axes.getD 0 []) (pt.getD 0 0) (by omega)
  have hposLo := (hall0 _ hmemLo).1
  have hplatPt := (hall0 _ hmemPt).2
  have h1 := isStrictlyAsc_mono (axes.getD 0 []) (box.getD 0 (0, 0)).1 (pt.getD 0 0) hasc0 hpt.1 (by omega)
  have h2 := isStrictlyAsc_mono (axes.getD 0 []) (pt.getD 0 0) (box.getD 0 (0, 0)).2 hasc0 hpt.2 hiv.2
  have h12 := isStrictlyAsc_mono (axes.getD 0 []) (box.getD 0 (0, 0)).1 (box.getD 0 (0, 0)).2 hasc0 hiv.1 hiv.2
  exact ⟨⟨hposLo, h12⟩, ⟨h1, h2⟩, hplatPt⟩

theorem engBoxOf_spec (axes : List (List Nat)) (specs : List EngSpec) (box : IdxBox) (pt : IdxPt) (e : Nat)
    (hav : axesValidBool axes specs = true) (hbv : boxValid axes box = true) (hin : inIdxBox box pt = true)
    (he : e < specs.length) :
    let b := engBoxOf axes box e
    let (t, tin, buf, gm, cw) := engPtVals axes pt e
    let bits := axisVal axes 0 (pt.getD 0 0)
    let r := engRdOf bits t gm cw
    EngBoxValid b ∧ InEngBox b t tin buf r ∧
    axisVal axes (1 + 5 * e + 3) (box.getD (1 + 5 * e + 3) (0, 0)).1 ≤ gm ∧
    gm ≤ axisVal axes (1 + 5 * e + 3) (box.getD (1 + 5 * e + 3) (0, 0)).2 ∧
    axisVal axes (1 + 5 * e + 4) (box.getD (1 + 5 * e + 4) (0, 0)).1 ≤ cw ∧
    cw ≤ axisVal axes (1 + 5 * e + 4) (box.getD (1 + 5 * e + 4) (0, 0)).2 := by
  simp only [axesValidBool, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true, List.mem_range] at hav
  obtain ⟨⟨⟨⟨⟨_, hlen⟩, _⟩, _⟩, _⟩, heng⟩ := hav
  have hcur := heng e he
  simp only [engAxesValidBool, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at hcur
  obtain ⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨hTlen, hTasc⟩, hTall⟩, hTinlen⟩, hTinasc⟩, hTinall⟩, hBuflen⟩, hBufasc⟩, hBufall⟩,
    hGmlen⟩, hGmasc⟩, hGmall⟩, hCwlen⟩, hCwasc⟩, hCwall⟩ := hcur
  have hblen := boxValid_len hbv
  have hivT := getD_boxValid axes box (1 + 5 * e) hbv (by omega)
  have hivTin := getD_boxValid axes box (1 + 5 * e + 1) hbv (by omega)
  have hivBuf := getD_boxValid axes box (1 + 5 * e + 2) hbv (by omega)
  have hivGm := getD_boxValid axes box (1 + 5 * e + 3) hbv (by omega)
  have hivCw := getD_boxValid axes box (1 + 5 * e + 4) hbv (by omega)
  have hptT := getD_inIdxBox box pt (1 + 5 * e) hin (by omega)
  have hptTin := getD_inIdxBox box pt (1 + 5 * e + 1) hin (by omega)
  have hptBuf := getD_inIdxBox box pt (1 + 5 * e + 2) hin (by omega)
  have hptGm := getD_inIdxBox box pt (1 + 5 * e + 3) hin (by omega)
  have hptCw := getD_inIdxBox box pt (1 + 5 * e + 4) hin (by omega)
  have htLoPos := hTall _ (getD_mem_of_lt (axes.getD (1 + 5 * e) []) (box.getD (1 + 5 * e) (0, 0)).1 (by omega))
  have htinLoPos := hTinall _ (getD_mem_of_lt (axes.getD (1 + 5 * e + 1) []) (box.getD (1 + 5 * e + 1) (0, 0)).1 (by omega))
  have hbufLoPos := hBufall _ (getD_mem_of_lt (axes.getD (1 + 5 * e + 2) []) (box.getD (1 + 5 * e + 2) (0, 0)).1 (by omega))
  have hcwHiGe := hCwall _ (getD_mem_of_lt (axes.getD (1 + 5 * e + 4) []) (box.getD (1 + 5 * e + 4) (0, 0)).2 hivCw.2)
  have hcwPtGe := hCwall _ (getD_mem_of_lt (axes.getD (1 + 5 * e + 4) []) (pt.getD (1 + 5 * e + 4) 0) (by omega))
  have ht1 := isStrictlyAsc_mono _ _ _ hTasc hptT.1 (by omega)
  have ht2 := isStrictlyAsc_mono _ _ _ hTasc hptT.2 hivT.2
  have ht12 := isStrictlyAsc_mono _ _ _ hTasc hivT.1 hivT.2
  have hti1 := isStrictlyAsc_mono _ _ _ hTinasc hptTin.1 (by omega)
  have hti2 := isStrictlyAsc_mono _ _ _ hTinasc hptTin.2 hivTin.2
  have hti12 := isStrictlyAsc_mono _ _ _ hTinasc hivTin.1 hivTin.2
  have hbf1 := isStrictlyAsc_mono _ _ _ hBufasc hptBuf.1 (by omega)
  have hbf2 := isStrictlyAsc_mono _ _ _ hBufasc hptBuf.2 hivBuf.2
  have hbf12 := isStrictlyAsc_mono _ _ _ hBufasc hivBuf.1 hivBuf.2
  have hgm1 := isStrictlyAsc_mono _ _ _ hGmasc hptGm.1 (by omega)
  have hgm2 := isStrictlyAsc_mono _ _ _ hGmasc hptGm.2 hivGm.2
  have hcw1 := isStrictlyAsc_mono _ _ _ hCwasc hptCw.1 (by omega)
  have hcw2 := isStrictlyAsc_mono _ _ _ hCwasc hptCw.2 hivCw.2
  have hgw : (if (axisVal axes (1 + 5 * e + 3) (pt.getD (1 + 5 * e + 3) 0) == 0) = true then 0 else 32 * axisVal axes (1 + 5 * e) (pt.getD (1 + 5 * e) 0)) ≤
      (if (axisVal axes (1 + 5 * e + 3) (box.getD (1 + 5 * e + 3) (0, 0)).2 == 0) = true then 0 else 32 * axisVal axes (1 + 5 * e) (box.getD (1 + 5 * e) (0, 0)).2) := by
    change (if (axisVal axes (1 + 5 * e + 3) (pt.getD (1 + 5 * e + 3) 0) == 0) = true then 0 else _) ≤ _
    cases hg : (axisVal axes (1 + 5 * e + 3) (box.getD (1 + 5 * e + 3) (0, 0)).2 == 0)
    · simp only [Bool.false_eq_true, ↓reduceIte]
      split
      · exact Nat.zero_le _
      · dsimp only [axisVal]; omega
    · simp only [beq_iff_eq] at hg
      have hgm0 : axisVal axes (1 + 5 * e + 3) (pt.getD (1 + 5 * e + 3) 0) = 0 := by dsimp only [axisVal] at hg hgm2 ⊢; omega
      simp only [hgm0, beq_self_eq_true, ↓reduceIte]; exact Nat.le_refl 0
  refine ⟨⟨htLoPos, ht12, htinLoPos, hti12, hbufLoPos, hbf12, Nat.zero_le _, hcwHiGe⟩,
    ⟨ht1, ht2, hti1, hti2, hbf1, hbf2, Nat.zero_le _, hgw, hcwPtGe, hcw2⟩,
    hgm1, hgm2, hcw1, hcw2⟩

/-! ### 7.1 Multi-Engine SoC Cost, Resources, Legality & Box Lower Bounds -/

def addOptNat : Option Nat → Option Nat → Option Nat
  | none, y => y
  | x, none => x
  | some a, some b => some (a + b)

def addOptAll : Option Nat → Option Nat → Option Nat
  | some a, some b => some (a + b)
  | _, _ => none

def socCostGo (axes : List (List Nat)) (pt : IdxPt) (bits : Nat) : Nat → List EngSpec → Nat
  | _, [] => 0
  | e, sp :: rest =>
    let (t, tin, buf, gm, cw) := engPtVals axes pt e
    let r := engRdOf bits t gm cw
    netCostRd sp.layers ((t, tin, buf), r) + socCostGo axes pt bits (e + 1) rest

/-- Total latency across all `E` engines (matches `DseRd.netCostRd` identically for `E = 1`). -/
def socCost (I : SocInst) (pt : IdxPt) : Nat :=
  let bits := axisVal I.axes 0 (pt.getD 0 0)
  socCostGo I.axes pt bits 0 I.specs

def socBaseLutGo (axes : List (List Nat)) (pt : IdxPt) : Nat → List EngSpec → Nat
  | _, [] => 0
  | e, sp :: rest =>
    let (t, tin, _, _, _) := engPtVals axes pt e
    socLut sp.prec sp.dw t tin + socBaseLutGo axes pt (e + 1) rest

def socBaseLut (I : SocInst) (pt : IdxPt) : Nat := socBaseLutGo I.axes pt 0 I.specs

def socDspGo (axes : List (List Nat)) (pt : IdxPt) : Nat → List EngSpec → Nat
  | _, [] => 0
  | e, sp :: rest =>
    let (t, tin, _, _, _) := engPtVals axes pt e
    socDsp sp.prec t tin + socDspGo axes pt (e + 1) rest

def socDspTotal (I : SocInst) (pt : IdxPt) : Nat := socDspGo I.axes pt 0 I.specs

def socRdAreaGo (axes : List (List Nat)) (pt : IdxPt) (bits : Nat) : Nat → List EngSpec → Area
  | _, [] => ⟨0, 0, 0, 0⟩
  | e, _ :: rest =>
    let (t, _, _, gm, cw) := engPtVals axes pt e
    let r := engRdOf bits t gm cw
    Area.add (rdArea256 r t false) (socRdAreaGo axes pt bits (e + 1) rest)

def socRdArea (I : SocInst) (pt : IdxPt) : Area :=
  let bits := axisVal I.axes 0 (pt.getD 0 0)
  socRdAreaGo I.axes pt bits 0 I.specs

theorem socRdAreaGo_dsp_zero (axes : List (List Nat)) (pt : IdxPt) (bits : Nat) :
    ∀ e sps, (socRdAreaGo axes pt bits e sps).dsp = 0
  | _, [] => rfl
  | e, _ :: rest => by
    simp only [socRdAreaGo, Area.add, rdArea256_dsp_zero, socRdAreaGo_dsp_zero axes pt bits (e + 1) rest]
    rfl

theorem socRdArea_dsp_zero (I : SocInst) (pt : IdxPt) : (socRdArea I pt).dsp = 0 :=
  socRdAreaGo_dsp_zero I.axes pt _ 0 I.specs

def socBram4Go (axes : List (List Nat)) (pt : IdxPt) : Nat → List EngSpec → Option Nat
  | _, [] => none
  | e, sp :: rest =>
    let (t, tin, buf, _, _) := engPtVals axes pt e
    addOptNat (socBram4 sp.prec sp.dw t tin (bufArg sp.prec buf)) (socBram4Go axes pt (e + 1) rest)

def socBram4Total (I : SocInst) (pt : IdxPt) : Option Nat := socBram4Go I.axes pt 0 I.specs

def socLuteq4Go (axes : List (List Nat)) (pt : IdxPt) (bits : Nat) : Nat → List EngSpec → Option Nat
  | _, [] => some 0
  | e, sp :: rest =>
    let (t, tin, buf, gm, cw) := engPtVals axes pt e
    let r := engRdOf bits t gm cw
    addOptAll (luteqRd sp.prec sp.dw (t, tin, buf) r) (socLuteq4Go axes pt bits (e + 1) rest)

def socLuteq4 (I : SocInst) (pt : IdxPt) : Option Nat :=
  let bits := axisVal I.axes 0 (pt.getD 0 0)
  socLuteq4Go I.axes pt bits 0 I.specs

/-- Board budget check (provably identical to `DseRd.fitsRd` when `E = 1`, additive across `E` engines). -/
def socBudgetOk (I : SocInst) (pt : IdxPt) : Bool :=
  let lut := socBaseLut I pt
  let dsp := socDspTotal I pt
  let bram := socBram4Total I pt
  let a := socRdArea I pt
  decide (100 * lut ≤ 85 * I.board.lut) &&
  decide (dsp ≤ I.board.dsp) &&
  bramOk I.board bram &&
  (a.isZero ||
    (decide (100 * (256 * (lut : Int) + a.lut) ≤ 85 * 256 * (I.board.lut : Int)) &&
     decide (256 * (dsp : Int) + a.dsp ≤ 256 * (I.board.dsp : Int)) &&
     (match bram with
      | none => true
      | some q => decide (64 * (q : Int) + a.bram ≤ 256 * (I.board.bram : Int)))))

/-- Single-engine static hardware & RTL legality (`tin` range, `rdOptions` reachability, `rdLegal`). -/
def engStaticOk (sp : EngSpec) (bits t tin gm cw : Nat) : Bool :=
  let r := engRdOf bits t gm cw
  (if sp.tun then (tin == t || tin == 2 * t) && decide (16 ≤ tin) else tin == t) &&
  (sp.mi.gemm || gm == 0) &&
  (sp.mi.conv || decide (cw ≤ 256)) &&
  rdLegal sp.mi t r

def socEngStaticGo (axes : List (List Nat)) (pt : IdxPt) (bits : Nat) : Nat → List EngSpec → Bool
  | _, [] => true
  | e, sp :: rest =>
    let (t, tin, _, gm, cw) := engPtVals axes pt e
    engStaticOk sp bits t tin gm cw && socEngStaticGo axes pt bits (e + 1) rest

/-- Full static legality: all engines RTL-legal and point outside all user rules and conflict cuts. -/
def socStaticOk (I : SocInst) (pt : IdxPt) : Bool :=
  let bits := axisVal I.axes 0 (pt.getD 0 0)
  socEngStaticGo I.axes pt bits 0 I.specs &&
  !(I.rules.any (fun rb => inIdxBox rb pt)) &&
  !(I.cuts.any (fun cb => inIdxBox cb pt))

def socLegal (I : SocInst) (pt : IdxPt) : Bool := socStaticOk I pt && socBudgetOk I pt

/-- Construct `SocRec` with caller-supplied latency `v` (used by verifier to avoid redundant re-eval). -/
def SocInst.evalRecWithVal (I : SocInst) (pt : IdxPt) (v : Nat) : SocRec :=
  { pt := pt, idx := idxOf I.axes pt, bits := axisVal I.axes 0 (pt.getD 0 0), val := v, luteq4 := socLuteq4 I pt }

def SocInst.evalRec (I : SocInst) (pt : IdxPt) : SocRec :=
  I.evalRecWithVal pt (socCost I pt)

/-! ### 7.2 Multi-Engine Box Lower Bounds (`boxSocPrefixLB`, `boxInfeasBudget`, `boxInfeasRule`) -/

def boxSocPrefixLBGo (axes : List (List Nat)) (box : IdxBox) (bLo bHi k : Nat) :
    Nat → List EngSpec → List (List Nat) → Nat
  | _, [], _ => 0
  | e, sp :: rest, rks =>
    let rk := rks.headD []
    let eb := engBoxOf axes box e
    boxPrefixLB rk k sp.layers eb bLo bHi + boxSocPrefixLBGo axes box bLo bHi k (e + 1) rest rks.tail

/-- Sound box lower bound on `socCost I pt` using only top-`k` ranked layers per engine. -/
def boxSocPrefixLB (I : SocInst) (ranks : List (List Nat)) (k : Nat) (box : IdxBox) : Nat :=
  let (bLo, bHi) := boxBitsRange I.axes box
  boxSocPrefixLBGo I.axes box bLo bHi k 0 I.specs ranks

theorem boxSocPrefixLBGo_le (axes : List (List Nat)) (specsAll : List EngSpec) (box : IdxBox) (pt : IdxPt)
    (k : Nat) (hav : axesValidBool axes specsAll = true) (hbv : boxValid axes box = true) (hin : inIdxBox box pt = true) :
    ∀ (e : Nat) (sps : List EngSpec) (rks : List (List Nat)),
      e + sps.length ≤ specsAll.length →
      boxSocPrefixLBGo axes box (boxBitsRange axes box).1 (boxBitsRange axes box).2 k e sps rks ≤
      socCostGo axes pt (axisVal axes 0 (pt.getD 0 0)) e sps
  | _, [], _, _ => Nat.le_refl 0
  | e, sp :: rest, rks, hlen => by
    simp only [boxSocPrefixLBGo, socCostGo]
    have hb := boxBitsRange_spec axes specsAll box pt hav hbv hin
    have he := engBoxOf_spec axes specsAll box pt e hav hbv hin (by simp at hlen; omega)
    have h1 := boxPrefixLB_le (rks.headD []) k sp.layers (engBoxOf axes box e)
      (boxBitsRange axes box).1 (boxBitsRange axes box).2 he.1 hb.1
      ((engPtVals axes pt e |>.1, (engPtVals axes pt e |>.2.1, engPtVals axes pt e |>.2.2.1)),
       engRdOf (axisVal axes 0 (pt.getD 0 0)) (engPtVals axes pt e).1 (engPtVals axes pt e).2.2.2.1 (engPtVals axes pt e).2.2.2.2)
      he.2.1 hb.2.1
    have h2 := boxSocPrefixLBGo_le axes specsAll box pt k hav hbv hin (e + 1) rest rks.tail (by simp at hlen; omega)
    exact Nat.add_le_add h1 h2

/-- ★★MULTI-ENGINE BOX COST BOUND THEOREM: `boxSocPrefixLB ≤ socCost` for EVERY point in `box`! -/
theorem boxSocPrefixLB_le (I : SocInst) (ranks : List (List Nat)) (k : Nat) (box : IdxBox) (pt : IdxPt)
    (hav : axesValidBool I.axes I.specs = true) (hbv : boxValid I.axes box = true) (hin : inIdxBox box pt = true) :
    boxSocPrefixLB I ranks k box ≤ socCost I pt :=
  boxSocPrefixLBGo_le I.axes I.specs box pt k hav hbv hin 0 I.specs ranks (by omega)

def boxBaseLutLBGo (axes : List (List Nat)) (box : IdxBox) : Nat → List EngSpec → Nat
  | _, [] => 0
  | e, sp :: rest =>
    let eb := engBoxOf axes box e
    engLutLB sp.prec sp.dw eb.tLo eb.tHi eb.tinLo eb.tinHi + boxBaseLutLBGo axes box (e + 1) rest

def boxBaseLutLB (I : SocInst) (box : IdxBox) : Nat := boxBaseLutLBGo I.axes box 0 I.specs

def boxDspLBGo (axes : List (List Nat)) (box : IdxBox) : Nat → List EngSpec → Nat
  | _, [] => 0
  | e, sp :: rest =>
    let eb := engBoxOf axes box e
    engDspLB sp.prec eb.tLo eb.tHi eb.tinLo eb.tinHi + boxDspLBGo axes box (e + 1) rest

def boxDspLB (I : SocInst) (box : IdxBox) : Nat := boxDspLBGo I.axes box 0 I.specs

def boxRdLut256LBGo (axes : List (List Nat)) (box : IdxBox) (bLo bHi : Nat) : Nat → List EngSpec → Int
  | _, [] => 0
  | e, _ :: rest =>
    let base := 1 + 5 * e
    let tLo := axisVal axes base (box.getD base (0, 0)).1
    let gmLo := axisVal axes (base + 3) (box.getD (base + 3) (0, 0)).1
    let cwLo := axisVal axes (base + 4) (box.getD (base + 4) (0, 0)).1
    rdLut256LB bLo bHi tLo gmLo cwLo + boxRdLut256LBGo axes box bLo bHi (e + 1) rest

def boxRdLut256LB (I : SocInst) (box : IdxBox) : Int :=
  let (bLo, bHi) := boxBitsRange I.axes box
  boxRdLut256LBGo I.axes box bLo bHi 0 I.specs

theorem boxBaseLutLBGo_le (axes : List (List Nat)) (specsAll : List EngSpec) (box : IdxBox) (pt : IdxPt)
    (hav : axesValidBool axes specsAll = true) (hbv : boxValid axes box = true) (hin : inIdxBox box pt = true) :
    ∀ e sps, e + sps.length ≤ specsAll.length →
      boxBaseLutLBGo axes box e sps ≤ socBaseLutGo axes pt e sps
  | _, [], _ => Nat.le_refl 0
  | e, sp :: rest, hlen => by
    simp only [boxBaseLutLBGo, socBaseLutGo]
    have he := engBoxOf_spec axes specsAll box pt e hav hbv hin (by simp at hlen; omega)
    have h1 := engLutLB_le sp.prec sp.dw _ _ _ _ _ _ he.2.1.1 he.2.1.2.1 he.2.1.2.2.1 he.2.1.2.2.2.1
    have h2 := boxBaseLutLBGo_le axes specsAll box pt hav hbv hin (e + 1) rest (by simp at hlen; omega)
    exact Nat.add_le_add h1 h2

theorem boxDspLBGo_le (axes : List (List Nat)) (specsAll : List EngSpec) (box : IdxBox) (pt : IdxPt)
    (hav : axesValidBool axes specsAll = true) (hbv : boxValid axes box = true) (hin : inIdxBox box pt = true) :
    ∀ e sps, e + sps.length ≤ specsAll.length →
      boxDspLBGo axes box e sps ≤ socDspGo axes pt e sps
  | _, [], _ => Nat.le_refl 0
  | e, sp :: rest, hlen => by
    simp only [boxDspLBGo, socDspGo]
    have he := engBoxOf_spec axes specsAll box pt e hav hbv hin (by simp at hlen; omega)
    have h1 := engDspLB_le sp.prec _ _ _ _ _ _ he.2.1.1 he.2.1.2.1 he.2.1.2.2.1 he.2.1.2.2.2.1
    have h2 := boxDspLBGo_le axes specsAll box pt hav hbv hin (e + 1) rest (by simp at hlen; omega)
    exact Nat.add_le_add h1 h2

theorem boxRdLut256LBGo_le (axes : List (List Nat)) (specsAll : List EngSpec) (box : IdxBox) (pt : IdxPt)
    (hav : axesValidBool axes specsAll = true) (hbv : boxValid axes box = true) (hin : inIdxBox box pt = true) :
    ∀ e sps, e + sps.length ≤ specsAll.length →
      boxRdLut256LBGo axes box (boxBitsRange axes box).1 (boxBitsRange axes box).2 e sps ≤
      (socRdAreaGo axes pt (axisVal axes 0 (pt.getD 0 0)) e sps).lut
  | _, [], _ => Int.le_refl 0
  | e, _ :: rest, hlen => by
    simp only [boxRdLut256LBGo, socRdAreaGo, Area.add]
    have hb := boxBitsRange_spec axes specsAll box pt hav hbv hin
    have he := engBoxOf_spec axes specsAll box pt e hav hbv hin (by simp at hlen; omega)
    dsimp only [engBoxOf, engPtVals, boxBitsRange, engRdOf] at hb he ⊢
    have h1 := rdLut256LB_le _ _ _ _ _ _ _ _ _ hb.2.1.1 hb.2.1.2 he.2.1.1 he.2.2.1 he.2.2.2.2.1
    have h2 := boxRdLut256LBGo_le axes specsAll box pt hav hbv hin (e + 1) rest (by simp at hlen; omega)
    exact Int.add_le_add h1 h2

/-- Whole-box resource budget refutation in `O(E)`. -/
def boxInfeasBudget (I : SocInst) (box : IdxBox) : Bool :=
  let baseLutLB := boxBaseLutLB I box
  let rdLutLB := boxRdLut256LB I box
  let dspLB := boxDspLB I box
  decide (85 * I.board.lut < 100 * baseLutLB) ||
  decide (I.board.dsp < dspLB) ||
  decide (85 * 256 * (I.board.lut : Int) < 100 * (256 * (baseLutLB : Int) + rdLutLB)) ||
  (isSingleton box && !socBudgetOk I (boxLoPt box))

/-- ★★BOX BUDGET INFEASIBILITY THEOREM: if `boxInfeasBudget I box = true`,
    then EVERY point in `box` fails the SoC board budget! -/
theorem boxInfeasBudget_sound (I : SocInst) (box : IdxBox) (pt : IdxPt)
    (hav : axesValidBool I.axes I.specs = true) (hbv : boxValid I.axes box = true)
    (hin : inIdxBox box pt = true) (hinf : boxInfeasBudget I box = true) :
    socBudgetOk I pt = false := by
  have hlut := boxBaseLutLBGo_le I.axes I.specs box pt hav hbv hin 0 I.specs (by omega)
  have hdsp := boxDspLBGo_le I.axes I.specs box pt hav hbv hin 0 I.specs (by omega)
  have hrd := boxRdLut256LBGo_le I.axes I.specs box pt hav hbv hin 0 I.specs (by omega)
  change boxBaseLutLB I box ≤ socBaseLut I pt at hlut
  change boxDspLB I box ≤ socDspTotal I pt at hdsp
  change boxRdLut256LB I box ≤ (socRdArea I pt).lut at hrd
  unfold boxInfeasBudget at hinf
  simp only [Bool.or_eq_true, Bool.and_eq_true, Bool.not_eq_true', decide_eq_true_eq] at hinf
  cases hb : socBudgetOk I pt with
  | false => rfl
  | true =>
    exfalso
    rcases hinf with ((h1 | h2) | h3) | ⟨hsing, hns⟩
    · unfold socBudgetOk at hb
      simp only [Bool.and_eq_true, decide_eq_true_eq] at hb; omega
    · unfold socBudgetOk at hb
      simp only [Bool.and_eq_true, decide_eq_true_eq] at hb; omega
    · unfold socBudgetOk at hb
      simp only [Bool.and_eq_true, Bool.or_eq_true, decide_eq_true_eq] at hb
      rcases hb.2 with hz | hchk
      · unfold Area.isZero at hz
        simp only [Bool.and_eq_true, beq_iff_eq] at hz
        have : (socRdArea I pt).lut = 0 := hz.1.1.1
        have : 100 * socBaseLut I pt ≤ 85 * I.board.lut := hb.1.1.1
        omega
      · have : 100 * (256 * (socBaseLut I pt : Int) + (socRdArea I pt).lut) ≤ 85 * 256 * (I.board.lut : Int) := hchk.1.1
        omega
    · have hpt := (inIdxBox_singleton_iff box pt hsing).1 hin
      rw [hpt, hns] at hb; cases hb

/-- Whole-box static legality refutation for one engine in `O(1)`. -/
def engBoxInfeasRule (axes : List (List Nat)) (box : IdxBox) (bLo bHi : Nat) (e : Nat) (sp : EngSpec) : Bool :=
  let base := 1 + 5 * e
  let tLo := axisVal axes base (box.getD base (0, 0)).1
  let tHi := axisVal axes base (box.getD base (0, 0)).2
  let tinLo := axisVal axes (base + 1) (box.getD (base + 1) (0, 0)).1
  let tinHi := axisVal axes (base + 1) (box.getD (base + 1) (0, 0)).2
  let gmLo := axisVal axes (base + 3) (box.getD (base + 3) (0, 0)).1
  let gmHi := axisVal axes (base + 3) (box.getD (base + 3) (0, 0)).2
  let cwLo := axisVal axes (base + 4) (box.getD (base + 4) (0, 0)).1
  let cwHi := axisVal axes (base + 4) (box.getD (base + 4) (0, 0)).2
  -- tin outside {t, 2*t} or tun/!tun constraints
  decide (tinHi < tLo) ||
  decide (2 * tHi < tinLo) ||
  decide (tHi < tinLo && tinHi < 2 * tLo) ||
  (!sp.tun && decide (tinHi < tLo || tHi < tinLo)) ||
  (sp.tun && decide (tinHi < 16)) ||
  -- narrow bus forbids wide load
  (decide (bHi < 256) && decide (0 < gmLo || 256 < cwLo)) ||
  -- GEMM wide-load shape: requires mi.gemm, t = 16, bits = 512
  (decide (0 < gmLo) && (!sp.mi.gemm || decide (tHi < 16 || 16 < tLo || bHi < 512 || 512 < bLo))) ||
  -- Conv 512 shape: requires mi.conv, !mi.dw, t = 32, bits = 512
  (decide (256 < cwLo) && (!sp.mi.conv || sp.mi.dw || decide (tHi < 32 || 32 < tLo || bHi < 512 || 512 < bLo))) ||
  -- Pure INT8 generic 512 forbidden
  (decide (256 < bLo && gmHi = 0 && cwHi ≤ 256) && (sp.mi.prec == .int8))

def socEngBoxInfeasRuleGo (axes : List (List Nat)) (box : IdxBox) (bLo bHi : Nat) : Nat → List EngSpec → Bool
  | _, [] => false
  | e, sp :: rest => engBoxInfeasRule axes box bLo bHi e sp || socEngBoxInfeasRuleGo axes box bLo bHi (e + 1) rest

/-- Whole-box static legality, user rule, and conflict cut refutation in `O(E + |rules| + |cuts|)`. -/
def boxInfeasRule (I : SocInst) (box : IdxBox) : Bool :=
  let (bLo, bHi) := boxBitsRange I.axes box
  socEngBoxInfeasRuleGo I.axes box bLo bHi 0 I.specs ||
  I.rules.any (fun rb => boxSub box rb) ||
  I.cuts.any (fun cb => boxSub box cb) ||
  (isSingleton box && !socStaticOk I (boxLoPt box))

theorem engBoxInfeasRule_core (sp : EngSpec)
    (bits bLo bHi t tLo tHi tin tinLo tinHi gm gmLo gmHi cw cwLo cwHi : Nat)
    (hposT : 0 < tLo) (hb1 : bLo ≤ bits) (hb2 : bits ≤ bHi)
    (ht1 : tLo ≤ t) (ht2 : t ≤ tHi) (hti1 : tinLo ≤ tin) (hti2 : tin ≤ tinHi)
    (hgm1 : gmLo ≤ gm) (hgm2 : gm ≤ gmHi) (hcw1 : cwLo ≤ cw) (hcw2 : cw ≤ cwHi)
    (hinf : (decide (tinHi < tLo) ||
             decide (2 * tHi < tinLo) ||
             decide (tHi < tinLo && tinHi < 2 * tLo) ||
             (!sp.tun && decide (tinHi < tLo || tHi < tinLo)) ||
             (sp.tun && decide (tinHi < 16)) ||
             (decide (bHi < 256) && decide (0 < gmLo || 256 < cwLo)) ||
             (decide (0 < gmLo) && (!sp.mi.gemm || decide (tHi < 16 || 16 < tLo || bHi < 512 || 512 < bLo))) ||
             (decide (256 < cwLo) && (!sp.mi.conv || sp.mi.dw || decide (tHi < 32 || 32 < tLo || bHi < 512 || 512 < bLo))) ||
             (decide (256 < bLo && gmHi = 0 && cwHi ≤ 256) && (sp.mi.prec == .int8))) = true) :
    engStaticOk sp bits t tin gm cw = false := by
  cases hok : engStaticOk sp bits t tin gm cw with
  | false => rfl
  | true =>
    exfalso
    unfold engStaticOk engRdOf at hok
    simp only [Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq, decide_eq_true_eq] at hok
    obtain ⟨⟨⟨htinOk, hgemmOk⟩, hconvOk⟩, hrdOk⟩ := hok
    have hshape := legal_wide_shape sp.mi t ⟨bits, if gm = 0 then 0 else 32 * t, cw⟩ hrdOk
    dsimp only at hshape
    simp only [Bool.or_eq_true, Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq, decide_eq_true_eq] at hinf
    rcases hinf with ((((((((h1 | h2) | h3) | h4) | h5) | h6) | h7) | h8) | h9)
    · cases htun : sp.tun <;> simp only [htun, ↓reduceIte, Bool.false_eq_true, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq, decide_eq_true_eq] at htinOk <;> omega
    · cases htun : sp.tun <;> simp only [htun, ↓reduceIte, Bool.false_eq_true, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq, decide_eq_true_eq] at htinOk <;> omega
    · cases htun : sp.tun <;> simp only [htun, ↓reduceIte, Bool.false_eq_true, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq, decide_eq_true_eq] at htinOk <;> omega
    · simp only [h4.1, Bool.false_eq_true, ↓reduceIte, beq_iff_eq] at htinOk; omega
    · simp only [h5.1, ↓reduceIte, Bool.and_eq_true, decide_eq_true_eq] at htinOk; omega
    · have hblt : bits < 256 := by omega
      unfold rdLegal inTree at hrdOk
      simp only [hblt, ↓reduceIte, Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at hrdOk
      rcases h6.2 with hgmpos | hcwgt
      · have hgmne : gm ≠ 0 := by omega
        have : (if gm = 0 then 0 else 32 * t) = 0 := hrdOk.1.2.1.2
        rw [ite_eq_right hgmne] at this; omega
      · have : cw ≤ 256 := hrdOk.1.2.2; omega
    · have hgmne : gm ≠ 0 := by omega
      have hgwne : (if gm = 0 then 0 else 32 * t) ≠ 0 := by rw [ite_eq_right hgmne]; omega
      have ⟨ht16, hb512⟩ := hshape.1 hgwne
      rcases h7.2 with hng | hbad
      · rcases hgemmOk with hg' | hg0
        · rw [hng] at hg'; cases hg'
        · omega
      · omega
    · have hcwgt : 256 < cw := by omega
      have ⟨ht32, hb512, hndw⟩ := hshape.2 hcwgt
      rcases h8.2 with (hnc | hdw) | hbad
      · rcases hconvOk with hc' | hcle
        · rw [hnc] at hc'; cases hc'
        · omega
      · rw [hdw] at hndw; cases hndw
      · omega
    · obtain ⟨⟨⟨h256, hgm0⟩, hcw256⟩, hp⟩ := h9
      have hnotlt : ¬ bits < 256 := by omega
      have hgmpt0 : gm = 0 := by omega
      unfold rdLegal inTree at hrdOk
      simp only [hnotlt, ↓reduceIte, hgmpt0, Bool.and_eq_true, Bool.or_eq_true,
        Bool.not_eq_true', Bool.and_eq_false_iff, decide_eq_true_eq, decide_eq_false_iff_not,
        bne_iff_ne] at hrdOk
      rcases hrdOk.1.2.2 with hleft | hne
      · rcases hleft with (hnb | hne0) | hncw
        · omega
        · simp at hne0
        · omega
      · exact hne hp

theorem engBoxInfeasRule_sound (axes : List (List Nat)) (specsAll : List EngSpec) (box : IdxBox) (pt : IdxPt)
    (e : Nat) (sp : EngSpec) (hav : axesValidBool axes specsAll = true) (hbv : boxValid axes box = true)
    (hin : inIdxBox box pt = true) (he : e < specsAll.length)
    (hinf : engBoxInfeasRule axes box (boxBitsRange axes box).1 (boxBitsRange axes box).2 e sp = true) :
    let bits := axisVal axes 0 (pt.getD 0 0)
    let (t, tin, _, gm, cw) := engPtVals axes pt e
    engStaticOk sp bits t tin gm cw = false := by
  have hb := boxBitsRange_spec axes specsAll box pt hav hbv hin
  have hbox := engBoxOf_spec axes specsAll box pt e hav hbv hin he
  exact engBoxInfeasRule_core sp
    (axisVal axes 0 (pt.getD 0 0)) (boxBitsRange axes box).1 (boxBitsRange axes box).2
    (engPtVals axes pt e).1 (engBoxOf axes box e).tLo (engBoxOf axes box e).tHi
    (engPtVals axes pt e).2.1 (engBoxOf axes box e).tinLo (engBoxOf axes box e).tinHi
    (engPtVals axes pt e).2.2.2.1 (axisVal axes (1 + 5 * e + 3) (box.getD (1 + 5 * e + 3) (0, 0)).1)
    (axisVal axes (1 + 5 * e + 3) (box.getD (1 + 5 * e + 3) (0, 0)).2)
    (engPtVals axes pt e).2.2.2.2 (axisVal axes (1 + 5 * e + 4) (box.getD (1 + 5 * e + 4) (0, 0)).1)
    (axisVal axes (1 + 5 * e + 4) (box.getD (1 + 5 * e + 4) (0, 0)).2)
    hbox.1.1 hb.2.1.1 hb.2.1.2 hbox.2.1.1 hbox.2.1.2.1 hbox.2.1.2.2.1 hbox.2.1.2.2.2.1
    hbox.2.2.1 hbox.2.2.2.1 hbox.2.2.2.2.1 hbox.2.2.2.2.2 hinf

theorem socEngBoxInfeasRuleGo_sound (axes : List (List Nat)) (specsAll : List EngSpec) (box : IdxBox) (pt : IdxPt)
    (hav : axesValidBool axes specsAll = true) (hbv : boxValid axes box = true) (hin : inIdxBox box pt = true) :
    ∀ e sps, e + sps.length ≤ specsAll.length →
      socEngBoxInfeasRuleGo axes box (boxBitsRange axes box).1 (boxBitsRange axes box).2 e sps = true →
      socEngStaticGo axes pt (axisVal axes 0 (pt.getD 0 0)) e sps = false
  | _, [], _, h => by simp [socEngBoxInfeasRuleGo] at h
  | e, sp :: rest, hlen, h => by
    simp only [socEngBoxInfeasRuleGo, Bool.or_eq_true] at h
    simp only [socEngStaticGo, Bool.and_eq_false_iff]
    rcases h with h1 | h2
    · left; exact engBoxInfeasRule_sound axes specsAll box pt e sp hav hbv hin (by simp at hlen; omega) h1
    · right; exact socEngBoxInfeasRuleGo_sound axes specsAll box pt hav hbv hin (e + 1) rest (by simp at hlen; omega) h2

/-- ★★BOX RULE / CUT INFEASIBILITY THEOREM: if `boxInfeasRule I box = true`,
    then EVERY point in `box` fails static legality, user rules, or conflict cuts! -/
theorem boxInfeasRule_sound (I : SocInst) (box : IdxBox) (pt : IdxPt)
    (hav : axesValidBool I.axes I.specs = true) (hbv : boxValid I.axes box = true)
    (hin : inIdxBox box pt = true) (hinf : boxInfeasRule I box = true) :
    socStaticOk I pt = false := by
  unfold boxInfeasRule at hinf
  simp only [Bool.or_eq_true, Bool.and_eq_true, Bool.not_eq_true', List.any_eq_true] at hinf
  unfold socStaticOk
  simp only [Bool.and_eq_false_iff, Bool.not_eq_false', List.any_eq_true]
  rcases hinf with ((h1 | ⟨rb, hrb, hsub⟩) | ⟨cb, hcb, hsub⟩) | ⟨hsing, hns⟩
  · left; left
    exact socEngBoxInfeasRuleGo_sound I.axes I.specs box pt hav hbv hin 0 I.specs (by omega) h1
  · left; right
    exact ⟨rb, hrb, inIdxBox_of_boxSub hsub hin⟩
  · right
    exact ⟨cb, hcb, inIdxBox_of_boxSub hsub hin⟩
  · have hpt := (inIdxBox_singleton_iff box pt hsing).1 hin
    rw [hpt]
    unfold socStaticOk at hns
    simp only [Bool.and_eq_false_iff, Bool.not_eq_false', List.any_eq_true] at hns
    exact hns

/-! ## 8. True `O(|T|)` Region-Level Verifier (`verifyRegion`) & Exhaustive Equivalence -/

/-- Leaf justification in a region-level B&B partition tree. -/
inductive RJust where
  | infeasBudget
  | infeasRule
  | bnd (lb k : Nat)
  | singleton (v : Nat)
  deriving Repr, DecidableEq, Inhabited

/-- Axis-aligned Cartesian space partition tree. -/
inductive RTree where
  | leaf (j : RJust)
  | node (ax cut : Nat) (l r : RTree)
  deriving Repr, DecidableEq, Inhabited

def validSplit (box : IdxBox) (ax cut : Nat) : Bool :=
  decide (ax < box.length) &&
  let iv := box.getD ax (0, 0)
  decide (iv.1 ≤ cut && cut < iv.2)

def setAt : IdxBox → Nat → (Nat × Nat) → IdxBox
  | [], _, _ => []
  | _ :: xs, 0, v => v :: xs
  | x :: xs, n + 1, v => x :: setAt xs n v

def splitLeft (box : IdxBox) (ax cut : Nat) : IdxBox :=
  setAt box ax ((box.getD ax (0, 0)).1, cut)

def splitRight (box : IdxBox) (ax cut : Nat) : IdxBox :=
  setAt box ax (cut + 1, (box.getD ax (0, 0)).2)

theorem setAt_valid : ∀ (axes : List (List Nat)) (box : IdxBox) (ax : Nat) (iv : Nat × Nat),
    boxValid axes box = true → ax < box.length → iv.1 ≤ iv.2 → iv.2 < (axes.getD ax []).length →
    boxValid axes (setAt box ax iv) = true
  | [], [], _, _, _, hlt, _, _ => by simp at hlt
  | [], _ :: _, _, _, hv, _, _, _ => by simp [boxValid] at hv
  | _ :: _, [], _, _, hv, _, _, _ => by simp [boxValid] at hv
  | ax0 :: rest, _ :: bs, 0, (lo', hi'), hv, _, h1, h2 => by
    simp only [boxValid, setAt, Bool.and_eq_true, decide_eq_true_eq] at hv ⊢
    exact ⟨⟨h1, by simpa using h2⟩, hv.2⟩
  | ax0 :: rest, iv0 :: bs, a + 1, iv, hv, hlt, h1, h2 => by
    simp only [boxValid, setAt, Bool.and_eq_true] at hv ⊢
    exact ⟨hv.1, setAt_valid rest bs a iv hv.2 (by simpa using hlt) h1 (by simpa using h2)⟩

theorem splitLeft_valid (axes : List (List Nat)) (box : IdxBox) (ax cut : Nat)
    (hv : boxValid axes box = true) (hs : validSplit box ax cut = true) :
    boxValid axes (splitLeft box ax cut) = true := by
  simp only [validSplit, Bool.and_eq_true, decide_eq_true_eq] at hs
  have hblen := boxValid_len hv
  have hiv := getD_boxValid axes box ax hv (by omega)
  exact setAt_valid axes box ax _ hv hs.1 hs.2.1 (by omega)

theorem splitRight_valid (axes : List (List Nat)) (box : IdxBox) (ax cut : Nat)
    (hv : boxValid axes box = true) (hs : validSplit box ax cut = true) :
    boxValid axes (splitRight box ax cut) = true := by
  simp only [validSplit, Bool.and_eq_true, decide_eq_true_eq] at hs
  have hblen := boxValid_len hv
  have hiv := getD_boxValid axes box ax hv (by omega)
  exact setAt_valid axes box ax _ hv hs.1 (by omega) hiv.2

theorem inIdxBox_setAt : ∀ (box : IdxBox) (pt : IdxPt) (ax : Nat) (iv : Nat × Nat),
    inIdxBox box pt = true → ax < box.length → iv.1 ≤ pt.getD ax 0 → pt.getD ax 0 ≤ iv.2 →
    inIdxBox (setAt box ax iv) pt = true
  | [], _, _, _, _, hlt, _, _ => by simp at hlt
  | _ :: _, [], _, _, hin, _, _, _ => by simp [inIdxBox] at hin
  | _ :: bs, x :: ps, 0, (lo', hi'), hin, _, h1, h2 => by
    simp only [inIdxBox, setAt, Bool.and_eq_true, decide_eq_true_eq] at hin ⊢
    exact ⟨⟨by simpa using h1, by simpa using h2⟩, hin.2⟩
  | iv0 :: bs, x :: ps, a + 1, iv, hin, hlt, h1, h2 => by
    simp only [inIdxBox, setAt, Bool.and_eq_true] at hin ⊢
    exact ⟨hin.1, inIdxBox_setAt bs ps a iv hin.2 (by simpa using hlt) (by simpa using h1) (by simpa using h2)⟩

theorem split_partition (box : IdxBox) (ax cut : Nat) (pt : IdxPt)
    (hs : validSplit box ax cut = true) (hin : inIdxBox box pt = true) :
    (pt.getD ax 0 ≤ cut → inIdxBox (splitLeft box ax cut) pt = true) ∧
    (cut < pt.getD ax 0 → inIdxBox (splitRight box ax cut) pt = true) := by
  simp only [validSplit, Bool.and_eq_true, decide_eq_true_eq] at hs
  have hpt := getD_inIdxBox box pt ax hin hs.1
  constructor
  · intro hle
    exact inIdxBox_setAt box pt ax _ hin hs.1 hpt.1 hle
  · intro hgt
    exact inIdxBox_setAt box pt ax _ hin hs.1 (by omega) hpt.2

theorem boxSub_setAt_left : ∀ (b1 b2 : IdxBox) (ax : Nat) (iv : Nat × Nat),
    boxSub b1 b2 = true → ax < b1.length →
    (b2.getD ax (0, 0)).1 ≤ iv.1 → iv.2 ≤ (b2.getD ax (0, 0)).2 →
    boxSub (setAt b1 ax iv) b2 = true
  | [], _, _, _, _, hlt, _, _ => by simp at hlt
  | _ :: _, [], _, _, hsub, _, _, _ => by simp [boxSub] at hsub
  | _ :: xs, (c, d) :: ys, 0, (lo', hi'), hsub, _, h1, h2 => by
    simp only [boxSub, setAt, Bool.and_eq_true, decide_eq_true_eq] at hsub ⊢
    exact ⟨⟨by simpa using h1, by simpa using h2⟩, hsub.2⟩
  | x :: xs, y :: ys, a + 1, iv, hsub, hlt, h1, h2 => by
    simp only [boxSub, setAt, Bool.and_eq_true] at hsub ⊢
    exact ⟨hsub.1, boxSub_setAt_left xs ys a iv hsub.2 (by simpa using hlt) (by simpa using h1) (by simpa using h2)⟩

theorem boxSub_setAt_right : ∀ (b1 b2 : IdxBox) (ax : Nat) (iv : Nat × Nat),
    boxSub b1 b2 = true → ax < b2.length →
    iv.1 ≤ (b1.getD ax (0, 0)).1 → (b1.getD ax (0, 0)).2 ≤ iv.2 →
    boxSub b1 (setAt b2 ax iv) = true
  | _, [], _, _, _, hlt, _, _ => by simp at hlt
  | [], _ :: _, _, _, hsub, _, _, _ => by simp [boxSub] at hsub
  | (a, b) :: xs, _ :: ys, 0, (lo', hi'), hsub, _, h1, h2 => by
    simp only [boxSub, setAt, Bool.and_eq_true, decide_eq_true_eq] at hsub ⊢
    exact ⟨⟨by simpa using h1, by simpa using h2⟩, hsub.2⟩
  | x :: xs, y :: ys, a + 1, iv, hsub, hlt, h1, h2 => by
    simp only [boxSub, setAt, Bool.and_eq_true] at hsub ⊢
    exact ⟨hsub.1, boxSub_setAt_right xs ys a iv hsub.2 (by simpa using hlt) (by simpa using h1) (by simpa using h2)⟩

theorem splitLeft_sub (box : IdxBox) (ax cut : Nat) (hs : validSplit box ax cut = true) :
    boxSub (splitLeft box ax cut) box = true := by
  simp only [validSplit, Bool.and_eq_true, decide_eq_true_eq] at hs
  exact boxSub_setAt_left box box ax _ (boxSub_refl box) hs.1 (Nat.le_refl _) (by omega)

theorem splitRight_sub (box : IdxBox) (ax cut : Nat) (hs : validSplit box ax cut = true) :
    boxSub (splitRight box ax cut) box = true := by
  simp only [validSplit, Bool.and_eq_true, decide_eq_true_eq] at hs
  exact boxSub_setAt_left box box ax _ (boxSub_refl box) hs.1 (by omega) (Nat.le_refl _)

/-- `O(1)` whole-box 3%-narrow-bus optimality check against box lower bound `lb`. -/
def condBoxLb (r m : SocRec) (bitsLo bitsHi lb : Nat) : Bool :=
  decide (r.val * mgDen ≤ lb * (mgDen + mgNum)) &&
  (!(bitsLo < r.bits) || decide (m.val * (mgDen + mgNum) < lb * mgDen)) &&
  (!(bitsLo ≤ r.bits && r.bits ≤ bitsHi) || decide (r.val < lb))

/-- Exact 3%-narrow-bus optimality check for a singleton point record `z`. -/
def condEx (r m z : SocRec) : Bool :=
  decide (r.val * mgDen ≤ z.val * (mgDen + mgNum)) &&
  (!(z.bits < r.bits) || decide (m.val * (mgDen + mgNum) < z.val * mgDen)) &&
  (!(z.bits == r.bits) || !keyLt (keyS z) (keyS r)) &&
  (!(z.bits == r.bits && z.idx < r.idx) || keyLt (keyS r) (keyS z))

/-- Check a single leaf in `O(E)` (for `infeas*`), `O(k)` (for `bnd`), or `O(|layers|)` (for `singleton`). -/
def checkLeaf (I : SocInst) (ranks : List (List Nat)) (r m : SocRec) (box : IdxBox) : RJust → Bool
  | .infeasBudget => boxInfeasBudget I box
  | .infeasRule => boxInfeasRule I box
  | .bnd lb k =>
    let (bLo, bHi) := boxBitsRange I.axes box
    condBoxLb r m bLo bHi lb && decide (lb ≤ boxSocPrefixLB I ranks k box)
  | .singleton v =>
    isSingleton box &&
    let pt := boxLoPt box
    socLegal I pt &&
    (socCost I pt == v) &&
    condEx r m (I.evalRecWithVal pt v)

/-- Recursive `O(|T|)` tree checker (NEVER enumerates points inside pruned boxes!). -/
def checkTree (I : SocInst) (ranks : List (List Nat)) (r m : SocRec) (box : IdxBox) : RTree → Bool
  | .leaf j => checkLeaf I ranks r m box j
  | .node ax cut l ri =>
    validSplit box ax cut &&
    checkTree I ranks r m (splitLeft box ax cut) l &&
    checkTree I ranks r m (splitRight box ax cut) ri

/-- ★★TRUE `O(|T|)` REGION-LEVEL VERIFIER: verifies global 3%-narrow-bus optimality over the
    entire Cartesian grid (even `|D| > 10^6`) by walking ONLY the certificate tree `T`! -/
def verifyRegion (I : SocInst) (ranks : List (List Nat)) (T : RTree) (rPt mPt : IdxPt) : Bool :=
  axesValidBool I.axes I.specs &&
  ptInGrid I.axes rPt && socLegal I rPt &&
  ptInGrid I.axes mPt && socLegal I mPt &&
  let r := I.evalRec rPt
  let m := I.evalRec mPt
  checkTree I ranks r m (rootBox I.axes) T

/-- Pointwise optimality predicate satisfied by every point in a verified box. -/
def PtOk (I : SocInst) (r m : SocRec) (pt : IdxPt) : Prop :=
  socLegal I pt = true →
  let z := I.evalRec pt
  r.val * mgDen ≤ z.val * (mgDen + mgNum) ∧
  (z.bits < r.bits → m.val * (mgDen + mgNum) < z.val * mgDen) ∧
  (z.bits = r.bits → keyLt (keyS z) (keyS r) = false) ∧
  (z.bits = r.bits → z.idx < r.idx → keyLt (keyS r) (keyS z) = true)

/-- Global 3%-narrow-bus optimality specification over the full Cartesian grid of `I`. -/
def SocOpt (I : SocInst) (r : SocRec) : Prop :=
  ptInGrid I.axes r.pt = true ∧
  r = I.evalRec r.pt ∧
  socLegal I r.pt = true ∧
  (∀ pt, ptInGrid I.axes pt = true → socLegal I pt = true →
    r.val * mgDen ≤ (I.evalRec pt).val * (mgDen + mgNum)) ∧
  (∀ pt, ptInGrid I.axes pt = true → socLegal I pt = true →
    (I.evalRec pt).bits < r.bits →
    ∃ mPt, ptInGrid I.axes mPt = true ∧ socLegal I mPt = true ∧
      (I.evalRec mPt).val * (mgDen + mgNum) < (I.evalRec pt).val * mgDen) ∧
  (∀ pt, ptInGrid I.axes pt = true → socLegal I pt = true →
    (I.evalRec pt).bits = r.bits → keyLt (keyS (I.evalRec pt)) (keyS r) = false) ∧
  (∀ pt, ptInGrid I.axes pt = true → socLegal I pt = true →
    (I.evalRec pt).bits = r.bits → (I.evalRec pt).idx < r.idx → keyLt (keyS r) (keyS (I.evalRec pt)) = true)

theorem condBoxLb_sound (I : SocInst) (r m : SocRec) (box : IdxBox) (pt : IdxPt) (lb : Nat)
    (hav : axesValidBool I.axes I.specs = true) (hbv : boxValid I.axes box = true)
    (hin : inIdxBox box pt = true)
    (hcond : condBoxLb r m (boxBitsRange I.axes box).1 (boxBitsRange I.axes box).2 lb = true)
    (hlb : lb ≤ socCost I pt) :
    PtOk I r m pt := by
  intro _
  have hb := boxBitsRange_spec I.axes I.specs box pt hav hbv hin
  have hb1 : (boxBitsRange I.axes box).1 ≤ (I.evalRec pt).bits := hb.2.1.1
  have hb2 : (I.evalRec pt).bits ≤ (boxBitsRange I.axes box).2 := hb.2.1.2
  have hval : lb ≤ (I.evalRec pt).val := hlb
  dsimp only [boxBitsRange, SocInst.evalRec, SocInst.evalRecWithVal] at hb1 hb2 hcond ⊢
  unfold condBoxLb at hcond
  simp only [Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true', decide_eq_true_eq,
    decide_eq_false_iff_not] at hcond
  obtain ⟨⟨h1, h2⟩, h3⟩ := hcond
  refine ⟨Nat.le_trans h1 (Nat.mul_le_mul_right _ hval), ?_, ?_, ?_⟩
  · intro hlt
    rcases h2 with hnot | hltm
    · omega
    · exact Nat.lt_of_lt_of_le hltm (Nat.mul_le_mul_right _ hval)
  · intro heq
    rcases h3 with hnot | hltv
    · exfalso
      simp only [Bool.and_eq_false_iff, decide_eq_false_iff_not] at hnot
      rcases hnot with hn | hn <;> omega
    · have hgt : r.val < (I.evalRec pt).val := Nat.lt_of_lt_of_le hltv hval
      unfold keyLt keyS
      simp only [Bool.or_eq_false_iff, Bool.and_eq_false_iff, decide_eq_false_iff_not]
      exact ⟨by omega, Or.inl (by omega)⟩
  · intro heq _
    rcases h3 with hnot | hltv
    · exfalso
      simp only [Bool.and_eq_false_iff, decide_eq_false_iff_not] at hnot
      rcases hnot with hn | hn <;> omega
    · have hgt : r.val < (I.evalRec pt).val := Nat.lt_of_lt_of_le hltv hval
      unfold keyLt keyS
      simp only [Bool.or_eq_true, decide_eq_true_eq]
      exact Or.inl hgt

theorem condEx_sound (I : SocInst) (r m : SocRec) (pt : IdxPt)
    (hcond : condEx r m (I.evalRec pt) = true) : PtOk I r m pt := by
  intro _
  unfold condEx at hcond
  simp only [Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true',
    decide_eq_true_eq, decide_eq_false_iff_not] at hcond
  obtain ⟨⟨⟨h1, h2⟩, h3⟩, h4⟩ := hcond
  refine ⟨h1, ?_, ?_, ?_⟩
  · intro hlt
    rcases h2 with h | h
    · omega
    · exact h
  · intro heq
    rcases h3 with h | h
    · exact absurd heq (by simpa [beq_eq_false_iff_ne] using h)
    · exact h
  · intro heq hidx
    rcases h4 with h | h
    · exfalso
      simp only [Bool.and_eq_false_iff, beq_eq_false_iff_ne, decide_eq_false_iff_not] at h
      rcases h with hne | hnlt
      · exact hne heq
      · omega
    · exact h

theorem checkLeaf_sound (I : SocInst) (ranks : List (List Nat)) (r m : SocRec) (box : IdxBox) (j : RJust) (pt : IdxPt)
    (hav : axesValidBool I.axes I.specs = true) (hbv : boxValid I.axes box = true)
    (hin : inIdxBox box pt = true) (hchk : checkLeaf I ranks r m box j = true) :
    PtOk I r m pt := by
  cases j with
  | infeasBudget =>
    intro hleg
    have hf := boxInfeasBudget_sound I box pt hav hbv hin hchk
    unfold socLegal at hleg; simp only [hf, Bool.and_false] at hleg; cases hleg
  | infeasRule =>
    intro hleg
    have hf := boxInfeasRule_sound I box pt hav hbv hin hchk
    unfold socLegal at hleg; simp only [hf, Bool.false_and] at hleg; cases hleg
  | bnd lb k =>
    simp only [checkLeaf, Bool.and_eq_true, decide_eq_true_eq] at hchk
    have hle := Nat.le_trans hchk.2 (boxSocPrefixLB_le I ranks k box pt hav hbv hin)
    exact condBoxLb_sound I r m box pt lb hav hbv hin hchk.1 hle
  | singleton v =>
    simp only [checkLeaf, Bool.and_eq_true, beq_iff_eq] at hchk
    obtain ⟨hsing, ⟨_, hv⟩, hcond⟩ := hchk
    have hpt := (inIdxBox_singleton_iff box pt hsing).1 hin
    subst hpt
    have heq : I.evalRecWithVal (boxLoPt box) v = I.evalRec (boxLoPt box) := by
      unfold SocInst.evalRec; rw [hv]
    rw [heq] at hcond
    exact condEx_sound I r m (boxLoPt box) hcond

theorem checkTree_sound (I : SocInst) (ranks : List (List Nat)) (r m : SocRec) :
    ∀ (T : RTree) (box : IdxBox),
      axesValidBool I.axes I.specs = true →
      boxValid I.axes box = true →
      checkTree I ranks r m box T = true →
      ∀ pt, inIdxBox box pt = true → PtOk I r m pt
  | .leaf j, box, hav, hbv, hchk, pt, hin =>
    checkLeaf_sound I ranks r m box j pt hav hbv hin hchk
  | .node ax cut l ri, box, hav, hbv, hchk, pt, hin => by
    simp only [checkTree, Bool.and_eq_true] at hchk
    obtain ⟨⟨hs, hl⟩, hr⟩ := hchk
    have hp := split_partition box ax cut pt hs hin
    by_cases hle : pt.getD ax 0 ≤ cut
    · exact checkTree_sound I ranks r m l (splitLeft box ax cut) hav (splitLeft_valid I.axes box ax cut hbv hs) hl pt (hp.1 hle)
    · exact checkTree_sound I ranks r m ri (splitRight box ax cut) hav (splitRight_valid I.axes box ax cut hbv hs) hr pt (hp.2 (by omega))

/-- ★★MAIN SOUNDNESS THEOREM FOR `O(|T|)` REGION VERIFIER:
    If `verifyRegion I ranks T rPt mPt = true`, then `I.evalRec rPt` is the unique global
    3%-narrow-bus optimal configuration across EVERY point in the entire Cartesian grid! -/
theorem verifyRegion_sound (I : SocInst) (ranks : List (List Nat)) (T : RTree) (rPt mPt : IdxPt)
    (h : verifyRegion I ranks T rPt mPt = true) :
    SocOpt I (I.evalRec rPt) := by
  unfold verifyRegion at h
  simp only [Bool.and_eq_true] at h
  obtain ⟨⟨⟨⟨⟨hav, hrGrid⟩, hrLeg⟩, hmGrid⟩, hmLeg⟩, htree⟩ := h
  have hrbValid := rootBox_valid I.axes (axesValid_all_nonempty I.axes I.specs hav)
  have hok := checkTree_sound I ranks (I.evalRec rPt) (I.evalRec mPt) T (rootBox I.axes) hav hrbValid htree
  refine ⟨hrGrid, rfl, hrLeg, ?_, ?_, ?_, ?_⟩
  · intro pt hpt hleg
    exact (hok pt (inIdxBox_rootBox I.axes pt hpt) hleg).1
  · intro pt hpt hleg hlt
    exact ⟨mPt, hmGrid, hmLeg, (hok pt (inIdxBox_rootBox I.axes pt hpt) hleg).2.1 hlt⟩
  · intro pt hpt hleg heq
    exact (hok pt (inIdxBox_rootBox I.axes pt hpt) hleg).2.2.1 heq
  · intro pt hpt hleg heq hidx
    exact (hok pt (inIdxBox_rootBox I.axes pt hpt) hleg).2.2.2 heq hidx

/-! ### 8.1 Exhaustive Equivalence (`verifyRegion_eq_exhaustive`) -/

/-- Specification-only exhaustive evaluation over the entire Cartesian grid. -/
def exhaustiveRecs (I : SocInst) : List SocRec :=
  (enumGrid I.axes).map (fun pt => I.evalRec pt)

/-- Specification-only exact exhaustive 3%-narrow-bus selection (matching `DseRd.pick`). -/
def exhaustivePick (I : SocInst) : Option SocRec :=
  pick mgNum mgDen platWidths (fun r => r.bits) (fun r => r.val) (fun r => r.luteq4)
    ((exhaustiveRecs I).filter (fun r => socLegal I r.pt))

theorem pairwise_range : ∀ n, (List.range n).Pairwise (· < ·)
  | 0 => List.Pairwise.nil
  | n + 1 => by
    rw [List.range_succ, List.pairwise_append]
    refine ⟨pairwise_range n, List.pairwise_singleton _ _, ?_⟩
    intro a ha b hb
    simp only [List.mem_range] at ha
    simp only [List.mem_singleton] at hb
    omega

theorem pairwise_flatMap {α β : Type} {R : β → β → Prop} {f : α → List β} :
    ∀ (l : List α),
      (∀ x ∈ l, (f x).Pairwise R) →
      (∀ a b, a ∈ l → b ∈ l → (∀ (l1 l2 : List α), l = l1 ++ a :: l2 → b ∈ l2 → ∀ u ∈ f a, ∀ v ∈ f b, R u v)) →
      (l.flatMap f).Pairwise R := by
  intro l
  induction l with
  | nil => intro _ _; exact List.Pairwise.nil
  | cons x xs ih =>
    intro hall hcross
    simp only [List.flatMap_cons, List.pairwise_append]
    refine ⟨hall x List.mem_cons_self, ih (fun y hy => hall y (List.mem_cons_of_mem _ hy)) ?_, ?_⟩
    · intro a b ha hb l1 l2 hsp hbl2 u hu v hv
      exact hcross a b (List.mem_cons_of_mem _ ha) (List.mem_cons_of_mem _ hb) (x :: l1) l2 (by simp [hsp]) hbl2 u hu v hv
    · intro u hu v hv
      simp only [List.mem_flatMap] at hv
      obtain ⟨y, hy, hvy⟩ := hv
      exact hcross x y List.mem_cons_self (List.mem_cons_of_mem _ hy) [] xs rfl hy u hu v hvy

theorem range_order (n a b : Nat) (l1 l2 : List Nat) (h : List.range n = l1 ++ a :: l2) (hb : b ∈ l2) : a < b := by
  have hp := pairwise_range n
  rw [h, List.pairwise_append] at hp
  exact (List.pairwise_cons.1 hp.2.1).1 b hb

theorem enumGrid_pairwise_idx : ∀ (axes : List (List Nat)),
    (enumGrid axes).Pairwise (fun p1 p2 => idxOf axes p1 < idxOf axes p2)
  | [] => List.pairwise_singleton _ _
  | ax :: rest => by
    unfold enumGrid
    apply pairwise_flatMap
    · intro i _
      have ih := enumGrid_pairwise_idx rest
      rw [List.pairwise_map]
      exact ih.imp (fun h => by simp only [idxOf]; omega)
    · intro i j hi hj l1 l2 hsp hjl2 u hu v hv
      have hij : i < j := range_order ax.length i j l1 l2 hsp hjl2
      simp only [List.mem_map] at hu hv
      obtain ⟨pu, hpu, rfl⟩ := hu
      obtain ⟨pv, hpv, rfl⟩ := hv
      have hpuG := (mem_enumGrid_iff rest pu).1 hpu
      have hlt := idxOf_lt_gridSize rest pu hpuG
      simp only [idxOf]
      have hmul : (i + 1) * gridSize rest ≤ j * gridSize rest := Nat.mul_le_mul_right _ hij
      rw [Nat.add_mul, Nat.one_mul] at hmul
      omega

theorem exhaustiveRecs_pairwise_idx (I : SocInst) :
    (exhaustiveRecs I).Pairwise (fun a b => a.idx < b.idx) := by
  unfold exhaustiveRecs
  rw [List.pairwise_map]
  exact (enumGrid_pairwise_idx I.axes).imp (fun h => h)

theorem argminFirst_before_s {α : Type} (key : α → Dse.Key) : ∀ (pre post : List α) (y : α),
    argminFirst key (pre ++ post) = some y → y ∈ post → (∀ z ∈ pre, z ≠ y) →
    ∀ z ∈ pre, keyLt (key y) (key z) = true
  | [], _, _, _, _, _, z, hz => by simp at hz
  | x :: pre, post, y, h, hy, hne, z, hz => by
    simp only [List.cons_append] at h
    unfold argminFirst at h
    cases hm : argminFirst key (pre ++ post) with
    | none =>
      have hne' : pre ++ post ≠ [] := by
        intro he; rw [List.append_eq_nil_iff] at he; rw [he.2] at hy; simp at hy
      have hs := argminFirst_some key _ hne'
      rw [hm] at hs; simp at hs
    | some w =>
      rw [hm] at h
      by_cases hlt : keyLt (key w) (key x) = true
      · simp only [hlt, ↓reduceIte, Option.some.injEq] at h
        subst h
        rcases List.mem_cons.1 hz with rfl | hz'
        · exact hlt
        · exact argminFirst_before_s key pre post w hm hy (fun u hu => hne u (List.mem_cons_of_mem _ hu)) z hz'
      · simp only [hlt, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at h
        exact absurd h (hne x List.mem_cons_self)

theorem mem_exhaustiveRecs_iff (I : SocInst) (r : SocRec) :
    r ∈ exhaustiveRecs I ↔ ptInGrid I.axes r.pt = true ∧ r = I.evalRec r.pt := by
  unfold exhaustiveRecs
  simp only [List.mem_map, mem_enumGrid_iff]
  constructor
  · rintro ⟨pt, hpt, rfl⟩; exact ⟨hpt, rfl⟩
  · rintro ⟨hpt, heq⟩; exact ⟨r.pt, hpt, heq.symm⟩

theorem exhaustiveRecs_bits_plat (I : SocInst) (hav : axesValidBool I.axes I.specs = true)
    (r : SocRec) (hr : r ∈ exhaustiveRecs I) : r.bits ∈ platWidths := by
  obtain ⟨hpt, heq⟩ := (mem_exhaustiveRecs_iff I r).1 hr
  have hrb := rootBox_valid I.axes (axesValid_all_nonempty I.axes I.specs hav)
  have hin := inIdxBox_rootBox I.axes r.pt hpt
  have hb := boxBitsRange_spec I.axes I.specs (rootBox I.axes) r.pt hav hrb hin
  rw [heq]; exact hb.2.2

theorem exhaustivePick_opt (I : SocInst) (hav : axesValidBool I.axes I.specs = true) (r : SocRec)
    (h : exhaustivePick I = some r) : SocOpt I r := by
  have h' : pick mgNum mgDen platWidths (fun r : SocRec => r.bits) (fun r => r.val) (fun r => r.luteq4)
      ((exhaustiveRecs I).filter (fun r => socLegal I r.pt)) = some r := h
  have hmem := pick_mem _ _ _ _ _ _ _ r h'
  rw [List.mem_filter] at hmem
  obtain ⟨hrGrid, hrEq⟩ := (mem_exhaustiveRecs_iff I r).1 hmem.1
  have hpw := exhaustiveRecs_pairwise_idx I
  refine ⟨hrGrid, hrEq, hmem.2, ?_, ?_, ?_, ?_⟩
  · intro pt hpt hleg
    have hm : I.evalRec pt ∈ (exhaustiveRecs I).filter (fun r => socLegal I r.pt) :=
      List.mem_filter.2 ⟨(mem_exhaustiveRecs_iff I _).2 ⟨hpt, rfl⟩, hleg⟩
    exact pick_within _ _ _ _ _ _ _ r h' _ hm
  · intro pt hpt hleg hlt
    have hzmem : I.evalRec pt ∈ exhaustiveRecs I := (mem_exhaustiveRecs_iff I _).2 ⟨hpt, rfl⟩
    have hm : I.evalRec pt ∈ (exhaustiveRecs I).filter (fun r => socLegal I r.pt) :=
      List.mem_filter.2 ⟨hzmem, hleg⟩
    obtain ⟨y, hy, _, hv⟩ := pick_narrowest _ _ _ _ _ _ _ r platWidths_sorted h' _ hm
      (exhaustiveRecs_bits_plat I hav _ hzmem) hlt
    rw [List.mem_filter] at hy
    obtain ⟨hyGrid, hyEq⟩ := (mem_exhaustiveRecs_iff I y).1 hy.1
    exact ⟨y.pt, hyGrid, hy.2, by rw [← hyEq]; exact hv⟩
  · intro pt hpt hleg heq
    have hm : I.evalRec pt ∈ (exhaustiveRecs I).filter (fun r => socLegal I r.pt) :=
      List.mem_filter.2 ⟨(mem_exhaustiveRecs_iff I _).2 ⟨hpt, rfl⟩, hleg⟩
    exact pick_first _ _ _ _ _ _ _ r h' _ hm heq
  · intro pt hpt hleg heq hidx
    unfold pick at h'
    cases hmv : minVal (fun r : SocRec => r.val) ((exhaustiveRecs I).filter (fun r => socLegal I r.pt)) with
    | none => rw [hmv] at h'; cases h'
    | some top =>
      rw [hmv] at h'
      obtain ⟨w, _, hb, _⟩ := scan_spec _ _ _ _ _ _ _ _ r h'
      have hrw := (bestIn_mem _ _ _ _ _ r hb).2
      unfold bestIn at hb
      have hpw2 : (((exhaustiveRecs I).filter (fun r => socLegal I r.pt)).filter (fun r => r.bits == w)).Pairwise
          (fun a b => a.idx < b.idx) := (hpw.filter _).filter _
      have hrL := argminFirst_mem _ _ r hb
      have hzL : I.evalRec pt ∈ ((exhaustiveRecs I).filter (fun r => socLegal I r.pt)).filter (fun r => r.bits == w) := by
        simp only [List.mem_filter, beq_iff_eq]
        exact ⟨⟨(mem_exhaustiveRecs_iff I _).2 ⟨hpt, rfl⟩, hleg⟩, heq.trans hrw⟩
      obtain ⟨pre, post, hsplit⟩ := List.append_of_mem hrL
      have hp := List.pairwise_append.1 (hsplit ▸ hpw2)
      have hpre : ∀ u ∈ pre, u.idx < r.idx := fun u hu => hp.2.2 u hu r List.mem_cons_self
      have hpost : ∀ u ∈ post, r.idx < u.idx := fun u hu => (List.pairwise_cons.1 hp.2.1).1 u hu
      have hzpre : I.evalRec pt ∈ pre := by
        rw [hsplit] at hzL
        rcases List.mem_append.1 hzL with h1 | h1
        · exact h1
        · rcases List.mem_cons.1 h1 with h2 | h2
          · rw [h2] at hidx; omega
          · have := hpost _ h2; omega
      rw [hsplit] at hb
      exact argminFirst_before_s _ pre (r :: post) r hb List.mem_cons_self
        (fun u hu he => by have := hpre u hu; rw [he] at this; omega) _ hzpre

theorem socOpt_unique (I : SocInst) (r1 r2 : SocRec) (h1 : SocOpt I r1) (h2 : SocOpt I r2) : r1 = r2 := by
  obtain ⟨g1, e1, l1, b1, c1, d1, f1⟩ := h1
  obtain ⟨g2, e2, l2, b2, c2, d2, f2⟩ := h2
  have hw : r1.bits = r2.bits := by
    rcases Nat.lt_trichotomy r1.bits r2.bits with h | h | h
    · obtain ⟨mPt, hmG, hmL, hv⟩ := c2 r1.pt g1 l1 (by rw [← e1]; exact h)
      have := b1 mPt hmG hmL
      rw [← e1] at hv
      simp only [mgDen, mgNum] at this hv; omega
    · exact h
    · obtain ⟨mPt, hmG, hmL, hv⟩ := c1 r2.pt g2 l2 (by rw [← e2]; exact h)
      have := b2 mPt hmG hmL
      rw [← e2] at hv
      simp only [mgDen, mgNum] at this hv; omega
  have k12 := d1 r2.pt g2 l2 (by rw [← e2]; exact hw.symm)
  have k21 := d2 r1.pt g1 l1 (by rw [← e1]; exact hw)
  rw [← e2] at k12; rw [← e1] at k21
  rcases Nat.lt_trichotomy r1.idx r2.idx with h | h | h
  · have := f2 r1.pt g1 l1 (by rw [← e1]; exact hw) (by rw [← e1]; exact h)
    rw [← e1] at this; rw [this] at k12; cases k12
  · have hidxEq : idxOf I.axes r1.pt = idxOf I.axes r2.pt := by
      have hi1 : r1.idx = idxOf I.axes r1.pt := by rw [e1]; rfl
      have hi2 : r2.idx = idxOf I.axes r2.pt := by rw [e2]; rfl
      omega
    have hptEq := idxOf_injective I.axes r1.pt r2.pt g1 g2 hidxEq
    rw [e1, e2, hptEq]
  · have := f1 r2.pt g2 l2 (by rw [← e2]; exact hw.symm) (by rw [← e2]; exact h)
    rw [← e2] at this; rw [this] at k21; cases k21

theorem exhaustivePick_some_of_legal (I : SocInst) (hav : axesValidBool I.axes I.specs = true)
    (pt : IdxPt) (hpt : ptInGrid I.axes pt = true) (hleg : socLegal I pt = true) :
    ∃ r, exhaustivePick I = some r := by
  let rs := (exhaustiveRecs I).filter (fun r => socLegal I r.pt)
  have hmem : I.evalRec pt ∈ rs := List.mem_filter.2 ⟨(mem_exhaustiveRecs_iff I _).2 ⟨hpt, rfl⟩, hleg⟩
  have hne : rs ≠ [] := List.ne_nil_of_mem hmem
  cases hmv : minVal (fun r : SocRec => r.val) rs with
  | none =>
    cases hrs : rs with
    | nil => exact absurd hrs hne
    | cons x xs => rw [hrs] at hmv; unfold minVal at hmv; cases hmv
  | some top =>
    obtain ⟨y, hy, hyv⟩ := minVal_mem (fun r : SocRec => r.val) rs top hmv
    have hyIn : y ∈ exhaustiveRecs I := (List.mem_filter.1 hy).1
    have hyPlat := exhaustiveRecs_bits_plat I hav y hyIn
    have hwithin : within mgNum mgDen y.val top = true := by
      unfold within; rw [hyv]; simp only [mgDen, mgNum]; exact decide_eq_true (by omega)
    have hsc := scan_some mgNum mgDen (fun r : SocRec => r.bits) (fun r => r.val) (fun r => r.luteq4) rs top
      platWidths ⟨y, hy, hyPlat, hwithin⟩
    cases hs : scan mgNum mgDen (fun r : SocRec => r.bits) (fun r => r.val) (fun r => r.luteq4) rs top platWidths with
    | none => rw [hs] at hsc; simp at hsc
    | some r =>
      refine ⟨r, ?_⟩
      unfold exhaustivePick pick
      change (match minVal (fun r : SocRec => r.val) rs with
        | none => none
        | some top => scan mgNum mgDen (fun r : SocRec => r.bits) (fun r => r.val) (fun r => r.luteq4) rs top platWidths) = some r
      rw [hmv]; exact hs

/-- ★★EXHAUSTIVE EQUIVALENCE THEOREM:
    If the `O(|T|)` region verifier accepts `T` with selection `rPt`, then its selection is
    PROVABLY IDENTICAL to exact exhaustive `DseRd.pick` over the ENTIRE Cartesian grid! -/
theorem verifyRegion_eq_exhaustive (I : SocInst) (ranks : List (List Nat)) (T : RTree) (rPt mPt : IdxPt)
    (h : verifyRegion I ranks T rPt mPt = true) :
    exhaustivePick I = some (I.evalRec rPt) := by
  have hopt := verifyRegion_sound I ranks T rPt mPt h
  unfold verifyRegion at h
  simp only [Bool.and_eq_true] at h
  have hav := h.1.1.1.1.1
  obtain ⟨r', hr'⟩ := exhaustivePick_some_of_legal I hav rPt hopt.1 hopt.2.2.1
  have hopt' := exhaustivePick_opt I hav r' hr'
  have heq := socOpt_unique I r' (I.evalRec rPt) hopt' hopt
  rw [hr', heq]

/-! ## 9. Subtree/Box-Level Selective Reuse (`verifyRegionWarm`) -/

/-- Same cost model inputs (same axes & per-engine specs/layers; board/rules/cuts may change). -/
def SameCost (I0 I : SocInst) : Prop := I0.axes = I.axes ∧ I0.specs = I.specs

theorem socCost_of_sameCost {I0 I : SocInst} (h : SameCost I0 I) (pt : IdxPt) :
    socCost I0 pt = socCost I pt := by
  unfold socCost; rw [h.1, h.2]

/-- Budget tightening check: `b1 ≤ b2` on LUT, DSP, and BRAM. -/
def boardLeBool (b1 b2 : Board) : Bool :=
  decide (b1.lut ≤ b2.lut && b1.dsp ≤ b2.dsp && b1.bram ≤ b2.bram)

theorem socBudgetOk_mono {I0 I : SocInst} (hsc : SameCost I0 I) (hb : boardLeBool I.board I0.board = true)
    (pt : IdxPt) (hok : socBudgetOk I pt = true) : socBudgetOk I0 pt = true := by
  simp only [boardLeBool, Bool.and_eq_true, decide_eq_true_eq] at hb
  have hlut : socBaseLut I0 pt = socBaseLut I pt := by unfold socBaseLut; rw [hsc.1, hsc.2]
  have hdsp : socDspTotal I0 pt = socDspTotal I pt := by unfold socDspTotal; rw [hsc.1, hsc.2]
  have hbram : socBram4Total I0 pt = socBram4Total I pt := by unfold socBram4Total; rw [hsc.1, hsc.2]
  have hrd : socRdArea I0 pt = socRdArea I pt := by unfold socRdArea; rw [hsc.1, hsc.2]
  unfold socBudgetOk at hok ⊢
  rw [hlut, hdsp, hbram, hrd]
  simp only [Bool.and_eq_true, Bool.or_eq_true, decide_eq_true_eq] at hok ⊢
  obtain ⟨⟨⟨h1, h2⟩, h3⟩, h4⟩ := hok
  refine ⟨⟨⟨by omega, by omega⟩, ?_⟩, ?_⟩
  · cases hbr : socBram4Total I pt with
    | none => rfl
    | some q =>
      rw [hbr] at h3; unfold bramOk at h3 ⊢; simp only [decide_eq_true_eq] at h3 ⊢; omega
  · rcases h4 with hz | ⟨⟨h4a, h4b⟩, h4c⟩
    · exact Or.inl hz
    · right
      refine ⟨⟨by omega, by omega⟩, ?_⟩
      cases hbr : socBram4Total I pt with
      | none => rfl
      | some q =>
        rw [hbr] at h4c; simp only [decide_eq_true_eq] at h4c ⊢; omega

/-- Monotonicity check for rule/cut tightening: every old forbidden box is contained in some new one. -/
def rulesSubBool (r0 r : List ForbidBox) : Bool :=
  r0.all (fun b0 => r.any (fun b => boxSub b0 b))

theorem socStaticOk_mono {I0 I : SocInst} (hsc : SameCost I0 I)
    (hr : rulesSubBool I0.rules I.rules = true) (hc : rulesSubBool I0.cuts I.cuts = true)
    (pt : IdxPt) (hok : socStaticOk I pt = true) : socStaticOk I0 pt = true := by
  simp only [rulesSubBool, List.all_eq_true, List.any_eq_true] at hr hc
  have heng : socEngStaticGo I0.axes pt (axisVal I0.axes 0 (pt.getD 0 0)) 0 I0.specs =
      socEngStaticGo I.axes pt (axisVal I.axes 0 (pt.getD 0 0)) 0 I.specs := by rw [hsc.1, hsc.2]
  unfold socStaticOk at hok ⊢
  dsimp only at hok ⊢
  rw [heng]
  simp only [Bool.and_eq_true, Bool.not_eq_true', List.any_eq_false] at hok ⊢
  refine ⟨⟨hok.1.1, ?_⟩, ?_⟩
  · intro b0 hb0 hin
    obtain ⟨b, hb, hsub⟩ := hr b0 hb0
    exact hok.1.2 b hb (inIdxBox_of_boxSub hsub hin)
  · intro c0 hc0 hin
    obtain ⟨c, hc', hsub⟩ := hc c0 hc0
    exact hok.2 c hc' (inIdxBox_of_boxSub hsub hin)

/-- Query prior verified tree `t0` for a sound lower bound over `target` (0 layer evaluations!). -/
def queryMinLB (target box0 : IdxBox) : RTree → Option Nat
  | .leaf (.bnd lb _) => some lb
  | .leaf (.singleton v) => some v
  | .leaf _ => none
  | .node ax cut l r =>
    let iv := target.getD ax (0, 0)
    if iv.2 ≤ cut then queryMinLB target (splitLeft box0 ax cut) l
    else if cut < iv.1 then queryMinLB target (splitRight box0 ax cut) r
    else
      match queryMinLB (splitLeft target ax cut) (splitLeft box0 ax cut) l,
            queryMinLB (splitRight target ax cut) (splitRight box0 ax cut) r with
      | some a, some b => some (min a b)
      | _, _ => none

/-- Query prior verified tree `t0` for an exact verified singleton cost (0 layer evaluations!). -/
def queryExactVal (target box0 : IdxBox) : RTree → Option Nat
  | .leaf (.singleton v) => some v
  | .leaf _ => none
  | .node ax cut l r =>
    let iv := target.getD ax (0, 0)
    if iv.2 ≤ cut then queryExactVal target (splitLeft box0 ax cut) l
    else if cut < iv.1 then queryExactVal target (splitRight box0 ax cut) r
    else none

/-- Query prior verified tree `t0` to check if `target` is completely covered by `.infeasBudget` leaves. -/
def queryAllInfeasBudget (target box0 : IdxBox) : RTree → Bool
  | .leaf .infeasBudget => true
  | .leaf _ => false
  | .node ax cut l r =>
    let iv := target.getD ax (0, 0)
    if iv.2 ≤ cut then queryAllInfeasBudget target (splitLeft box0 ax cut) l
    else if cut < iv.1 then queryAllInfeasBudget target (splitRight box0 ax cut) r
    else
      queryAllInfeasBudget (splitLeft target ax cut) (splitLeft box0 ax cut) l &&
      queryAllInfeasBudget (splitRight target ax cut) (splitRight box0 ax cut) r

/-- Query prior verified tree `t0` to check if `target` is completely covered by `.infeasRule` leaves. -/
def queryAllInfeasRule (target box0 : IdxBox) : RTree → Bool
  | .leaf .infeasRule => true
  | .leaf _ => false
  | .node ax cut l r =>
    let iv := target.getD ax (0, 0)
    if iv.2 ≤ cut then queryAllInfeasRule target (splitLeft box0 ax cut) l
    else if cut < iv.1 then queryAllInfeasRule target (splitRight box0 ax cut) r
    else
      queryAllInfeasRule (splitLeft target ax cut) (splitLeft box0 ax cut) l &&
      queryAllInfeasRule (splitRight target ax cut) (splitRight box0 ax cut) r

theorem queryMinLB_sound (I0 : SocInst) (ranks0 : List (List Nat)) (r0 m0 : SocRec)
    (hav : axesValidBool I0.axes I0.specs = true) :
    ∀ (t0 : RTree) (target box0 : IdxBox) (lb0 : Nat),
      boxValid I0.axes target = true → boxValid I0.axes box0 = true →
      checkTree I0 ranks0 r0 m0 box0 t0 = true →
      queryMinLB target box0 t0 = some lb0 →
      ∀ pt, inIdxBox target pt = true → inIdxBox box0 pt = true → lb0 ≤ socCost I0 pt
  | .leaf .infeasBudget, _, _, _, _, _, _, hq, _, _, _ => by simp [queryMinLB] at hq
  | .leaf .infeasRule, _, _, _, _, _, _, hq, _, _, _ => by simp [queryMinLB] at hq
  | .leaf (.bnd lb k), target, box0, lb0, _, hbv0, hchk, hq, pt, _, hin0 => by
    simp only [queryMinLB, Option.some.injEq] at hq; subst hq
    simp only [checkTree, checkLeaf, Bool.and_eq_true, decide_eq_true_eq] at hchk
    exact Nat.le_trans hchk.2 (boxSocPrefixLB_le I0 ranks0 k box0 pt hav hbv0 hin0)
  | .leaf (.singleton v), target, box0, lb0, _, _, hchk, hq, pt, _, hin0 => by
    simp only [queryMinLB, Option.some.injEq] at hq; subst hq
    simp only [checkTree, checkLeaf, Bool.and_eq_true, beq_iff_eq] at hchk
    have hpt := (inIdxBox_singleton_iff box0 pt hchk.1).1 hin0
    rw [hpt, hchk.2.1.2]; exact Nat.le_refl _
  | .node ax cut l r, target, box0, lb0, hvt, hbv0, hchk, hq, pt, hint, hin0 => by
    simp only [checkTree, Bool.and_eq_true] at hchk
    obtain ⟨⟨hs0, hl⟩, hr⟩ := hchk
    have htl := boxValid_len hvt
    have hbl := boxValid_len hbv0
    have hax0 : ax < box0.length := (by simp only [validSplit, Bool.and_eq_true, decide_eq_true_eq] at hs0; exact hs0.1)
    have hptT := getD_inIdxBox target pt ax hint (by omega)
    have hp0 := split_partition box0 ax cut pt hs0 hin0
    unfold queryMinLB at hq
    dsimp only at hq
    split at hq
    · rename_i hle
      exact queryMinLB_sound I0 ranks0 r0 m0 hav l target (splitLeft box0 ax cut) lb0
        hvt (splitLeft_valid I0.axes box0 ax cut hbv0 hs0) hl hq pt hint (hp0.1 (by omega))
    · split at hq
      · rename_i _ hgt
        exact queryMinLB_sound I0 ranks0 r0 m0 hav r target (splitRight box0 ax cut) lb0
          hvt (splitRight_valid I0.axes box0 ax cut hbv0 hs0) hr hq pt hint (hp0.2 (by omega))
      · rename_i hnot1 hnot2
        have hst : validSplit target ax cut = true := by
          simp only [validSplit, Bool.and_eq_true, decide_eq_true_eq]
          exact ⟨by omega, by omega, by omega⟩
        have hptP := split_partition target ax cut pt hst hint
        cases hql : queryMinLB (splitLeft target ax cut) (splitLeft box0 ax cut) l with
        | none => rw [hql] at hq; simp at hq
        | some a =>
          cases hqr : queryMinLB (splitRight target ax cut) (splitRight box0 ax cut) r with
          | none => rw [hql, hqr] at hq; simp at hq
          | some b =>
            rw [hql, hqr] at hq; simp only [Option.some.injEq] at hq; subst hq
            by_cases hpc : pt.getD ax 0 ≤ cut
            · have ha := queryMinLB_sound I0 ranks0 r0 m0 hav l (splitLeft target ax cut) (splitLeft box0 ax cut) a
                (splitLeft_valid I0.axes target ax cut hvt hst) (splitLeft_valid I0.axes box0 ax cut hbv0 hs0)
                hl hql pt (hptP.1 hpc) (hp0.1 hpc)
              exact Nat.le_trans (Nat.min_le_left a b) ha
            · have hb := queryMinLB_sound I0 ranks0 r0 m0 hav r (splitRight target ax cut) (splitRight box0 ax cut) b
                (splitRight_valid I0.axes target ax cut hvt hst) (splitRight_valid I0.axes box0 ax cut hbv0 hs0)
                hr hqr pt (hptP.2 (by omega)) (hp0.2 (by omega))
              exact Nat.le_trans (Nat.min_le_right a b) hb

theorem queryExactVal_sound (I0 : SocInst) (ranks0 : List (List Nat)) (r0 m0 : SocRec)
    (hav : axesValidBool I0.axes I0.specs = true) :
    ∀ (t0 : RTree) (target box0 : IdxBox) (v0 : Nat),
      boxValid I0.axes target = true → boxValid I0.axes box0 = true →
      checkTree I0 ranks0 r0 m0 box0 t0 = true →
      queryExactVal target box0 t0 = some v0 →
      ∀ pt, inIdxBox target pt = true → inIdxBox box0 pt = true → socCost I0 pt = v0
  | .leaf (.singleton v), target, box0, v0, _, _, hchk, hq, pt, _, hin0 => by
    simp only [queryExactVal, Option.some.injEq] at hq; subst hq
    simp only [checkTree, checkLeaf, Bool.and_eq_true, beq_iff_eq] at hchk
    have hpt := (inIdxBox_singleton_iff box0 pt hchk.1).1 hin0
    rw [hpt, hchk.2.1.2]
  | .leaf .infeasBudget, _, _, _, _, _, _, hq, _, _, _ => by simp [queryExactVal] at hq
  | .leaf .infeasRule, _, _, _, _, _, _, hq, _, _, _ => by simp [queryExactVal] at hq
  | .leaf (.bnd _ _), _, _, _, _, _, _, hq, _, _, _ => by simp [queryExactVal] at hq
  | .node ax cut l r, target, box0, v0, hvt, hbv0, hchk, hq, pt, hint, hin0 => by
    simp only [checkTree, Bool.and_eq_true] at hchk
    obtain ⟨⟨hs0, hl⟩, hr⟩ := hchk
    have htl := boxValid_len hvt
    have hbl := boxValid_len hbv0
    have hax0 : ax < box0.length := (by simp only [validSplit, Bool.and_eq_true, decide_eq_true_eq] at hs0; exact hs0.1)
    have hptT := getD_inIdxBox target pt ax hint (by omega)
    have hp0 := split_partition box0 ax cut pt hs0 hin0
    unfold queryExactVal at hq; dsimp only at hq
    split at hq
    · rename_i hle
      exact queryExactVal_sound I0 ranks0 r0 m0 hav l target (splitLeft box0 ax cut) v0
        hvt (splitLeft_valid I0.axes box0 ax cut hbv0 hs0) hl hq pt hint (hp0.1 (by omega))
    · split at hq
      · rename_i _ hgt
        exact queryExactVal_sound I0 ranks0 r0 m0 hav r target (splitRight box0 ax cut) v0
          hvt (splitRight_valid I0.axes box0 ax cut hbv0 hs0) hr hq pt hint (hp0.2 (by omega))
      · cases hq

theorem queryAllInfeasBudget_sound (I0 : SocInst) (ranks0 : List (List Nat)) (r0 m0 : SocRec)
    (hav : axesValidBool I0.axes I0.specs = true) :
    ∀ (t0 : RTree) (target box0 : IdxBox),
      boxValid I0.axes target = true → boxValid I0.axes box0 = true →
      checkTree I0 ranks0 r0 m0 box0 t0 = true →
      queryAllInfeasBudget target box0 t0 = true →
      ∀ pt, inIdxBox target pt = true → inIdxBox box0 pt = true → socBudgetOk I0 pt = false
  | .leaf .infeasBudget, target, box0, _, hbv0, hchk, _, pt, _, hin0 =>
    boxInfeasBudget_sound I0 box0 pt hav hbv0 hin0 hchk
  | .leaf .infeasRule, _, _, _, _, _, hq, _, _, _ => by simp [queryAllInfeasBudget] at hq
  | .leaf (.bnd _ _), _, _, _, _, _, hq, _, _, _ => by simp [queryAllInfeasBudget] at hq
  | .leaf (.singleton _), _, _, _, _, _, hq, _, _, _ => by simp [queryAllInfeasBudget] at hq
  | .node ax cut l r, target, box0, hvt, hbv0, hchk, hq, pt, hint, hin0 => by
    simp only [checkTree, Bool.and_eq_true] at hchk
    obtain ⟨⟨hs0, hl⟩, hr⟩ := hchk
    have htl := boxValid_len hvt
    have hbl := boxValid_len hbv0
    have hax0 : ax < box0.length := (by simp only [validSplit, Bool.and_eq_true, decide_eq_true_eq] at hs0; exact hs0.1)
    have hptT := getD_inIdxBox target pt ax hint (by omega)
    have hp0 := split_partition box0 ax cut pt hs0 hin0
    unfold queryAllInfeasBudget at hq; dsimp only at hq
    split at hq
    · rename_i hle
      exact queryAllInfeasBudget_sound I0 ranks0 r0 m0 hav l target (splitLeft box0 ax cut)
        hvt (splitLeft_valid I0.axes box0 ax cut hbv0 hs0) hl hq pt hint (hp0.1 (by omega))
    · split at hq
      · rename_i _ hgt
        exact queryAllInfeasBudget_sound I0 ranks0 r0 m0 hav r target (splitRight box0 ax cut)
          hvt (splitRight_valid I0.axes box0 ax cut hbv0 hs0) hr hq pt hint (hp0.2 (by omega))
      · rename_i hnot1 hnot2
        simp only [Bool.and_eq_true] at hq
        have hst : validSplit target ax cut = true := by
          simp only [validSplit, Bool.and_eq_true, decide_eq_true_eq]
          exact ⟨by omega, by omega, by omega⟩
        have hptP := split_partition target ax cut pt hst hint
        by_cases hpc : pt.getD ax 0 ≤ cut
        · exact queryAllInfeasBudget_sound I0 ranks0 r0 m0 hav l (splitLeft target ax cut) (splitLeft box0 ax cut)
            (splitLeft_valid I0.axes target ax cut hvt hst) (splitLeft_valid I0.axes box0 ax cut hbv0 hs0)
            hl hq.1 pt (hptP.1 hpc) (hp0.1 hpc)
        · exact queryAllInfeasBudget_sound I0 ranks0 r0 m0 hav r (splitRight target ax cut) (splitRight box0 ax cut)
            (splitRight_valid I0.axes target ax cut hvt hst) (splitRight_valid I0.axes box0 ax cut hbv0 hs0)
            hr hq.2 pt (hptP.2 (by omega)) (hp0.2 (by omega))

theorem queryAllInfeasRule_sound (I0 : SocInst) (ranks0 : List (List Nat)) (r0 m0 : SocRec)
    (hav : axesValidBool I0.axes I0.specs = true) :
    ∀ (t0 : RTree) (target box0 : IdxBox),
      boxValid I0.axes target = true → boxValid I0.axes box0 = true →
      checkTree I0 ranks0 r0 m0 box0 t0 = true →
      queryAllInfeasRule target box0 t0 = true →
      ∀ pt, inIdxBox target pt = true → inIdxBox box0 pt = true → socStaticOk I0 pt = false
  | .leaf .infeasRule, target, box0, _, hbv0, hchk, _, pt, _, hin0 =>
    boxInfeasRule_sound I0 box0 pt hav hbv0 hin0 hchk
  | .leaf .infeasBudget, _, _, _, _, _, hq, _, _, _ => by simp [queryAllInfeasRule] at hq
  | .leaf (.bnd _ _), _, _, _, _, _, hq, _, _, _ => by simp [queryAllInfeasRule] at hq
  | .leaf (.singleton _), _, _, _, _, _, hq, _, _, _ => by simp [queryAllInfeasRule] at hq
  | .node ax cut l r, target, box0, hvt, hbv0, hchk, hq, pt, hint, hin0 => by
    simp only [checkTree, Bool.and_eq_true] at hchk
    obtain ⟨⟨hs0, hl⟩, hr⟩ := hchk
    have htl := boxValid_len hvt
    have hbl := boxValid_len hbv0
    have hax0 : ax < box0.length := (by simp only [validSplit, Bool.and_eq_true, decide_eq_true_eq] at hs0; exact hs0.1)
    have hptT := getD_inIdxBox target pt ax hint (by omega)
    have hp0 := split_partition box0 ax cut pt hs0 hin0
    unfold queryAllInfeasRule at hq; dsimp only at hq
    split at hq
    · rename_i hle
      exact queryAllInfeasRule_sound I0 ranks0 r0 m0 hav l target (splitLeft box0 ax cut)
        hvt (splitLeft_valid I0.axes box0 ax cut hbv0 hs0) hl hq pt hint (hp0.1 (by omega))
    · split at hq
      · rename_i _ hgt
        exact queryAllInfeasRule_sound I0 ranks0 r0 m0 hav r target (splitRight box0 ax cut)
          hvt (splitRight_valid I0.axes box0 ax cut hbv0 hs0) hr hq pt hint (hp0.2 (by omega))
      · rename_i hnot1 hnot2
        simp only [Bool.and_eq_true] at hq
        have hst : validSplit target ax cut = true := by
          simp only [validSplit, Bool.and_eq_true, decide_eq_true_eq]
          exact ⟨by omega, by omega, by omega⟩
        have hptP := split_partition target ax cut pt hst hint
        by_cases hpc : pt.getD ax 0 ≤ cut
        · exact queryAllInfeasRule_sound I0 ranks0 r0 m0 hav l (splitLeft target ax cut) (splitLeft box0 ax cut)
            (splitLeft_valid I0.axes target ax cut hvt hst) (splitLeft_valid I0.axes box0 ax cut hbv0 hs0)
            hl hq.1 pt (hptP.1 hpc) (hp0.1 hpc)
        · exact queryAllInfeasRule_sound I0 ranks0 r0 m0 hav r (splitRight target ax cut) (splitRight box0 ax cut)
            (splitRight_valid I0.axes target ax cut hvt hst) (splitRight_valid I0.axes box0 ax cut hbv0 hs0)
            hr hq.2 pt (hptP.2 (by omega)) (hp0.2 (by omega))

/-- Narrow enclosing prior subtree `t0` in `O(1)` when `childBox` falls strictly on one side of `t0`'s root split. -/
def stepChildT0 (childBox box0 : IdxBox) (t0 : RTree) : IdxBox × RTree :=
  match t0 with
  | .node ax0 cut0 l0 r0 =>
    let iv := childBox.getD ax0 (0, 0)
    if iv.2 ≤ cut0 then (splitLeft box0 ax0 cut0, l0)
    else if cut0 < iv.1 then (splitRight box0 ax0 cut0, r0)
    else (box0, t0)
  | .leaf _ => (box0, t0)

theorem getD_boxSub : ∀ (b1 b2 : IdxBox) (a : Nat),
    boxSub b1 b2 = true → a < b2.length →
    (b2.getD a (0, 0)).1 ≤ (b1.getD a (0, 0)).1 ∧ (b1.getD a (0, 0)).2 ≤ (b2.getD a (0, 0)).2
  | [], [], _, _, ha => by simp at ha
  | [], _ :: _, _, hsub, _ => by simp [boxSub] at hsub
  | _ :: _, [], _, hsub, _ => by simp [boxSub] at hsub
  | (a1, c1) :: xs, (a2, c2) :: ys, 0, hsub, _ => by
    simp only [boxSub, Bool.and_eq_true, decide_eq_true_eq] at hsub
    simpa only [List.getD_cons_zero] using hsub.1
  | _ :: xs, _ :: ys, a + 1, hsub, ha => by
    simp only [boxSub, Bool.and_eq_true] at hsub
    simpa only [List.getD_cons_succ] using getD_boxSub xs ys a hsub.2 (by simpa using ha)

theorem stepChildT0_spec (I0 : SocInst) (ranks0 : List (List Nat)) (r0 m0 : SocRec)
    (childBox box0 : IdxBox) (t0 : RTree)
    (hv0 : boxValid I0.axes box0 = true)
    (hsub : boxSub childBox box0 = true)
    (hchk : checkTree I0 ranks0 r0 m0 box0 t0 = true) :
    let (box0', t0') := stepChildT0 childBox box0 t0
    boxValid I0.axes box0' = true ∧ boxSub childBox box0' = true ∧ checkTree I0 ranks0 r0 m0 box0' t0' = true := by
  cases t0 with
  | leaf j => exact ⟨hv0, hsub, hchk⟩
  | node ax0 cut0 l0 r0 =>
    simp only [checkTree, Bool.and_eq_true] at hchk
    obtain ⟨⟨hs0, hl0⟩, hr0⟩ := hchk
    have hax0 : ax0 < box0.length := (by simp only [validSplit, Bool.and_eq_true, decide_eq_true_eq] at hs0; exact hs0.1)
    have hsubAx := getD_boxSub childBox box0 ax0 hsub hax0
    unfold stepChildT0; dsimp only
    split
    · rename_i hle
      exact ⟨splitLeft_valid I0.axes box0 ax0 cut0 hv0 hs0,
        boxSub_setAt_right childBox box0 ax0 _ hsub hax0 hsubAx.1 hle, hl0⟩
    · split
      · rename_i _ hgt
        exact ⟨splitRight_valid I0.axes box0 ax0 cut0 hv0 hs0,
          boxSub_setAt_right childBox box0 ax0 _ hsub hax0 (by omega) hsubAx.2, hr0⟩
      · exact ⟨hv0, hsub, by simp [checkTree, hs0, hl0, hr0]⟩

/-- Evaluate cost of `pt`, reusing exact verified singleton cost from `t0` if present (0 layer evals!). -/
def evalCostWarm (I : SocInst) (box0 : IdxBox) (t0 : RTree) (pt : IdxPt) : Nat :=
  match queryExactVal (singletonBox pt) box0 t0 with
  | some v0 => v0
  | none => socCost I pt

theorem boxValid_singletonBox : ∀ (axes : List (List Nat)) (pt : IdxPt),
    ptInGrid axes pt = true → boxValid axes (singletonBox pt) = true
  | [], [], _ => rfl
  | [], _ :: _, h => by simp [ptInGrid] at h
  | _ :: _, [], h => by simp [ptInGrid] at h
  | ax :: rest, i :: ps, h => by
    simp only [ptInGrid, Bool.and_eq_true, decide_eq_true_eq] at h
    simp only [singletonBox, List.map_cons, boxValid, Bool.and_eq_true, decide_eq_true_eq]
    exact ⟨⟨Nat.le_refl i, h.1⟩, boxValid_singletonBox rest ps h.2⟩

theorem evalCostWarm_eq (I0 I : SocInst) (ranks0 : List (List Nat)) (r0 m0 : SocRec) (t0 : RTree) (pt : IdxPt)
    (hsc : SameCost I0 I) (hav : axesValidBool I0.axes I0.specs = true)
    (hchk : checkTree I0 ranks0 r0 m0 (rootBox I0.axes) t0 = true)
    (hpt : ptInGrid I.axes pt = true) :
    evalCostWarm I (rootBox I.axes) t0 pt = socCost I pt := by
  unfold evalCostWarm
  cases hq : queryExactVal (singletonBox pt) (rootBox I.axes) t0 with
  | none => rfl
  | some v0 =>
    have hpt0 : ptInGrid I0.axes pt = true := by rw [hsc.1]; exact hpt
    have hrb := rootBox_valid I0.axes (axesValid_all_nonempty I0.axes I0.specs hav)
    have hq0 : queryExactVal (singletonBox pt) (rootBox I0.axes) t0 = some v0 := by rw [hsc.1]; exact hq
    have hval := queryExactVal_sound I0 ranks0 r0 m0 hav t0 (singletonBox pt) (rootBox I0.axes) v0
      (boxValid_singletonBox I0.axes pt hpt0) hrb hchk hq0 pt
      (inIdxBox_singletonBox_self pt) (inIdxBox_rootBox I0.axes pt hpt0)
    rw [← socCost_of_sameCost hsc pt, hval]

/-- Leaf checker with subtree/box-level selective reuse from verified prior tree `t0`. -/
def checkLeafWarm (allowBudget allowRule : Bool) (I : SocInst) (ranks : List (List Nat)) (r m : SocRec)
    (box box0 : IdxBox) (t0 : RTree) : RJust → Bool
  | .infeasBudget =>
    (allowBudget && queryAllInfeasBudget box box0 t0) || boxInfeasBudget I box
  | .infeasRule =>
    (allowRule && queryAllInfeasRule box box0 t0) || boxInfeasRule I box
  | .bnd lb k =>
    let (bLo, bHi) := boxBitsRange I.axes box
    condBoxLb r m bLo bHi lb &&
    ((match queryMinLB box box0 t0 with | some lb0 => decide (lb ≤ lb0) | none => false) ||
     decide (lb ≤ boxSocPrefixLB I ranks k box))
  | .singleton v =>
    isSingleton box &&
    let pt := boxLoPt box
    socLegal I pt &&
    ((match queryExactVal box box0 t0 with | some v0 => v0 == v | none => false) ||
     (socCost I pt == v)) &&
    condEx r m (I.evalRecWithVal pt v)

/-- Co-recursive `O(|T|)` warm tree checker narrowing `t0` in `O(1)` per matching split. -/
def checkTreeWarm (allowBudget allowRule : Bool) (I : SocInst) (ranks : List (List Nat)) (r m : SocRec)
    (box : IdxBox) (T : RTree) (box0 : IdxBox) (t0 : RTree) : Bool :=
  match T with
  | .leaf j => checkLeafWarm allowBudget allowRule I ranks r m box box0 t0 j
  | .node ax cut l ri =>
    validSplit box ax cut &&
    let boxL := splitLeft box ax cut
    let boxR := splitRight box ax cut
    let (box0L, t0L) := stepChildT0 boxL box0 t0
    let (box0R, t0R) := stepChildT0 boxR box0 t0
    checkTreeWarm allowBudget allowRule I ranks r m boxL l box0L t0L &&
    checkTreeWarm allowBudget allowRule I ranks r m boxR ri box0R t0R

/-- ★★WARM `O(|T|)` REGION VERIFIER WITH SELECTIVE SUBTREE/BOX REUSE:
    - When `allow = false` (RTL checksum or cost model changed), falls back identically to cold `verifyRegion`!
    - When `allow = true`, reuses verified box bounds (`.bnd`/`.singleton`, 0 layer evals!),
      budget infeasibility (when `boardLeBool I.board I0.board`), and rule/cut infeasibility
      (when `rulesSubBool I0.rules I.rules && rulesSubBool I0.cuts I.cuts`)! -/
def verifyRegionWarm (allow : Bool) (I0 : SocInst) (T0 : RTree)
    (I : SocInst) (ranks : List (List Nat)) (T : RTree) (rPt mPt : IdxPt) : Bool :=
  if !allow then verifyRegion I ranks T rPt mPt
  else
    axesValidBool I.axes I.specs &&
    ptInGrid I.axes rPt && socLegal I rPt &&
    ptInGrid I.axes mPt && socLegal I mPt &&
    let root := rootBox I.axes
    let rVal := evalCostWarm I root T0 rPt
    let mVal := evalCostWarm I root T0 mPt
    let r := I.evalRecWithVal rPt rVal
    let m := I.evalRecWithVal mPt mVal
    let allowBudget := boardLeBool I.board I0.board
    let allowRule := rulesSubBool I0.rules I.rules && rulesSubBool I0.cuts I.cuts
    checkTreeWarm allowBudget allowRule I ranks r m root T root T0

/-- ★★WARM RESET THEOREM: when `allow = false` (e.g., RTL hash or cost parameters changed),
    `verifyRegionWarm` is identically equal to cold `verifyRegion` (0% reuse)! -/
theorem verifyRegionWarm_reset (I0 : SocInst) (T0 : RTree)
    (I : SocInst) (ranks : List (List Nat)) (T : RTree) (rPt mPt : IdxPt) :
    verifyRegionWarm false I0 T0 I ranks T rPt mPt = verifyRegion I ranks T rPt mPt := rfl

theorem checkLeafWarm_sound (I0 I : SocInst) (ranks0 ranks : List (List Nat)) (r0 m0 r m : SocRec)
    (allowBudget allowRule : Bool) (box box0 : IdxBox) (t0 : RTree) (j : RJust) (pt : IdxPt)
    (hsc : SameCost I0 I)
    (hav : axesValidBool I.axes I.specs = true)
    (hbv : boxValid I.axes box = true)
    (hbv0 : boxValid I0.axes box0 = true)
    (hsub : boxSub box box0 = true)
    (ht0 : checkTree I0 ranks0 r0 m0 box0 t0 = true)
    (hab : allowBudget = true → boardLeBool I.board I0.board = true)
    (har : allowRule = true → rulesSubBool I0.rules I.rules = true ∧ rulesSubBool I0.cuts I.cuts = true)
    (hin : inIdxBox box pt = true)
    (hchk : checkLeafWarm allowBudget allowRule I ranks r m box box0 t0 j = true) :
    PtOk I r m pt := by
  have hav0 : axesValidBool I0.axes I0.specs = true := by rw [hsc.1, hsc.2]; exact hav
  have hbv' : boxValid I0.axes box = true := by rw [hsc.1]; exact hbv
  have hin0 : inIdxBox box0 pt = true := inIdxBox_of_boxSub hsub hin
  cases j with
  | infeasBudget =>
    simp only [checkLeafWarm, Bool.or_eq_true, Bool.and_eq_true] at hchk
    intro hleg
    unfold socLegal at hleg; simp only [Bool.and_eq_true] at hleg
    rcases hchk with ⟨habt, hq⟩ | hcold
    · have h0ok := socBudgetOk_mono hsc (hab habt) pt hleg.2
      have h0f := queryAllInfeasBudget_sound I0 ranks0 r0 m0 hav0 t0 box box0 hbv' hbv0 ht0 hq pt hin hin0
      rw [h0ok] at h0f; cases h0f
    · have hf := boxInfeasBudget_sound I box pt hav hbv hin hcold
      rw [hleg.2] at hf; cases hf
  | infeasRule =>
    simp only [checkLeafWarm, Bool.or_eq_true, Bool.and_eq_true] at hchk
    intro hleg
    unfold socLegal at hleg; simp only [Bool.and_eq_true] at hleg
    rcases hchk with ⟨hart, hq⟩ | hcold
    · obtain ⟨hrsub, hcsub⟩ := har hart
      have h0ok := socStaticOk_mono hsc hrsub hcsub pt hleg.1
      have h0f := queryAllInfeasRule_sound I0 ranks0 r0 m0 hav0 t0 box box0 hbv' hbv0 ht0 hq pt hin hin0
      rw [h0ok] at h0f; cases h0f
    · have hf := boxInfeasRule_sound I box pt hav hbv hin hcold
      rw [hleg.1] at hf; cases hf
  | bnd lb k =>
    simp only [checkLeafWarm, Bool.and_eq_true, Bool.or_eq_true, decide_eq_true_eq] at hchk
    rcases hchk.2 with hwarm | hcold
    · cases hq : queryMinLB box box0 t0 with
      | none => rw [hq] at hwarm; cases hwarm
      | some lb0 =>
        rw [hq] at hwarm; simp only [decide_eq_true_eq] at hwarm
        have hle0 := queryMinLB_sound I0 ranks0 r0 m0 hav0 t0 box box0 lb0 hbv' hbv0 ht0 hq pt hin hin0
        rw [socCost_of_sameCost hsc pt] at hle0
        exact condBoxLb_sound I r m box pt lb hav hbv hin hchk.1 (Nat.le_trans hwarm hle0)
    · have hle := Nat.le_trans hcold (boxSocPrefixLB_le I ranks k box pt hav hbv hin)
      exact condBoxLb_sound I r m box pt lb hav hbv hin hchk.1 hle
  | singleton v =>
    simp only [checkLeafWarm, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq] at hchk
    obtain ⟨hsing, ⟨_, hvOr⟩, hcond⟩ := hchk
    have hpt := (inIdxBox_singleton_iff box pt hsing).1 hin
    subst hpt
    have hveq : socCost I (boxLoPt box) = v := by
      rcases hvOr with hwarm | hcold
      · cases hq : queryExactVal box box0 t0 with
        | none => rw [hq] at hwarm; cases hwarm
        | some v0 =>
          rw [hq] at hwarm; simp only [beq_iff_eq] at hwarm
          have h0 := queryExactVal_sound I0 ranks0 r0 m0 hav0 t0 box box0 v0 hbv' hbv0 ht0 hq (boxLoPt box) hin hin0
          rw [← socCost_of_sameCost hsc (boxLoPt box), h0, hwarm]
      · exact hcold
    have heq : I.evalRecWithVal (boxLoPt box) v = I.evalRec (boxLoPt box) := by
      unfold SocInst.evalRec; rw [hveq]
    rw [heq] at hcond
    exact condEx_sound I r m (boxLoPt box) hcond

theorem checkTreeWarm_sound (I0 I : SocInst) (ranks0 ranks : List (List Nat)) (r0 m0 r m : SocRec)
    (allowBudget allowRule : Bool) (hsc : SameCost I0 I)
    (hav : axesValidBool I.axes I.specs = true)
    (hab : allowBudget = true → boardLeBool I.board I0.board = true)
    (har : allowRule = true → rulesSubBool I0.rules I.rules = true ∧ rulesSubBool I0.cuts I.cuts = true) :
    ∀ (T : RTree) (box box0 : IdxBox) (t0 : RTree),
      boxValid I.axes box = true →
      boxValid I0.axes box0 = true →
      boxSub box box0 = true →
      checkTree I0 ranks0 r0 m0 box0 t0 = true →
      checkTreeWarm allowBudget allowRule I ranks r m box T box0 t0 = true →
      ∀ pt, inIdxBox box pt = true → PtOk I r m pt
  | .leaf j, box, box0, t0, hbv, hbv0, hsub, ht0, hchk, pt, hin =>
    checkLeafWarm_sound I0 I ranks0 ranks r0 m0 r m allowBudget allowRule box box0 t0 j pt
      hsc hav hbv hbv0 hsub ht0 hab har hin hchk
  | .node ax cut l ri, box, box0, t0, hbv, hbv0, hsub, ht0, hchk, pt, hin => by
    simp only [checkTreeWarm, Bool.and_eq_true] at hchk
    obtain ⟨hs, hl, hr⟩ := hchk
    have hp := split_partition box ax cut pt hs hin
    by_cases hle : pt.getD ax 0 ≤ cut
    · have hstep := stepChildT0_spec I0 ranks0 r0 m0 (splitLeft box ax cut) box0 t0 hbv0
        (boxSub_trans (splitLeft_sub box ax cut hs) hsub) ht0
      exact checkTreeWarm_sound I0 I ranks0 ranks r0 m0 r m allowBudget allowRule hsc hav hab har
        l (splitLeft box ax cut) (stepChildT0 (splitLeft box ax cut) box0 t0).1 (stepChildT0 (splitLeft box ax cut) box0 t0).2
        (splitLeft_valid I.axes box ax cut hbv hs) hstep.1 hstep.2.1 hstep.2.2 hl pt (hp.1 hle)
    · have hstep := stepChildT0_spec I0 ranks0 r0 m0 (splitRight box ax cut) box0 t0 hbv0
        (boxSub_trans (splitRight_sub box ax cut hs) hsub) ht0
      exact checkTreeWarm_sound I0 I ranks0 ranks r0 m0 r m allowBudget allowRule hsc hav hab har
        ri (splitRight box ax cut) (stepChildT0 (splitRight box ax cut) box0 t0).1 (stepChildT0 (splitRight box ax cut) box0 t0).2
        (splitRight_valid I.axes box ax cut hbv hs) hstep.1 hstep.2.1 hstep.2.2 hr pt (hp.2 (by omega))

/-- ★★MAIN WARM REUSE SOUNDNESS THEOREM:
    Given a previously verified tree `T0` on `I0` with `SameCost I0 I`, any certificate `T`
    accepted by `verifyRegionWarm` proves global 3%-narrow-bus optimality `SocOpt I (I.evalRec rPt)`! -/
theorem verifyRegionWarm_sound (allow : Bool) (I0 : SocInst) (ranks0 : List (List Nat)) (T0 : RTree) (rPt0 mPt0 : IdxPt)
    (I : SocInst) (ranks : List (List Nat)) (T : RTree) (rPt mPt : IdxPt)
    (h0 : verifyRegion I0 ranks0 T0 rPt0 mPt0 = true)
    (hsc : SameCost I0 I)
    (hw : verifyRegionWarm allow I0 T0 I ranks T rPt mPt = true) :
    SocOpt I (I.evalRec rPt) := by
  cases allow with
  | false =>
    rw [verifyRegionWarm_reset] at hw
    exact verifyRegion_sound I ranks T rPt mPt hw
  | true =>
    unfold verifyRegion at h0
    simp only [Bool.and_eq_true] at h0
    obtain ⟨⟨⟨⟨⟨hav0, _⟩, _⟩, _⟩, _⟩, ht0⟩ := h0
    unfold verifyRegionWarm at hw
    simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte, Bool.and_eq_true] at hw
    obtain ⟨⟨⟨⟨⟨hav, hrGrid⟩, hrLeg⟩, hmGrid⟩, hmLeg⟩, htree⟩ := hw
    have hrVal := evalCostWarm_eq I0 I ranks0 (I0.evalRec rPt0) (I0.evalRec mPt0) T0 rPt hsc hav0 ht0 hrGrid
    have hmVal := evalCostWarm_eq I0 I ranks0 (I0.evalRec rPt0) (I0.evalRec mPt0) T0 mPt hsc hav0 ht0 hmGrid
    have hrEq : I.evalRecWithVal rPt (evalCostWarm I (rootBox I.axes) T0 rPt) = I.evalRec rPt := by
      unfold SocInst.evalRec; rw [hrVal]
    have hmEq : I.evalRecWithVal mPt (evalCostWarm I (rootBox I.axes) T0 mPt) = I.evalRec mPt := by
      unfold SocInst.evalRec; rw [hmVal]
    rw [hrEq, hmEq] at htree
    have hrb := rootBox_valid I.axes (axesValid_all_nonempty I.axes I.specs hav)
    have hrb0 := rootBox_valid I0.axes (axesValid_all_nonempty I0.axes I0.specs hav0)
    have ht0' : checkTree I0 ranks0 (I0.evalRec rPt0) (I0.evalRec mPt0) (rootBox I.axes) T0 = true := by
      rw [← hsc.1]; exact ht0
    have hrb0' : boxValid I0.axes (rootBox I.axes) = true := by rw [← hsc.1]; exact hrb0
    have hok := checkTreeWarm_sound I0 I ranks0 ranks (I0.evalRec rPt0) (I0.evalRec mPt0)
      (I.evalRec rPt) (I.evalRec mPt) (boardLeBool I.board I0.board)
      (rulesSubBool I0.rules I.rules && rulesSubBool I0.cuts I.cuts)
      hsc hav (fun h => h) (fun h => by simpa only [Bool.and_eq_true] using h)
      T (rootBox I.axes) (rootBox I.axes) T0 hrb hrb0' (boxSub_refl _) ht0' htree
    refine ⟨hrGrid, rfl, hrLeg, ?_, ?_, ?_, ?_⟩
    · intro pt hpt hleg; exact (hok pt (inIdxBox_rootBox I.axes pt hpt) hleg).1
    · intro pt hpt hleg hlt; exact ⟨mPt, hmGrid, hmLeg, (hok pt (inIdxBox_rootBox I.axes pt hpt) hleg).2.1 hlt⟩
    · intro pt hpt hleg heq; exact (hok pt (inIdxBox_rootBox I.axes pt hpt) hleg).2.2.1 heq
    · intro pt hpt hleg heq hidx; exact (hok pt (inIdxBox_rootBox I.axes pt hpt) hleg).2.2.2 heq hidx

/-- Corollary: warm verification acceptance also implies exact equality with `exhaustivePick I`! -/
theorem verifyRegionWarm_eq_exhaustive (allow : Bool) (I0 : SocInst) (ranks0 : List (List Nat)) (T0 : RTree) (rPt0 mPt0 : IdxPt)
    (I : SocInst) (ranks : List (List Nat)) (T : RTree) (rPt mPt : IdxPt)
    (h0 : verifyRegion I0 ranks0 T0 rPt0 mPt0 = true)
    (hsc : SameCost I0 I)
    (hw : verifyRegionWarm allow I0 T0 I ranks T rPt mPt = true) :
    exhaustivePick I = some (I.evalRec rPt) := by
  have hopt := verifyRegionWarm_sound allow I0 ranks0 T0 rPt0 mPt0 I ranks T rPt mPt h0 hsc hw
  have hav : axesValidBool I.axes I.specs = true := by
    cases allow
    · rw [verifyRegionWarm_reset] at hw
      unfold verifyRegion at hw; simp only [Bool.and_eq_true] at hw; exact hw.1.1.1.1.1
    · unfold verifyRegionWarm at hw
      simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte, Bool.and_eq_true] at hw; exact hw.1.1.1.1.1
  obtain ⟨r', hr'⟩ := exhaustivePick_some_of_legal I hav rPt hopt.1 hopt.2.2.1
  have hopt' := exhaustivePick_opt I hav r' hr'
  have heq := socOpt_unique I r' (I.evalRec rPt) hopt' hopt
  rw [hr', heq]

end RegionBnb
end Aivado
