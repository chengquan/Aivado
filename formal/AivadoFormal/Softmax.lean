/-
Softmax.lean —— Softmax 算子(src/operator/ops/softmax)。

这个算子的骨架和卷积 / 矩阵乘不一样:没有片上缓存、没有权重,同一段输入从 DRAM 读三遍 ——
    第 0 趟  每行求最大值(一拍 16 路的比较树,再按行跨通道组取大)
    第 1 趟  e^(x − max)(FP16 减 → e^x 近似),一拍 16 路求和,按行跨通道组累加,平方,平方根倒数 → 1/Σ
    第 2 趟  再算一遍 e^(x − max),乘 1/Σ,转回 FP16
每一块前几轮都有模型(比较器、FP16 加法器、e^x 近似、FP20 累加、FP20 加法 / 乘法、FP20 → FP16),
这里新写的只有两样:比较树的接法(cmpTree16)和平方根倒数(recipSqrt,LN/stage1/ln_fp20_recip_sqrt.v)。
按行跨通道组的那两级累加(softmax_s0_cal / softmax_s1_cal)和矩阵乘的累加级是同一副骨架,
Mvm.lean 的 acc_stripe 是对任意运算证的,直接适用(这里的「stripe」是一段里的各行,「遍」是各通道组)。

证明了什么:
  · cmpTree16_ge —— 比较树输出的数值不小于 16 路里的任何一路(每个比较器的输出又一定是它两个输入之一,cmpOut_mem);
  · smRowMax_ge —— 行最大值的数值 ≥ 这一行每一个(掩码后的)输入的数值;
  · sub_max_sign —— x 的数值 ≤ max 的数值时,加法器算出的 x − max 要么符号位为 1,要么就是 +0。
    e^x 近似不看符号位、由调用方保证 x ≤ 0(第六轮的前提 17),这一条说明 Softmax 的确保证了;
  · smExp_arg_ok —— 合起来:Softmax 里送进 e^x 近似的每一个数都满足上面那一条,而且指数域到不了 31。
整个算子的输出(smOut)和 RTL 的对拍见 formal/cosim/run_softmax.sh。离真正的 softmax 多远没有证(没有实数),对拍时量了一下。
-/
import AivadoFormal.Mvm

namespace Aivado

/-! ## 平方根倒数 -/

/-- ln_fp20_recip_sqrt:Quake 的快速平方根倒数,一次牛顿迭代,FP20 版。输入按正数处理(不看符号位)。
      y0   = 魔数 0x5CDB6 − (输入的低 19 位 >> 1)
      half = 输入 / 2(指数域减 1;指数域为 0 时尾数右移 1 位)
      out  = y0 × (1.5 − half × y0²)
    三个乘法都是带次正规数的那个乘法器(mul20x),减法是「加上符号位置 1 的数」。 -/
def recipSqrt (x : Nat) : Nat :=
  let y0 := (380342 + 1048576 - x % 524288 / 2) % 1048576
  let half := if x / 8192 % 64 = 0 then x % 8192 / 2 else (x / 8192 % 64 - 1) * 8192 + x % 8192
  let y0sq := (mul20x y0 y0).out
  let t := (mul20x half y0sq).out
  let nf := (add20 258048 (524288 + t % 524288)).out
  (mul20x y0 nf).out

/-! ## 比较树 -/

/-- common_fp_fp16_argmax_tree(16 路;B3 前叫 softmax_argmax):每一级把当前的数对半分,上半当 A、下半当 B 两两比。 -/
def cmpTree16 (xs : Nat → Nat) : Nat :=
  let l0 : Nat → Nat := fun j => cmpOut (xs (8 + j)) (xs j)
  let l1 : Nat → Nat := fun j => cmpOut (l0 (4 + j)) (l0 j)
  let l2 : Nat → Nat := fun j => cmpOut (l1 (2 + j)) (l1 j)
  cmpOut (l2 1) (l2 0)

theorem cmpOut_ge (a b : Nat) : fp16Val a ≤ fp16Val (cmpOut a b) ∧ fp16Val b ≤ fp16Val (cmpOut a b) := by
  have := cmpOut_max a b
  omega

theorem cmpOut_mem (a b : Nat) : cmpOut a b = a ∨ cmpOut a b = b := by
  unfold cmpOut; split <;> simp

/-- ★比较树的输出,数值不小于 16 路里的任何一路。 -/
theorem cmpTree16_ge (xs : Nat → Nat) (i : Nat) (hi : i < 16) :
    fp16Val (xs i) ≤ fp16Val (cmpTree16 xs) := by
  simp only [cmpTree16]
  have a0 := cmpOut_ge (xs (8 + 0)) (xs 0); have a1 := cmpOut_ge (xs (8 + 1)) (xs 1)
  have a2 := cmpOut_ge (xs (8 + 2)) (xs 2); have a3 := cmpOut_ge (xs (8 + 3)) (xs 3)
  have a4 := cmpOut_ge (xs (8 + 4)) (xs 4); have a5 := cmpOut_ge (xs (8 + 5)) (xs 5)
  have a6 := cmpOut_ge (xs (8 + 6)) (xs 6); have a7 := cmpOut_ge (xs (8 + 7)) (xs 7)
  have b0 := cmpOut_ge (cmpOut (xs (8 + (4 + 0))) (xs (4 + 0))) (cmpOut (xs (8 + 0)) (xs 0))
  have b1 := cmpOut_ge (cmpOut (xs (8 + (4 + 1))) (xs (4 + 1))) (cmpOut (xs (8 + 1)) (xs 1))
  have b2 := cmpOut_ge (cmpOut (xs (8 + (4 + 2))) (xs (4 + 2))) (cmpOut (xs (8 + 2)) (xs 2))
  have b3 := cmpOut_ge (cmpOut (xs (8 + (4 + 3))) (xs (4 + 3))) (cmpOut (xs (8 + 3)) (xs 3))
  have c0 := cmpOut_ge
    (cmpOut (cmpOut (xs (8 + (4 + (2 + 0)))) (xs (4 + (2 + 0)))) (cmpOut (xs (8 + (2 + 0))) (xs (2 + 0))))
    (cmpOut (cmpOut (xs (8 + (4 + 0))) (xs (4 + 0))) (cmpOut (xs (8 + 0)) (xs 0)))
  have c1 := cmpOut_ge
    (cmpOut (cmpOut (xs (8 + (4 + (2 + 1)))) (xs (4 + (2 + 1)))) (cmpOut (xs (8 + (2 + 1))) (xs (2 + 1))))
    (cmpOut (cmpOut (xs (8 + (4 + 1))) (xs (4 + 1))) (cmpOut (xs (8 + 1)) (xs 1)))
  have d := cmpOut_ge
    (cmpOut (cmpOut (cmpOut (xs (8 + (4 + (2 + 1)))) (xs (4 + (2 + 1)))) (cmpOut (xs (8 + (2 + 1))) (xs (2 + 1))))
      (cmpOut (cmpOut (xs (8 + (4 + 1))) (xs (4 + 1))) (cmpOut (xs (8 + 1)) (xs 1))))
    (cmpOut (cmpOut (cmpOut (xs (8 + (4 + (2 + 0)))) (xs (4 + (2 + 0)))) (cmpOut (xs (8 + (2 + 0))) (xs (2 + 0))))
      (cmpOut (cmpOut (xs (8 + (4 + 0))) (xs (4 + 0))) (cmpOut (xs (8 + 0)) (xs 0))))
  simp only [Nat.reduceAdd, Nat.add_zero] at *
  have hi' : i = 0 ∨ i = 1 ∨ i = 2 ∨ i = 3 ∨ i = 4 ∨ i = 5 ∨ i = 6 ∨ i = 7 ∨ i = 8 ∨ i = 9 ∨ i = 10 ∨
      i = 11 ∨ i = 12 ∨ i = 13 ∨ i = 14 ∨ i = 15 := by omega
  rcases hi' with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;>
    omega

/-! ## 一行的 Softmax -/

/-- 把行最大值的符号位翻过来(softmax_get_exp 里送进加法器 B 口的那个数)。 -/
def negMax (m : Nat) : Nat := if m / 32768 % 2 = 1 then m % 32768 else 32768 + m % 32768

/-- 掩码:通道号 ≥ ulen 的那几路换成 FP16 最负的有限值(0xFBFF)。x g i = 第 g 个通道组第 i 路。 -/
def smMask (ulen : Nat) (x : Nat → Nat → Nat) : Nat → Nat → Nat :=
  fun g i => if ulen ≤ 16 * g + i then 64511 else x g i

/-- 行最大值:每个通道组先过比较树,再从 0xFBFF 起按通道组的次序取大(softmax_s0_cal:旧值是 A、新值是 B)。 -/
def smRowMax (G : Nat) (xm : Nat → Nat → Nat) : Nat :=
  accum (fun old d => cmpOut old d) 64511 (fun g _ => cmpTree16 (xm g)) G 0

/-- e^(v − max):FP16 加法器算 v + (−max),再过 e^x 近似,FP20。 -/
def smExp (mx v : Nat) : Nat := (expNeg (add16 v (negMax mx)).out).1

/-- 行的 Σ e^(x − max):每个通道组一次 16 路 FP20 求和(common_fp_fp20_tout_acc),再用 FP20 加法器按通道组的次序累加。 -/
def smRowSum (G : Nat) (xm : Nat → Nat → Nat) (mx : Nat) : Nat :=
  accum (fun old d => (add20 old d).out) 0
    (fun g _ => (ftaHw 4 16 true (fun i => smExp mx (xm g i))).out) G 0

/-- 1/Σ:先平方(普通的 FP20 乘法器),再求平方根倒数。 -/
def smFactor (s : Nat) : Nat := recipSqrt (mul20 s s).out

/-- 整个算子对第 g 个通道组第 i 路的输出(FP16 位型)。 -/
def smOut (G : Nat) (xm : Nat → Nat → Nat) (g i : Nat) : Nat :=
  let mx := smRowMax G xm
  f20to16 (mul20 (smFactor (smRowSum G xm mx)) (smExp mx (xm g i))).out

/-! ### 任意 Tout(一拍 T = 2^k 路)

2026-12-02:比较树、掩码、行最大值、行的 Σ 都按 Tout 展开;T = 16 时和上面逐字相同(cmpTreeN_4、smMaskT_16 …)。 -/

/-- 2^k 路的比较树:每一级把当前的数对半分,上半当 A、下半当 B(同 common_fp_fp16_argmax_tree 的 generate)。 -/
def cmpTreeN : Nat → (Nat → Nat) → Nat
  | 0, xs => xs 0
  | k + 1, xs => cmpTreeN k (fun j => cmpOut (xs (2 ^ k + j)) (xs j))

theorem cmpTreeN_4 (xs : Nat → Nat) : cmpTreeN 4 xs = cmpTree16 xs := rfl

def smMaskT (T ulen : Nat) (x : Nat → Nat → Nat) : Nat → Nat → Nat :=
  fun g i => if ulen ≤ T * g + i then 64511 else x g i

def smRowMaxT (T G : Nat) (xm : Nat → Nat → Nat) : Nat :=
  accum (fun old d => cmpOut old d) 64511 (fun g _ => cmpTreeN (Nat.log2 T) (xm g)) G 0

def smRowSumT (T G : Nat) (xm : Nat → Nat → Nat) (mx : Nat) : Nat :=
  accum (fun old d => (add20 old d).out) 0
    (fun g _ => (ftaHw (Nat.log2 T) T true (fun i => smExp mx (xm g i))).out) G 0

theorem smMaskT_16 (ulen : Nat) (x : Nat → Nat → Nat) : smMaskT 16 ulen x = smMask ulen x := rfl

theorem smRowMaxT_16 (G : Nat) (xm : Nat → Nat → Nat) : smRowMaxT 16 G xm = smRowMax G xm := by
  have h : Nat.log2 16 = 4 := by decide
  simp only [smRowMaxT, smRowMax, h, cmpTreeN_4]

theorem smRowSumT_16 (G : Nat) (xm : Nat → Nat → Nat) (mx : Nat) : smRowSumT 16 G xm mx = smRowSum G xm mx := by
  have h : Nat.log2 16 = 4 := by decide
  simp only [smRowSumT, smRowSum, h]

/-- ★行最大值的数值 ≥ 这一行每一个输入的数值。 -/
theorem smRowMax_ge (G : Nat) (xm : Nat → Nat → Nat) (g i : Nat) (hg : g < G) (hi : i < 16) :
    fp16Val (xm g i) ≤ fp16Val (smRowMax G xm) := by
  unfold smRowMax
  induction G with
  | zero => omega
  | succ G ih =>
    simp only [accum]
    have h1 := cmpOut_ge (accum (fun old d => cmpOut old d) 64511 (fun g _ => cmpTree16 (xm g)) G 0)
      (cmpTree16 (xm G))
    by_cases h : g < G
    · have := ih h; omega
    · have e : g = G := by omega
      subst e
      have := cmpTree16_ge (xm g) i hi
      omega

/-! ## 送进 e^x 近似的数是不是真的 ≤ 0 -/

/-- 加法器输出的符号位就是 addSign;和为 0 时输出只剩符号位。 -/
theorem add16_out_cases (a b : Nat) :
    ((add16 a b).out / 32768 % 2 = 1 ↔ addSign 1024 (dec16 a) (dec16 b) = true) ∧
    (addR 1024 (dec16 a) (dec16 b) = 0 → addSign 1024 (dec16 a) (dec16 b) = false → (add16 a b).out = 0) := by
  have key : ∀ r : Fp, (enc16 r / 32768 % 2 = 1 ↔ r.s = true) := by
    intro r; unfold enc16; cases r.s <;> simp <;> omega
  have hs : (addCore 1024 15 13 (dec16 a) (dec16 b)).r.s = addSign 1024 (dec16 a) (dec16 b) := by
    simp only [addCore]
    generalize (if addR 1024 (dec16 a) (dec16 b) = 0 then (0 : Int) else addE 1024 13 (dec16 a) (dec16 b)) = e
    by_cases hu : e ≤ 0
    · simp [hu]
    · by_cases ho : (31 : Int) ≤ e <;> simp [hu, ho]
  refine ⟨by simp only [add16]; rw [key, hs], ?_⟩
  intro hR hsg
  simp only [add16, addCore, hR, ↓reduceIte, Int.le_refl, decide_true, hsg, enc16]
  simp

/-- ★x 的数值 ≤ m 的数值 ⇒ 加法器算出的 x + (−m),要么符号位为 1,要么就是 +0(位型 0)。
    e^x 近似只看指数和尾数、不看符号位,所以这一条说的是:Softmax 里它拿到的确实是「0 或者负数」。 -/
theorem sub_max_sign (x m : Nat) (h : fp16Val x ≤ fp16Val m) :
    (add16 x (negMax m)).out / 32768 % 2 = 1 ∨ (add16 x (negMax m)).out = 0 := by
  obtain ⟨hsign, hzero⟩ := add16_out_cases x (negMax m)
  by_cases hs : addSign 1024 (dec16 x) (dec16 (negMax m)) = true
  · exact Or.inl (hsign.mpr hs)
  · right
    have hsf : addSign 1024 (dec16 x) (dec16 (negMax m)) = false := by simpa using hs
    apply hzero _ hsf
    -- 把 −m 的三个域写出来:指数域、尾数域与 m 相同,符号相反
    have be : (dec16 (negMax m)).e = m / 1024 % 32 := by
      simp only [dec16, negMax]; split <;> omega
    have bm : (dec16 (negMax m)).m = m % 1024 := by
      simp only [dec16, negMax]; split <;> omega
    have bs : (dec16 (negMax m)).s = !decide (m / 32768 % 2 = 1) := by
      simp only [dec16, negMax]
      by_cases hm : m / 32768 % 2 = 1
      · simp [hm] <;> omega
      · simp [hm] <;> omega
    have ae : (dec16 x).e = x / 1024 % 32 := rfl
    have am : (dec16 x).m = x % 1024 := rfl
    have as' : (dec16 x).s = decide (x / 32768 % 2 = 1) := rfl
    have hvx : fp16Val x = sgn (decide (x / 32768 % 2 = 1)) (fp16Mag x) := rfl
    have hvm : fp16Val m = sgn (decide (m / 32768 % 2 = 1)) (fp16Mag m) := rfl
    -- (指数域, 尾数域)的三种大小关系,各自对应绝对值的大小
    have tri : (x / 1024 % 32 < m / 1024 % 32 ∨ (x / 1024 % 32 = m / 1024 % 32 ∧ x % 1024 < m % 1024)) ∨
        (m / 1024 % 32 < x / 1024 % 32 ∨ (m / 1024 % 32 = x / 1024 % 32 ∧ m % 1024 < x % 1024)) ∨
        (x / 1024 % 32 = m / 1024 % 32 ∧ x % 1024 = m % 1024) := by omega
    unfold addSign at hsf
    unfold addR
    simp only [Fp.frac, ae, am, as', be, bm, bs] at hsf ⊢
    generalize hex : x / 1024 % 32 = ex at *
    generalize hem : m / 1024 % 32 = em at *
    generalize hmx : x % 1024 = mx at *
    generalize hmm : m % 1024 = mm at *
    rcases tri with hlt | hgt | ⟨he, hmeq⟩
    · -- |x| < |m|(按指数域、尾数域比):−m 那一方定符号
      have hmag := fp16Mag_lt (a := x) (b := m) (by rw [hex, hem, hmx, hmm]; exact hlt)
      rcases hlt with hlt | ⟨he, hlm⟩
      · have h1 : ¬ (em < ex) := by omega
        simp only [h1, hlt, ↓reduceIte] at hsf
        -- 符号取 −m 的:为正 ⇒ m 为负 ⇒ x ≤ m < 0 且 |x| < |m|,矛盾
        have hmneg : m / 32768 % 2 = 1 := by simpa using hsf
        simp only [hvx, hvm, hmneg, decide_true, sgn, ↓reduceIte] at h
        split at h <;> omega
      · subst he
        by_cases e0 : ex = 0
        · -- 两边的指数域都是 0:加法器把两边都当 0
          simp [e0]
        · have h1 : ¬ ((if ex = 0 then 0 else 1024 + mm) ≤ (if ex = 0 then 0 else 1024 + mx)) := by
            simp only [e0, ↓reduceIte]; omega
          simp only [Nat.lt_irrefl, h1, ↓reduceIte] at hsf
          have hmneg : m / 32768 % 2 = 1 := by simpa using hsf
          simp only [hvx, hvm, hmneg, decide_true, sgn, ↓reduceIte] at h
          split at h <;> omega
    · -- |x| > |m|:x 那一方定符号,为正 ⇒ x > 0 ≥ … 与 x ≤ m 矛盾
      have hmag := fp16Mag_lt (a := m) (b := x) (by rw [hex, hem, hmx, hmm]; exact hgt)
      have hxpos : ¬ (x / 32768 % 2 = 1) := by
        rcases hgt with hgt | ⟨he, hlm⟩
        · simp only [hgt, ↓reduceIte] at hsf
          simpa using hsf
        · subst he
          by_cases e0 : em = 0
          · simp only [e0, Nat.lt_irrefl, ↓reduceIte, Nat.le_refl] at hsf
            simpa using hsf
          · have h1 : (if em = 0 then 0 else 1024 + mm) ≤ (if em = 0 then 0 else 1024 + mx) := by
              simp only [e0, ↓reduceIte]; omega
            simp only [Nat.lt_irrefl, h1, ↓reduceIte] at hsf
            simpa using hsf
      rcases hgt with hgt | ⟨he, hlm⟩
      · simp only [hvx, hvm, hxpos, decide_false, sgn, Bool.false_eq_true, ↓reduceIte] at h
        split at h <;> omega
      · subst he
        by_cases e0 : em = 0
        · simp [e0]
        · simp only [hvx, hvm, hxpos, decide_false, sgn, Bool.false_eq_true, ↓reduceIte] at h
          split at h <;> omega
    · -- 指数域、尾数域都相同:绝对值相同
      subst he; subst hmeq
      have hmag := fp16Mag_eq (a := x) (b := m) (by rw [hex, hem]) (by rw [hmx, hmm])
      simp only [Nat.lt_irrefl, Nat.le_refl, ↓reduceIte] at hsf
      have hxpos : ¬ (x / 32768 % 2 = 1) := by simpa using hsf
      by_cases e0 : ex = 0
      · simp [e0]
      · -- x 为正;m 若为负则 x > m 矛盾(|x| = |m| > 0);m 为正 ⇒ 两个数符号相反、大小相同,相减得 0
        have hpos : 0 < fp16Mag x := by
          unfold fp16Mag fp16Man fp16Exp
          rw [hex, hmx]
          simp only [e0, ↓reduceIte]
          exact Nat.mul_pos (by omega) (Nat.two_pow_pos _)
        have hmpos : ¬ (m / 32768 % 2 = 1) := by
          intro hmneg
          simp only [hvx, hvm, hxpos, hmneg, decide_true, decide_false, sgn, Bool.false_eq_true,
            ↓reduceIte] at h
          omega
        simp [hxpos, hmpos]

/-- ★Softmax 里送进 e^x 近似的每一个数:符号位为 1 或者就是 +0,而且指数域到不了 31。
    (第六轮的前提 17 和「指数域 31 时输出 0.98」那个角落,在这个算子里都走不到。) -/
theorem smExp_arg_ok (G : Nat) (xm : Nat → Nat → Nat) (g i : Nat) (hg : g < G) (hi : i < 16) :
    ((add16 (xm g i) (negMax (smRowMax G xm))).out / 32768 % 2 = 1 ∨
      (add16 (xm g i) (negMax (smRowMax G xm))).out = 0) ∧
    (add16 (xm g i) (negMax (smRowMax G xm))).out / 1024 % 32 ≤ 30 :=
  ⟨sub_max_sign _ _ (smRowMax_ge G xm g i hg hi), add16_exp_le _ _⟩

end Aivado
