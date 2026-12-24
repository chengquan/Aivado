/-
FpCompare.lean —— 浮点库里「求最大指数、以及每一路到它的差」的那棵比较树
(src/operator/common/fp/shared/FP_exp_compare_*.v、common_fp_compare_logic_4in.v)。

RTL 的做法不是逐个比大小,而是:
  · 两两相减(多一位),最高位当比较结果,再把差取成绝对值(cmpDiff / cmpLe / cmpPos);
  · 4 路单元拿环上的四个比较位 {01, 12, 23, 30} 查一张 16 项的表,选出最大的一路和另外三路到它的差(cmp4);
  · 8 / 16 / 32 / 64 / 21 路是分组:组内的差 + 该组最大值到全局最大值的差(join2 / join4)。
这里照着这个结构写模型,证明对任意位宽、任意输入,它给出的就是「最大值」和「最大值 − 该路」。
对阶的右移量正是这个差,所以后面的求和模型(FpSum.lean)可以直接用最大值和减法来写。

下面的 P 都是 2^WIDTH,只用到 P > 0 和「每个指数 < P」。
-/
namespace Aivado

/-! ## 一对指数的比较 -/

/-- `diff_ab = {1'b0, a} + {1'b1, ~b}`,WIDTH+1 位。 -/
def cmpDiff (P a b : Nat) : Nat := (a + (P + (P - 1 - b))) % (2 * P)

/-- `compare_ab = diff_ab[WIDTH]`。 -/
def cmpLe (P a b : Nat) : Bool := decide (P ≤ cmpDiff P a b)

/-- `pos_diff_ab = compare_ab ? ~diff_ab[WIDTH-1:0] : diff_ab[WIDTH-1:0] + 1`。 -/
def cmpPos (P a b : Nat) : Nat :=
  if cmpLe P a b then P - 1 - cmpDiff P a b % P else (cmpDiff P a b % P + 1) % P

theorem cmpDiff_le {P a b : Nat} (_ha : a < P) (hb : b < P) (h : a ≤ b) :
    cmpDiff P a b = P + (P - 1 - (b - a)) := by
  unfold cmpDiff
  rw [Nat.mod_eq_of_lt (by omega)]; omega

theorem cmpDiff_gt {P a b : Nat} (ha : a < P) (hb : b < P) (h : b < a) :
    cmpDiff P a b = a - b - 1 := by
  unfold cmpDiff
  have e : a + (P + (P - 1 - b)) = 2 * P + (a - b - 1) := by omega
  rw [e, Nat.add_mod_left, Nat.mod_eq_of_lt (by omega)]

/-- 比较位就是 a ≤ b,取出来的差就是 |a − b|。 -/
theorem cmp_spec {P a b : Nat} (ha : a < P) (hb : b < P) :
    cmpLe P a b = decide (a ≤ b) ∧ cmpPos P a b = if a ≤ b then b - a else a - b := by
  by_cases h : a ≤ b
  · have e := cmpDiff_le ha hb h
    have m : (P + (P - 1 - (b - a))) % P = P - 1 - (b - a) := by
      rw [Nat.add_mod_left, Nat.mod_eq_of_lt (by omega)]
    have l : cmpLe P a b = true := by simp [cmpLe, e]
    refine ⟨by simp [l, h], ?_⟩
    simp only [cmpPos, l, e, m, h, ↓reduceIte]; omega
  · have e := cmpDiff_gt ha hb (by omega)
    have l : cmpLe P a b = false := by simp only [cmpLe, e, decide_eq_false_iff_not]; omega
    refine ⟨by simp [l, h], ?_⟩
    simp only [cmpPos, l, e, h, ↓reduceIte, Bool.false_eq_true]
    rw [Nat.mod_eq_of_lt (a := a - b - 1) (by omega), Nat.mod_eq_of_lt (by omega)]; omega

/-! ## 2 路和 4 路单元 -/

/-- `common_fp_exp_compare_unit_2in`:(最大值, 第 0 路的差, 第 1 路的差)。相等时选第 1 路。 -/
def cmp2 (P a b : Nat) : Nat × Nat × Nat :=
  if cmpLe P a b then (b, cmpPos P a b, 0) else (a, 0, cmpPos P a b)

theorem cmp2_spec {P a b : Nat} (ha : a < P) (hb : b < P) :
    cmp2 P a b = (max a b, max a b - a, max a b - b) := by
  obtain ⟨l, p⟩ := cmp_spec ha hb
  by_cases h : a ≤ b
  · simp only [cmp2, l, p, h, decide_true, ↓reduceIte, Prod.mk.injEq]; omega
  · simp only [cmp2, l, p, h, decide_false, ↓reduceIte, Bool.false_eq_true, Prod.mk.injEq]; omega

/-- `common_fp_exp_compare_unit_4in` + `common_fp_compare_logic_4in`:(最大值, 四路各自的差)。
    match 的四个比较位依次是 compare_01、compare_12、compare_23、compare_30,十六行与 RTL 的 case 一一对应。 -/
def cmp4 (P e0 e1 e2 e3 : Nat) : Nat × Nat × Nat × Nat × Nat :=
  let d01 := cmpPos P e0 e1
  let d12 := cmpPos P e1 e2
  let d23 := cmpPos P e2 e3
  let d30 := cmpPos P e3 e0
  let d02 := cmpPos P e0 e2
  let d13 := cmpPos P e1 e3
  match cmpLe P e0 e1, cmpLe P e1 e2, cmpLe P e2 e3, cmpLe P e3 e0 with
  | false, false, false, false => (e0, 0, 0, 0, 0)
  | false, false, false, true  => (e0, 0, d01, d02, d30)
  | false, false, true,  false => (e3, d30, d13, d23, 0)
  | false, false, true,  true  => (e0, 0, d01, d02, d30)
  | false, true,  false, false => (e2, d02, d12, 0, d23)
  | false, true,  false, true  =>
      if cmpLe P e0 e2 then (e2, d02, d12, 0, d23) else (e0, 0, d01, d02, d30)
  | false, true,  true,  false => (e3, d30, d13, d23, 0)
  | false, true,  true,  true  => (e0, 0, d01, d02, d30)
  | true,  false, false, false => (e1, d01, 0, d12, d13)
  | true,  false, false, true  => (e1, d01, 0, d12, d13)
  | true,  false, true,  false =>
      if cmpLe P e1 e3 then (e3, d30, d13, d23, 0) else (e1, d01, 0, d12, d13)
  | true,  false, true,  true  => (e1, d01, 0, d12, d13)
  | true,  true,  false, false => (e2, d02, d12, 0, d23)
  | true,  true,  false, true  => (e2, d02, d12, 0, d23)
  | true,  true,  true,  false => (e3, d30, d13, d23, 0)
  | true,  true,  true,  true  => (e0, 0, 0, 0, 0)

/-- ★那张 16 项的表是对的:对任意四个指数,选出来的是最大值,四个输出是各路到最大值的差。 -/
theorem cmp4_spec {P e0 e1 e2 e3 : Nat} (h0 : e0 < P) (h1 : e1 < P) (h2 : e2 < P) (h3 : e3 < P) :
    cmp4 P e0 e1 e2 e3 =
      (max (max e0 e1) (max e2 e3), max (max e0 e1) (max e2 e3) - e0, max (max e0 e1) (max e2 e3) - e1,
       max (max e0 e1) (max e2 e3) - e2, max (max e0 e1) (max e2 e3) - e3) := by
  generalize hm : max (max e0 e1) (max e2 e3) = m
  simp only [cmp4, (cmp_spec h0 h1).1, (cmp_spec h0 h1).2, (cmp_spec h1 h2).1, (cmp_spec h1 h2).2,
    (cmp_spec h2 h3).1, (cmp_spec h2 h3).2, (cmp_spec h3 h0).1, (cmp_spec h3 h0).2,
    (cmp_spec h0 h2).1, (cmp_spec h0 h2).2, (cmp_spec h1 h3).1, (cmp_spec h1 h3).2]
  by_cases a : e0 ≤ e1 <;> by_cases b : e1 ≤ e2 <;> by_cases c : e2 ≤ e3 <;> by_cases d : e3 ≤ e0 <;>
    by_cases e : e0 ≤ e2 <;> by_cases f : e1 ≤ e3 <;>
    simp only [a, b, c, d, e, f, decide_true, decide_false, ↓reduceIte, Bool.false_eq_true,
      Prod.mk.injEq] <;> omega

/-! ## 多路:分组再合并 -/

/-- 前 n 个数的最大值(n = 0 时为 0)。 -/
def maxTo : Nat → (Nat → Nat) → Nat
  | 0, _ => 0
  | n + 1, e => max (maxTo n e) (e n)

theorem le_maxTo {n : Nat} {e : Nat → Nat} {i : Nat} (h : i < n) : e i ≤ maxTo n e := by
  induction n with
  | zero => omega
  | succ n ih =>
    simp only [maxTo]
    by_cases hi : i < n
    · have := ih hi; omega
    · have : i = n := by omega
      subst this; omega

theorem maxTo_lt {n : Nat} {e : Nat → Nat} {P : Nat} (hP : 0 < P) (h : ∀ i, i < n → e i < P) :
    maxTo n e < P := by
  induction n with
  | zero => simpa [maxTo] using hP
  | succ n ih =>
    simp only [maxTo]
    have := ih (fun i hi => h i (by omega))
    have := h n (by omega)
    omega

theorem maxTo_le {n : Nat} {e : Nat → Nat} {B : Nat} (h : ∀ i, i < n → e i ≤ B) : maxTo n e ≤ B := by
  induction n with
  | zero => simp [maxTo]
  | succ n ih =>
    simp only [maxTo]
    have := ih (fun i hi => h i (by omega))
    have := h n (by omega)
    omega

theorem maxTo_congr {n : Nat} {e f : Nat → Nat} (h : ∀ i, i < n → e i = f i) : maxTo n e = maxTo n f := by
  induction n with
  | zero => rfl
  | succ n ih => simp only [maxTo]; rw [ih (fun i hi => h i (by omega)), h n (by omega)]

theorem maxTo_split (n m : Nat) (e : Nat → Nat) :
    maxTo (n + m) e = max (maxTo n e) (maxTo m (fun i => e (n + i))) := by
  induction m with
  | zero => simp [maxTo]
  | succ m ih => rw [← Nat.add_assoc]; simp only [maxTo]; rw [ih]; omega

/-- n > 0 时最大值是某一路取到的。 -/
theorem maxTo_attained {n : Nat} (e : Nat → Nat) (hn : 0 < n) : ∃ i, i < n ∧ e i = maxTo n e := by
  induction n with
  | zero => omega
  | succ n ih =>
    simp only [maxTo]
    by_cases h0 : n = 0
    · subst h0; exact ⟨0, by omega, by simp [maxTo]⟩
    · obtain ⟨i, hi, he⟩ := ih (by omega)
      by_cases hc : maxTo n e ≤ e n
      · exact ⟨n, by omega, by omega⟩
      · exact ⟨i, by omega, by omega⟩

/-- 一棵比较树的输出:最大值,和每一路的右移量。 -/
structure CmpOut where
  mx : Nat
  sh : Nat → Nat

/-- 对的含义:最大值是前 n 路的最大值,第 i 路的右移量是最大值减它自己。 -/
def CmpOut.Ok (o : CmpOut) (n : Nat) (e : Nat → Nat) : Prop :=
  o.mx = maxTo n e ∧ ∀ i, i < n → o.sh i = maxTo n e - e i

/-- `common_fp_exp_compare_4in`:一个 4 路单元。 -/
def cmpN4 (P : Nat) (e : Nat → Nat) : CmpOut :=
  let r := cmp4 P (e 0) (e 1) (e 2) (e 3)
  ⟨r.1, fun i => if i = 0 then r.2.1 else if i = 1 then r.2.2.1 else if i = 2 then r.2.2.2.1 else r.2.2.2.2⟩

theorem cmpN4_ok {P : Nat} {e : Nat → Nat} (h : ∀ i, i < 4 → e i < P) : (cmpN4 P e).Ok 4 e := by
  have hm : maxTo 4 e = max (max (e 0) (e 1)) (max (e 2) (e 3)) := by simp only [maxTo]; omega
  refine ⟨?_, ?_⟩
  · simp only [cmpN4, cmp4_spec (h 0 (by omega)) (h 1 (by omega)) (h 2 (by omega)) (h 3 (by omega)), hm]
  · intro i hi
    simp only [cmpN4, cmp4_spec (h 0 (by omega)) (h 1 (by omega)) (h 2 (by omega)) (h 3 (by omega)), hm]
    have : i = 0 ∨ i = 1 ∨ i = 2 ∨ i = 3 := by omega
    rcases this with rfl | rfl | rfl | rfl <;> simp

/-- 只有一路:最大值就是它,右移量 0(21 路比较里单独的第 20 路)。 -/
def cmpN1 (e : Nat → Nat) : CmpOut := ⟨e 0, fun _ => 0⟩

theorem cmpN1_ok (e : Nat → Nat) : (cmpN1 e).Ok 1 e := by
  refine ⟨by simp [cmpN1, maxTo], ?_⟩
  intro i hi
  have : i = 0 := by omega
  subst this; simp [cmpN1, maxTo]

/-- 两组合并:用 2 路单元比两个组内最大值,每一路的右移量 = 组内的差 + 该组到全局最大值的差(WIDTH 位相加)。 -/
def join2 (P n : Nat) (a b : CmpOut) : CmpOut :=
  let r := cmp2 P a.mx b.mx
  ⟨r.1, fun i => if i < n then (a.sh i + r.2.1) % P else (b.sh (i - n) + r.2.2) % P⟩

theorem join2_ok {P n m : Nat} {e : Nat → Nat} {a b : CmpOut} (hP : 0 < P)
    (he : ∀ i, i < n + m → e i < P) (ha : a.Ok n e) (hb : b.Ok m (fun i => e (n + i))) :
    (join2 P n a b).Ok (n + m) e := by
  obtain ⟨am, as⟩ := ha
  obtain ⟨bm, bs⟩ := hb
  have la : maxTo n e < P := maxTo_lt hP (fun i hi => he i (by omega))
  have lb : maxTo m (fun i => e (n + i)) < P := maxTo_lt hP (fun i hi => he (n + i) (by omega))
  have sp := maxTo_split n m e
  refine ⟨?_, ?_⟩
  · simp only [join2, am, bm, cmp2_spec la lb, sp]
  · intro i hi
    simp only [join2, am, bm, cmp2_spec la lb, sp]
    by_cases hin : i < n
    · have := le_maxTo (e := e) hin
      simp only [hin, ↓reduceIte, as i hin]
      rw [Nat.mod_eq_of_lt (by omega)]; omega
    · have h2 : i - n < m := by omega
      have := le_maxTo (e := fun i => e (n + i)) h2
      have ei : e (n + (i - n)) = e i := by congr 1; omega
      rw [ei] at this
      simp only [hin, ↓reduceIte, bs (i - n) h2, ei]
      rw [Nat.mod_eq_of_lt (by omega)]; omega

/-- 四组(每组 n 路)合并:用 4 路单元比四个组内最大值。 -/
def join4 (P n : Nat) (a b c d : CmpOut) : CmpOut :=
  let r := cmp4 P a.mx b.mx c.mx d.mx
  ⟨r.1, fun i =>
    if i < n then (a.sh i + r.2.1) % P
    else if i < n + n then (b.sh (i - n) + r.2.2.1) % P
    else if i < n + n + n then (c.sh (i - (n + n)) + r.2.2.2.1) % P
    else (d.sh (i - (n + n + n)) + r.2.2.2.2) % P⟩

theorem join4_ok {P n : Nat} {e : Nat → Nat} {a b c d : CmpOut} (hP : 0 < P)
    (he : ∀ i, i < n + n + n + n → e i < P) (ha : a.Ok n e) (hb : b.Ok n (fun i => e (n + i)))
    (hc : c.Ok n (fun i => e (n + n + i))) (hd : d.Ok n (fun i => e (n + n + n + i))) :
    (join4 P n a b c d).Ok (n + n + n + n) e := by
  obtain ⟨am, as⟩ := ha
  obtain ⟨bm, bs⟩ := hb
  obtain ⟨cm, cs⟩ := hc
  obtain ⟨dm, ds⟩ := hd
  have la : maxTo n e < P := maxTo_lt hP (fun i hi => he i (by omega))
  have lb : maxTo n (fun i => e (n + i)) < P := maxTo_lt hP (fun i hi => he (n + i) (by omega))
  have lc : maxTo n (fun i => e (n + n + i)) < P := maxTo_lt hP (fun i hi => he (n + n + i) (by omega))
  have ld : maxTo n (fun i => e (n + n + n + i)) < P :=
    maxTo_lt hP (fun i hi => he (n + n + n + i) (by omega))
  have sp : maxTo (n + n + n + n) e =
      max (max (maxTo n e) (maxTo n (fun i => e (n + i))))
        (max (maxTo n (fun i => e (n + n + i))) (maxTo n (fun i => e (n + n + n + i)))) := by
    rw [maxTo_split (n + n + n) n, maxTo_split (n + n) n, maxTo_split n n]; omega
  refine ⟨?_, ?_⟩
  · simp only [join4, am, bm, cm, dm, cmp4_spec la lb lc ld, sp]
  · intro i hi
    simp only [join4, am, bm, cm, dm, cmp4_spec la lb lc ld, sp]
    by_cases h1 : i < n
    · have := le_maxTo (e := e) h1
      simp only [h1, ↓reduceIte, as i h1]
      rw [Nat.mod_eq_of_lt (by omega)]; omega
    · by_cases h2 : i < n + n
      · have k : i - n < n := by omega
        have := le_maxTo (e := fun i => e (n + i)) k
        have ei : e (n + (i - n)) = e i := by congr 1; omega
        rw [ei] at this
        simp only [h1, h2, ↓reduceIte, bs (i - n) k, ei]
        rw [Nat.mod_eq_of_lt (by omega)]; omega
      · by_cases h3 : i < n + n + n
        · have k : i - (n + n) < n := by omega
          have := le_maxTo (e := fun i => e (n + n + i)) k
          have ei : e (n + n + (i - (n + n))) = e i := by congr 1; omega
          rw [ei] at this
          simp only [h1, h2, h3, ↓reduceIte, cs (i - (n + n)) k, ei]
          rw [Nat.mod_eq_of_lt (by omega)]; omega
        · have k : i - (n + n + n) < n := by omega
          have := le_maxTo (e := fun i => e (n + n + n + i)) k
          have ei : e (n + n + n + (i - (n + n + n))) = e i := by congr 1; omega
          rw [ei] at this
          simp only [h1, h2, h3, ↓reduceIte, ds (i - (n + n + n)) k, ei]
          rw [Nat.mod_eq_of_lt (by omega)]; omega

/-- `common_fp_exp_compare_8in`:两个 4 路单元 + 一个 2 路单元。 -/
def cmpN8 (P : Nat) (e : Nat → Nat) : CmpOut :=
  join2 P 4 (cmpN4 P e) (cmpN4 P (fun i => e (4 + i)))

/-- `common_fp_exp_compare_16in`:四个 4 路单元,第五个比四个组内最大值。 -/
def cmpN16 (P : Nat) (e : Nat → Nat) : CmpOut :=
  join4 P 4 (cmpN4 P e) (cmpN4 P (fun i => e (4 + i))) (cmpN4 P (fun i => e (4 + 4 + i)))
    (cmpN4 P (fun i => e (4 + 4 + 4 + i)))

/-- `common_fp_exp_compare_32in`:两个 16 路 + 一个 2 路单元。 -/
def cmpN32 (P : Nat) (e : Nat → Nat) : CmpOut :=
  join2 P 16 (cmpN16 P e) (cmpN16 P (fun i => e (16 + i)))

/-- `common_fp_exp_compare_64in`:四个 16 路 + 一个 4 路单元(现有配置走不到)。 -/
def cmpN64 (P : Nat) (e : Nat → Nat) : CmpOut :=
  join4 P 16 (cmpN16 P e) (cmpN16 P (fun i => e (16 + i))) (cmpN16 P (fun i => e (16 + 16 + i)))
    (cmpN16 P (fun i => e (16 + 16 + 16 + i)))

/-- `common_fp_ffm_21acc_exp_compare_21in`:16 路 + 4 路先合并,再和单独的第 20 路合并。 -/
def cmpN21 (P : Nat) (e : Nat → Nat) : CmpOut :=
  join2 P 20 (join2 P 16 (cmpN16 P e) (cmpN4 P (fun i => e (16 + i)))) (cmpN1 (fun i => e (20 + i)))

theorem cmpN8_ok {P : Nat} {e : Nat → Nat} (hP : 0 < P) (h : ∀ i, i < 8 → e i < P) : (cmpN8 P e).Ok 8 e :=
  join2_ok (n := 4) (m := 4) hP h (cmpN4_ok (fun i hi => h i (by omega)))
    (cmpN4_ok (fun i hi => h (4 + i) (by omega)))

theorem cmpN16_ok {P : Nat} {e : Nat → Nat} (hP : 0 < P) (h : ∀ i, i < 16 → e i < P) :
    (cmpN16 P e).Ok 16 e :=
  join4_ok (n := 4) hP h (cmpN4_ok (fun i hi => h i (by omega)))
    (cmpN4_ok (fun i hi => h (4 + i) (by omega))) (cmpN4_ok (fun i hi => h (4 + 4 + i) (by omega)))
    (cmpN4_ok (fun i hi => h (4 + 4 + 4 + i) (by omega)))

theorem cmpN32_ok {P : Nat} {e : Nat → Nat} (hP : 0 < P) (h : ∀ i, i < 32 → e i < P) :
    (cmpN32 P e).Ok 32 e :=
  join2_ok (n := 16) (m := 16) hP h (cmpN16_ok hP (fun i hi => h i (by omega)))
    (cmpN16_ok hP (fun i hi => h (16 + i) (by omega)))

theorem cmpN64_ok {P : Nat} {e : Nat → Nat} (hP : 0 < P) (h : ∀ i, i < 64 → e i < P) :
    (cmpN64 P e).Ok 64 e :=
  join4_ok (n := 16) hP h (cmpN16_ok hP (fun i hi => h i (by omega)))
    (cmpN16_ok hP (fun i hi => h (16 + i) (by omega)))
    (cmpN16_ok hP (fun i hi => h (16 + 16 + i) (by omega)))
    (cmpN16_ok hP (fun i hi => h (16 + 16 + 16 + i) (by omega)))

theorem cmpN21_ok {P : Nat} {e : Nat → Nat} (hP : 0 < P) (h : ∀ i, i < 21 → e i < P) :
    (cmpN21 P e).Ok 21 e :=
  join2_ok (n := 20) (m := 1) hP h
    (join2_ok (n := 16) (m := 4) hP (fun i hi => h i (by omega))
      (cmpN16_ok hP (fun i hi => h i (by omega))) (cmpN4_ok (fun i hi => h (16 + i) (by omega))))
    (cmpN1_ok _)

end Aivado
