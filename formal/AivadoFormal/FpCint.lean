/-
FpCint.lean —— 浮点库第六个子库 FPCINT_mac(src/operator/common/fp/FPCINT_mac):
    out = scale × Σ a[k] × b[k]        a:FP16,b:4 位补码整数,scale:FP16(隐含位恒取 1),out:FP20
INT8 之前的定点卷积(ops/conv/core/conv_core_col_pair.v)用它,那里 scale 接常数 1.0。

和另外五个子库(FpSum.lean 的骨架)不一样的地方:
  · 全程补码:{隐含位, 尾数} 先按符号取负,再和整数做有符号乘法(16 位);
  · 对阶是算术右移(向 −∞ 取整),移位量 ≥ 21 时直接给 0;
  · 求和之后先规格化,再乘 scale 的 11 位尾数,乘积最高位为 1 时指数再加 1 —— 两步规格化。
这里把它写成模型(fimRun / fimHw),证明:
  · fimSum_bound —— 加法树不溢出,而且和的绝对值 < 2^(19+L),比位宽还少两位;
  · fimZc_ne_zero —— 所以前导零个数至少是 2:RTL 里 $signed({1'b1, -zero_cnt}) 那个写法只在 zero_cnt = 0 时出错,而它到不了 0;
  · fim_align_err —— 对阶的总误差 ≤ 路数 × (2^X − 1);
  · fimPack_eq —— 「规格化 → 乘 scale → 再规格化一位」与「先乘 scale 再一次规格化」(FpSum.lean 的 Sk.pack)逐位相同,
                  指数公式里的常数是对的;
  · fim_error —— 端到端误差界。
-/
import AivadoFormal.FpConv

namespace Aivado

/-! ## 一路:FP16 × INT4 -/

/-- 4 位补码整数。 -/
def toS4 (b : Nat) : Int := if b % 16 < 8 then ((b % 16 : Nat) : Int) else ((b % 16 : Nat) : Int) - 16

theorem toS4_abs (b : Nat) : (toS4 b).natAbs ≤ 8 := by unfold toS4; split <;> omega

/-- 一路:c = ±{隐含位, 尾数} × b(补码,16 位装得下),ex = a 的指数。 -/
structure FimLane where
  c : Int
  ex : Nat

/-- vld = 0 的那一拍,寄存进去的全是 0(连指数也是 0,不是 1)。 -/
def fimLane (vld : Bool) (a b : Nat) : FimLane :=
  if vld then ⟨sgn (fp16Neg a) (fp16Man a) * toS4 b, fp16Exp a⟩ else ⟨0, 0⟩

def fimLanes (vld : Bool) (a b : Nat → Nat) : Nat → FimLane := fun i => fimLane vld (a i) (b i)

/-- 乘积的绝对值 ≤ 2047 × 8 = 16376。 -/
theorem fimLane_c_abs (vld : Bool) (a b : Nat) : (fimLane vld a b).c.natAbs ≤ 16376 := by
  cases vld
  · simp [fimLane]
  · have h1 : (sgn (fp16Neg a) (fp16Man a)).natAbs = fp16Man a := by
      cases fp16Neg a <;> simp only [sgn, ↓reduceIte, Bool.false_eq_true] <;> omega
    have := fp16Man_lt a
    have h3 := toS4_abs b
    simp only [fimLane, ↓reduceIte, Int.natAbs_mul, h1]
    have := Nat.mul_le_mul (by omega : fp16Man a ≤ 2047) h3
    omega

theorem fimLane_ex_le (vld : Bool) (a b : Nat) : (fimLane vld a b).ex ≤ 31 := by
  have := fp16Exp_range a
  cases vld <;> simp only [fimLane, ↓reduceIte, Bool.false_eq_true] <;> omega

/-! ## 对阶和求和 -/

/-- common_fp_fim_alignment:乘积右侧补 5 个保护位(21 位补码),算术右移 sh 位;sh ≥ 21 时结果取 0。
    Lean 里整数除以正数是向下取整,和算术右移一致。 -/
def fimAl (c : Int) (sh : Nat) : Int := if 21 ≤ sh then 0 else c * 32 / ((2 ^ sh : Nat) : Int)

def fimExs (ls : Nat → FimLane) : Nat → Nat := fun i => (ls i).ex

/-- 加法树的输出,右移量取自比较树 c。 -/
def fimSumWith (n : Nat) (ls : Nat → FimLane) (c : CmpOut) : Int :=
  sumTo n (fun i => fimAl (ls i).c (c.sh i))

def fimIdeal (n : Nat) (ls : Nat → FimLane) : CmpOut :=
  ⟨maxTo n (fimExs ls), fun i => maxTo n (fimExs ls) - (ls i).ex⟩

def fimSum (n : Nat) (ls : Nat → FimLane) : Int := fimSumWith n ls (fimIdeal n ls)

/-- 不丢任何位的精确和:Σ c·2^ex。 -/
def fimExact (n : Nat) (ls : Nat → FimLane) : Int :=
  sumTo n (fun i => (ls i).c * ((2 ^ (ls i).ex : Nat) : Int))

/-- 整数向下取整的除法不会把绝对值变大。 -/
theorem ediv_abs_le {x : Int} {d B : Nat} (hd : 0 < d) (h1 : -(B : Int) ≤ x) (h2 : x ≤ B) :
    -(B : Int) ≤ x / (d : Int) ∧ x / (d : Int) ≤ B := by
  have hd' : (0 : Int) < d := by omega
  have hdm := Int.mul_ediv_add_emod x d
  have hm0 := Int.emod_nonneg x (by omega : (d : Int) ≠ 0)
  have hm1 := Int.emod_lt_of_pos x hd'
  generalize x / (d : Int) = q at *
  generalize x % (d : Int) = r at *
  by_cases hq : 0 ≤ q
  · have h := Int.mul_nonneg (by omega : (0 : Int) ≤ (d : Int) - 1) hq
    have e : ((d : Int) - 1) * q = d * q - q := by grind
    omega
  · have h := Int.mul_nonneg (by omega : (0 : Int) ≤ (d : Int) - 1) (by omega : (0 : Int) ≤ -(q + 1))
    have e : ((d : Int) - 1) * (-(q + 1)) = -(d * q) - d + q + 1 := by grind
    omega

theorem fimAl_abs {c : Int} (sh : Nat) (hc : c.natAbs ≤ 16376) :
    -524032 ≤ fimAl c sh ∧ fimAl c sh ≤ 524032 := by
  unfold fimAl; split
  · omega
  · have := ediv_abs_le (x := c * 32) (d := 2 ^ sh) (B := 524032) (Nat.two_pow_pos sh) (by omega) (by omega)
    omega

/-- ★加法树不溢出:任意 n ≤ 2^L 路的和,绝对值 < 2^(19+L)。
    树的输出是 21+L 位补码,所以除了符号位还空着一位;取绝对值之后前导零至少 2 个。 -/
theorem fimSum_bound (n L : Nat) (ls : Nat → FimLane) (c : CmpOut)
    (hc : ∀ i, i < n → (ls i).c.natAbs ≤ 16376) (hn : n ≤ 2 ^ L) :
    (fimSumWith n ls c).natAbs < 2 ^ (19 + L) := by
  have hhi := sumTo_le n (fun i => fimAl (ls i).c (c.sh i)) 524032 (fun i hi => (fimAl_abs _ (hc i hi)).2)
  have hlo := sumTo_ge n (fun i => fimAl (ls i).c (c.sh i)) (-524032) (fun i hi => (fimAl_abs _ (hc i hi)).1)
  have e : 2 ^ (19 + L) = 524288 * 2 ^ L := two_pow_eq (a := 19) (b := L) rfl
  have := Nat.two_pow_pos L
  unfold fimSumWith
  rw [e]
  generalize 2 ^ L = T at *
  omega

/-- 一路对阶:右移后的值放回原来的刻度,与原值之差的绝对值不到 2^X。
    右移量 < 21 时是向下取整(差在 0 到 2^X − 2^ex 之间);右移量 ≥ 21 时整路被丢掉,它本身就不到 2^(X−2)。 -/
theorem fim_lane_err {c : Int} {e X : Nat} (he : e ≤ X) (hc : c.natAbs ≤ 16376) :
    -((2 ^ X - 1 : Nat) : Int) ≤
        c * 32 * ((2 ^ e : Nat) : Int) - fimAl c (X - e) * ((2 ^ X : Nat) : Int) ∧
      c * 32 * ((2 ^ e : Nat) : Int) - fimAl c (X - e) * ((2 ^ X : Nat) : Int) ≤ ((2 ^ X - 1 : Nat) : Int) := by
  have hX : 2 ^ X = 2 ^ (X - e) * 2 ^ e := two_pow_eq (by omega)
  have hp := Nat.two_pow_pos e
  have hdp := Nat.two_pow_pos (X - e)
  unfold fimAl
  by_cases hs : 21 ≤ X - e
  · simp only [hs, ↓reduceIte, Int.zero_mul, Int.sub_zero]
    have h21 : 2 ^ 21 ≤ 2 ^ (X - e) := Nat.pow_le_pow_right (by omega) hs
    rw [hX]
    generalize 2 ^ (X - e) = d at *
    generalize 2 ^ e = p at *
    have l1 : 2097152 * p ≤ d * p := Nat.mul_le_mul_right p (by omega)
    have u1 : c * 32 * (p : Int) ≤ 524032 * (p : Int) :=
      Int.mul_le_mul_of_nonneg_right (by omega) (by omega)
    have u2 : -524032 * (p : Int) ≤ c * 32 * (p : Int) :=
      Int.mul_le_mul_of_nonneg_right (by omega) (by omega)
    generalize c * 32 * (p : Int) = z at *
    omega
  · simp only [hs, ↓reduceIte]
    have hdm := Int.mul_ediv_add_emod (c * 32) ((2 ^ (X - e) : Nat) : Int)
    have hm0 := Int.emod_nonneg (c * 32) (by omega : ((2 ^ (X - e) : Nat) : Int) ≠ 0)
    have hm1 := Int.emod_lt_of_pos (c * 32) (by omega : (0 : Int) < ((2 ^ (X - e) : Nat) : Int))
    rw [hX]
    generalize 2 ^ (X - e) = d at *
    generalize 2 ^ e = p at *
    generalize c * 32 / (d : Int) = q at *
    generalize c * 32 % (d : Int) = r at *
    have e1 : c * 32 * (p : Int) - q * ((d * p : Nat) : Int) = r * (p : Int) := by
      rw [← hdm, Int.natCast_mul]; grind
    have r0 : 0 ≤ r * (p : Int) := Int.mul_nonneg hm0 (by omega)
    have r1 : r * (p : Int) ≤ ((d : Int) - 1) * (p : Int) :=
      Int.mul_le_mul_of_nonneg_right (by omega) (by omega)
    have e2 : ((d : Int) - 1) * (p : Int) = ((d * p : Nat) : Int) - p := by
      rw [Int.natCast_mul]; grind
    generalize r * (p : Int) = z at *
    omega

/-- ★对阶的总误差:|32 · 精确和 − 2^X · 加法树的和| ≤ 路数 × (2^X − 1)。X 是最大指数,32 是 5 个保护位。 -/
theorem fim_align_err (n : Nat) (ls : Nat → FimLane) (hc : ∀ i, i < n → (ls i).c.natAbs ≤ 16376) :
    -((n * (2 ^ maxTo n (fimExs ls) - 1) : Nat) : Int) ≤
        32 * fimExact n ls - ((2 ^ maxTo n (fimExs ls) : Nat) : Int) * fimSum n ls ∧
      32 * fimExact n ls - ((2 ^ maxTo n (fimExs ls) : Nat) : Int) * fimSum n ls ≤
        ((n * (2 ^ maxTo n (fimExs ls) - 1) : Nat) : Int) := by
  have hle : ∀ i, i < n → (ls i).ex ≤ maxTo n (fimExs ls) := fun i hi => le_maxTo (e := fimExs ls) hi
  have key : 32 * fimExact n ls - ((2 ^ maxTo n (fimExs ls) : Nat) : Int) * fimSum n ls =
      sumTo n (fun i => (ls i).c * 32 * ((2 ^ (ls i).ex : Nat) : Int) -
        fimAl (ls i).c (maxTo n (fimExs ls) - (ls i).ex) * ((2 ^ maxTo n (fimExs ls) : Nat) : Int)) := by
    simp only [fimExact, fimSum, fimSumWith, fimIdeal, sumTo_mul_left, sumTo_sub]
    apply sumTo_congr
    intro i _
    grind
  rw [key]
  generalize maxTo n (fimExs ls) = X at *
  constructor
  · have := sumTo_ge n _ (-((2 ^ X - 1 : Nat) : Int)) (fun i hi => (fim_lane_err (hle i hi) (hc i hi)).1)
    rw [Int.mul_neg] at this
    rw [Int.natCast_mul]; exact this
  · have := sumTo_le n _ ((2 ^ X - 1 : Nat) : Int) (fun i hi => (fim_lane_err (hle i hi) (hc i hi)).2)
    rw [Int.natCast_mul]; exact this

/-! ## 规格化、乘 scale、打包(common_fp_fim_pip3_processing) -/

/-- 前导零个数(common_fp_lza,位宽 21+L;全 0 时给 位宽−1)。 -/
def fimZc (L a : Nat) : Nat := 21 + L - 1 - msbIdx (21 + L) a

/-- scale 的 11 位尾数 × 左移规格化后的和。 -/
def fimP (L a sf : Nat) : Nat := sf * (a * 2 ^ fimZc L a % 2 ^ (21 + L))

/-- 乘积的最高位(bit 31+L)。 -/
def fimC (L a sf : Nat) : Bool := decide (fimP L a sf / 2 ^ (21 + L + 10) % 2 = 1)

/-- 结果指数:exp_max + $signed({1'b1, -zero_cnt}) + 1 + INT_DW + LOG2_TIN + scale_e + 1,乘积最高位为 1 时再 +1。
    那个拼接在 zero_cnt = 0 时得到的是 −32(zero_cnt 是 5 位),不是 0;照 RTL 写。8 位有符号装得下(−23..73),这里用整数。 -/
def fimE (L X a ws : Nat) : Int :=
  (X : Int) + (if fimZc L a = 0 then -32 else -(fimZc L a : Int)) + 1 + 4 + L +
    ((ws / 1024 % 32 : Nat) : Int) + 1 + (if fimC L a (1024 + ws % 1024) then 1 else 0)

/-- 结果尾数:乘积最高位下面的 13 位(最高位为 0 时再往下错一位)。 -/
def fimM (L a sf : Nat) : Nat :=
  if fimC L a sf then fimP L a sf / 2 ^ (21 + L - 3) % 8192 else fimP L a sf / 2 ^ (21 + L - 4) % 8192

/-- common_fp_fim_pip3_processing:X = 最大指数,S = 加法树的和,ws = scale 的位型。
    和为 0 或 scale 的指数域为 0 → 输出全 0;两个标志只按指数算。 -/
def fimPack (L X : Nat) (S : Int) (ws : Nat) : FpOut :=
  let a := S.natAbs
  let e := fimE L X a ws
  let unf := decide (e ≤ 0)
  let ovf := decide (63 ≤ e)
  let s := if (S < 0 ↔ ws / 32768 % 2 = 1) then 0 else 524288
  let r := if unf then s else if ovf then s + 62 * 8192 + 8191
           else s + e.toNat % 64 * 8192 + fimM L a (1024 + ws % 1024)
  ⟨if a = 0 ∨ ws / 1024 % 32 = 0 then 0 else r, ovf, unf⟩

theorem msbIdx_zero (w : Nat) : msbIdx w 0 = 0 := by
  induction w with
  | zero => rfl
  | succ w ih => simp [msbIdx, ih]

/-- a·2^zc / 2^sh 取低 13 位 = a 的最高 14 位去掉最前面的 1(sh + 13 = 最高位位置 + zc)。 -/
theorem top14_shift {a zc j sh : Nat} (j1 : 2 ^ j ≤ a) (j2 : a < 2 ^ (j + 1)) (hsh : sh + 13 = j + zc) :
    a * 2 ^ zc / 2 ^ sh % 8192 = top14 j a - 8192 := by
  obtain ⟨t1, t2⟩ := top14_range j1 j2
  have hq : a * 2 ^ zc / 2 ^ sh = top14 j a := by
    unfold top14
    by_cases h : 13 ≤ j
    · have e : 2 ^ sh = 2 ^ (j - 13) * 2 ^ zc := two_pow_eq (by omega)
      rw [e, Nat.mul_div_mul_right _ _ (Nat.two_pow_pos zc)]
      simp only [h, ↓reduceIte]
    · have e : 2 ^ zc = 2 ^ (13 - j) * 2 ^ sh := two_pow_eq (by omega)
      rw [e, ← Nat.mul_assoc, Nat.mul_div_cancel _ (Nat.two_pow_pos sh)]
      simp only [h, ↓reduceIte]
  rw [hq]; omega

/-- ★两步规格化合起来看(和不为 0、|和| < 2^(19+L)、scale 的尾数 sf 在 1024..2047)。记 j = (|和|·sf) 的最高位位置:
      · 前导零个数 ≥ 2;
      · j + 前导零个数 = 30 + L + (乘积最高位);
      · 取出来的尾数 = (|和|·sf) 的最高 14 位去掉最前面的 1。 -/
theorem fim_norm {L a sf : Nat} (h0 : a ≠ 0) (ha : a < 2 ^ (19 + L)) (hs1 : 1024 ≤ sf) (hs2 : sf < 2048) :
    2 ≤ fimZc L a ∧ 10 ≤ msbIdx (32 + L) (a * sf) ∧
    msbIdx (32 + L) (a * sf) + fimZc L a = 30 + L + (if fimC L a sf then 1 else 0) ∧
    fimM L a sf = top14 (msbIdx (32 + L) (a * sf)) (a * sf) - 8192 := by
  have e21 : 2 ^ (21 + L) = 4 * 2 ^ (19 + L) := two_pow_eq (a := 2) (b := 19 + L) (by omega)
  have haW : a < 2 ^ (21 + L) := by omega
  obtain ⟨hi, n1, n2⟩ := norm_top h0 haW
  obtain ⟨m1, -⟩ := msbIdx_spec h0 haW
  have hi2 : msbIdx (21 + L) a < 19 + L := pow_lt_imp m1 ha
  have hzc : fimZc L a = 21 + L - 1 - msbIdx (21 + L) a := rfl
  have hz2 : 2 ≤ fimZc L a := by omega
  rw [← hzc] at n1 n2
  have e20 : 21 + L - 1 = 20 + L := by omega
  rw [e20] at n1
  have hP : fimP L a sf = a * sf * 2 ^ fimZc L a := by
    unfold fimP; rw [Nat.mod_eq_of_lt n2]; grind
  have e30 : 2 ^ (30 + L) = 1024 * 2 ^ (20 + L) := two_pow_eq (a := 10) (b := 20 + L) (by omega)
  have e32 : 2 ^ (32 + L) = 2048 * 2 ^ (21 + L) := two_pow_eq (a := 11) (b := 21 + L) (by omega)
  have e31 : 2 ^ (31 + L) = 2 * 2 ^ (30 + L) := two_pow_eq (a := 1) (b := 30 + L) (by omega)
  have e32' : 2 ^ (32 + L) = 2 * 2 ^ (31 + L) := two_pow_eq (a := 1) (b := 31 + L) (by omega)
  have pl : 2 ^ (30 + L) ≤ fimP L a sf := by
    unfold fimP; rw [Nat.mod_eq_of_lt n2, e30]; exact Nat.mul_le_mul hs1 n1
  have pu : fimP L a sf < 2 ^ (32 + L) := by
    unfold fimP; rw [Nat.mod_eq_of_lt n2, e32]; exact Nat.mul_lt_mul'' hs2 n2
  have ha' : a * sf ≠ 0 := Nat.mul_ne_zero h0 (by omega)
  have ha'lt : a * sf < 2 ^ (32 + L) := by
    have := Nat.le_mul_of_pos_right (a * sf) (Nat.two_pow_pos (fimZc L a))
    rw [← hP] at this; omega
  obtain ⟨j1, j2⟩ := msbIdx_spec ha' ha'lt
  generalize msbIdx (32 + L) (a * sf) = j at *
  have j10 : 10 ≤ j := by
    have h1024 : 2 ^ 10 ≤ a * sf := by
      have := Nat.mul_le_mul (Nat.pos_of_ne_zero h0) hs1
      omega
    have := pow_lt_imp h1024 j2
    omega
  have q1 : 2 ^ (j + fimZc L a) ≤ fimP L a sf := by
    rw [hP, Nat.pow_add]; exact Nat.mul_le_mul_right _ j1
  have q2 : fimP L a sf < 2 ^ (j + 1 + fimZc L a) := by
    rw [hP, Nat.pow_add]; exact (Nat.mul_lt_mul_right (Nat.two_pow_pos _)).mpr j2
  have hcb : fimC L a sf = decide (2 ^ (31 + L) ≤ fimP L a sf) := by
    unfold fimC
    rw [show 21 + L + 10 = 31 + L from by omega]
    have hq : fimP L a sf / 2 ^ (31 + L) < 2 := (Nat.div_lt_iff_lt_mul (Nat.two_pow_pos _)).mpr (by omega)
    have hle : 1 ≤ fimP L a sf / 2 ^ (31 + L) ↔ 1 * 2 ^ (31 + L) ≤ fimP L a sf :=
      Nat.le_div_iff_mul_le (Nat.two_pow_pos _)
    apply decide_eq_decide.mpr
    generalize fimP L a sf / 2 ^ (31 + L) = x at *
    constructor
    · intro h
      have := hle.mp (by omega)
      omega
    · intro h
      have := hle.mpr (by omega)
      omega
  by_cases hc : 2 ^ (31 + L) ≤ fimP L a sf
  · have hcT : fimC L a sf = true := by rw [hcb]; exact decide_eq_true hc
    have s1 := pow_lt_imp hc q2
    have s2 := pow_lt_imp q1 pu
    refine ⟨hz2, j10, by rw [hcT]; simp only [↓reduceIte]; omega, ?_⟩
    unfold fimM
    rw [hcT]
    simp only [↓reduceIte]
    rw [hP]
    exact top14_shift j1 j2 (by omega)
  · have hcF : fimC L a sf = false := by rw [hcb]; exact decide_eq_false hc
    have s1 := pow_lt_imp pl q2
    have s2 := pow_lt_imp q1 (by omega : fimP L a sf < 2 ^ (31 + L))
    refine ⟨hz2, j10, by rw [hcF]; simp only [Bool.false_eq_true, ↓reduceIte]; omega, ?_⟩
    unfold fimM
    rw [hcF]
    simp only [Bool.false_eq_true, ↓reduceIte]
    rw [hP]
    exact top14_shift j1 j2 (by omega)

/-- ★前导零个数到不了 0(和为 0 时是 20+L,否则 ≥ 2):`$signed({1'b1, -zero_cnt})` 的那个角落走不到。 -/
theorem fimZc_ne_zero {L a : Nat} (ha : a < 2 ^ (19 + L)) : fimZc L a ≠ 0 := by
  by_cases h0 : a = 0
  · subst h0; simp only [fimZc, msbIdx_zero]; omega
  · have := (fim_norm (sf := 1024) h0 ha (by omega) (by omega)).1
    omega

/-- 结果指数的真值:最大指数 + scale 的指数域 + (|和|·sf 的最高位位置) − 24。 -/
theorem fimE_eq {L X a ws : Nat} (h0 : a ≠ 0) (ha : a < 2 ^ (19 + L)) :
    fimE L X a ws = (X : Int) + ((ws / 1024 % 32 : Nat) : Int) +
      ((msbIdx (32 + L) (a * (1024 + ws % 1024)) : Nat) : Int) - 24 := by
  obtain ⟨z2, -, hjz, -⟩ := fim_norm (L := L) (sf := 1024 + ws % 1024) h0 ha (by omega) (by omega)
  unfold fimE
  have hz : ¬ (fimZc L a = 0) := by omega
  simp only [hz, ↓reduceIte]
  cases hc : fimC L a (1024 + ws % 1024) <;>
    simp only [hc, ↓reduceIte, Bool.false_eq_true] at hjz ⊢ <;> omega

/-- 「先乘 scale 再一次规格化」用的骨架常数:乘积 |和|·sf 至多 31+L 位,结果指数 = 最高位位置 + (X + scale 指数) − 24。 -/
def skFIM (L : Nat) : Sk := ⟨26, 5, L, 24, 7 + L, true⟩

/-- S·(±sf) < 0 ⇔ S 的符号和 scale 的符号不同。 -/
theorem mul_sgn_neg {S : Int} {sf : Nat} (hs : 0 < sf) (h0 : S ≠ 0) (p : Prop) [Decidable p] :
    (S * sgn (decide p) sf < 0) ↔ ¬ (S < 0 ↔ p) := by
  have hp : (0 : Int) < sf := by omega
  by_cases hpp : p
  · rw [decide_eq_true hpp]
    simp only [sgn, ↓reduceIte]
    by_cases hS : S < 0
    · have := Int.mul_pos_of_neg_of_neg hS (by omega : -(sf : Int) < 0)
      constructor
      · intro h; omega
      · intro h; exact absurd ⟨fun _ => hpp, fun _ => hS⟩ h
    · have := Int.mul_neg_of_pos_of_neg (by omega : 0 < S) (by omega : -(sf : Int) < 0)
      constructor
      · intro _ h; exact hS (h.mpr hpp)
      · intro _; exact this
  · rw [decide_eq_false hpp]
    simp only [sgn, Bool.false_eq_true, ↓reduceIte]
    by_cases hS : S < 0
    · have := Int.mul_neg_of_neg_of_pos hS hp
      constructor
      · intro _ h; exact hpp (h.mp hS)
      · intro _; exact this
    · have := Int.mul_pos (by omega : 0 < S) hp
      constructor
      · intro h; omega
      · intro h; exact absurd ⟨fun h' => absurd h' hS, fun h' => absurd h' hpp⟩ h

/-- 乘上 scale 的带符号尾数之后的那个数:绝对值 = |S|·sf,不为 0,装得进 31+L 位。 -/
theorem fim_scaled {L : Nat} {S : Int} {ws : Nat} (h0 : S ≠ 0) (hS : S.natAbs < 2 ^ (19 + L)) :
    (S * sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024)).natAbs = S.natAbs * (1024 + ws % 1024) ∧
    S * sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024) ≠ 0 ∧
    S.natAbs * (1024 + ws % 1024) < 2 ^ (26 + 5 + L) := by
  have hsf : (sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024)).natAbs = 1024 + ws % 1024 := by
    cases decide (ws / 32768 % 2 = 1) <;> simp only [sgn, ↓reduceIte, Bool.false_eq_true] <;> omega
  have hna : (S * sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024)).natAbs =
      S.natAbs * (1024 + ws % 1024) := by rw [Int.natAbs_mul, hsf]
  have hprod0 : S.natAbs * (1024 + ws % 1024) ≠ 0 := Nat.mul_ne_zero (by omega) (by omega)
  have hlt : S.natAbs * (1024 + ws % 1024) < 2 ^ (26 + 5 + L) := by
    have e : 2 ^ (26 + 5 + L) = 2 ^ (19 + L) * 4096 := two_pow_eq (a := 19 + L) (b := 12) (by omega)
    rw [e]; exact Nat.mul_lt_mul'' hS (by omega)
  refine ⟨hna, ?_, hlt⟩
  intro h
  rw [h] at hna
  exact hprod0 hna.symm

/-- ★「规格化 → 乘 scale 的尾数 → 再规格化一位」= 「先乘再一次规格化」:
    common_fp_fim_pip3_processing 的输出和两个标志,等于把 S·(±sf) 交给 FpSum.lean 的打包函数、最大指数取 X + scale 的指数域。
    所以 RTL 指数公式里的 +1 + INT_DW + LOG2_TIN + 1 这几个常数是对的。前提:和不为 0、scale 的指数域不为 0。 -/
theorem fimPack_eq {L X : Nat} {S : Int} {ws : Nat} (hL : L ≤ 6) (hX : X ≤ 31) (h0 : S ≠ 0)
    (hS : S.natAbs < 2 ^ (19 + L)) (hse : ws / 1024 % 32 ≠ 0) :
    fimPack L X S ws =
      (skFIM L).pack (X + ws / 1024 % 32) (S * sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024)) := by
  have ha0 : S.natAbs ≠ 0 := by omega
  obtain ⟨-, -, -, hM⟩ := fim_norm (L := L) (sf := 1024 + ws % 1024) ha0 hS (by omega) (by omega)
  have hE := fimE_eq (X := X) (ws := ws) ha0 hS
  obtain ⟨hna, hS'0, hlt⟩ := fim_scaled (ws := ws) h0 hS
  have hsg := mul_sgn_neg (S := S) (sf := 1024 + ws % 1024) (by omega) h0 (ws / 32768 % 2 = 1)
  have hOW : (skFIM L).OW = 32 + L := by simp only [Sk.OW, skFIM] <;> omega
  have hD : (skFIM L).D = 24 := rfl
  obtain ⟨p1, p2, p3⟩ := (skFIM L).pack_cases (X := X + ws / 1024 % 32)
    (S := S * sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024))
    (by simp only [skFIM] <;> omega) (by simp only [skFIM] <;> omega) (by simp only [skFIM] <;> omega)
    (by simp only [skFIM] <;> omega) hS'0 (by rw [hna]; exact hlt)
  rw [hOW, hna, hD] at p1 p2 p3
  have hor : ¬ (S.natAbs = 0 ∨ ws / 1024 % 32 = 0) := by omega
  have hsb : (if S * sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024) < 0 then 524288 else 0) =
      (if (S < 0 ↔ ws / 32768 % 2 = 1) then 0 else 524288) := by
    by_cases h : (S < 0 ↔ ws / 32768 % 2 = 1)
    · have hn : ¬ (S * sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024) < 0) :=
        fun hh => (hsg.mp hh) h
      simp only [h, hn, ↓reduceIte]
    · have hn : S * sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024) < 0 := hsg.mpr h
      simp only [h, hn, ↓reduceIte]
  simp only [fimPack, hE, hM, hor, ↓reduceIte]
  generalize msbIdx (32 + L) (S.natAbs * (1024 + ws % 1024)) = j at *
  generalize top14 j (S.natAbs * (1024 + ws % 1024)) = t at *
  generalize ws / 1024 % 32 = se at *
  by_cases c1 : X + se + j ≤ 24
  · rw [p1 c1, hsb]
    have e1 : (X : Int) + (se : Int) + (j : Int) - 24 ≤ 0 := by omega
    have e2 : ¬ ((63 : Int) ≤ (X : Int) + (se : Int) + (j : Int) - 24) := by omega
    simp only [e1, e2, decide_true, decide_false, ↓reduceIte]
  · by_cases c2 : X + se + j < 24 + 63
    · rw [p2 (by omega) c2, hsb]
      have e1 : ¬ ((X : Int) + (se : Int) + (j : Int) - 24 ≤ 0) := by omega
      have e2 : ¬ ((63 : Int) ≤ (X : Int) + (se : Int) + (j : Int) - 24) := by omega
      have e3 : ((X : Int) + (se : Int) + (j : Int) - 24).toNat % 64 = X + se + j - 24 := by omega
      simp only [e1, e2, e3, decide_false, Bool.false_eq_true, ↓reduceIte]
    · rw [p3 (by omega), hsb]
      have e1 : ¬ ((X : Int) + (se : Int) + (j : Int) - 24 ≤ 0) := by omega
      have e2 : (63 : Int) ≤ (X : Int) + (se : Int) + (j : Int) - 24 := by omega
      simp only [e1, e2, decide_true, decide_false, Bool.false_eq_true, ↓reduceIte]

/-! ## 比较树(FIM_exp_compare_*,带寄存器的那一套) -/

/-- `common_fp_fim_exp_compare_8in`:两个 4 路单元,再用一个 4 路单元合并(输入喂的是 m0, m1, m0, m1,只取前两个差)。 -/
def fimCmp8 (P : Nat) (e : Nat → Nat) : CmpOut :=
  let g0 := cmpN4 P e
  let g1 := cmpN4 P (fun i => e (4 + i))
  let r := cmp4 P g0.mx g1.mx g0.mx g1.mx
  ⟨r.1, fun i => if i < 4 then (g0.sh i + r.2.1) % P else (g1.sh (i - 4) + r.2.2.1) % P⟩

theorem fimCmp8_ok {P : Nat} {e : Nat → Nat} (hP : 0 < P) (h : ∀ i, i < 8 → e i < P) :
    (fimCmp8 P e).Ok 8 e := by
  obtain ⟨am, as⟩ := cmpN4_ok (P := P) (e := e) (fun i hi => h i (by omega))
  obtain ⟨bm, bs⟩ := cmpN4_ok (P := P) (e := fun i => e (4 + i)) (fun i hi => h (4 + i) (by omega))
  have la : maxTo 4 e < P := maxTo_lt hP (fun i hi => h i (by omega))
  have lb : maxTo 4 (fun i => e (4 + i)) < P := maxTo_lt hP (fun i hi => h (4 + i) (by omega))
  have sp : maxTo 8 e = max (maxTo 4 e) (maxTo 4 (fun i => e (4 + i))) := maxTo_split 4 4 e
  refine ⟨?_, ?_⟩
  · simp only [fimCmp8, am, bm, cmp4_spec la lb la lb, sp]; omega
  · intro i hi
    simp only [fimCmp8, am, bm, cmp4_spec la lb la lb, sp]
    by_cases hin : i < 4
    · have := le_maxTo (e := e) hin
      simp only [hin, ↓reduceIte, as i hin]
      rw [Nat.mod_eq_of_lt (by omega)]; omega
    · have h2 : i - 4 < 4 := by omega
      have := le_maxTo (e := fun i => e (4 + i)) h2
      have ei : e (4 + (i - 4)) = e i := by congr 1; omega
      rw [ei] at this
      simp only [hin, ↓reduceIte, bs (i - 4) h2, ei]
      rw [Nat.mod_eq_of_lt (by omega)]; omega

/-- 按路数选:8 → fimCmp8;16 → 与共用的 16 路同一结构;32 → 两个 16 路 + 2 路单元;64 → 两个 32 路 + 2 路单元。 -/
def fimCmp (n P : Nat) (e : Nat → Nat) : CmpOut :=
  if n = 8 then fimCmp8 P e else if n = 16 then cmpN16 P e else if n = 32 then cmpN32 P e
  else join2 P 32 (cmpN32 P e) (cmpN32 P (fun i => e (32 + i)))

/-- FPCINT_mac 支持的路数(RTL 里还有 128 / 256 两档,头文件给不出来,这里不管)。 -/
def FimCount (n : Nat) : Prop := n = 8 ∨ n = 16 ∨ n = 32 ∨ n = 64

theorem fimCmp_ok {n P : Nat} {e : Nat → Nat} (hn : FimCount n) (hP : 0 < P) (h : ∀ i, i < n → e i < P) :
    (fimCmp n P e).Ok n e := by
  rcases hn with rfl | rfl | rfl | rfl
  · exact fimCmp8_ok hP h
  · exact cmpN16_ok hP h
  · exact cmpN32_ok hP h
  · exact join2_ok (n := 32) (m := 32) hP h (cmpN32_ok hP (fun i hi => h i (by omega)))
      (cmpN32_ok hP (fun i hi => h (32 + i) (by omega)))

/-! ## 整条通路 -/

/-- 模型:n 路(n ≤ 2^L),右移量用最大值和减法写。 -/
def fimRun (L n : Nat) (vld : Bool) (a b : Nat → Nat) (ws : Nat) : FpOut :=
  fimPack L (maxTo n (fimExs (fimLanes vld a b))) (fimSum n (fimLanes vld a b)) ws

/-- 同一个模型,右移量和最大指数取自 RTL 结构的比较树(5 位指数)。对拍用它。 -/
def fimHw (L n : Nat) (vld : Bool) (a b : Nat → Nat) (ws : Nat) : FpOut :=
  fimPack L (fimCmp n 32 (fimExs (fimLanes vld a b))).mx
    (fimSumWith n (fimLanes vld a b) (fimCmp n 32 (fimExs (fimLanes vld a b)))) ws

theorem fimHw_eq (L n : Nat) (vld : Bool) (a b : Nat → Nat) (ws : Nat) (hn : FimCount n) :
    fimHw L n vld a b ws = fimRun L n vld a b ws := by
  obtain ⟨hm, hs⟩ := fimCmp_ok (n := n) (P := 32) (e := fimExs (fimLanes vld a b)) hn (by omega)
    (fun i _ => by
      have := fimLane_ex_le vld (a i) (b i)
      show (fimLane vld (a i) (b i)).ex < 32
      omega)
  have e : fimSumWith n (fimLanes vld a b) (fimCmp n 32 (fimExs (fimLanes vld a b))) =
      fimSum n (fimLanes vld a b) := by
    unfold fimSum fimSumWith
    apply sumTo_congr
    intro i hi
    simp only [fimIdeal, hs i hi, fimExs]
  simp only [fimHw, fimRun, e, hm]

/-- vld = 0:输出 0。 -/
theorem fim_invalid (L n : Nat) (a b : Nat → Nat) (ws : Nat) : (fimRun L n false a b ws).out = 0 := by
  have e : fimSum n (fimLanes false a b) = 0 := by
    unfold fimSum fimSumWith
    rw [← sumTo_const_zero n]
    apply sumTo_congr
    intro i _
    simp [fimLanes, fimLane, fimAl]
  simp [fimRun, e, fimPack]

/-- 精确的 Σ a·b:a 按 FP16 读,b 按 4 位补码读。单位 2^-24。 -/
def dotI (n : Nat) (a b : Nat → Nat) : Int := sumTo n (fun i => fp16Val (a i) * toS4 (b i))

/-- scale 代表的数(隐含位恒取 1;指数域不为 0 时与 fp16Val 相同)。单位 2^-24。 -/
def scaleVal (ws : Nat) : Int :=
  sgn (decide (ws / 32768 % 2 = 1)) ((1024 + ws % 1024) * 2 ^ (ws / 1024 % 32 - 1))

theorem fim_exact (n : Nat) (a b : Nat → Nat) : fimExact n (fimLanes true a b) = 2 * dotI n a b := by
  unfold fimExact dotI
  rw [sumTo_mul_left]
  apply sumTo_congr
  intro i _
  obtain ⟨hx, -⟩ := fp16Exp_range (a i)
  have e : 2 ^ fp16Exp (a i) = 2 ^ (fp16Exp (a i) - 1) * 2 :=
    two_pow_eq (a := fp16Exp (a i) - 1) (b := 1) (by omega)
  simp only [fimLanes, fimLane, ↓reduceIte, fp16Val]
  rw [e, ← sgn_mul_right (fp16Neg (a i)) (fp16Man (a i)) (2 ^ (fp16Exp (a i) - 1)), Int.natCast_mul]
  generalize sgn (fp16Neg (a i)) (fp16Man (a i)) = u
  generalize ((2 ^ (fp16Exp (a i) - 1) : Nat) : Int) = p
  generalize toS4 (b i) = t
  have : ((2 : Nat) : Int) = 2 := rfl
  rw [this]
  grind

/-- 最大指数、加法树的和、(|和|·scale 尾数) 的最高位位置。 -/
abbrev fimX (n : Nat) (a b : Nat → Nat) : Nat := maxTo n (fimExs (fimLanes true a b))
abbrev fimS (n : Nat) (a b : Nat → Nat) : Int := fimSum n (fimLanes true a b)
abbrev fimJ (L n : Nat) (a b : Nat → Nat) (ws : Nat) : Nat :=
  msbIdx (32 + L) ((fimS n a b).natAbs * (1024 + ws % 1024))

/-- ★FPCINT_mac 的误差界(和不为 0、scale 的指数域不为 0、结果没有下溢也没有饱和)。两边都按 2^-55 为单位:
        | scale × Σ a·b − 输出 |  <  2^(X + se) · (路数 × sf + 2^(j−13))
    X = a 各路指数的最大值,se / sf = scale 的指数域 / 带隐含位的尾数,j = (|和|·sf) 的最高位位置。
    第一项:对阶丢的,每路不到 2^(X−30) × |scale|(X−30 = 最大的那一路 a 的最低位再往下 5 个保护位);
    第二项:输出自己的一个最低位(截断)。 -/
theorem fim_error (L n : Nat) (a b : Nat → Nat) (ws : Nat) (hn : n ≤ 2 ^ L) (hL : L ≤ 6)
    (hse : ws / 1024 % 32 ≠ 0) (h0 : fimS n a b ≠ 0)
    (h1 : 24 < fimX n a b + ws / 1024 % 32 + fimJ L n a b ws)
    (h2 : fimX n a b + ws / 1024 % 32 + fimJ L n a b ws < 87) :
    -((2 ^ (fimX n a b + ws / 1024 % 32) *
          (n * (1024 + ws % 1024) + 2 ^ (fimJ L n a b ws - 13)) : Nat) : Int) <
        128 * (dotI n a b * scaleVal ws) - 4096 * fp20Val (fimRun L n true a b ws).out ∧
      128 * (dotI n a b * scaleVal ws) - 4096 * fp20Val (fimRun L n true a b ws).out <
        ((2 ^ (fimX n a b + ws / 1024 % 32) *
          (n * (1024 + ws % 1024) + 2 ^ (fimJ L n a b ws - 13)) : Nat) : Int) := by
  have hc : ∀ i, i < n → (fimLanes true a b i).c.natAbs ≤ 16376 := fun i _ => fimLane_c_abs true (a i) (b i)
  have hSb : (fimS n a b).natAbs < 2 ^ (19 + L) :=
    fimSum_bound n L (fimLanes true a b) (fimIdeal n (fimLanes true a b)) hc hn
  have hXle : fimX n a b ≤ 31 := maxTo_le (fun i _ => fimLane_ex_le true (a i) (b i))
  have heq := fimPack_eq (X := fimX n a b) (ws := ws) hL hXle h0 hSb hse
  obtain ⟨hna, hS'0, hlt⟩ := fim_scaled (ws := ws) h0 hSb
  have hOW : (skFIM L).OW = 32 + L := by simp only [Sk.OW, skFIM] <;> omega
  have hv0 := (skFIM L).pack_mid_val (X := fimX n a b + ws / 1024 % 32)
    (S := fimS n a b * sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024))
    (by simp only [skFIM] <;> omega) (by simp only [skFIM] <;> omega) (by simp only [skFIM] <;> omega)
    (by simp only [skFIM] <;> omega) hS'0 (by rw [hna]; exact hlt)
    (by rw [hOW, hna]; exact h1) (by rw [hOW, hna]; exact h2)
  have eD : 2 ^ (skFIM L).D = 16777216 := rfl
  rw [← heq, hOW, hna, eD] at hv0
  have hv : fp20Val (fimPack L (fimX n a b) (fimS n a b) ws).out * ((16777216 : Nat) : Int) =
      sgn (decide (fimS n a b * sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024) < 0))
        (trunc14 (fimJ L n a b ws) ((fimS n a b).natAbs * (1024 + ws % 1024)) *
          2 ^ (fimX n a b + ws / 1024 % 32 + 12)) := hv0
  clear hv0
  have hrun : (fimRun L n true a b ws).out = (fimPack L (fimX n a b) (fimS n a b) ws).out := rfl
  rw [hrun]
  obtain ⟨a1, a2⟩ : (-((n * (2 ^ fimX n a b - 1) : Nat) : Int) ≤
        32 * fimExact n (fimLanes true a b) - ((2 ^ fimX n a b : Nat) : Int) * fimS n a b) ∧
      (32 * fimExact n (fimLanes true a b) - ((2 ^ fimX n a b : Nat) : Int) * fimS n a b ≤
        ((n * (2 ^ fimX n a b - 1) : Nat) : Int)) := fim_align_err n (fimLanes true a b) hc
  rw [fim_exact] at a1 a2
  have tl := trunc14_le (fimJ L n a b ws) ((fimS n a b).natAbs * (1024 + ws % 1024))
  have tu := lt_trunc14_add (fimJ L n a b ws) ((fimS n a b).natAbs * (1024 + ws % 1024))
  -- scale:2·scaleVal = (±sf)·2^se
  have hse1 : 1 ≤ ws / 1024 % 32 := by omega
  have hsv2 : 2 * scaleVal ws =
      sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024) * ((2 ^ (ws / 1024 % 32) : Nat) : Int) := by
    unfold scaleVal
    rw [sgn_mul_right, show (2 : Int) = ((2 : Nat) : Int) from rfl, sgn_mul]
    have e : 2 ^ (ws / 1024 % 32) = 2 ^ (ws / 1024 % 32 - 1) * 2 :=
      two_pow_eq (a := ws / 1024 % 32 - 1) (b := 1) (by omega)
    rw [e, Nat.mul_assoc]
  have hw : -((1024 + ws % 1024 : Nat) : Int) ≤ sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024) ∧
      sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024) ≤ ((1024 + ws % 1024 : Nat) : Int) :=
    sgn_abs_le _ (Nat.le_refl _)
  have hwabs : (sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024)).natAbs = 1024 + ws % 1024 := by
    cases decide (ws / 32768 % 2 = 1) <;> simp only [sgn, ↓reduceIte, Bool.false_eq_true] <;> omega
  have eK : 2 ^ (fimX n a b + ws / 1024 % 32) = 2 ^ fimX n a b * 2 ^ (ws / 1024 % 32) := Nat.pow_add _ _ _
  have eK12 : 2 ^ (fimX n a b + ws / 1024 % 32 + 12) = 2 ^ fimX n a b * 2 ^ (ws / 1024 % 32) * 4096 := by
    rw [Nat.pow_add, eK]
  have hT := Nat.two_pow_pos (fimX n a b)
  have hU := Nat.two_pow_pos (ws / 1024 % 32)
  have hQ := Nat.two_pow_pos (fimJ L n a b ws - 13)
  rw [eK12] at hv
  rw [eK]
  generalize fimJ L n a b ws = j at *
  generalize fimX n a b = X at *
  generalize hSd : fimS n a b = S at *
  generalize dotI n a b = D at *
  generalize scaleVal ws = sv at *
  generalize sgn (decide (ws / 32768 % 2 = 1)) (1024 + ws % 1024) = w at *
  generalize 1024 + ws % 1024 = sf at *
  generalize ws / 1024 % 32 = se at *
  generalize 2 ^ X = T at *
  generalize 2 ^ se = U at *
  generalize fp20Val (fimPack L X S ws).out = O at *
  obtain ⟨q, hq⟩ : ∃ q, 2 ^ (j - 13) = q + 1 := ⟨2 ^ (j - 13) - 1, by omega⟩
  rw [hq] at tu ⊢
  generalize trunc14 j (S.natAbs * sf) = tr at *
  -- (1) 对阶那一项乘上 scale:|128·D·sv − T·U·(S·w)| ≤ n·sf·(T·U)
  have i1 : 128 * (D * sv) = 64 * D * (w * (U : Int)) := by rw [← hsv2]; grind
  have i2 : ((T * U : Nat) : Int) * (S * w) = (T : Int) * S * (w * (U : Int)) := by
    rw [Int.natCast_mul]; grind
  have i3 : 128 * (D * sv) - ((T * U : Nat) : Int) * (S * w) = (32 * (2 * D) - (T : Int) * S) * (w * (U : Int)) := by
    rw [i1, i2]; grind
  have dl : -((n * T : Nat) : Int) ≤ 32 * (2 * D) - (T : Int) * S := by
    have : n * (T - 1) ≤ n * T := Nat.mul_le_mul_left n (by omega)
    omega
  have du : 32 * (2 * D) - (T : Int) * S ≤ ((n * T : Nat) : Int) := by
    have : n * (T - 1) ≤ n * T := Nat.mul_le_mul_left n (by omega)
    omega
  have f1 : -((n * sf * (T * U) : Nat) : Int) ≤ 128 * (D * sv) - ((T * U : Nat) : Int) * (S * w) ∧
      128 * (D * sv) - ((T * U : Nat) : Int) * (S * w) ≤ ((n * sf * (T * U) : Nat) : Int) := by
    rw [i3]
    generalize 32 * (2 * D) - (T : Int) * S = dlt at *
    have eN : ((n * sf * (T * U) : Nat) : Int) = ((n * T : Nat) : Int) * ((sf : Int) * (U : Int)) := by
      simp only [Int.natCast_mul]; grind
    rw [eN]
    have hU0 : (0 : Int) ≤ (U : Int) := by omega
    have hsf0 : (0 : Int) ≤ (sf : Int) := by omega
    have hNT : (0 : Int) ≤ ((n * T : Nat) : Int) := by omega
    -- |dlt·w| ≤ (n·T)·sf,再乘 U
    have key : -(((n * T : Nat) : Int) * (sf : Int)) ≤ dlt * w ∧ dlt * w ≤ ((n * T : Nat) : Int) * (sf : Int) := by
      have hab : (dlt * w).natAbs ≤ (n * T) * sf := by
        rw [Int.natAbs_mul, hwabs]
        exact Nat.mul_le_mul_right sf (by omega)
      have ec : (((n * T) * sf : Nat) : Int) = ((n * T : Nat) : Int) * (sf : Int) := Int.natCast_mul _ _
      omega
    have m1 := Int.mul_le_mul_of_nonneg_right key.1 hU0
    have m2 := Int.mul_le_mul_of_nonneg_right key.2 hU0
    have r1 : dlt * (w * (U : Int)) = dlt * w * (U : Int) := by grind
    have r2 : ((n * T : Nat) : Int) * ((sf : Int) * (U : Int)) = ((n * T : Nat) : Int) * (sf : Int) * (U : Int) := by
      grind
    have r3 : -(((n * T : Nat) : Int) * (sf : Int)) * (U : Int) =
        -(((n * T : Nat) : Int) * (sf : Int) * (U : Int)) := by grind
    rw [r1, r2]
    rw [r3] at m1
    exact ⟨m1, m2⟩
  -- (2) 截断那一项:|4096·T·U·(S·w) − 2^24·输出| ≤ q·(T·U·4096)
  have hSs : S * w = sgn (decide (S * w < 0)) (S * w).natAbs := by
    simp only [sgn, decide_eq_true_eq]; split <;> omega
  have hTS : ((T * U * 4096 : Nat) : Int) * (S * w) =
      sgn (decide (S * w < 0)) (S.natAbs * sf * (T * U * 4096)) := by
    rw [← hna, ← sgn_mul, ← hSs]
  have b := sgn_bounds (decide (S * w < 0)) (u := S.natAbs * sf * (T * U * 4096))
    (v := tr * (T * U * 4096)) (B := q * (T * U * 4096))
    (Nat.mul_le_mul_right _ tl)
    (by rw [← Nat.add_mul]; exact Nat.mul_le_mul_right _ (by omega))
  rw [← hTS, ← hv] at b
  have c1 : ((T * U * 4096 : Nat) : Int) * (S * w) = 4096 * (((T * U : Nat) : Int) * (S * w)) := by
    rw [Int.natCast_mul]; grind
  rw [c1] at b
  have n1 : q * (T * U * 4096) = 4096 * (q * (T * U)) := by grind
  have n2 : T * U * (n * sf + (q + 1)) = n * sf * (T * U) + q * (T * U) + T * U := by grind
  have hK : 0 < T * U := Nat.mul_pos hT hU
  rw [n1] at b
  rw [n2]
  generalize ((T * U : Nat) : Int) * (S * w) = KS at *
  generalize D * sv = V at *
  generalize n * sf * (T * U) = P1 at *
  generalize q * (T * U) = P2 at *
  generalize T * U = K at *
  omega

/-! ## 几个具体的输入 -/

/-- ★对阶是向 −∞ 取整的:一路很小的负数(−2^-14),右移 20 位时把和拉低一个保护位的最低位,
    右移 21 位以上时整路当 0;同样大小的正数两种情况都贡献 0。差别不超过误差界里的那一档。 -/
theorem fim_floor_points :
    fimSum 8 (fimLanes true (lanesOf [0x5400, 0x8400]) (lanesOf [1, 1])) = 32767 ∧
    fimSum 8 (fimLanes true (lanesOf [0x5400, 0x0400]) (lanesOf [1, 1])) = 32768 ∧
    fimSum 8 (fimLanes true (lanesOf [0x5800, 0x8400]) (lanesOf [1, 1])) = 32768 := by decide +kernel

/-- 1.0 × 1 + 1.0 × (−1) = 0 → 输出 0;1.0 × 3,scale = 1.0 → 3.0;同样的输入、scale 的指数域为 0 → 输出 0。 -/
theorem fim_points :
    fimRun 3 8 true (lanesOf [0x3c00, 0x3c00]) (lanesOf [1, 15]) 0x3c00 = ⟨0, false, false⟩ ∧
    fimRun 3 8 true (lanesOf [0x3c00]) (lanesOf [3]) 0x3c00 = ⟨266240, false, false⟩ ∧
    fp20Val 266240 = 3 * 8796093022208 ∧
    fimRun 3 8 true (lanesOf [0x3c00]) (lanesOf [3]) 0x03ff = ⟨0, false, false⟩ := by decide +kernel

end Aivado
