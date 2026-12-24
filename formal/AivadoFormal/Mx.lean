/-
  MX 矩阵 × 向量算子(第三十五轮;B5f 起是 GEMM 的 MX 档,src/operator/ops/mx/):y[n] = Σ_k W[n,k] · x[k]。
  权重在 DRAM 里是 MXFP4 或 MXINT8(每 32 个一块,一个 E8M0 缩放字节);激活在 DRAM 里是 FP16,载入时按块量化成 MXINT8;
  输出是 FP16。逐位的规定在 models/mx/mx_gemv_ref.py 的文件头,这里照它写成 Lean 的函数,再证位宽、范围和误差。

  这里的函数既出现在定理里,也被 i8ref mx-check 拿去算数、和 RTL 写回的输出逐位比(formal/cosim/run_mx.sh)。
  数一律用自然数 / 整数表示:FP16 是 16 位的位型(0 … 65535),不引入实数。
-/
namespace Aivado

/-! ## 1. FP16 的拆法 -/

def mxSign (x : Nat) : Bool := decide ((x / 32768) % 2 = 1)
def mxExp (x : Nat) : Nat := (x / 1024) % 32
def mxFrac (x : Nat) : Nat := x % 1024
/-- 有效数字(11 位):规格化数补上隐含的 1。|x| = mxSig · 2^(mxEe − 25)。指数域 31 不特殊对待(当普通的数)。 -/
def mxSig (x : Nat) : Nat := if mxExp x = 0 then mxFrac x else 1024 + mxFrac x
def mxEe (x : Nat) : Nat := if mxExp x = 0 then 1 else mxExp x

theorem mxSig_lt (x : Nat) : mxSig x < 2048 := by
  unfold mxSig mxFrac
  split <;> omega

theorem mxEe_bounds (x : Nat) : 1 ≤ mxEe x ∧ mxEe x ≤ 31 := by
  unfold mxEe mxExp
  split <;> omega

/-! ## 2. 就近舍入、平局取偶 -/

/-- v / 2^r 就近舍入,平局取偶(r = 0 时就是 v)。激活量化和出口转 FP16 用的是同一个。 -/
def mxRne (v r : Nat) : Nat :=
  if r = 0 then v
  else if v % 2 ^ r > 2 ^ (r - 1) ∨ (v % 2 ^ r = 2 ^ (r - 1) ∧ (v / 2 ^ r) % 2 = 1) then v / 2 ^ r + 1
  else v / 2 ^ r

theorem mxRne_zero (r : Nat) : mxRne 0 r = 0 := by
  unfold mxRne
  by_cases hr : r = 0
  · simp [hr]
  · simp [hr]

/-- ★舍入的结果离真值不超过半个单位:|v − mxRne v r · 2^r| ≤ 2^(r−1)。 -/
theorem mxRne_bounds (v r : Nat) (hr : 0 < r) :
    v ≤ mxRne v r * 2 ^ r + 2 ^ (r - 1) ∧ mxRne v r * 2 ^ r ≤ v + 2 ^ (r - 1) := by
  have hP : 2 ^ r = 2 * 2 ^ (r - 1) := by
    cases r with
    | zero => omega
    | succ k => simp [Nat.pow_succ, Nat.mul_comm]
  have hmod : v % 2 ^ r < 2 ^ r := Nat.mod_lt _ (Nat.two_pow_pos r)
  have hv : v = v / 2 ^ r * 2 ^ r + v % 2 ^ r := by
    have := Nat.div_add_mod v (2 ^ r)
    rw [Nat.mul_comm] at this
    omega
  have hr0 : r ≠ 0 := by omega
  unfold mxRne
  simp only [hr0, ↓reduceIte]
  generalize 2 ^ (r - 1) = H at *
  generalize 2 ^ r = P at *
  generalize v / P = q at *
  generalize v % P = m at *
  split
  · rw [Nat.add_mul, Nat.one_mul]
    omega
  · omega

/-- 平局时结果是偶数。 -/
theorem mxRne_tie_even (v r : Nat) (hr : 0 < r) (h : v % 2 ^ r = 2 ^ (r - 1)) : mxRne v r % 2 = 0 := by
  have hr0 : r ≠ 0 := by omega
  unfold mxRne
  simp only [hr0, ↓reduceIte, h]
  by_cases hodd : (v / 2 ^ r) % 2 = 1
  · simp [hodd]
    omega
  · simp [hodd]
    omega

/-! ## 3. 激活:FP16 → MXINT8(每块 32 个) -/

/-- floor(log2 |x|) + 25;0 留给「x 是 0」(非零的数至少是 1)。 -/
def mxLq (x : Nat) : Nat := if mxSig x = 0 then 0 else Nat.log2 (mxSig x) + mxEe x

/-- 块的共享指数(同样加了 25;全零的块是 0)。 -/
def mxBlkM (blk : List Nat) : Nat := blk.foldl (fun a x => max a (mxLq x)) 0

/-- 量化后的绝对值(夹之前)。M = 这一块的 mxBlkM。真值 |x| ≈ mxMag · 2^(M − 31)。 -/
def mxMag (M x : Nat) : Nat :=
  if M ≤ mxEe x + 6 then mxSig x * 2 ^ (mxEe x + 6 - M) else mxRne (mxSig x) (M - 6 - mxEe x)

/-- 量化后的 int8:正数夹到 127,负数夹到 −128。 -/
def mxQa (M x : Nat) : Int :=
  if mxSign x then -((min (mxMag M x) 128 : Nat) : Int) else ((min (mxMag M x) 127 : Nat) : Int)

/-- 激活块的缩放字节(E8M0):2^(SA − 127) = 2^(M − 25);全零的块是 0(= 规定里的 X = −127)。 -/
def mxSA (M : Nat) : Nat := if M = 0 then 0 else M + 102

theorem mxQa_range (M x : Nat) : -128 ≤ mxQa M x ∧ mxQa M x ≤ 127 := by
  unfold mxQa
  split <;> omega

theorem mxLq_le (x : Nat) : mxLq x ≤ 41 := by
  unfold mxLq
  split
  · omega
  · have h1 := mxSig_lt x
    have h2 := (mxEe_bounds x).2
    have h3 : Nat.log2 (mxSig x) < 11 := by
      rw [Nat.log2_lt (by assumption)]
      omega
    omega

theorem mxFoldMax_ge (f : Nat → Nat) (l : List Nat) : ∀ (a : Nat),
    a ≤ l.foldl (fun a x => max a (f x)) a ∧ ∀ x ∈ l, f x ≤ l.foldl (fun a x => max a (f x)) a := by
  induction l with
  | nil => intro a; simp
  | cons y ys ih =>
    intro a
    obtain ⟨h1, h2⟩ := ih (max a (f y))
    refine ⟨by simp only [List.foldl_cons]; omega, ?_⟩
    intro x hx
    simp only [List.foldl_cons]
    rcases List.mem_cons.mp hx with rfl | hx
    · omega
    · exact h2 x hx

/-- 共享指数不小于块里每一个数的指数。 -/
theorem mxBlkM_ge (blk : List Nat) (x : Nat) (hx : x ∈ blk) : mxLq x ≤ mxBlkM blk :=
  (mxFoldMax_ge mxLq blk 0).2 x hx

/-- 舍入的位数到不了 40(规定里「r > 40 就当 0」那一支走不到)。 -/
theorem mxMag_shift_le (M x : Nat) (hM : M ≤ 41) : M - 6 - mxEe x ≤ 34 := by
  have := (mxEe_bounds x).1
  omega

/-- ★指数不超过共享指数的数,量化后的绝对值不超过 128(所以正数最多被夹掉 1,负数不用夹)。 -/
theorem mxMag_le (M x : Nat) (h : mxLq x ≤ M) : mxMag M x ≤ 128 := by
  unfold mxMag
  by_cases hs : mxSig x = 0
  · split
    · simp [hs]
    · simp [hs, mxRne_zero]
  · have hL : Nat.log2 (mxSig x) + mxEe x ≤ M := by simpa [mxLq, hs] using h
    have hlt : mxSig x < 2 ^ (Nat.log2 (mxSig x) + 1) := Nat.lt_log2_self
    split
    · rename_i hle
      have hpow : 2 ^ (Nat.log2 (mxSig x) + 1) * 2 ^ (mxEe x + 6 - M) ≤ 2 ^ 7 := by
        rw [← Nat.pow_add]
        exact Nat.pow_le_pow_right (by decide) (by omega)
      have : mxSig x * 2 ^ (mxEe x + 6 - M) < 2 ^ (Nat.log2 (mxSig x) + 1) * 2 ^ (mxEe x + 6 - M) :=
        Nat.mul_lt_mul_of_pos_right hlt (Nat.two_pow_pos _)
      omega
    · rename_i hgt
      have hr : 0 < M - 6 - mxEe x := by omega
      have hb := (mxRne_bounds (mxSig x) (M - 6 - mxEe x) hr).2
      have hle : 2 ^ (Nat.log2 (mxSig x) + 1) ≤ 128 * 2 ^ (M - 6 - mxEe x) := by
        have : (128 : Nat) = 2 ^ 7 := by decide
        rw [this, ← Nat.pow_add]
        exact Nat.pow_le_pow_right (by decide) (by omega)
      have hH : 2 ^ (M - 6 - mxEe x - 1) < 2 ^ (M - 6 - mxEe x) := Nat.pow_lt_pow_right (by decide) (by omega)
      have hlt2 : mxRne (mxSig x) (M - 6 - mxEe x) * 2 ^ (M - 6 - mxEe x) < 129 * 2 ^ (M - 6 - mxEe x) := by
        have : 129 * 2 ^ (M - 6 - mxEe x) = 128 * 2 ^ (M - 6 - mxEe x) + 2 ^ (M - 6 - mxEe x) := by omega
        omega
      have := Nat.lt_of_mul_lt_mul_right hlt2
      omega

/-- ★指数等于共享指数的数(每个非零的块里至少有一个),量化后的绝对值至少 64 —— 8 位用满了高位。 -/
theorem mxMag_top (M x : Nat) (hs : mxSig x ≠ 0) (h : mxLq x = M) : 64 ≤ mxMag M x := by
  unfold mxMag
  have hL : Nat.log2 (mxSig x) + mxEe x = M := by simpa [mxLq, hs] using h
  have hge : 2 ^ Nat.log2 (mxSig x) ≤ mxSig x := Nat.log2_self_le hs
  split
  · rename_i hle
    have hpow : 2 ^ 6 = 2 ^ Nat.log2 (mxSig x) * 2 ^ (mxEe x + 6 - M) := by
      rw [← Nat.pow_add]
      congr 1
      omega
    have : 2 ^ Nat.log2 (mxSig x) * 2 ^ (mxEe x + 6 - M) ≤ mxSig x * 2 ^ (mxEe x + 6 - M) :=
      Nat.mul_le_mul_right _ hge
    omega
  · rename_i hgt
    have hr : 0 < M - 6 - mxEe x := by omega
    have hb := (mxRne_bounds (mxSig x) (M - 6 - mxEe x) hr).1
    have hpow : 2 ^ Nat.log2 (mxSig x) = 64 * 2 ^ (M - 6 - mxEe x) := by
      have : (64 : Nat) = 2 ^ 6 := by decide
      rw [this, ← Nat.pow_add]
      congr 1
      omega
    have hH : 2 ^ (M - 6 - mxEe x - 1) < 2 ^ (M - 6 - mxEe x) := Nat.pow_lt_pow_right (by decide) (by omega)
    have hgt2 : 63 * 2 ^ (M - 6 - mxEe x) < mxRne (mxSig x) (M - 6 - mxEe x) * 2 ^ (M - 6 - mxEe x) := by
      have : 64 * 2 ^ (M - 6 - mxEe x) = 63 * 2 ^ (M - 6 - mxEe x) + 2 ^ (M - 6 - mxEe x) := by omega
      omega
    have := Nat.lt_of_mul_lt_mul_right hgt2
    omega

/-- ★量化误差:没有被夹的时候(mxMag ≤ 127,或者是负数),|x| 与量化值相差不超过半个量化单位。
    用整数写:|mxSig − mxMag · 2^r| ≤ 2^(r−1),r = M − 6 − mxEe(两边同乘 2^(mxEe − 25) 就是真值)。
    r = 0(M ≤ mxEe + 6)时是精确的。 -/
theorem mxMag_err (M x : Nat) (hgt : mxEe x + 6 < M) :
    mxSig x ≤ mxMag M x * 2 ^ (M - 6 - mxEe x) + 2 ^ (M - 6 - mxEe x - 1) ∧
    mxMag M x * 2 ^ (M - 6 - mxEe x) ≤ mxSig x + 2 ^ (M - 6 - mxEe x - 1) := by
  have hr : 0 < M - 6 - mxEe x := by omega
  have hne : ¬ M ≤ mxEe x + 6 := by omega
  simp only [mxMag, hne, ↓reduceIte]
  exact mxRne_bounds _ _ hr

theorem mxMag_exact (M x : Nat) (hle : M ≤ mxEe x + 6) : mxMag M x = mxSig x * 2 ^ (mxEe x + 6 - M) := by
  simp [mxMag, hle]

/-! ## 4. 权重元素 -/

/-- MXFP4(E2M1)的 3 位数值码 → 整数(真值的 2 倍)。 -/
def mxFp4Mag (c : Nat) : Nat :=
  match c % 8 with
  | 0 => 0 | 1 => 1 | 2 => 2 | 3 => 3 | 4 => 4 | 5 => 6 | 6 => 8 | _ => 12

/-- 权重元素的整数值。int8 = false:4 位码(符号 1 位、指数 2 位、尾数 1 位),真值 = qw · 2^-1;
    int8 = true:8 位补码,真值 = qw · 2^-6。 -/
def mxQw (int8 : Bool) (c : Nat) : Int :=
  if int8 then (if c % 256 < 128 then ((c % 256 : Nat) : Int) else ((c % 256 : Nat) : Int) - 256)
  else (if (c / 8) % 2 = 1 then -((mxFp4Mag c : Nat) : Int) else ((mxFp4Mag c : Nat) : Int))

/-- 查表的 8 个值就是 E2M1 的定义:指数域 0 是次正规(0、0.5),其余是 (1 + m/2) · 2^(e−1);这里都乘了 2。 -/
theorem mxFp4_e2m1 : ∀ c, c < 8 →
    mxFp4Mag c = (if (c / 2) % 4 = 0 then c % 2 else (2 + c % 2) * 2 ^ ((c / 2) % 4 - 1)) := by
  decide

theorem mxFp4Mag_le (c : Nat) : mxFp4Mag c ≤ 12 := by
  unfold mxFp4Mag
  split <;> omega

theorem mxQw_abs (int8 : Bool) (c : Nat) : (mxQw int8 c).natAbs ≤ 128 := by
  unfold mxQw
  have := mxFp4Mag_le c
  cases int8 <;> simp <;> split <;> omega

/-! ## 5. 块内的点积、行内的累加 -/

def mxDot : List Int → List Int → Int
  | a :: as, b :: bs => a * b + mxDot as bs
  | _, _ => 0

/-- ★块内 32 个乘积的和放得进 21 位:|P| ≤ 32 × 128 × 128 = 2^19。 -/
theorem mxDot_abs : ∀ (qw qa : List Int), (∀ a ∈ qw, a.natAbs ≤ 128) → (∀ b ∈ qa, b.natAbs ≤ 128) →
    (mxDot qw qa).natAbs ≤ qw.length * 16384 := by
  intro qw
  induction qw with
  | nil => intro qa _ _; simp [mxDot]
  | cons a as ih =>
    intro qa hw ha
    cases qa with
    | nil => simp [mxDot]
    | cons b bs =>
      have h1 : a.natAbs ≤ 128 := hw a (by simp)
      have h2 : b.natAbs ≤ 128 := ha b (by simp)
      have h3 := ih bs (fun x hx => hw x (by simp [hx])) (fun x hx => ha x (by simp [hx]))
      have h4 : (a * b).natAbs ≤ 16384 := by
        rw [Int.natAbs_mul]
        exact Nat.mul_le_mul h1 h2
      have h5 := Int.natAbs_add_le (a * b) (mxDot as bs)
      simp only [mxDot, List.length_cons]
      omega

/-- 一块对累加器的贡献:(P << 16) 算术右移 d 位(向下取整),d 最多按 63 算。d = T_max − T_b。 -/
def mxTerm (p : Int) (d : Nat) : Int := (p * 65536) >>> (min d 63)

/-- 行内最大的 T。 -/
def mxTmax (ts : List Nat) : Nat := ts.foldl max 0

/-- 48 位累加器的值。ps = 各块的点积,ts = 各块的 T = SA + SW。 -/
def mxAcc (tmax : Nat) : List Int → List Nat → Int
  | p :: ps, t :: ts => mxTerm p (tmax - t) + mxAcc tmax ps ts
  | _, _ => 0

/-- 右移是向下取整:term · 2^d ≤ P · 2^16 < (term + 1) · 2^d。 -/
theorem mxTerm_floor (p : Int) (d : Nat) :
    mxTerm p d * 2 ^ (min d 63) ≤ p * 65536 ∧ p * 65536 < (mxTerm p d + 1) * 2 ^ (min d 63) := by
  unfold mxTerm
  rw [Int.shiftRight_eq_div_pow]
  have hpos : (0 : Int) < 2 ^ (min d 63) := Int.pow_pos (by decide)
  exact ⟨Int.ediv_mul_le _ (Int.ne_of_gt hpos), Int.lt_ediv_add_one_mul_self _ hpos⟩

/-- 一块的贡献的绝对值不超过 |P| · 2^16。 -/
theorem mxTerm_abs (p : Int) (d : Nat) : (mxTerm p d).natAbs ≤ p.natAbs * 65536 := by
  obtain ⟨h1, h2⟩ := mxTerm_floor p d
  have hpos : (1 : Int) ≤ 2 ^ (min d 63) := Int.pow_pos (by decide)
  generalize (2 : Int) ^ (min d 63) = P at *
  generalize mxTerm p d = t at *
  have hp : ((p.natAbs * 65536 : Nat) : Int) = (p * 65536).natAbs := by simp [Int.natAbs_mul]
  generalize p * 65536 = a at *
  -- t·P ≤ a < (t+1)·P,P ≥ 1 ⟹ |t| ≤ |a|
  by_cases ht : 0 ≤ t
  · have : t ≤ t * P := by
      have := Int.mul_le_mul_of_nonneg_left hpos ht
      simpa using this
    omega
  · have htn : t + 1 ≤ 0 := by omega
    have : (t + 1) * P ≤ t + 1 := by
      have := Int.mul_le_mul_of_nonpos_left htn hpos
      simpa using this
    omega

/-- ★累加器不溢出:nb 块时 |ACC| ≤ nb · 2^35。K ≤ 8192 即 nb ≤ 256:|ACC| ≤ 2^43,48 位有符号放得下。 -/
theorem mxAcc_abs (tmax : Nat) : ∀ (ps : List Int) (ts : List Nat), (∀ p ∈ ps, p.natAbs ≤ 524288) →
    (mxAcc tmax ps ts).natAbs ≤ ps.length * 34359738368 := by
  intro ps
  induction ps with
  | nil => intro ts _; simp [mxAcc]
  | cons p ps ih =>
    intro ts hp
    cases ts with
    | nil => simp [mxAcc]
    | cons t ts =>
      have h1 : p.natAbs ≤ 524288 := hp p (by simp)
      have h2 := ih ts (fun x hx => hp x (by simp [hx]))
      have h3 := mxTerm_abs p (tmax - t)
      have h4 := Int.natAbs_add_le (mxTerm p (tmax - t)) (mxAcc tmax ps ts)
      simp only [mxAcc, List.length_cons]
      omega

theorem mxAcc_fits_48 (tmax : Nat) (ps : List Int) (ts : List Nat) (hp : ∀ p ∈ ps, p.natAbs ≤ 524288)
    (hn : ps.length ≤ 256) : (mxAcc tmax ps ts).natAbs < 2 ^ 47 := by
  have := mxAcc_abs tmax ps ts hp
  have h2 : ps.length * 34359738368 ≤ 256 * 34359738368 := Nat.mul_le_mul_right _ hn
  have h3 : (256 : Nat) * 34359738368 < 2 ^ 47 := by decide
  omega

/-- 「不截断」的和,通分到 2^D(D ≥ 每一块的右移位数):Σ P_b · 2^16 · 2^(D − d_b)。 -/
def mxExact (D tmax : Nat) : List Int → List Nat → Int
  | p :: ps, t :: ts => p * 65536 * 2 ^ (D - min (tmax - t) 63) + mxExact D tmax ps ts
  | _, _ => 0

/-- ★截断的误差:累加器的值不大于精确值,差不到「块数」个累加器的最小单位。
    ACC · 2^D ≤ 精确值 < (ACC + nb) · 2^D。(一个累加器单位 = 2^(T_max − 276 − FW)。) -/
theorem mxAcc_trunc (D tmax : Nat) : ∀ (ps : List Int) (ts : List Nat), ps.length = ts.length →
    (∀ t ∈ ts, min (tmax - t) 63 ≤ D) →
    mxAcc tmax ps ts * 2 ^ D ≤ mxExact D tmax ps ts ∧
    mxExact D tmax ps ts < (mxAcc tmax ps ts + ps.length) * 2 ^ D ∨ ps = [] := by
  intro ps
  induction ps with
  | nil => intro ts _ _; right; rfl
  | cons p ps ih =>
    intro ts hlen hD
    cases ts with
    | nil => simp at hlen
    | cons t ts =>
      left
      have hd : min (tmax - t) 63 ≤ D := hD t (by simp)
      obtain ⟨f1, f2⟩ := mxTerm_floor p (tmax - t)
      have hsplit : (2 : Int) ^ D = 2 ^ (min (tmax - t) 63) * 2 ^ (D - min (tmax - t) 63) := by
        rw [← Int.pow_add]
        congr 1
        omega
      have hq : (0 : Int) < 2 ^ (D - min (tmax - t) 63) := Int.pow_pos (by decide)
      -- 这一块:term · 2^D ≤ P·2^16·2^(D−d) < (term + 1) · 2^D
      have g1 : mxTerm p (tmax - t) * 2 ^ D ≤ p * 65536 * 2 ^ (D - min (tmax - t) 63) := by
        rw [hsplit, ← Int.mul_assoc]
        exact Int.mul_le_mul_of_nonneg_right f1 (Int.le_of_lt hq)
      have g2 : p * 65536 * 2 ^ (D - min (tmax - t) 63) < (mxTerm p (tmax - t) + 1) * 2 ^ D := by
        rw [hsplit, ← Int.mul_assoc]
        exact Int.mul_lt_mul_of_pos_right f2 hq
      have hlen' : ps.length = ts.length := by simpa using hlen
      have hD' : ∀ t ∈ ts, min (tmax - t) 63 ≤ D := fun x hx => hD x (by simp [hx])
      simp only [mxAcc, mxExact, List.length_cons]
      rcases ih ts hlen' hD' with ⟨i1, i2⟩ | hnil
      · constructor
        · rw [Int.add_mul]
          omega
        · have e : (mxTerm p (tmax - t) + mxAcc tmax ps ts + ((ps.length + 1 : Nat) : Int)) * 2 ^ D =
              (mxTerm p (tmax - t) + 1) * 2 ^ D + (mxAcc tmax ps ts + (ps.length : Int)) * 2 ^ D := by
            simp only [Int.add_mul, Int.natCast_add, Int.natCast_one]
            omega
          rw [e]
          omega
      · subst hnil
        cases ts with
        | nil => exact ⟨by simpa [mxAcc, mxExact] using g1, by simpa [mxAcc, mxExact] using g2⟩
        | cons _ _ => simp at hlen'

/-- ★块之间相消时,截断的误差可以和结果一样大(甚至把 0 变成非零):三块,T_max = 300。
    精确值是 1·2^16 − 2^16/2^17 − 131071·2^16/2^17 = 65536 − 0.5 − 65535.5 = 0,累加器里是 −1。
    所以「输出与精确值相差不超过 FP16 的半个最小单位」只在 |ACC| 远大于块数时成立;一般的说法是上面那条绝对误差。 -/
theorem mx_cancel_example :
    mxAcc 300 [1, -1, -131071] [300, 283, 283] = -1 ∧ mxExact 17 300 [1, -1, -131071] [300, 283, 283] = 0 := by
  decide

/-! ## 6. 出口:定点 → FP16 -/

/-- 出口丢掉的位数(负数 = 左移)。nb = |acc| 的位数,e2 = 累加器最低位的指数。 -/
def mxDrop (nb e2 : Int) : Int := if nb - 1 + e2 ≥ -14 then nb - 11 else -24 - e2

/-- acc · 2^e2 舍入成 FP16 的位型(就近、平局取偶;上溢 → ±Inf;acc = 0 → +0;结果太小时落到次正规数或 0)。 -/
def mxToFp16 (acc : Int) (e2 : Int) : Nat :=
  if acc = 0 then 0
  else
    let sign : Nat := if acc < 0 then 32768 else 0
    let m := acc.natAbs
    let nb : Int := (Nat.log2 m + 1 : Nat)
    let drop : Int := mxDrop nb e2
    let q0 := if drop > 0 then mxRne m drop.toNat else m * 2 ^ (-drop).toNat
    let carry := decide (q0 ≥ 2048)
    let q := if carry then q0 / 2 else q0
    let lsb : Int := e2 + drop + (if carry then 1 else 0)
    if q < 1024 then sign + q
    else if lsb + 25 ≥ 31 then sign + 31744
    else sign + (lsb + 25).toNat * 1024 + (q - 1024)

theorem mxToFp16_zero (e2 : Int) : mxToFp16 0 e2 = 0 := by simp [mxToFp16]

/-- 几个具体的值:1.0、−1.0、1.5、最大的有限数、刚好上溢、最小的次正规数、它的一半(平局取偶 → 0)、一半多一点(→ 最小的次正规数)。 -/
theorem mxToFp16_examples :
    mxToFp16 1 0 = 0x3C00 ∧ mxToFp16 (-1) 0 = 0xBC00 ∧ mxToFp16 3 (-1) = 0x3E00 ∧
    mxToFp16 2047 5 = 0x7BFF ∧ mxToFp16 4095 4 = 0x7C00 ∧ mxToFp16 1 (-24) = 0x0001 ∧
    mxToFp16 1 (-25) = 0x0000 ∧ mxToFp16 3 (-26) = 0x0001 ∧ mxToFp16 2049 0 = 0x6800 ∧ mxToFp16 2051 0 = 0x6802 := by
  decide

/-! ## 6.5 RTL 里几处「夹住移位量,结果不变」和位宽的说法 -/

/-- ★RTL 的舍入写的是 guard / sticky:商 + (guard ∧ (sticky ∨ 商是奇数))。它就是 mxRne。
    guard = 被移掉的最高位,sticky = 其余被移掉的位里有没有 1。激活量化(mx_act_quant)和出口(mx_to_fp16)都是这个写法。 -/
theorem mxRne_guard_sticky (v r : Nat) (hr : 0 < r) :
    mxRne v r = v / 2 ^ r +
      (if (v / 2 ^ (r - 1)) % 2 = 1 ∧ (v % 2 ^ (r - 1) ≠ 0 ∨ (v / 2 ^ r) % 2 = 1) then 1 else 0) := by
  have hP : 2 ^ r = 2 ^ (r - 1) * 2 := by
    cases r with
    | zero => omega
    | succ k => simp [Nat.pow_succ]
  have hmod : v % 2 ^ r = v % 2 ^ (r - 1) + 2 ^ (r - 1) * (v / 2 ^ (r - 1) % 2) := by
    rw [hP]
    exact Nat.mod_mul
  have hlt : v % 2 ^ (r - 1) < 2 ^ (r - 1) := Nat.mod_lt _ (Nat.two_pow_pos _)
  have hg : v / 2 ^ (r - 1) % 2 < 2 := Nat.mod_lt _ (by decide)
  have hr0 : r ≠ 0 := by omega
  unfold mxRne
  simp only [hr0, ↓reduceIte, hmod]
  generalize v % 2 ^ (r - 1) = s at *
  generalize 2 ^ (r - 1) = H at *
  generalize v / H % 2 = g at *
  generalize v / 2 ^ r = q at *
  have hg' : g = 0 ∨ g = 1 := by omega
  rcases hg' with rfl | rfl
  · simp
    omega
  · simp only [Nat.mul_one]
    by_cases hs : s = 0
    · subst hs
      by_cases hq : q % 2 = 1 <;> simp [hq]
    · have : s + H > H := by omega
      simp [this, hs]

/-- 被舍的数不到半个单位时结果是 0。 -/
theorem mxRne_small (v r : Nat) (hr : 0 < r) (h : v < 2 ^ (r - 1)) : mxRne v r = 0 := by
  have hP : 2 ^ r = 2 * 2 ^ (r - 1) := by
    cases r with
    | zero => omega
    | succ k => simp [Nat.pow_succ, Nat.mul_comm]
  have hlt : v < 2 ^ r := by omega
  have hr0 : r ≠ 0 := by omega
  unfold mxRne
  have hno : ¬ (v > 2 ^ (r - 1) ∨ v = 2 ^ (r - 1) ∧ 0 % 2 = 1) := by omega
  simp only [hr0, ↓reduceIte, Nat.mod_eq_of_lt hlt, Nat.div_eq_of_lt hlt, hno]

/-- mx_act_quant 把右移位数夹到 13:右移 13 位以上结果都是 0(有效数字不到 2^11),夹不夹一样。 -/
theorem mx_quant_clamp_hi (x r : Nat) (hr : 13 ≤ r) : mxRne (mxSig x) r = mxRne (mxSig x) 13 := by
  have h := mxSig_lt x
  have h12 : (2 : Nat) ^ 12 ≤ 2 ^ (r - 1) := Nat.pow_le_pow_right (by decide) (by omega)
  rw [mxRne_small _ r (by omega) (by omega), mxRne_small _ 13 (by decide) (by simpa using (by omega : mxSig x < 4096))]

/-- mx_act_quant 把左移位数夹到 6:非零的数的指数不超过共享指数,左移最多 6 位(零左移多少位都是 0)。 -/
theorem mx_quant_clamp_lo (M x : Nat) (hs : mxSig x ≠ 0) (h : mxLq x ≤ M) : mxEe x + 6 - M ≤ 6 := by
  have hL : Nat.log2 (mxSig x) + mxEe x ≤ M := by simpa [mxLq, hs] using h
  omega

/-- 非零的块:共享指数 X = M − 25 在 −24 … 16(RTL 用 8 位有符号数装它);缩放字节 SA ≤ 143。 -/
theorem mxBlkM_range (blk : List Nat) : mxBlkM blk ≤ 41 ∧ mxSA (mxBlkM blk) ≤ 143 := by
  have h : mxBlkM blk ≤ 41 := by
    unfold mxBlkM
    have key : ∀ (l : List Nat) (a : Nat), a ≤ 41 → l.foldl (fun a x => max a (mxLq x)) a ≤ 41 := by
      intro l
      induction l with
      | nil => intro a ha; simpa using ha
      | cons y ys ih =>
        intro a ha
        have := mxLq_le y
        simp only [List.foldl_cons]
        exact ih (max a (mxLq y)) (by omega)
    exact key blk 0 (by decide)
  refine ⟨h, ?_⟩
  unfold mxSA
  split <;> omega

/-- T = SA + SW ≤ 143 + 255 = 398:9 位装得下;出口的指数 e2 = T_max − 282(或 − 277)在 −282 … 121,12 位有符号装得下。 -/
theorem mxT_range (M sw : Nat) (hM : M ≤ 41) (hsw : sw ≤ 255) : mxSA M + sw ≤ 398 := by
  unfold mxSA
  split <;> omega

/-- 行内最大的 T 不小于每一块的 T:右移位数 T_max − T_b 不会是负的(RTL 的 ierr 里「移位量为负」那一项走不到)。 -/
theorem mxTmax_ge (ts : List Nat) (t : Nat) (ht : t ∈ ts) : t ≤ mxTmax ts :=
  (mxFoldMax_ge id ts 0).2 t ht

/-- ★行内右移的位数按 63 算:|P| < 2^47 时,右移 63 位和右移真正的位数(只要不小于 63)是同一个数(0 或 −1)。 -/
theorem mxShift_clamp (x : Int) (n : Nat) (hn : 63 ≤ n) (hx : x.natAbs < 2 ^ 63) : x >>> n = x >>> 63 := by
  have key : ∀ k : Nat, 63 ≤ k → x >>> k = if 0 ≤ x then 0 else -1 := by
    intro k hk
    rw [Int.shiftRight_eq_div_pow]
    have hpow : (2 : Nat) ^ 63 ≤ 2 ^ k := Nat.pow_le_pow_right (by decide) hk
    have hb : ((x.natAbs : Nat) : Int) < ((2 ^ k : Nat) : Int) :=
      Int.ofNat_lt.mpr (by omega)
    generalize ((2 ^ k : Nat) : Int) = B at *
    have hpos : (0 : Int) < B := by omega
    by_cases h0 : 0 ≤ x
    · simp only [h0, ↓reduceIte]
      exact Int.ediv_eq_zero_of_lt h0 (by omega)
    · simp only [h0, ↓reduceIte]
      have h1 : (x + 1 * B) / B = x / B + 1 := Int.add_mul_ediv_right x 1 (by omega)
      have h2 : (x + 1 * B) / B = 0 := Int.ediv_eq_zero_of_lt (by omega) (by omega)
      omega
  rw [key n hn, key 63 (Nat.le_refl _)]

/-- 所以 mxTerm 里的 min d 63 不改变数值:它就是 (P · 2^16) 右移 d 位。 -/
theorem mxTerm_eq (p : Int) (d : Nat) (hp : p.natAbs ≤ 524288) : mxTerm p d = (p * 65536) >>> d := by
  unfold mxTerm
  by_cases hd : d ≤ 63
  · rw [Nat.min_eq_left hd]
  · have h63 : min d 63 = 63 := by omega
    rw [h63]
    have hx : (p * 65536).natAbs < 2 ^ 63 := by
      rw [Int.natAbs_mul]
      have h3 : (65536 : Int).natAbs = 65536 := rfl
      rw [h3]
      have h4 : (2 : Nat) ^ 63 = 9223372036854775808 := by decide
      omega
    exact (mxShift_clamp _ d (by omega) hx).symm

/-- 出口左移最多 10 位(RTL 的左移量是 4 位)。 -/
theorem mxDrop_lsh_le (nb e2 : Int) (hnb : 1 ≤ nb) : -mxDrop nb e2 ≤ 10 := by
  unfold mxDrop
  split <;> omega

/-- 出口右移按 48 位算:|acc| < 2^47 时,右移 48 位以上都舍成 0。 -/
theorem mx_tofp_clamp (m r : Nat) (hm : m < 2 ^ 47) (hr : 48 ≤ r) : mxRne m r = mxRne m 48 := by
  have h47 : (2 : Nat) ^ 47 ≤ 2 ^ (r - 1) := Nat.pow_le_pow_right (by decide) (by omega)
  rw [mxRne_small _ r (by omega) (by omega), mxRne_small _ 48 (by decide) (by simpa using hm)]

/-! ## 7. 整个算子 -/

/-- 把一个表按 32 个一块切开(最后不足 32 的也算一块;算子要求 K 是 64 的倍数,不会有)。 -/
def mxChunks : Nat → List α → List (List α)
  | 0, _ => []
  | _, [] => []
  | fuel + 1, l => l.take 32 :: mxChunks fuel (l.drop 32)

/-- 一个 token 的激活(K 个 FP16)量化:每块给出(缩放字节 SA,32 个 int8)。 -/
def mxActQuant (xs : List Nat) : List (Nat × List Int) :=
  (mxChunks xs.length xs).map (fun blk => let M := mxBlkM blk; (mxSA M, blk.map (mxQa M)))

/-- 一行的输出。aq = mxActQuant 的结果;codes = 这一行 K 个权重码;scales = 这一行各块的缩放字节 SW。 -/
def mxRowOut (int8 : Bool) (aq : List (Nat × List Int)) (codes : List Nat) (scales : List Nat) : Nat :=
  let wblks := (mxChunks codes.length codes).map (fun blk => blk.map (mxQw int8))
  let ps := List.zipWith (fun w a => mxDot w a.2) wblks aq
  let ts := List.zipWith (fun a sw => a.1 + sw) aq scales
  let tmax := mxTmax ts
  mxToFp16 (mxAcc tmax ps ts) ((tmax : Int) - 276 - (if int8 then 6 else 1))

end Aivado
