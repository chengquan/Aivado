/-
FpConv.lean —— 浮点库根目录里剩下的几个小模块(src/operator/common/fp):

  common_fp_fp16_to_fp20_comb                      FP16 → FP20,精确                    f16to20
  common_fp_fp20_to_fp16(_comb)                    FP20 → FP16,四舍五入                f20to16
  common_fp_fp16_argmax_comb            两个 FP16 取大的那个                 cmpSel / cmpOut
  common_fp_exp_negative_fp16_comb         e^x 的近似(x ≤ 0)                   expNeg
  common_fp_appx_extra3bit_fp20multfp20_out_fp20   FP20 乘法,带次正规数                mul20x

证明了什么:
  · f16to20_exact —— 转换一位不丢(包括次正规数;−0 变成 +0,数值上还是 0);
  · f20to16_round —— 指数域 ≤ 46 时,输出离输入不超过输出的半个最低位(四舍五入,不是截断);
    f20to16_carry_top / f20to16_not_monotone —— 指数域 46、尾数进位进到头时,输出是「指数域 31、尾数 0」的位型:
    按这个库自己的读法它是 65536(舍入是对的),按 IEEE 的读法是 Inf;而再大一点的输入(指数域 47)输出 65504,反而变小了;
  · cmpOut_max —— 比较器输出的数值 = 两个输入数值里较大的那个;
  · expNeg_linear —— |x| < 0.05 那一支算出来的是 1 − ⌊q/2⌋/2^14(q = |x| 的 Q14 定点值),即 1 − |x|/2,不是 1 − |x|;
    expNeg_main_mono —— 主分支随 |x| 增大单调不增;
    expNeg_exp31 —— 输入指数域为 31 时主分支给出 0.98 而不是 0(移位量 30 − 31 在 32 位无符号里算,成了一个很大的数);
    Softmax 里它的输入来自 FP16 加法器,指数域到不了 31(FpScalar.lean 的 add16_exp_le)。
  · mul20x_eq_mul20 —— 带次正规数的那个乘法器,在两个操作数都是正规数、结果也是正规数时,与普通乘法器的输出相同。
e^x 近似离真正的 e^x 有多远:Lean 自带的库里没有实数,这里没有证;生成对拍向量时对全部 32768 个负数输入用浮点数量了一遍(见 README)。
-/
import AivadoFormal.FpScalar

namespace Aivado

theorem sgn_zero (b : Bool) : sgn b 0 = 0 := by cases b <;> rfl

theorem sgn_abs_le (b : Bool) {v B : Nat} (h : v ≤ B) : -(B : Int) ≤ sgn b v ∧ sgn b v ≤ B := by
  cases b <;> simp only [sgn, ↓reduceIte, Bool.false_eq_true] <;> omega

theorem abs_swap {A B : Int} {C : Nat} (h : -(C : Int) ≤ A - B ∧ A - B ≤ C) :
    -(C : Int) ≤ B - A ∧ B - A ≤ C := by omega

/-- 2^m ≤ P < 2^n ⇒ m < n。 -/
theorem pow_lt_imp {m n P : Nat} (h1 : 2 ^ m ≤ P) (h2 : P < 2 ^ n) : m < n :=
  Nat.lt_of_not_le (fun h => by
    have := Nat.pow_le_pow_right (by omega : 0 < 2) h; omega)

/-- 正规的 FP20 位型读出来的数。 -/
theorem fp20Val_mk {s e m : Nat} (hs : s ≤ 1) (he : 0 < e) (he' : e < 64) (hm : m < 8192) :
    fp20Val (s * 524288 + e * 8192 + m) = sgn (decide (s = 1)) ((8192 + m) * 2 ^ (e - 1)) := by
  have e1 : (s * 524288 + e * 8192 + m) / 8192 % 64 = e := by omega
  have e2 : (s * 524288 + e * 8192 + m) % 8192 = m := by omega
  have e3 : decide ((s * 524288 + e * 8192 + m) / 524288 % 2 = 1) = decide (s = 1) :=
    decide_eq_decide.mpr (by omega)
  have e4 : ¬ e = 0 := by omega
  simp only [fp20Val, e1, e2, e3, e4, ↓reduceIte]

/-- 正规的 FP16 位型读出来的数和指数。 -/
theorem fp16_mk {s e m : Nat} (hs : s ≤ 1) (he : 0 < e) (he' : e < 32) (hm : m < 1024) :
    fp16Val (s * 32768 + e * 1024 + m) = sgn (decide (s = 1)) ((1024 + m) * 2 ^ (e - 1)) ∧
    fp16Exp (s * 32768 + e * 1024 + m) = e := by
  have e1 : (s * 32768 + e * 1024 + m) / 1024 % 32 = e := by omega
  have e2 : (s * 32768 + e * 1024 + m) % 1024 = m := by omega
  have e3 : decide ((s * 32768 + e * 1024 + m) / 32768 % 2 = 1) = decide (s = 1) :=
    decide_eq_decide.mpr (by omega)
  have e4 : ¬ e = 0 := by omega
  simp only [fp16Val, fp16Neg, fp16Man, fp16Exp, e1, e2, e3, e4, ↓reduceIte, and_self]

/-- 次正规的 FP16 位型(指数域 0)读出来的数和指数。 -/
theorem fp16_sub {s m : Nat} (hs : s ≤ 1) (hm : m < 1024) :
    fp16Val (s * 32768 + m) = sgn (decide (s = 1)) m ∧ fp16Exp (s * 32768 + m) = 1 := by
  have e1 : (s * 32768 + m) / 1024 % 32 = 0 := by omega
  have e2 : (s * 32768 + m) % 1024 = m := by omega
  have e3 : decide ((s * 32768 + m) / 32768 % 2 = 1) = decide (s = 1) := decide_eq_decide.mpr (by omega)
  simp only [fp16Val, fp16Neg, fp16Man, fp16Exp, e1, e2, e3, ↓reduceIte, Nat.zero_add, Nat.sub_self,
    Nat.pow_zero, Nat.mul_one, and_self]

/-! ## FP16 → FP20 -/

/-- common_fp_fp16_to_fp20_comb:指数 +16,尾数左移 3 位;
    次正规数先规格化 —— 最高的 1 在尾数 bit i 时,尾数左移到隐含位的位置(隐含位移出 13 位之外),指数域取 7 + i。 -/
def f16to20 (x : Nat) : Nat :=
  let s := x / 32768 % 2
  let e := x / 1024 % 32
  let f := x % 1024
  if e = 0 then
    if f = 0 then 0
    else s * 524288 + (7 + msbIdx 10 f) * 8192 + f * 8 * 2 ^ (10 - msbIdx 10 f) % 8192
  else s * 524288 + (e + 16) * 8192 + f * 8

/-- ★FP16 → FP20 是精确的:输出代表的数 = 输入代表的数(FP20 的单位是 2^-43,FP16 的是 2^-24,差 2^19)。
    对任何输入都成立,包括次正规数。 -/
theorem f16to20_exact (x : Nat) : fp20Val (f16to20 x) = 524288 * fp16Val x := by
  have hs : x / 32768 % 2 ≤ 1 := by omega
  have hf : x % 1024 < 1024 := by omega
  have he : x / 1024 % 32 < 32 := by omega
  unfold f16to20 fp16Val fp16Neg fp16Man fp16Exp
  generalize x / 32768 % 2 = s at *
  generalize x / 1024 % 32 = e at *
  generalize x % 1024 = f at *
  rw [show (524288 : Int) = ((524288 : Nat) : Int) from rfl, sgn_mul]
  by_cases he0 : e = 0
  · by_cases hf0 : f = 0
    · have v0 : fp20Val 0 = 0 := by decide +kernel
      simp only [he0, hf0, ↓reduceIte, Nat.zero_add, Nat.zero_mul, sgn_zero]
      exact v0
    · obtain ⟨m1, m2⟩ := msbIdx_spec (w := 10) hf0 (by omega)
      have hi : msbIdx 10 f < 10 := pow_lt_imp m1 (by omega)
      simp only [he0, hf0, ↓reduceIte, Nat.zero_add, Nat.sub_self, Nat.pow_zero, Nat.mul_one]
      generalize msbIdx 10 f = i at *
      have e8 : f * 8 * 2 ^ (10 - i) = f * 2 ^ (13 - i) := by
        rw [Nat.mul_assoc, two_pow_eq (n := 13 - i) (a := 3) (b := 10 - i) (by omega)]
      have b1 : 8192 ≤ f * 2 ^ (13 - i) := by
        have : 2 ^ 13 = 2 ^ i * 2 ^ (13 - i) := two_pow_eq (by omega)
        have := Nat.mul_le_mul_right (2 ^ (13 - i)) m1
        omega
      have b2 : f * 2 ^ (13 - i) < 16384 := by
        have : 2 ^ 14 = 2 ^ (i + 1) * 2 ^ (13 - i) := two_pow_eq (by omega)
        have := (Nat.mul_lt_mul_right (Nat.two_pow_pos (13 - i))).mpr m2
        omega
      rw [e8, fp20Val_mk hs (by omega) (by omega) (Nat.mod_lt _ (by omega))]
      congr 1
      have e19 : 2 ^ 19 = 2 ^ (13 - i) * 2 ^ (7 + i - 1) := two_pow_eq (by omega)
      have hm : f * 2 ^ (13 - i) % 8192 = f * 2 ^ (13 - i) - 8192 := by omega
      rw [hm, show 8192 + (f * 2 ^ (13 - i) - 8192) = f * 2 ^ (13 - i) from by omega, Nat.mul_assoc, ← e19]
  · simp only [he0, ↓reduceIte]
    have e1 : 2 ^ (e + 16 - 1) = 2 ^ (e - 1) * 65536 := two_pow_eq (a := e - 1) (b := 16) (by omega)
    have key : (8192 + f * 8) * 2 ^ (e + 16 - 1) = (1024 + f) * 2 ^ (e - 1) * 524288 := by
      rw [e1]
      generalize 2 ^ (e - 1) = T
      grind
    rw [fp20Val_mk hs (by omega) (by omega) (by omega), key]

/-! ## FP20 → FP16 -/

/-- common_fp_fp20_to_fp16 / common_fp_fp20_to_fp16_comb 的组合逻辑。
      e < 6            → 0(符号也丢掉)
      e ≥ 47           → 饱和 {s, 30, 全 1}
      17 ≤ e ≤ 46      → 指数 −16,尾数取高 10 位,按被丢掉的最高位(尾数 bit2)进位;进位进到头时指数再 +1
      6 ≤ e ≤ 16       → 次正规数:{1, 尾数} 右移 17−e 位,再按 bit2 进位取高 10 位;进位进到头时变成最小的正规数 -/
def f20to16 (x : Nat) : Nat :=
  let s := x / 524288 % 2
  let e := x / 8192 % 64
  let f := x % 8192
  if e < 6 then 0
  else if 47 ≤ e then s * 32768 + 30 * 1024 + 1023
  else if 17 ≤ e then
    if f / 4 % 2 = 1 then
      s * 32768 + (if f / 8 = 1023 then e - 15 else e - 16) % 32 * 1024 + (f / 8 + 1) % 1024
    else s * 32768 + (e - 16) % 32 * 1024 + f / 8
  else
    if (8192 + f) / 2 ^ (2 + (17 - e)) % 2 = 1 then
      s * 32768 + (if ((8192 + f) / 2 ^ (17 - e) + 8) / 8 % 1024 = 0 then 1 else 0) * 1024 +
        ((8192 + f) / 2 ^ (17 - e) + 8) / 8 % 1024
    else s * 32768 + (8192 + f) / 2 ^ (17 - e) / 8 % 1024

/-- ★FP20 → FP16 是四舍五入:输入的指数域 ≤ 46 时(单位 2^-43),
        | 输出 − 输入 |  ≤  输出的半个最低位。
    输出按这个库自己的读法读(指数域 31 是普通的数)。指数域 ≥ 47 的输入走饱和,不在这条里。 -/
theorem f20to16_round (x : Nat) (he : x / 8192 % 64 ≤ 46) :
    -((262144 * 2 ^ (fp16Exp (f20to16 x) - 1) : Nat) : Int) ≤ 524288 * fp16Val (f20to16 x) - fp20Val x ∧
    524288 * fp16Val (f20to16 x) - fp20Val x ≤ ((262144 * 2 ^ (fp16Exp (f20to16 x) - 1) : Nat) : Int) := by
  have hs : x / 524288 % 2 ≤ 1 := by omega
  have hf : x % 8192 < 8192 := by omega
  have e3 : decide (x / 524288 % 2 = 1) = decide (x / 524288 % 2 = 1) := rfl
  unfold f20to16 fp20Val
  generalize x / 524288 % 2 = s at *
  generalize x / 8192 % 64 = e at *
  generalize x % 8192 = f at *
  rw [show (524288 : Int) = ((524288 : Nat) : Int) from rfl]
  by_cases h6 : e < 6
  · -- 小于最小次正规数的一半:输出 0
    have v0 : fp16Val 0 = 0 := by decide
    have x0 : fp16Exp 0 = 1 := by decide
    have hb : (if e = 0 then f else (8192 + f) * 2 ^ (e - 1)) ≤ 262144 := by
      split
      · omega
      · have h1 : 2 ^ (e - 1) ≤ 2 ^ 4 := Nat.pow_le_pow_right (by omega) (by omega)
        have h2 := Nat.mul_le_mul (by omega : 8192 + f ≤ 16383) h1
        omega
    have := sgn_abs_le (decide (s = 1)) hb
    simp only [h6, ↓reduceIte, v0, x0, Nat.sub_self, Nat.pow_zero, Nat.mul_one, Int.mul_zero]
    omega
  · have h47 : ¬ (47 ≤ e) := by omega
    have e0 : ¬ e = 0 := by omega
    by_cases h17 : 17 ≤ e
    · -- 正规数
      have hT : 2 ^ (e - 1) = 2 ^ (e - 17) * 65536 := two_pow_eq (a := e - 17) (b := 16) (by omega)
      have hTp := Nat.two_pow_pos (e - 17)
      simp only [h6, h47, h17, e0, ↓reduceIte, hT]
      obtain ⟨q, r, hqr, hr8⟩ : ∃ q r, f = 8 * q + r ∧ r < 8 := ⟨f / 8, f % 8, by omega, by omega⟩
      subst hqr
      have q8 : (8 * q + r) / 8 = q := by omega
      have q4 : (8 * q + r) / 4 % 2 = r / 4 := by omega
      rw [q8, q4]
      by_cases hr : r / 4 = 1
      · simp only [hr, ↓reduceIte]
        by_cases hq : q = 1023
        · -- 进位进到头:{s, e−15, 0}
          have ho : s * 32768 + (if q = 1023 then e - 15 else e - 16) % 32 * 1024 + (q + 1) % 1024 =
              s * 32768 + (e - 15) * 1024 + 0 := by simp only [hq, ↓reduceIte]; omega
          obtain ⟨v, xx⟩ := fp16_mk (s := s) (e := e - 15) (m := 0) hs (by omega) (by omega) (by omega)
          rw [ho, v, xx, sgn_mul]
          have hT2 : 2 ^ (e - 15 - 1) = 2 ^ (e - 17) * 2 := two_pow_eq (a := e - 17) (b := 1) (by omega)
          rw [hT2]
          generalize 2 ^ (e - 17) = T at *
          have b := sgn_bounds (decide (s = 1)) (u := (1024 + 0) * (T * 2) * 524288)
            (v := (8192 + (8 * q + r)) * (T * 65536)) (B := 262144 * (T * 2))
            (by
              have ev : (8192 + (8 * q + r)) * (T * 65536) =
                  536870912 * T + 524288 * (q * T) + 65536 * (r * T) := by grind
              have := Nat.mul_le_mul_right T (by omega : r ≤ 7)
              have : q * T = 1023 * T := by rw [hq]
              omega)
            (by
              have ev : (8192 + (8 * q + r)) * (T * 65536) =
                  536870912 * T + 524288 * (q * T) + 65536 * (r * T) := by grind
              have := Nat.mul_le_mul_right T (by omega : 4 ≤ r)
              have : q * T = 1023 * T := by rw [hq]
              omega)
          exact b
        · -- 进位,没到头:{s, e−16, q+1}
          have ho : s * 32768 + (if q = 1023 then e - 15 else e - 16) % 32 * 1024 + (q + 1) % 1024 =
              s * 32768 + (e - 16) * 1024 + (q + 1) := by simp only [hq, ↓reduceIte]; omega
          obtain ⟨v, xx⟩ := fp16_mk (s := s) (e := e - 16) (m := q + 1) hs (by omega) (by omega) (by omega)
          rw [ho, v, xx, sgn_mul]
          have hT2 : e - 16 - 1 = e - 17 := by omega
          rw [hT2]
          generalize 2 ^ (e - 17) = T at *
          have b := sgn_bounds (decide (s = 1)) (u := (1024 + (q + 1)) * T * 524288)
            (v := (8192 + (8 * q + r)) * (T * 65536)) (B := 262144 * T)
            (by
              have ev : (8192 + (8 * q + r)) * (T * 65536) =
                  536870912 * T + 524288 * (q * T) + 65536 * (r * T) := by grind
              have eu : (1024 + (q + 1)) * T * 524288 = 537395200 * T + 524288 * (q * T) := by grind
              have := Nat.mul_le_mul_right T (by omega : r ≤ 7)
              omega)
            (by
              have ev : (8192 + (8 * q + r)) * (T * 65536) =
                  536870912 * T + 524288 * (q * T) + 65536 * (r * T) := by grind
              have eu : (1024 + (q + 1)) * T * 524288 = 537395200 * T + 524288 * (q * T) := by grind
              have := Nat.mul_le_mul_right T (by omega : 4 ≤ r)
              omega)
          exact b
      · -- 不进位:{s, e−16, q}
        have hr0 : ¬ (r / 4 = 1) := hr
        simp only [hr0, ↓reduceIte]
        have ho : s * 32768 + (e - 16) % 32 * 1024 + q = s * 32768 + (e - 16) * 1024 + q := by omega
        obtain ⟨v, xx⟩ := fp16_mk (s := s) (e := e - 16) (m := q) hs (by omega) (by omega) (by omega)
        rw [ho, v, xx, sgn_mul]
        have hT2 : e - 16 - 1 = e - 17 := by omega
        rw [hT2]
        generalize 2 ^ (e - 17) = T at *
        have b := sgn_bounds (decide (s = 1)) (u := (8192 + (8 * q + r)) * (T * 65536))
          (v := (1024 + q) * T * 524288) (B := 262144 * T)
          (by
            have ev : (8192 + (8 * q + r)) * (T * 65536) =
                536870912 * T + 524288 * (q * T) + 65536 * (r * T) := by grind
            have eu : (1024 + q) * T * 524288 = 536870912 * T + 524288 * (q * T) := by grind
            omega)
          (by
            have ev : (8192 + (8 * q + r)) * (T * 65536) =
                536870912 * T + 524288 * (q * T) + 65536 * (r * T) := by grind
            have eu : (1024 + q) * T * 524288 = 536870912 * T + 524288 * (q * T) := by grind
            have := Nat.mul_le_mul_right T (by omega : r ≤ 3)
            omega)
        exact abs_swap b
    · -- 输出是次正规数(或者进位成最小的正规数):右移 sh = 17 − e 位
      simp only [h6, h47, h17, e0, ↓reduceIte]
      have hdd : (8192 + f) / 2 ^ (2 + (17 - e)) = (8192 + f) / 2 ^ (17 - e) / 4 := by
        rw [Nat.div_div_eq_div_mul, two_pow_eq (n := 2 + (17 - e)) (a := 17 - e) (b := 2) (by omega)]
      rw [hdd]
      have hd := Nat.div_add_mod (8192 + f) (2 ^ (17 - e))
      have hm := Nat.mod_lt (8192 + f) (Nat.two_pow_pos (17 - e))
      have h16 : 2 ^ 16 = 2 ^ (17 - e) * 2 ^ (e - 1) := two_pow_eq (by omega)
      have hu : (8192 + f) / 2 ^ (17 - e) ≤ 8191 := by
        have : (8192 + f) / 2 ^ (17 - e) ≤ (8192 + f) / 2 :=
          Nat.div_le_div_left (by
            have := Nat.pow_le_pow_right (by omega : 0 < 2) (by omega : 1 ≤ 17 - e); omega) (by omega)
        omega
      have hpp := Nat.two_pow_pos (e - 1)
      generalize (8192 + f) / 2 ^ (17 - e) = u at *
      generalize (8192 + f) % 2 ^ (17 - e) = rho at *
      generalize 2 ^ (17 - e) = d at *
      generalize 2 ^ (e - 1) = p at *
      -- 输入的绝对值 = u·2^16 + (不到 2^16 的零头)
      have em : (8192 + f) * p = u * 65536 + rho * p := by
        have h16' : d * p = 65536 := by omega
        rw [← hd, Nat.add_mul, Nat.mul_right_comm, h16', Nat.mul_comm 65536 u]
      have el : rho * p < 65536 := by
        have := (Nat.mul_lt_mul_right hpp).mpr hm
        omega
      rw [em]
      generalize rho * p = z at *
      by_cases hr : u / 4 % 2 = 1
      · simp only [hr, ↓reduceIte]
        by_cases hc : (u + 8) / 8 % 1024 = 0
        · -- 进位成最小的正规数 {s, 1, 0}
          have ho : s * 32768 + (if (u + 8) / 8 % 1024 = 0 then 1 else 0) * 1024 + (u + 8) / 8 % 1024 =
              s * 32768 + 1 * 1024 + 0 := by simp only [hc, ↓reduceIte]
          obtain ⟨v, xx⟩ := fp16_mk (s := s) (e := 1) (m := 0) hs (by omega) (by omega) (by omega)
          rw [ho, v, xx, sgn_mul, show (2 : Nat) ^ (1 - 1) = 1 from rfl]
          have b := sgn_bounds (decide (s = 1)) (u := (1024 + 0) * 1 * 524288)
            (v := u * 65536 + z) (B := 262144 * 1) (by omega) (by omega)
          exact b
        · have ho : s * 32768 + (if (u + 8) / 8 % 1024 = 0 then 1 else 0) * 1024 + (u + 8) / 8 % 1024 =
              s * 32768 + (u / 8 + 1) := by simp only [hc, ↓reduceIte]; omega
          obtain ⟨v, xx⟩ := fp16_sub (s := s) (m := u / 8 + 1) hs (by omega)
          rw [ho, v, xx, sgn_mul, show (2 : Nat) ^ (1 - 1) = 1 from rfl]
          have b := sgn_bounds (decide (s = 1)) (u := (u / 8 + 1) * 524288)
            (v := u * 65536 + z) (B := 262144 * 1) (by omega) (by omega)
          exact b
      · have hr0 : ¬ (u / 4 % 2 = 1) := hr
        simp only [hr0, ↓reduceIte]
        have ho : s * 32768 + u / 8 % 1024 = s * 32768 + u / 8 := by omega
        obtain ⟨v, xx⟩ := fp16_sub (s := s) (m := u / 8) hs (by omega)
        rw [ho, v, xx, sgn_mul, show (2 : Nat) ^ (1 - 1) = 1 from rfl]
        have b := sgn_bounds (decide (s = 1)) (u := u * 65536 + z)
          (v := u / 8 * 524288) (B := 262144 * 1) (by omega) (by omega)
        exact abs_swap b

/-- 指数域 ≥ 47:饱和成 {s, 30, 全 1}(65504)。 -/
theorem f20to16_sat (x : Nat) (he : 47 ≤ x / 8192 % 64) :
    f20to16 x = x / 524288 % 2 * 32768 + 31743 := by
  have h6 : ¬ (x / 8192 % 64 < 6) := by omega
  show (if x / 8192 % 64 < 6 then 0
    else if 47 ≤ x / 8192 % 64 then x / 524288 % 2 * 32768 + 30 * 1024 + 1023 else _) = _
  rw [ite_eq_right h6, ite_eq_left he]

/-- ★指数域 46、尾数高 10 位全 1、舍入位为 1:输出是「指数域 31、尾数 0」的位型(0x7C00)。
    按这个库的读法它是 65536(= 2^40 个 2^-24),离输入不到半个最低位,舍入是对的;按 IEEE 半精度的读法,这个位型是 +Inf。 -/
theorem f20to16_carry_top :
    f20to16 (46 * 8192 + 8188) = 0x7C00 ∧ f20to16 (46 * 8192 + 8191) = 0x7C00 ∧
    fp16Val 0x7C00 = 1099511627776 := by decide +kernel

/-- ★不单调:输入从「指数域 46、尾数全 1」(差一点到 65536)变成「指数域 47、尾数 0」(正好 65536),
    输出从 0x7C00(这个库读作 65536)变成 0x7BFF(65504)—— 输入变大,输出变小。 -/
theorem f20to16_not_monotone :
    fp20Val (46 * 8192 + 8191) < fp20Val (47 * 8192) ∧
    f20to16 (46 * 8192 + 8191) = 0x7C00 ∧ f20to16 (47 * 8192) = 0x7BFF ∧
    fp16Val 0x7BFF < fp16Val 0x7C00 := by decide +kernel

/-! ## 比较器 -/

/-- common_fp_fp16_argmax_comb:选 A 还是选 B(true = 选 A)。
    先比绝对值(指数域、再尾数),再按两个符号位分四种情况。 -/
def cmpSel (a b : Nat) : Bool :=
  let aLarger : Bool :=
    if a / 1024 % 32 < b / 1024 % 32 then false
    else if b / 1024 % 32 < a / 1024 % 32 then true
    else decide (b % 1024 < a % 1024)
  match decide (a / 32768 % 2 = 1), decide (b / 32768 % 2 = 1) with
  | false, true  => true
  | true,  false => false
  | true,  true  => !aLarger
  | false, false => aLarger

def cmpOut (a b : Nat) : Nat := if cmpSel a b then a else b

/-- 绝对值随(指数域, 尾数)严格增。 -/
theorem fp16Mag_lt {a b : Nat}
    (h : a / 1024 % 32 < b / 1024 % 32 ∨ (a / 1024 % 32 = b / 1024 % 32 ∧ a % 1024 < b % 1024)) :
    fp16Mag a < fp16Mag b := by
  have ha : a % 1024 < 1024 := by omega
  have hb : b % 1024 < 1024 := by omega
  unfold fp16Mag fp16Man fp16Exp
  generalize a / 1024 % 32 = ea at *
  generalize b / 1024 % 32 = eb at *
  generalize a % 1024 = ma at *
  generalize b % 1024 = mb at *
  rcases h with h | ⟨h1, h2⟩
  · have eb0 : ¬ eb = 0 := by omega
    simp only [eb0, ↓reduceIte]
    by_cases ea0 : ea = 0
    · simp only [ea0, ↓reduceIte, Nat.sub_self, Nat.pow_zero, Nat.mul_one, Nat.zero_add]
      have := Nat.two_pow_pos (eb - 1)
      have := Nat.mul_le_mul (by omega : 1024 ≤ 1024 + mb) this
      omega
    · simp only [ea0, ↓reduceIte]
      have e1 : 2 ^ (eb - 1) = 2 ^ (ea - 1) * 2 ^ (eb - ea) := two_pow_eq (by omega)
      have e2 : 2 ≤ 2 ^ (eb - ea) := by
        have := Nat.pow_le_pow_right (by omega : 0 < 2) (by omega : 1 ≤ eb - ea); omega
      have hp := Nat.two_pow_pos (ea - 1)
      rw [e1]
      generalize 2 ^ (ea - 1) = p at *
      generalize 2 ^ (eb - ea) = d at *
      have l1 : (1024 + ma) * p < 2048 * p := (Nat.mul_lt_mul_right hp).mpr (by omega)
      have l2 : 1024 * (p * 2) ≤ (1024 + mb) * (p * d) :=
        Nat.mul_le_mul (by omega) (Nat.mul_le_mul_left p e2)
      omega
  · subst h1
    by_cases ea0 : ea = 0
    · simp only [ea0, ↓reduceIte, Nat.sub_self, Nat.pow_zero, Nat.mul_one, Nat.zero_add]; omega
    · simp only [ea0, ↓reduceIte]
      exact (Nat.mul_lt_mul_right (Nat.two_pow_pos _)).mpr (by omega)

theorem fp16Mag_eq {a b : Nat} (h1 : a / 1024 % 32 = b / 1024 % 32) (h2 : a % 1024 = b % 1024) :
    fp16Mag a = fp16Mag b := by
  simp only [fp16Mag, fp16Man, fp16Exp, h1, h2]

/-- ★比较器输出的数值 = 两个输入数值里较大的那个(按带符号的数值比;+0 与 −0 数值相同)。 -/
theorem cmpOut_max (a b : Nat) : fp16Val (cmpOut a b) = max (fp16Val a) (fp16Val b) := by
  have tri : (a / 1024 % 32 < b / 1024 % 32 ∨ (a / 1024 % 32 = b / 1024 % 32 ∧ a % 1024 < b % 1024)) ∨
      (b / 1024 % 32 < a / 1024 % 32 ∨ (b / 1024 % 32 = a / 1024 % 32 ∧ b % 1024 < a % 1024)) ∨
      (a / 1024 % 32 = b / 1024 % 32 ∧ a % 1024 = b % 1024) := by omega
  have hva : fp16Val a = sgn (decide (a / 32768 % 2 = 1)) (fp16Mag a) := rfl
  have hvb : fp16Val b = sgn (decide (b / 32768 % 2 = 1)) (fp16Mag b) := rfl
  -- 「A 的绝对值更大」那一位,和它的含义
  obtain ⟨L, hL, hmag⟩ : ∃ L : Bool, (if a / 1024 % 32 < b / 1024 % 32 then false
        else if b / 1024 % 32 < a / 1024 % 32 then true else decide (b % 1024 < a % 1024)) = L ∧
      (if L = true then fp16Mag b < fp16Mag a else fp16Mag a ≤ fp16Mag b) := by
    rcases tri with h | h | ⟨h1, h2⟩
    · refine ⟨false, ?_, by simpa using Nat.le_of_lt (fp16Mag_lt h)⟩
      rcases h with h | ⟨h1, h2⟩
      · simp [h]
      · have : ¬ (b % 1024 < a % 1024) := by omega
        simp [h1, this]
    · refine ⟨true, ?_, by simpa using fp16Mag_lt h⟩
      rcases h with h | ⟨h1, h2⟩
      · have : ¬ (a / 1024 % 32 < b / 1024 % 32) := by omega
        simp [h, this]
      · simp [h1, h2]
    · exact ⟨false, by simp [h1, h2], by simpa using Nat.le_of_eq (fp16Mag_eq h1 h2)⟩
  by_cases ha : a / 32768 % 2 = 1 <;> by_cases hb : b / 32768 % 2 = 1 <;> cases L <;>
    simp only [cmpOut, cmpSel, hL, ha, hb, decide_true, decide_false, Bool.not_true, Bool.not_false,
      Bool.false_eq_true, ↓reduceIte, hva, hvb, sgn] at hmag ⊢ <;> omega

/-! ## e^x 的近似 -/

/-- common_fp_exp_negative_fp16_comb:(out, underflow)。只用输入的指数和尾数(由调用方保证 x ≤ 0)。
    主分支:pf = 11819·{隐含位, 尾数} 右移到 Q13(= |x| / ln2 的定点值),out = 253622 − pf(把 FP20 的 {指数, 尾数} 当整数);
            移位量 30 − 指数在 RTL 里是 32 位无符号算的,指数为 31 时是个很大的数,右移得 0。
    线性分支(位型 < 0xaa66):q = |x| 的 Q14 定点值,b = 2^14 − q(15 位),
            b 的最高位为 1 → 1.0;否则 {指数域 30, b[13:1]},b[0] 为 1 时再加 1。 -/
def expNeg (x : Nat) : Nat × Bool :=
  let am := fp16Man x
  let ae := fp16Exp x
  let pf := if ae ≤ 30 then 11819 * am * 32 / 2 ^ (30 - ae) else 0
  let q := if ae ≤ 15 then am * 16 / 2 ^ (15 - ae) else 0
  let b := (16384 + 32768 - q) % 32768
  let lin := if b / 16384 % 2 = 1 then 253952 else 245760 + b / 2 % 8192 + b % 2
  (if x < 43622 then lin else if 253622 < pf then 0 else 253622 - pf, decide (253622 < pf))

/-- ★线性分支(x 为负、|x| < 0.05,即位型在 0x8000..0xaa65)。q = ⌊|x|·2^14⌋:
      · 输出的位型 = 253952 − ⌊q/2⌋(253952 是 1.0);
      · 输出代表的数 = (2^14 − ⌊q/2⌋)·2^-14,即 1 − |x|/2(差不到 2^-14),不是 1 − |x|;
      · 最后两行把它和输入的数值夹在一起(单位 2^-43):2·(1 − 输出) ≤ |x| < 2·(1 − 输出) + 2^-13。 -/
theorem expNeg_linear (x : Nat) (h1 : 32768 ≤ x) (h2 : x < 43622) :
    fp16Man x * 16 / 2 ^ (15 - fp16Exp x) ≤ 1023 ∧
    (expNeg x).1 = 253952 - fp16Man x * 16 / 2 ^ (15 - fp16Exp x) / 2 ∧
    fp20Val (expNeg x).1 = ((16384 - fp16Man x * 16 / 2 ^ (15 - fp16Exp x) / 2) * 536870912 : Nat) ∧
    2 * (8796093022208 - fp20Val (expNeg x).1) ≤ ((524288 * fp16Mag x : Nat) : Int) ∧
    ((524288 * fp16Mag x : Nat) : Int) < 2 * (8796093022208 - fp20Val (expNeg x).1) + 1073741824 := by
  have hm := fp16Man_lt x
  obtain ⟨he1, -⟩ := fp16Exp_range x
  have he10 : fp16Exp x ≤ 10 := by unfold fp16Exp; split <;> omega
  have hq : fp16Man x * 16 / 2 ^ (15 - fp16Exp x) ≤ 1023 := by
    have p5 : 32 ≤ 2 ^ (15 - fp16Exp x) := by
      have := Nat.pow_le_pow_right (by omega : 0 < 2) (by omega : 5 ≤ 15 - fp16Exp x)
      omega
    have : fp16Man x * 16 / 2 ^ (15 - fp16Exp x) ≤ fp16Man x * 16 / 32 :=
      Nat.div_le_div_left p5 (by omega)
    omega
  have hd := div_bracket (fp16Man x * 16) (2 ^ (15 - fp16Exp x)) (Nat.two_pow_pos _)
  have e29 : 2 ^ 29 = 2 ^ (15 - fp16Exp x) * 2 ^ (fp16Exp x + 14) := two_pow_eq (by omega)
  have e18 : 2 ^ (fp16Exp x + 18) = 16 * 2 ^ (fp16Exp x + 14) :=
    by rw [show fp16Exp x + 18 = 4 + (fp16Exp x + 14) from by omega, Nat.pow_add]
  have e19 : 524288 * 2 ^ (fp16Exp x - 1) = 2 ^ (fp16Exp x + 18) :=
    (two_pow_eq (n := fp16Exp x + 18) (a := 19) (b := fp16Exp x - 1) (by omega)).symm
  have hout : (expNeg x).1 = 253952 - fp16Man x * 16 / 2 ^ (15 - fp16Exp x) / 2 := by
    have h15 : fp16Exp x ≤ 15 := by omega
    simp only [expNeg, h2, h15, ↓reduceIte]
    generalize fp16Man x * 16 / 2 ^ (15 - fp16Exp x) = q at *
    split <;> omega
  have hval : fp20Val (expNeg x).1 =
      ((16384 - fp16Man x * 16 / 2 ^ (15 - fp16Exp x) / 2) * 536870912 : Nat) := by
    rw [hout]
    generalize fp16Man x * 16 / 2 ^ (15 - fp16Exp x) = q at *
    have p29 : (2 : Nat) ^ (30 - 1) = 536870912 := by decide
    have p30 : (2 : Nat) ^ (31 - 1) = 1073741824 := by decide
    by_cases hq0 : q / 2 = 0
    · have e : 253952 - q / 2 = 0 * 524288 + 31 * 8192 + 0 := by omega
      have k : (8192 + 0) * 2 ^ (31 - 1) = (16384 - q / 2) * 536870912 := by omega
      rw [e, fp20Val_mk (by omega) (by omega) (by omega) (by omega), k]
      rfl
    · have e : 253952 - q / 2 = 0 * 524288 + 30 * 8192 + (8192 - q / 2) := by omega
      have k : (8192 + (8192 - q / 2)) * 2 ^ (30 - 1) = (16384 - q / 2) * 536870912 := by omega
      rw [e, fp20Val_mk (by omega) (by omega) (by omega) (by omega), k]
      rfl
  refine ⟨hq, hout, hval, ?_, ?_⟩
  · rw [hval]
    have key : fp16Man x * 16 / 2 ^ (15 - fp16Exp x) * 536870912 ≤ 524288 * fp16Mag x := by
      have := Nat.mul_le_mul_right (2 ^ (fp16Exp x + 14)) hd.1
      have e : 524288 * fp16Mag x = fp16Man x * 16 * 2 ^ (fp16Exp x + 14) := by
        unfold fp16Mag
        rw [Nat.mul_comm 524288, Nat.mul_assoc, Nat.mul_comm _ 524288, e19, e18, Nat.mul_assoc]
      rw [e]
      rw [Nat.mul_assoc, ← e29] at this
      exact this
    generalize fp16Man x * 16 / 2 ^ (15 - fp16Exp x) = q at *
    generalize 524288 * fp16Mag x = V at *
    omega
  · rw [hval]
    have key : 524288 * fp16Mag x < (fp16Man x * 16 / 2 ^ (15 - fp16Exp x) + 1) * 536870912 := by
      have := (Nat.mul_lt_mul_right (Nat.two_pow_pos (fp16Exp x + 14))).mpr hd.2
      have e : 524288 * fp16Mag x = fp16Man x * 16 * 2 ^ (fp16Exp x + 14) := by
        unfold fp16Mag
        rw [Nat.mul_comm 524288, Nat.mul_assoc, Nat.mul_comm _ 524288, e19, e18, Nat.mul_assoc]
      rw [e]
      rw [Nat.mul_assoc (_ + 1), ← e29] at this
      exact this
    generalize fp16Man x * 16 / 2 ^ (15 - fp16Exp x) = q at *
    generalize 524288 * fp16Mag x = V at *
    omega

/-- 主分支里的 pf 随(指数, 尾数)单调不减。 -/
theorem expNeg_pf_mono {ex mx ey my : Nat} (hy : ey ≤ 30) (hmx : mx < 1024) (hmy : my < 1024)
    (h : ex < ey ∨ (ex = ey ∧ mx ≤ my)) :
    11819 * (1024 + mx) * 32 / 2 ^ (30 - ex) ≤ 11819 * (1024 + my) * 32 / 2 ^ (30 - ey) := by
  rcases h with h | ⟨h1, h2⟩
  · have e1 : 2 ^ (30 - ex) = 2 ^ (ey - ex) * 2 ^ (30 - ey) := two_pow_eq (by omega)
    have e2 : 2 ≤ 2 ^ (ey - ex) := by
      have := Nat.pow_le_pow_right (by omega : 0 < 2) (by omega : 1 ≤ ey - ex); omega
    rw [e1, ← Nat.div_div_eq_div_mul]
    apply Nat.div_le_div_right
    have : 11819 * (1024 + mx) * 32 / 2 ^ (ey - ex) ≤ 11819 * (1024 + mx) * 32 / 2 :=
      Nat.div_le_div_left e2 (by omega)
    omega
  · subst h1
    exact Nat.div_le_div_right (by omega)

/-- ★主分支单调:两个负数输入都走主分支、指数域都不到 31 时,|x| 越大(位型越大)输出越小(或相等)。 -/
theorem expNeg_main_mono (x y : Nat) (h1 : 43622 ≤ x) (h2 : x ≤ y) (h3 : y < 64512) :
    (expNeg y).1 ≤ (expNeg x).1 := by
  have hx : ¬ (x < 43622) := by omega
  have hy : ¬ (y < 43622) := by omega
  have ex0 : ¬ (x / 1024 % 32 = 0) := by omega
  have ey0 : ¬ (y / 1024 % 32 = 0) := by omega
  have ex30 : x / 1024 % 32 ≤ 30 := by omega
  have ey30 : y / 1024 % 32 ≤ 30 := by omega
  have pm := expNeg_pf_mono (ex := x / 1024 % 32) (ey := y / 1024 % 32) (mx := x % 1024) (my := y % 1024)
    ey30 (by omega) (by omega) (by omega)
  simp only [expNeg, fp16Man, fp16Exp, hx, hy, ex0, ey0, ex30, ey30, ↓reduceIte]
  generalize 11819 * (1024 + x % 1024) * 32 / 2 ^ (30 - x / 1024 % 32) = px at *
  generalize 11819 * (1024 + y % 1024) * 32 / 2 ^ (30 - y / 1024 % 32) = py at *
  split <;> split <;> omega

/-- ★具体的几个输入:
      · −0(0x8000)和 +0 → 253952(1.0);
      · 两支的交界:0xaa65(线性分支的最后一个)→ 253543(0.9750),0xaa66(主分支的第一个)→ 253032(0.9439),
        而 e^−0.05 = 0.9512;
      · 指数域 31(0xfc00,这个库读作 −65536)→ 253622(0.98),underflow = 0。 -/
theorem expNeg_points :
    expNeg 0x8000 = (253952, false) ∧ expNeg 0 = (253952, false) ∧
    expNeg 0xaa65 = (253543, false) ∧ expNeg 0xaa66 = (253032, false) ∧
    expNeg 0xfc00 = (253622, false) ∧ expNeg 0xfbff = (0, true) := by decide +kernel

/-! ## 带次正规数的 FP20 乘法器 -/

/-- common_fp_appx_extra3bit_fp20multfp20_out_fp20 的组合逻辑。
    次正规的操作数:隐含位 0,尾数只取高 3 位(下面两位是 11 时进 1),指数按 1。
    乘积最高的 1 落在 bit20..27 时规格化,否则当 0;结果指数 ≤ 0 时输出次正规数(尾数右移)。 -/
def mul20x (a b : Nat) : FpOut :=
  let ea := a / 8192 % 64
  let eb := b / 8192 % 64
  let ma := a % 8192
  let mb := b % 8192
  let fa := if ea = 0 then ma / 1024 * 1024 + (if ma / 256 % 4 = 3 then 1024 else 0) else 8192 + ma
  let fb := if eb = 0 then mb / 1024 * 1024 + (if mb / 256 % 4 = 3 then 1024 else 0) else 8192 + mb
  let xa : Int := if ea = 0 then -30 else (ea : Int) - 31
  let xb : Int := if eb = 0 then -30 else (eb : Int) - 31
  let P := fa * fb
  let k := msbIdx 28 P
  let et : Int := if 1048576 ≤ P then xa + xb + (k : Int) + 5 else 0
  let m0 := if 1048576 ≤ P then P / 2 ^ (k - 13) else 0
  let re : Int := if et ≤ 0 then 0 else et
  let rm := if et ≤ 0 then (if et ≤ -13 then 0 else m0 / 2 / 2 ^ (-et).toNat) else m0 % 8192
  let sN := if (decide (a / 524288 % 2 = 1) != decide (b / 524288 % 2 = 1)) then 524288 else 0
  let unf := decide (re = 0 ∧ rm = 0)
  let ovf := decide (63 ≤ re)
  ⟨if unf then sN else if ovf then sN + 62 * 8192 + 8191 else sN + re.toNat % 64 * 8192 + rm, ovf, unf⟩

/-- ★两个操作数都是正规数、结果指数在 1..62:带次正规数的乘法器与普通乘法器(mul20)输出相同。
    (操作数或结果是次正规数的情况只做了对拍,没有定理。) -/
theorem mul20x_eq_mul20 {a b : Nat} (ha : a / 8192 % 64 ≠ 0) (hb : b / 8192 % 64 ≠ 0)
    (h1 : 0 < mulE 8192 31 (dec20 a) (dec20 b)) (h2 : mulE 8192 31 (dec20 a) (dec20 b) ≤ 62) :
    (mul20x a b).out = (mul20 a b).out := by
  have hma : a % 8192 < 8192 := by omega
  have hmb : b % 8192 < 8192 := by omega
  have hea : a / 8192 % 64 < 64 := by omega
  have heb : b / 8192 % 64 < 64 := by omega
  have pl : 8192 * 8192 ≤ (8192 + a % 8192) * (8192 + b % 8192) := Nat.mul_le_mul (by omega) (by omega)
  have pu : (8192 + a % 8192) * (8192 + b % 8192) < 16384 * 16384 := Nat.mul_lt_mul'' (by omega) (by omega)
  have hu : ¬ (mulE 8192 31 (dec20 a) (dec20 b) ≤ 0) := by omega
  have ho : ¬ (2 * ((31 : Nat) : Int) + 1 ≤ mulE 8192 31 (dec20 a) (dec20 b)) := by omega
  have hz : ¬ ((dec20 a).e = 0 ∨ (dec20 b).e = 0) := by simp only [dec20]; omega
  have hbig : 1048576 ≤ (8192 + a % 8192) * (8192 + b % 8192) := by omega
  obtain ⟨k1, k2⟩ := msbIdx_spec (w := 28) (a := (8192 + a % 8192) * (8192 + b % 8192)) (by omega) (by omega)
  have hk : msbIdx 28 ((8192 + a % 8192) * (8192 + b % 8192)) = 26 ∨
      msbIdx 28 ((8192 + a % 8192) * (8192 + b % 8192)) = 27 := by
    have := pow_lt_imp k1 (by omega : (8192 + a % 8192) * (8192 + b % 8192) < 2 ^ 28)
    have := pow_lt_imp (by omega : 2 ^ 26 ≤ (8192 + a % 8192) * (8192 + b % 8192)) k2
    omega
  simp only [mul20, mulCore, hu, ho, hz, decide_false, Bool.false_eq_true, ↓reduceIte, enc20]
  simp only [mul20x, ha, hb, ↓reduceIte, hbig]
  unfold mulE at h1 h2 ⊢
  simp only [dec20] at h1 h2 ⊢
  obtain ⟨P, hP⟩ : ∃ P, (8192 + a % 8192) * (8192 + b % 8192) = P := ⟨_, rfl⟩
  obtain ⟨ea, hea'⟩ : ∃ ea, a / 8192 % 64 = ea := ⟨_, rfl⟩
  obtain ⟨eb, heb'⟩ : ∃ eb, b / 8192 % 64 = eb := ⟨_, rfl⟩
  obtain ⟨sx, hsx⟩ : ∃ sx, (decide (a / 524288 % 2 = 1) != decide (b / 524288 % 2 = 1)) = sx := ⟨_, rfl⟩
  simp only [hP, hea', heb', hsx] at pl pu hbig k1 k2 hk h1 h2 ha hb hea heb ⊢
  rcases hk with hk | hk
  · rw [hk] at k1 k2 ⊢
    have hc : ¬ (2 * 8192 * 8192 ≤ P) := by omega
    simp only [hc, ↓reduceIte] at h1 h2 ⊢
    have et : (ea : Int) - 31 + ((eb : Int) - 31) + ((26 : Nat) : Int) + 5 = (ea : Int) + eb - 31 := by omega
    have etn : ((ea : Int) + eb - ((31 : Nat) : Int) + 0) = (ea : Int) + eb - 31 := by omega
    rw [et, etn] at *
    have hle : ¬ ((ea : Int) + eb - 31 ≤ 0) := by omega
    have h63 : ¬ (63 ≤ (ea : Int) + eb - 31) := by omega
    have hre : ¬ ((ea : Int) + eb - 31 = 0 ∧ P / 2 ^ (26 - 13) % 8192 = 0) := by omega
    simp only [hle, h63, hre, decide_false, Bool.false_eq_true, ↓reduceIte]
    have : P / 2 ^ (26 - 13) = P / 8192 := rfl
    rw [this]
    omega
  · rw [hk] at k1 k2 ⊢
    have hc : 2 * 8192 * 8192 ≤ P := by omega
    simp only [hc, ↓reduceIte] at h1 h2 ⊢
    have et : (ea : Int) - 31 + ((eb : Int) - 31) + ((27 : Nat) : Int) + 5 = (ea : Int) + eb - 30 := by omega
    have etn : ((ea : Int) + eb - ((31 : Nat) : Int) + 1) = (ea : Int) + eb - 30 := by omega
    rw [et, etn] at *
    have hle : ¬ ((ea : Int) + eb - 30 ≤ 0) := by omega
    have h63 : ¬ (63 ≤ (ea : Int) + eb - 30) := by omega
    have hre : ¬ ((ea : Int) + eb - 30 = 0 ∧ P / 2 ^ (27 - 13) % 8192 = 0) := by omega
    simp only [hle, h63, hre, decide_false, Bool.false_eq_true, ↓reduceIte]
    have e1 : P / 2 ^ (27 - 13) = P / 16384 := rfl
    have e2 : P / (2 * 8192) = P / 16384 := rfl
    rw [e1, e2]
    omega

/-! ## 几个具体的输入 -/

/-- ★乘法器和加法器把指数域为 0 的操作数当 0、结果也不产生次正规数。几个具体输入(都在对拍向量的范围里,RTL 上一致):
      · 0x03ff × 0x7800:按数值是「最大的次正规数 × 32768」≈ 1.998,乘法器给 0;
      · 2^-14 × 2^-14:结果指数 ≤ 0,给 0,underflow = 1;
      · x + (−x):输出 0,符号取第一个操作数的(1.0 + (−1.0) = +0,(−1.0) + 1.0 = −0),underflow = 1;
      · 两个最小的次正规数相加:给 0;
      · 带次正规数的那个 FP20 乘法器:2^-33(次正规数)× 1.0 = 2^-33,普通的 FP20 乘法器给 0。 -/
theorem scalar_points :
    mul16 0x03ff 0x7800 = ⟨0, false, false⟩ ∧ fp16Val 0x03ff * fp16Val 0x7800 = 562400197607424 ∧
    mul16 0x0400 0x0400 = ⟨0, false, true⟩ ∧
    add16 0x3c00 0xbc00 = ⟨0, false, true⟩ ∧ add16 0xbc00 0x3c00 = ⟨0x8000, false, true⟩ ∧
    add16 0x0001 0x0001 = ⟨0, false, true⟩ ∧
    mul20x 0x00400 0x3e000 = ⟨0x00400, false, false⟩ ∧ mul20 0x00400 0x3e000 = ⟨0, false, true⟩ := by
  decide +kernel

end Aivado
