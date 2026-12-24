/-
Sum.lean —— 有限求和 `sumTo n f = f 0 + f 1 + … + f (n-1)` 和它的几条性质。

整套证明只用 Lean 自带的库(不依赖 Mathlib),所以求和自己定义。后面用到的就是这几条:
  · sumTo_blocks   把 0..a*b-1 按每 b 个一组拆成两层求和(「按 Tin 个通道一组」「按 Tout 个像素一条」)
  · sumTo_comm     两层求和交换次序(硬件的循环次序与卷积定义的次序不同)
  · sumTo_extend   尾部全是 0 时,求和的上限可以缩回去(通道数不是 Tin 的整数倍时补 0)
  · sumTo_le / sumTo_ge   逐项有界 ⇒ 和有界(位宽够不够)
-/
namespace Aivado

/-- `sumTo n f` = f 0 + f 1 + … + f (n-1)。 -/
def sumTo (n : Nat) (f : Nat → Int) : Int :=
  match n with
  | 0 => 0
  | n + 1 => sumTo n f + f n

@[simp] theorem sumTo_zero (f : Nat → Int) : sumTo 0 f = 0 := rfl

theorem sumTo_succ (n : Nat) (f : Nat → Int) : sumTo (n + 1) f = sumTo n f + f n := rfl

/-- 逐项相等 ⇒ 和相等。 -/
theorem sumTo_congr {n : Nat} {f g : Nat → Int} (h : ∀ i, i < n → f i = g i) :
    sumTo n f = sumTo n g := by
  induction n with
  | zero => rfl
  | succ n ih =>
    rw [sumTo_succ, sumTo_succ, ih (fun i hi => h i (Nat.lt_succ_of_lt hi)),
      h n (Nat.lt_succ_self n)]

theorem sumTo_const_zero (n : Nat) : sumTo n (fun _ => 0) = 0 := by
  induction n with
  | zero => rfl
  | succ n ih => rw [sumTo_succ, ih]; rfl

theorem sumTo_add (n : Nat) (f g : Nat → Int) :
    sumTo n (fun i => f i + g i) = sumTo n f + sumTo n g := by
  induction n with
  | zero => rfl
  | succ n ih => simp only [sumTo_succ, ih]; omega

/-- 前 n 项 + 后 m 项。 -/
theorem sumTo_split (n m : Nat) (f : Nat → Int) :
    sumTo (n + m) f = sumTo n f + sumTo m (fun i => f (n + i)) := by
  induction m with
  | zero => simp
  | succ m ih => rw [← Nat.add_assoc, sumTo_succ, ih, sumTo_succ]; omega

/-- 0..a*b-1 按每 b 个一组:Σ_{t<a*b} f t = Σ_{i<a} Σ_{j<b} f (i*b + j)。 -/
theorem sumTo_blocks (a b : Nat) (f : Nat → Int) :
    sumTo (a * b) f = sumTo a (fun i => sumTo b (fun j => f (i * b + j))) := by
  induction a with
  | zero => simp
  | succ a ih => rw [Nat.succ_mul, sumTo_split, ih, sumTo_succ]

/-- 两层求和交换次序。 -/
theorem sumTo_comm (n m : Nat) (f : Nat → Nat → Int) :
    sumTo n (fun i => sumTo m (fun j => f i j)) = sumTo m (fun j => sumTo n (fun i => f i j)) := by
  induction n with
  | zero => simp [sumTo_const_zero]
  | succ n ih => simp only [sumTo_succ]; rw [ih, ← sumTo_add]

/-- n 之后全是 0 ⇒ 求到 m 与求到 n 相同。 -/
theorem sumTo_extend {n m : Nat} (h : n ≤ m) (f : Nat → Int)
    (hz : ∀ i, n ≤ i → i < m → f i = 0) : sumTo m f = sumTo n f := by
  obtain ⟨k, rfl⟩ := Nat.exists_eq_add_of_le h
  rw [sumTo_split]
  have h0 : sumTo k (fun i => f (n + i)) = 0 := by
    rw [← sumTo_const_zero k]
    exact sumTo_congr (fun i hi => hz (n + i) (Nat.le_add_right n i) (by omega))
  omega

/-- 每项 ≤ hi ⇒ 和 ≤ n*hi。 -/
theorem sumTo_le (n : Nat) (f : Nat → Int) (hi : Int) (h : ∀ i, i < n → f i ≤ hi) :
    sumTo n f ≤ n * hi := by
  induction n with
  | zero => simp
  | succ n ih =>
    have h1 := ih (fun i hi' => h i (Nat.lt_succ_of_lt hi'))
    have h2 := h n (Nat.lt_succ_self n)
    have e : ((n + 1 : Nat) : Int) * hi = n * hi + hi := by
      rw [Int.natCast_add, Int.add_mul]; simp
    rw [sumTo_succ, e]; omega

/-- 每项 ≥ lo ⇒ 和 ≥ n*lo。 -/
theorem sumTo_ge (n : Nat) (f : Nat → Int) (lo : Int) (h : ∀ i, i < n → lo ≤ f i) :
    n * lo ≤ sumTo n f := by
  induction n with
  | zero => simp
  | succ n ih =>
    have h1 := ih (fun i hi' => h i (Nat.lt_succ_of_lt hi'))
    have h2 := h n (Nat.lt_succ_self n)
    have e : ((n + 1 : Nat) : Int) * lo = n * lo + lo := by
      rw [Int.natCast_add, Int.add_mul]; simp
    rw [sumTo_succ, e]; omega

/-- 常数项求和。 -/
theorem sumTo_const (n : Nat) (c : Int) : sumTo n (fun _ => c) = n * c := by
  induction n with
  | zero => simp
  | succ n ih =>
    have e : ((n + 1 : Nat) : Int) * c = n * c + c := by
      rw [Int.natCast_add, Int.add_mul]; simp
    rw [sumTo_succ, ih, e]

/-- 常数乘进求和里。 -/
theorem sumTo_mul_left (n : Nat) (c : Int) (f : Nat → Int) :
    c * sumTo n f = sumTo n (fun i => c * f i) := by
  induction n with
  | zero => simp
  | succ n ih => rw [sumTo_succ, sumTo_succ, Int.mul_add, ih]

/-- 两个求和相减 = 逐项相减再求和。 -/
theorem sumTo_sub (n : Nat) (f g : Nat → Int) :
    sumTo n f - sumTo n g = sumTo n (fun i => f i - g i) := by
  induction n with
  | zero => simp
  | succ n ih => simp only [sumTo_succ, ← ih]; omega

end Aivado
