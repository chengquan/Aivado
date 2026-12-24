/-
FpLib.lean —— 把 FpSum.lean 的骨架套到浮点库的五个子库上(src/operator/common/fp):

  子库                    顶层模块                   算什么            W   G   D   C       和为 0 时的前导零
  FP16FP16_mac            common_fp_fp16fp16_mac_top           Σ a·b(N 路)     22  5   24  3+L     位宽−1
  FP16FP16_mac_21ACC      common_fp_fp16fp16_mac_21acc_top     Σ a·b(21 路)    22  5   24  3+5     位宽−1
  Tout_FP16_acc           common_fp_fp16_tout_acc              Σ x              11  8   2   17+L    0
  Tout_FP16_square_acc    common_fp_fp16_square_tout_acc       Σ x²             22  10  29  3+L     0
  Tout_FP20_acc           common_fp_fp20_tout_acc              Σ x(FP20)       14  5   18  1+L     位宽−1

(W = 每路尾数位宽,G = 保护位,L = log2(路数),C = RTL 指数公式里的常数,D = W+G+L−C。)

每个子库三样东西:
  · *Run   模型:解包 → 骨架;
  · *Hw    同一个模型,但右移量取自照 RTL 结构写的比较树(对拍时用它),并证明它等于 *Run;
  · *_error  输出与精确值(把输入位型按浮点数读出来、不丢任何位地算)的误差界。
第六个子库 FPCINT_mac(FP16 × INT4,带 scale)做法不同(全程补码、算术右移),这里没有。
-/
import AivadoFormal.FpSum

namespace Aivado

/-! ## 解包 -/

/-- FP16 {s[15], e[14:10], m[9:0]} 的符号位。 -/
def fp16Neg (x : Nat) : Bool := decide (x / 32768 % 2 = 1)
/-- 指数:指数域为 0 时按 1 算。 -/
def fp16Exp (x : Nat) : Nat := if x / 1024 % 32 = 0 then 1 else x / 1024 % 32
/-- 11 位尾数 {隐含位, m}:指数域为 0 时隐含位取 0。 -/
def fp16Man (x : Nat) : Nat := (if x / 1024 % 32 = 0 then 0 else 1024) + x % 1024
/-- 一个 FP16 位型代表的数,单位 2^-24(指数偏置 15)。指数域 31 不特殊对待。 -/
def fp16Val (x : Nat) : Int := sgn (fp16Neg x) (fp16Man x * 2 ^ (fp16Exp x - 1))

def fp20Neg (x : Nat) : Bool := decide (x / 524288 % 2 = 1)
def fp20Exp (x : Nat) : Nat := if x / 8192 % 64 = 0 then 1 else x / 8192 % 64
def fp20Man (x : Nat) : Nat := (if x / 8192 % 64 = 0 then 0 else 8192) + x % 8192

theorem fp16Man_lt (x : Nat) : fp16Man x < 2048 := by unfold fp16Man; split <;> omega
theorem fp16Exp_range (x : Nat) : 1 ≤ fp16Exp x ∧ fp16Exp x ≤ 31 := by unfold fp16Exp; split <;> omega
theorem fp20Man_lt (x : Nat) : fp20Man x < 16384 := by unfold fp20Man; split <;> omega
theorem fp20Exp_range (x : Nat) : 1 ≤ fp20Exp x ∧ fp20Exp x ≤ 63 := by unfold fp20Exp; split <;> omega

/-- `fp20Val`(FpSum.lean)用解包后的三个量写。 -/
theorem fp20Val_unpack (x : Nat) : fp20Val x = sgn (fp20Neg x) (fp20Man x * 2 ^ (fp20Exp x - 1)) := by
  unfold fp20Val fp20Neg fp20Man fp20Exp
  split <;> simp

theorem sgn_mul_sgn (x y : Bool) (u v : Nat) : sgn x u * sgn y v = sgn (x != y) (u * v) := by
  cases x <;> cases y <;> simp [sgn, Int.natCast_mul, Int.mul_neg, Int.neg_mul]

/-! ## 按路数选比较树 -/

/-- RTL 里按路数例化的那一棵:4 / 8 / 16 / 32 / 64 路,其余当 21 路(FFM_21ACC)。 -/
def cmpTree (n P : Nat) (e : Nat → Nat) : CmpOut :=
  if n = 4 then cmpN4 P e else if n = 8 then cmpN8 P e else if n = 16 then cmpN16 P e
  else if n = 32 then cmpN32 P e else if n = 64 then cmpN64 P e else cmpN21 P e

/-- 支持的路数。 -/
def LaneCount (n : Nat) : Prop := n = 4 ∨ n = 8 ∨ n = 16 ∨ n = 32 ∨ n = 64 ∨ n = 21

theorem cmpTree_ok {n P : Nat} {e : Nat → Nat} (hn : LaneCount n) (hP : 0 < P)
    (h : ∀ i, i < n → e i < P) : (cmpTree n P e).Ok n e := by
  rcases hn with rfl | rfl | rfl | rfl | rfl | rfl
  · exact cmpN4_ok h
  · exact cmpN8_ok hP h
  · exact cmpN16_ok hP h
  · exact cmpN32_ok hP h
  · exact cmpN64_ok hP h
  · exact cmpN21_ok hP h

/-! ## FP16FP16_mac / FP16FP16_mac_21ACC:Σ a·b -/

/-- 一路:符号异或、11×11 位尾数相乘、两个指数相加。vld = 0 时这一路按 0 处理。 -/
def ffmLane (vld : Bool) (a b : Nat) : Lane :=
  if vld then ⟨fp16Neg a != fp16Neg b, fp16Man a * fp16Man b, fp16Exp a + fp16Exp b⟩ else ⟨false, 0, 0⟩

def ffmLanes (vld : Bool) (a b : Nat → Nat) : Nat → Lane := fun i => ffmLane vld (a i) (b i)

def skFFM (L : Nat) : Sk := ⟨22, 5, L, 24, 3 + L, true⟩

/-- 模型:n 路(n ≤ 2^L)。common_fp_fp16fp16_mac_top 取 n = 2^L;common_fp_fp16fp16_mac_21acc_top 取 n = 21、L = 5。 -/
def ffmRun (L n : Nat) (vld : Bool) (a b : Nat → Nat) : FpOut := (skFFM L).run n (ffmLanes vld a b)

/-- 同一个模型,右移量取自 RTL 结构的比较树(6 位指数和)。 -/
def ffmHw (L n : Nat) (vld : Bool) (a b : Nat → Nat) : FpOut :=
  (skFFM L).runWith n (ffmLanes vld a b) (cmpTree n 64 (exs (ffmLanes vld a b)))

theorem ffmLane_ex_le (vld : Bool) (a b : Nat) : (ffmLane vld a b).ex ≤ 62 := by
  have := fp16Exp_range a
  have := fp16Exp_range b
  cases vld <;> simp only [ffmLane, ↓reduceIte, Bool.false_eq_true] <;> omega

/-- 乘积装得进 22 位(11 位 × 11 位)。 -/
theorem ffmLane_mag_lt (vld : Bool) (a b : Nat) : (ffmLane vld a b).mag < 2 ^ 22 := by
  have ha := fp16Man_lt a
  have hb := fp16Man_lt b
  cases vld
  · simp [ffmLane]
  · simp only [ffmLane, ↓reduceIte]
    have := Nat.mul_le_mul (Nat.le_of_lt_succ ha) (Nat.le_of_lt_succ hb)
    have e : (2 : Nat) ^ 22 = 4194304 := by decide
    omega

theorem ffm_wf (L n : Nat) (vld : Bool) (a b : Nat → Nat) (hn : n ≤ 2 ^ L) (hL : L ≤ 6) :
    (skFFM L).WF n (ffmLanes vld a b) where
  mag := fun i _ => ffmLane_mag_lt vld (a i) (b i)
  cnt := hn
  cd := by simp only [skFFM]; omega
  ow := by simp only [skFFM]; omega
  ex := fun i _ => by
    have := ffmLane_ex_le vld (a i) (b i)
    simp only [skFFM, ffmLanes]; omega
  c8 := by simp only [skFFM]; omega
  d8 := by simp only [skFFM]; omega

/-- 比较树给的右移量就是「最大指数和 − 该路指数和」;6 位装得下(指数和 ≤ 62)。 -/
theorem ffmHw_eq (L n : Nat) (vld : Bool) (a b : Nat → Nat) (hn : LaneCount n) :
    ffmHw L n vld a b = ffmRun L n vld a b :=
  (skFFM L).runWith_eq n _ _ (cmpTree_ok hn (by omega) (fun i _ => by
    have := ffmLane_ex_le vld (a i) (b i)
    show (ffmLane vld (a i) (b i)).ex < 64
    omega))

/-- 精确的点积:把每个 FP16 位型按浮点数读出来相乘再求和,不丢任何位。单位 2^-48。 -/
def dot16 (n : Nat) (a b : Nat → Nat) : Int := sumTo n (fun i => fp16Val (a i) * fp16Val (b i))

theorem ffm_exact (n : Nat) (a b : Nat → Nat) : exact n (ffmLanes true a b) = 4 * dot16 n a b := by
  unfold exact dot16
  rw [sumTo_mul_left]
  apply sumTo_congr
  intro i _
  obtain ⟨ha, -⟩ := fp16Exp_range (a i)
  obtain ⟨hb, -⟩ := fp16Exp_range (b i)
  simp only [ffmLanes, ffmLane, ↓reduceIte, fp16Val, sgn_mul_sgn]
  rw [show (4 : Int) = ((4 : Nat) : Int) from rfl, sgn_mul]
  congr 1
  have e : 2 ^ (fp16Exp (a i) + fp16Exp (b i)) = 2 ^ (fp16Exp (a i) - 1) * 2 ^ (fp16Exp (b i) - 1) * 4 := by
    rw [← Nat.pow_add, show (4 : Nat) = 2 ^ 2 from rfl, ← Nat.pow_add]; congr 1; omega
  rw [e]; grind

/-- 最大的指数和、加法树的和、和的最高位位置。 -/
abbrev ffmX (n : Nat) (a b : Nat → Nat) : Nat := maxTo n (exs (ffmLanes true a b))
abbrev ffmS (L n : Nat) (a b : Nat → Nat) : Int := (skFFM L).sum n (ffmLanes true a b)
abbrev ffmI (L n : Nat) (a b : Nat → Nat) : Nat := msbIdx (skFFM L).OW (ffmS L n a b).natAbs

/-- ★FP16×FP16 乘加的误差界(结果没有下溢、没有饱和时)。两边都按 2^-55 为单位:
        | 精确点积 − 输出 |  <  2^X · (路数 + 2^(i−13))
    X = 各路两个指数之和的最大值,i = 和的最高位位置。
    第一项:对阶丢的,每路不到 2^(X−55);第二项:输出自己的一个最低位。 -/
theorem ffm_error (L n : Nat) (a b : Nat → Nat) (hn : n ≤ 2 ^ L) (hL : L ≤ 6)
    (h0 : ffmS L n a b ≠ 0) (h1 : 24 < ffmX n a b + ffmI L n a b) (h2 : ffmX n a b + ffmI L n a b < 87) :
    -((2 ^ ffmX n a b * (n + 2 ^ (ffmI L n a b - 13)) : Nat) : Int) <
        128 * dot16 n a b - 4096 * fp20Val (ffmRun L n true a b).out ∧
      128 * dot16 n a b - 4096 * fp20Val (ffmRun L n true a b).out <
        ((2 ^ ffmX n a b * (n + 2 ^ (ffmI L n a b - 13)) : Nat) : Int) := by
  have h := (skFFM L).run_err n (ffmLanes true a b) (ffm_wf L n true a b hn hL) h0 h1 h2
  rw [ffm_exact] at h
  have e12 : (2 : Nat) ^ 12 = 4096 := by decide
  have eG : 2 ^ ((skFFM L).G + 12) = 131072 := by simp [skFFM]
  have eD : 2 ^ (skFFM L).D = 16777216 := rfl
  rw [eG, eD, Nat.pow_add, e12] at h
  have e : 2 ^ ffmX n a b * 4096 * (n + 2 ^ (ffmI L n a b - 13)) =
      4096 * (2 ^ ffmX n a b * (n + 2 ^ (ffmI L n a b - 13))) := by grind
  rw [e] at h
  unfold ffmRun
  generalize 2 ^ ffmX n a b * (n + 2 ^ (ffmI L n a b - 13)) = Z at *
  omega

/-- vld = 0:输出 0。 -/
theorem ffm_invalid (L n : Nat) (a b : Nat → Nat) : (ffmRun L n false a b).out = 0 := by
  have e : (skFFM L).sumWith n (ffmLanes false a b) (idealCmp n (ffmLanes false a b)) = 0 := by
    unfold Sk.sumWith
    rw [← sumTo_const_zero n]
    apply sumTo_congr
    intro i _
    simp [ffmLanes, ffmLane, Sk.aligned, sgn]
  simp only [ffmRun, Sk.run, Sk.runWith, e]
  exact (skFFM L).pack_zero _

/-! ## Tout_FP16_acc:Σ x -/

def taLane (vld : Bool) (x : Nat) : Lane :=
  if vld then ⟨fp16Neg x, fp16Man x, fp16Exp x⟩ else ⟨false, 0, 0⟩

def taLanes (vld : Bool) (x : Nat → Nat) : Nat → Lane := fun i => taLane vld (x i)

def skTA (L : Nat) : Sk := ⟨11, 8, L, 2, 17 + L, false⟩

def taRun (L n : Nat) (vld : Bool) (x : Nat → Nat) : FpOut := (skTA L).run n (taLanes vld x)

def taHw (L n : Nat) (vld : Bool) (x : Nat → Nat) : FpOut :=
  (skTA L).runWith n (taLanes vld x) (cmpTree n 32 (exs (taLanes vld x)))

theorem taLane_ex_le (vld : Bool) (x : Nat) : (taLane vld x).ex ≤ 31 := by
  have := fp16Exp_range x
  cases vld <;> simp only [taLane, ↓reduceIte, Bool.false_eq_true] <;> omega

theorem taLane_mag_lt (vld : Bool) (x : Nat) : (taLane vld x).mag < 2 ^ 11 := by
  have := fp16Man_lt x
  have e : (2 : Nat) ^ 11 = 2048 := by decide
  cases vld <;> simp only [taLane, ↓reduceIte, Bool.false_eq_true] <;> omega

theorem ta_wf (L n : Nat) (vld : Bool) (x : Nat → Nat) (hn : n ≤ 2 ^ L) (hL : L ≤ 6) :
    (skTA L).WF n (taLanes vld x) where
  mag := fun i _ => taLane_mag_lt vld (x i)
  cnt := hn
  cd := by simp only [skTA]; omega
  ow := by simp only [skTA]; omega
  ex := fun i _ => by
    have := taLane_ex_le vld (x i)
    simp only [skTA, taLanes]; omega
  c8 := by simp only [skTA]; omega
  d8 := by simp only [skTA]; omega

theorem taHw_eq (L n : Nat) (vld : Bool) (x : Nat → Nat) (hn : LaneCount n) :
    taHw L n vld x = taRun L n vld x :=
  (skTA L).runWith_eq n _ _ (cmpTree_ok hn (by omega) (fun i _ => by
    have := taLane_ex_le vld (x i)
    show (taLane vld (x i)).ex < 32
    omega))

/-- 精确的和,单位 2^-24。 -/
def sum16 (n : Nat) (x : Nat → Nat) : Int := sumTo n (fun i => fp16Val (x i))

theorem ta_exact (n : Nat) (x : Nat → Nat) : exact n (taLanes true x) = 2 * sum16 n x := by
  unfold exact sum16
  rw [sumTo_mul_left]
  apply sumTo_congr
  intro i _
  obtain ⟨hx, -⟩ := fp16Exp_range (x i)
  simp only [taLanes, taLane, ↓reduceIte, fp16Val]
  rw [show (2 : Int) = ((2 : Nat) : Int) from rfl, sgn_mul]
  congr 1
  have e : 2 ^ fp16Exp (x i) = 2 ^ (fp16Exp (x i) - 1) * 2 := by
    rw [← Nat.pow_succ]; congr 1; omega
  rw [e, Nat.mul_assoc]

abbrev taX (n : Nat) (x : Nat → Nat) : Nat := maxTo n (exs (taLanes true x))
abbrev taS (L n : Nat) (x : Nat → Nat) : Int := (skTA L).sum n (taLanes true x)
abbrev taI (L n : Nat) (x : Nat → Nat) : Nat := msbIdx (skTA L).OW (taS L n x).natAbs

/-- ★FP16 累加的误差界(单位 2^-43):| 精确和 − 输出 | < 1024 · 2^X · (路数 + 2^(i−13))。
    X = 最大指数,i = 和的最高位位置;每路对阶丢的不到 2^(X−33),外加输出自己的一个最低位。 -/
theorem ta_error (L n : Nat) (x : Nat → Nat) (hn : n ≤ 2 ^ L) (hL : L ≤ 6)
    (h0 : taS L n x ≠ 0) (h1 : 2 < taX n x + taI L n x) (h2 : taX n x + taI L n x < 65) :
    -((1024 * (2 ^ taX n x * (n + 2 ^ (taI L n x - 13))) : Nat) : Int) <
        524288 * sum16 n x - fp20Val (taRun L n true x).out ∧
      524288 * sum16 n x - fp20Val (taRun L n true x).out <
        ((1024 * (2 ^ taX n x * (n + 2 ^ (taI L n x - 13))) : Nat) : Int) := by
  have h := (skTA L).run_err n (taLanes true x) (ta_wf L n true x hn hL) h0 h1 h2
  rw [ta_exact] at h
  have e12 : (2 : Nat) ^ 12 = 4096 := by decide
  have eG : 2 ^ ((skTA L).G + 12) = 1048576 := by simp [skTA]
  have eD : 2 ^ (skTA L).D = 4 := rfl
  rw [eG, eD, Nat.pow_add, e12] at h
  have e : 2 ^ taX n x * 4096 * (n + 2 ^ (taI L n x - 13)) =
      4096 * (2 ^ taX n x * (n + 2 ^ (taI L n x - 13))) := by grind
  rw [e] at h
  unfold taRun
  generalize 2 ^ taX n x * (n + 2 ^ (taI L n x - 13)) = Z at *
  omega

/-! ## Tout_FP16_square_acc:Σ x² -/

/-- 一路:尾数自乘(22 位),指数翻倍,符号丢掉。 -/
def tsaLane (vld : Bool) (x : Nat) : Lane :=
  if vld then ⟨false, fp16Man x * fp16Man x, 2 * fp16Exp x⟩ else ⟨false, 0, 0⟩

def tsaLanes (vld : Bool) (x : Nat → Nat) : Nat → Lane := fun i => tsaLane vld (x i)

def skTSA (L : Nat) : Sk := ⟨22, 10, L, 29, 3 + L, false⟩

def tsaRun (L n : Nat) (vld : Bool) (x : Nat → Nat) : FpOut := (skTSA L).run n (tsaLanes vld x)

/-- RTL 是对「没翻倍的指数」(5 位)求最大值和差,再把差乘 2、把最大值乘 2。 -/
def dblCmp (c : CmpOut) : CmpOut := ⟨2 * c.mx, fun i => 2 * c.sh i⟩

theorem maxTo_dbl (n : Nat) (e : Nat → Nat) : maxTo n (fun i => 2 * e i) = 2 * maxTo n e := by
  induction n with
  | zero => rfl
  | succ n ih => simp only [maxTo, ih]; omega

theorem dblCmp_ok {c : CmpOut} {n : Nat} {e : Nat → Nat} (h : c.Ok n e) :
    (dblCmp c).Ok n (fun i => 2 * e i) := by
  obtain ⟨hm, hs⟩ := h
  refine ⟨by simp only [dblCmp, hm, maxTo_dbl], fun i hi => ?_⟩
  simp only [dblCmp, hs i hi, maxTo_dbl]; omega

def tsaHw (L n : Nat) (vld : Bool) (x : Nat → Nat) : FpOut :=
  (skTSA L).runWith n (tsaLanes vld x) (dblCmp (cmpTree n 32 (exs (taLanes vld x))))

theorem tsaLane_ex (vld : Bool) (x : Nat) : (tsaLane vld x).ex = 2 * (taLane vld x).ex := by
  cases vld <;> simp [tsaLane, taLane]

theorem tsaLane_mag_lt (vld : Bool) (x : Nat) : (tsaLane vld x).mag < 2 ^ 22 := by
  have hx := fp16Man_lt x
  cases vld
  · simp [tsaLane]
  · simp only [tsaLane, ↓reduceIte]
    have := Nat.mul_le_mul (Nat.le_of_lt_succ hx) (Nat.le_of_lt_succ hx)
    have e : (2 : Nat) ^ 22 = 4194304 := by decide
    omega

theorem tsa_wf (L n : Nat) (vld : Bool) (x : Nat → Nat) (hn : n ≤ 2 ^ L) (hL : L ≤ 6) :
    (skTSA L).WF n (tsaLanes vld x) where
  mag := fun i _ => tsaLane_mag_lt vld (x i)
  cnt := hn
  cd := by simp only [skTSA]; omega
  ow := by simp only [skTSA]; omega
  ex := fun i _ => by
    have := taLane_ex_le vld (x i)
    have := tsaLane_ex vld (x i)
    simp only [skTSA, tsaLanes]; omega
  c8 := by simp only [skTSA]; omega
  d8 := by simp only [skTSA]; omega

/-- 翻倍后的右移量最大 60,6 位装得下;最大值乘 2 就是翻倍后指数的最大值。 -/
theorem tsaHw_eq (L n : Nat) (vld : Bool) (x : Nat → Nat) (hn : LaneCount n) :
    tsaHw L n vld x = tsaRun L n vld x := by
  have hc : (cmpTree n 32 (exs (taLanes vld x))).Ok n (exs (taLanes vld x)) :=
    cmpTree_ok hn (by omega) (fun i _ => by
      have := taLane_ex_le vld (x i)
      show (taLane vld (x i)).ex < 32
      omega)
  have he : exs (tsaLanes vld x) = fun i => 2 * exs (taLanes vld x) i := by
    funext i; exact tsaLane_ex vld (x i)
  exact (skTSA L).runWith_eq n _ _ (he ▸ dblCmp_ok hc)

/-- 翻倍后的右移量不超过 62:RTL 给它留的 6 位装得下。 -/
theorem tsa_shift_le (n : Nat) (vld : Bool) (x : Nat → Nat) (hn : LaneCount n) (i : Nat) (hi : i < n) :
    (dblCmp (cmpTree n 32 (exs (taLanes vld x)))).sh i ≤ 62 := by
  have hc : (cmpTree n 32 (exs (taLanes vld x))).Ok n (exs (taLanes vld x)) :=
    cmpTree_ok hn (by omega) (fun i _ => by
      have := taLane_ex_le vld (x i)
      show (taLane vld (x i)).ex < 32
      omega)
  have hm : maxTo n (exs (taLanes vld x)) ≤ 31 :=
    maxTo_le (fun j _ => taLane_ex_le vld (x j))
  simp only [dblCmp, hc.2 i hi]
  omega

/-- 精确的平方和,单位 2^-48。 -/
def sq16 (n : Nat) (x : Nat → Nat) : Int := sumTo n (fun i => fp16Val (x i) * fp16Val (x i))

theorem tsa_exact (n : Nat) (x : Nat → Nat) : exact n (tsaLanes true x) = 4 * sq16 n x := by
  unfold exact sq16
  rw [sumTo_mul_left]
  apply sumTo_congr
  intro i _
  obtain ⟨hx, -⟩ := fp16Exp_range (x i)
  simp only [tsaLanes, tsaLane, ↓reduceIte, fp16Val, sgn_mul_sgn, bne_self_eq_false]
  rw [show (4 : Int) = ((4 : Nat) : Int) from rfl, sgn_mul]
  congr 1
  have e : 2 ^ (2 * fp16Exp (x i)) = 2 ^ (fp16Exp (x i) - 1) * 2 ^ (fp16Exp (x i) - 1) * 4 := by
    rw [← Nat.pow_add, show (4 : Nat) = 2 ^ 2 from rfl, ← Nat.pow_add]; congr 1; omega
  rw [e]; grind

abbrev tsaX (n : Nat) (x : Nat → Nat) : Nat := maxTo n (exs (tsaLanes true x))
abbrev tsaS (L n : Nat) (x : Nat → Nat) : Int := (skTSA L).sum n (tsaLanes true x)
abbrev tsaI (L n : Nat) (x : Nat → Nat) : Nat := msbIdx (skTSA L).OW (tsaS L n x).natAbs

/-- ★FP16 平方和的误差界(单位 2^-60):| 精确平方和 − 输出 | < 2^X · (路数 + 2^(i−13))。
    X = 最大指数的两倍,i = 和的最高位位置。 -/
theorem tsa_error (L n : Nat) (x : Nat → Nat) (hn : n ≤ 2 ^ L) (hL : L ≤ 6)
    (h0 : tsaS L n x ≠ 0) (h1 : 29 < tsaX n x + tsaI L n x) (h2 : tsaX n x + tsaI L n x < 92) :
    -((2 ^ tsaX n x * (n + 2 ^ (tsaI L n x - 13)) : Nat) : Int) <
        4096 * sq16 n x - 131072 * fp20Val (tsaRun L n true x).out ∧
      4096 * sq16 n x - 131072 * fp20Val (tsaRun L n true x).out <
        ((2 ^ tsaX n x * (n + 2 ^ (tsaI L n x - 13)) : Nat) : Int) := by
  have h := (skTSA L).run_err n (tsaLanes true x) (tsa_wf L n true x hn hL) h0 h1 h2
  rw [tsa_exact] at h
  have e12 : (2 : Nat) ^ 12 = 4096 := by decide
  have eG : 2 ^ ((skTSA L).G + 12) = 4194304 := by simp [skTSA]
  have eD : 2 ^ (skTSA L).D = 536870912 := rfl
  rw [eG, eD, Nat.pow_add, e12] at h
  have e : 2 ^ tsaX n x * 4096 * (n + 2 ^ (tsaI L n x - 13)) =
      4096 * (2 ^ tsaX n x * (n + 2 ^ (tsaI L n x - 13))) := by grind
  rw [e] at h
  unfold tsaRun
  generalize 2 ^ tsaX n x * (n + 2 ^ (tsaI L n x - 13)) = Z at *
  omega

/-- 平方和不会是负的:输出的符号位恒为 0。 -/
theorem tsa_nonneg (L n : Nat) (vld : Bool) (x : Nat → Nat) : 0 ≤ (skTSA L).sum n (tsaLanes vld x) := by
  have := sumTo_ge n (fun i => sgn (tsaLanes vld x i).neg
    ((skTSA L).aligned ((idealCmp n (tsaLanes vld x)).sh i) (tsaLanes vld x i))) 0 (fun i _ => by
      have : (tsaLanes vld x i).neg = false := by cases vld <;> simp [tsaLanes, tsaLane]
      simp only [this, sgn, Bool.false_eq_true, ↓reduceIte]; omega)
  simp only [Int.mul_zero] at this
  exact this

/-! ## Tout_FP20_acc:Σ x(FP20 输入) -/

def ftaLane (vld : Bool) (x : Nat) : Lane :=
  if vld then ⟨fp20Neg x, fp20Man x, fp20Exp x⟩ else ⟨false, 0, 0⟩

def ftaLanes (vld : Bool) (x : Nat → Nat) : Nat → Lane := fun i => ftaLane vld (x i)

def skFTA (L : Nat) : Sk := ⟨14, 5, L, 18, 1 + L, true⟩

def ftaRun (L n : Nat) (vld : Bool) (x : Nat → Nat) : FpOut := (skFTA L).run n (ftaLanes vld x)

def ftaHw (L n : Nat) (vld : Bool) (x : Nat → Nat) : FpOut :=
  (skFTA L).runWith n (ftaLanes vld x) (cmpTree n 64 (exs (ftaLanes vld x)))

theorem ftaLane_ex_le (vld : Bool) (x : Nat) : (ftaLane vld x).ex ≤ 63 := by
  have := fp20Exp_range x
  cases vld <;> simp only [ftaLane, ↓reduceIte, Bool.false_eq_true] <;> omega

theorem ftaLane_mag_lt (vld : Bool) (x : Nat) : (ftaLane vld x).mag < 2 ^ 14 := by
  have := fp20Man_lt x
  have e : (2 : Nat) ^ 14 = 16384 := by decide
  cases vld <;> simp only [ftaLane, ↓reduceIte, Bool.false_eq_true] <;> omega

theorem fta_wf (L n : Nat) (vld : Bool) (x : Nat → Nat) (hn : n ≤ 2 ^ L) (hL : L ≤ 6) :
    (skFTA L).WF n (ftaLanes vld x) where
  mag := fun i _ => ftaLane_mag_lt vld (x i)
  cnt := hn
  cd := by simp only [skFTA]; omega
  ow := by simp only [skFTA]; omega
  ex := fun i _ => by
    have := ftaLane_ex_le vld (x i)
    simp only [skFTA, ftaLanes]; omega
  c8 := by simp only [skFTA]; omega
  d8 := by simp only [skFTA]; omega

theorem ftaHw_eq (L n : Nat) (vld : Bool) (x : Nat → Nat) (hn : LaneCount n) :
    ftaHw L n vld x = ftaRun L n vld x :=
  (skFTA L).runWith_eq n _ _ (cmpTree_ok hn (by omega) (fun i _ => by
    have := ftaLane_ex_le vld (x i)
    show (ftaLane vld (x i)).ex < 64
    omega))

/-- 精确的和,单位 2^-43。 -/
def sum20 (n : Nat) (x : Nat → Nat) : Int := sumTo n (fun i => fp20Val (x i))

theorem fta_exact (n : Nat) (x : Nat → Nat) : exact n (ftaLanes true x) = 2 * sum20 n x := by
  unfold exact sum20
  rw [sumTo_mul_left]
  apply sumTo_congr
  intro i _
  obtain ⟨hx, -⟩ := fp20Exp_range (x i)
  simp only [ftaLanes, ftaLane, ↓reduceIte, fp20Val_unpack]
  rw [show (2 : Int) = ((2 : Nat) : Int) from rfl, sgn_mul]
  congr 1
  have e : 2 ^ fp20Exp (x i) = 2 ^ (fp20Exp (x i) - 1) * 2 := by
    rw [← Nat.pow_succ]; congr 1; omega
  rw [e, Nat.mul_assoc]

abbrev ftaX (n : Nat) (x : Nat → Nat) : Nat := maxTo n (exs (ftaLanes true x))
abbrev ftaS (L n : Nat) (x : Nat → Nat) : Int := (skFTA L).sum n (ftaLanes true x)
abbrev ftaI (L n : Nat) (x : Nat → Nat) : Nat := msbIdx (skFTA L).OW (ftaS L n x).natAbs

/-- ★FP20 累加的误差界(单位 2^-49):| 精确和 − 输出 | < 2^X · (路数 + 2^(i−13))。 -/
theorem fta_error (L n : Nat) (x : Nat → Nat) (hn : n ≤ 2 ^ L) (hL : L ≤ 6)
    (h0 : ftaS L n x ≠ 0) (h1 : 18 < ftaX n x + ftaI L n x) (h2 : ftaX n x + ftaI L n x < 81) :
    -((2 ^ ftaX n x * (n + 2 ^ (ftaI L n x - 13)) : Nat) : Int) <
        64 * sum20 n x - 64 * fp20Val (ftaRun L n true x).out ∧
      64 * sum20 n x - 64 * fp20Val (ftaRun L n true x).out <
        ((2 ^ ftaX n x * (n + 2 ^ (ftaI L n x - 13)) : Nat) : Int) := by
  have h := (skFTA L).run_err n (ftaLanes true x) (fta_wf L n true x hn hL) h0 h1 h2
  rw [fta_exact] at h
  have e12 : (2 : Nat) ^ 12 = 4096 := by decide
  have eG : 2 ^ ((skFTA L).G + 12) = 131072 := by simp [skFTA]
  have eD : 2 ^ (skFTA L).D = 262144 := rfl
  rw [eG, eD, Nat.pow_add, e12] at h
  have e : 2 ^ ftaX n x * 4096 * (n + 2 ^ (ftaI L n x - 13)) =
      4096 * (2 ^ ftaX n x * (n + 2 ^ (ftaI L n x - 13))) := by grind
  rw [e] at h
  unfold ftaRun
  generalize 2 ^ ftaX n x * (n + 2 ^ (ftaI L n x - 13)) = Z at *
  omega

/-! ## 模型里看到的两件事(具体的输入) -/

/-- 取表里第 i 个数,没有就是 0。 -/
def lanesOf (l : List Nat) : Nat → Nat := fun i => l.getD i 0

/-- ★一路的乘积是 0,它的指数照样参加「求最大指数」:
    a = [0, 2^-13, 0, 0]、b = [32768, 2^-13, 0, 0],精确的点积是 2^-26(不是 0),硬件给 0 ——
    第 0 路 0 × 32768 的指数和是 31,把第 1 路整个右移出去了。
    把 b 的第 0 路也换成 0,硬件就给出准确的 2^-26。 -/
theorem ffm_zero_lane_masks :
    ffmRun 2 4 true (lanesOf [0x0000, 0x0800, 0, 0]) (lanesOf [0x7800, 0x0800, 0, 0]) = ⟨0, false, false⟩ ∧
    dot16 4 (lanesOf [0x0000, 0x0800, 0, 0]) (lanesOf [0x7800, 0x0800, 0, 0]) = 4194304 ∧
    ffmRun 2 4 true (lanesOf [0x0000, 0x0800, 0, 0]) (lanesOf [0x0000, 0x0800, 0, 0]) = ⟨40960, false, false⟩ ∧
    32 * fp20Val 40960 = 4194304 := by decide +kernel

/-- 和恰好为 0 时输出是 0,但 underflow 标志可能是 1(RTL 注释里写了;调用处都没有用这两个标志):
    2^-3 × 2^-3 − 2^-3 × 2^-3。 -/
theorem ffm_zero_sum_sets_underflow :
    ffmRun 2 4 true (lanesOf [0x3000, 0x3000, 0, 0]) (lanesOf [0x3000, 0xB000, 0, 0]) = ⟨0, false, true⟩ := by
  decide +kernel

end Aivado
