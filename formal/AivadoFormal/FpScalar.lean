/-
FpScalar.lean —— 浮点库根目录里的两输入乘法器和加法器(src/operator/common/fp/appx_*.v)。

  common_fp_appx_fp16multfp16_out_fp16(_comb)     两个 FP16 相乘,截断
  common_fp_appx_fp20multfp20_out_fp20(_comb)     两个 FP20 相乘,截断
  common_fp_appx_fp16addfp16_out_fp16(_comb)      两个 FP16 相加,1 个保护位,截断
  common_fp_appx_fp20addfp20_out_fp20(_comb)      两个 FP20 相加,同一套做法

FP16 和 FP20 的两份 RTL 只差位宽,所以模型和证明按「尾数的权 M、指数偏置 B」写一遍:
    FP16:M = 1024、B = 15(加法器里和的位宽 W = 13)
    FP20:M = 8192、B = 31(W = 16)
先在「拆成三个域的数」(Fp)上证,再包成位型(mul16 / add16 / mul20 / add20),对拍用的是位型那一层。

证明了什么(都是「结果指数在 1..2B 之间」这种正常情况;下溢 / 饱和 / 操作数指数域为 0 的行为直接写在模型里):
  · mulCore_val —— 乘法器的输出 = 精确乘积按截断保留 M 那么多位有效数字:输出 ≤ 精确值 < 输出 + 输出自己的一个最低位;
  · addCore_err —— 加法器的输出与精确和之差 < 对阶丢的(不到大数最低位的一半)+ 输出自己的一个最低位。
两个模块都把指数域为 0 的操作数(零和次正规数)当 0;「精确值」也按这个读法算(Fp.valN)。
-/
import AivadoFormal.FpLib

namespace Aivado

/-- 拆成三个域的浮点数:符号、指数域、尾数域。 -/
structure Fp where
  s : Bool
  e : Nat
  m : Nat
  deriving DecidableEq, Repr

/-- 带隐含位的尾数;指数域为 0 时取 0(这两类模块对零和次正规数的读法)。 -/
def Fp.frac (M : Nat) (x : Fp) : Nat := if x.e = 0 then 0 else M + x.m
/-- 绝对值,单位是「指数域为 1 时尾数最低位的权」。指数域为 0 的当 0。 -/
def Fp.magN (M : Nat) (x : Fp) : Nat := x.frac M * 2 ^ (x.e - 1)
/-- 带符号的数值。 -/
def Fp.valN (M : Nat) (x : Fp) : Int := sgn x.s (x.magN M)

/-- 一个结果和两个标志。 -/
structure FpR where
  r : Fp
  ovf : Bool
  unf : Bool

theorem Fp.frac_lt {M : Nat} {x : Fp} (h : x.m < M) : x.frac M < 2 * M := by
  unfold Fp.frac; split <;> omega

theorem Fp.frac_pos {M : Nat} {x : Fp} (h : x.e ≠ 0) : x.frac M = M + x.m := by
  simp [Fp.frac, h]

theorem Fp.frac_zero {M : Nat} {x : Fp} (h : x.e = 0) : x.frac M = 0 := by
  simp [Fp.frac, h]

theorem two_pow_eq {n a b : Nat} (h : n = a + b) : 2 ^ n = 2 ^ a * 2 ^ b := by
  subst h; exact Nat.pow_add 2 a b

theorem two_pow_eq2 {n a b : Nat} (h : n = a + b + 1) : 2 ^ n = 2 * (2 ^ a * 2 ^ b) := by
  subst h; rw [Nat.pow_succ, Nat.pow_add, Nat.mul_comm]

/-- 整除的两头:商 × 除数 ≤ 被除数 < (商 + 1) × 除数。 -/
theorem div_bracket (P d : Nat) (hd : 0 < d) : P / d * d ≤ P ∧ P < (P / d + 1) * d :=
  ⟨Nat.div_mul_le_self P d, (Nat.div_lt_iff_lt_mul hd).mp (Nat.lt_succ_self _)⟩

/-! ## 乘法器 -/

/-- 结果指数(RTL 里是 7 / 8 位有符号数;范围 −B..2(2B+1)−B+1,装得下,这里直接用整数)。
    两个带隐含位的尾数相乘,最高位进位时指数多加 1。 -/
def mulE (M B : Nat) (a b : Fp) : Int :=
  (a.e : Int) + b.e - B + (if 2 * M * M ≤ (M + a.m) * (M + b.m) then 1 else 0)

/-- appx_FPxxmultFPxx_out_FPxx 的组合逻辑。
    尾数:{1, m} × {1, m},最高位为 1 时取它下面的 M 那么多位,否则再往下错一位;不舍入。
    指数 ≤ 0 → {s, 0, 0};≥ 2B+1 → {s, 2B, 全 1};任一操作数的指数域为 0 → 全 0(符号也清掉)。
    两个标志只按指数算,不看操作数的指数域是不是 0。 -/
def mulCore (M B : Nat) (a b : Fp) : FpR :=
  let P := (M + a.m) * (M + b.m)
  let e := mulE M B a b
  let m := if 2 * M * M ≤ P then P / (2 * M) % M else P / M % M
  let s := a.s != b.s
  let unf := decide (e ≤ 0)
  let ovf := decide (2 * (B : Int) + 1 ≤ e)
  let r : Fp := if unf then ⟨s, 0, 0⟩ else if ovf then ⟨s, 2 * B, M - 1⟩ else ⟨s, e.toNat, m⟩
  ⟨if a.e = 0 ∨ b.e = 0 then ⟨false, 0, 0⟩ else r, ovf, unf⟩

/-- ★乘法器(两个操作数都是正规数、结果指数在 1..2B):
      符号 = 两个符号的异或;结果指数 = mulE;
      输出 ≤ 精确乘积 < 输出 + 输出自己的一个最低位   (两边乘上 M·2^(B−1) 换到同一个单位)。
    也就是:精确乘积只保留最高的 log2(M)+1 位,其余截掉;没有别的误差。 -/
theorem mulCore_val {M B : Nat} {a b : Fp} (hM : 0 < M) (hB : 1 ≤ B) (ha : a.m < M) (hb : b.m < M)
    (ea : a.e ≠ 0) (eb : b.e ≠ 0) (h1 : 0 < mulE M B a b) (h2 : mulE M B a b ≤ 2 * (B : Int)) :
    (mulCore M B a b).r.s = (a.s != b.s) ∧ ((mulCore M B a b).r.e : Int) = mulE M B a b ∧
    (mulCore M B a b).r.m < M ∧
    (mulCore M B a b).r.magN M * (M * 2 ^ (B - 1)) ≤ a.magN M * b.magN M ∧
    a.magN M * b.magN M <
      ((mulCore M B a b).r.magN M + 2 ^ ((mulCore M B a b).r.e - 1)) * (M * 2 ^ (B - 1)) := by
  have hu : ¬ (mulE M B a b ≤ 0) := by omega
  have ho : ¬ (2 * (B : Int) + 1 ≤ mulE M B a b) := by omega
  have hz : ¬ (a.e = 0 ∨ b.e = 0) := by omega
  have hr : (mulCore M B a b).r = ⟨a.s != b.s, (mulE M B a b).toNat,
      if 2 * M * M ≤ (M + a.m) * (M + b.m) then (M + a.m) * (M + b.m) / (2 * M) % M
      else (M + a.m) * (M + b.m) / M % M⟩ := by
    simp only [mulCore, hu, ho, hz, decide_false, Bool.false_eq_true, ↓reduceIte]
  rw [hr]
  have hmag : a.magN M * b.magN M = (M + a.m) * (M + b.m) * (2 ^ (a.e - 1) * 2 ^ (b.e - 1)) := by
    simp only [Fp.magN, Fp.frac_pos ea, Fp.frac_pos eb]; grind
  rw [hmag]
  have pl : M * M ≤ (M + a.m) * (M + b.m) := Nat.mul_le_mul (by omega) (by omega)
  have pu : (M + a.m) * (M + b.m) < 2 * M * (2 * M) := Nat.mul_lt_mul'' (by omega) (by omega)
  have ea1 : 1 ≤ a.e := by omega
  have eb1 : 1 ≤ b.e := by omega
  by_cases hc : 2 * M * M ≤ (M + a.m) * (M + b.m)
  · have he : mulE M B a b = (a.e : Int) + b.e - B + 1 := by simp only [mulE, hc, ↓reduceIte]
    simp only [hc, ↓reduceIte]
    generalize hre : (mulE M B a b).toNat = re
    have hre' : re + B = a.e + b.e + 1 := by omega
    obtain ⟨l1, l2⟩ := div_bracket ((M + a.m) * (M + b.m)) (2 * M) (by omega)
    have s1 : M ≤ (M + a.m) * (M + b.m) / (2 * M) :=
      (Nat.le_div_iff_mul_le (by omega)).mpr (by
        have : M * (2 * M) = 2 * M * M := by grind
        omega)
    have s2 : (M + a.m) * (M + b.m) / (2 * M) < 2 * M := (Nat.div_lt_iff_lt_mul (by omega)).mpr pu
    generalize (M + a.m) * (M + b.m) = P at *
    generalize P / (2 * M) = sig at *
    have hm : sig % M = sig - M := by rw [Nat.mod_eq_sub_mod s1, Nat.mod_eq_of_lt (by omega)]
    have hre0 : re ≠ 0 := by omega
    have eE : 2 ^ (re - 1) * 2 ^ (B - 1) = 2 * (2 ^ (a.e - 1) * 2 ^ (b.e - 1)) := by
      rw [← Nat.pow_add]; exact two_pow_eq2 (by omega)
    have hT : 0 < 2 ^ (a.e - 1) * 2 ^ (b.e - 1) := Nat.mul_pos (Nat.two_pow_pos _) (Nat.two_pow_pos _)
    have hfr : M + (sig - M) = sig := by omega
    refine ⟨by first | rfl | trivial, by omega, by rw [hm]; omega, ?_, ?_⟩
    · simp only [Fp.magN, Fp.frac, hre0, ↓reduceIte, hm, hfr]
      generalize 2 ^ (a.e - 1) * 2 ^ (b.e - 1) = T at *
      generalize 2 ^ (re - 1) = E at *
      generalize 2 ^ (B - 1) = F at *
      have g : sig * E * (M * F) = sig * (2 * M) * T := by
        calc sig * E * (M * F) = sig * M * (E * F) := by grind
          _ = sig * (2 * M) * T := by rw [eE]; grind
      rw [g]; exact Nat.mul_le_mul_right T l1
    · simp only [Fp.magN, Fp.frac, hre0, ↓reduceIte, hm, hfr]
      generalize 2 ^ (a.e - 1) * 2 ^ (b.e - 1) = T at *
      generalize 2 ^ (re - 1) = E at *
      generalize 2 ^ (B - 1) = F at *
      have g : (sig * E + E) * (M * F) = (sig + 1) * (2 * M) * T := by
        calc (sig * E + E) * (M * F) = (sig + 1) * M * (E * F) := by grind
          _ = (sig + 1) * (2 * M) * T := by rw [eE]; grind
      rw [g]; exact (Nat.mul_lt_mul_right hT).mpr l2
  · have he : mulE M B a b = (a.e : Int) + b.e - B := by simp only [mulE, hc, ↓reduceIte]; omega
    simp only [hc, ↓reduceIte]
    generalize hre : (mulE M B a b).toNat = re
    have hre' : re + B = a.e + b.e := by omega
    obtain ⟨l1, l2⟩ := div_bracket ((M + a.m) * (M + b.m)) M hM
    have s1 : M ≤ (M + a.m) * (M + b.m) / M := (Nat.le_div_iff_mul_le hM).mpr pl
    have s2 : (M + a.m) * (M + b.m) / M < 2 * M :=
      (Nat.div_lt_iff_lt_mul hM).mpr (by
        have : 2 * M * M = 2 * M * M := rfl
        omega)
    generalize (M + a.m) * (M + b.m) = P at *
    generalize P / M = sig at *
    have hm : sig % M = sig - M := by rw [Nat.mod_eq_sub_mod s1, Nat.mod_eq_of_lt (by omega)]
    have hre0 : re ≠ 0 := by omega
    have eE : 2 ^ (re - 1) * 2 ^ (B - 1) = 2 ^ (a.e - 1) * 2 ^ (b.e - 1) := by
      rw [← Nat.pow_add]; exact two_pow_eq (by omega)
    have hT : 0 < 2 ^ (a.e - 1) * 2 ^ (b.e - 1) := Nat.mul_pos (Nat.two_pow_pos _) (Nat.two_pow_pos _)
    have hfr : M + (sig - M) = sig := by omega
    refine ⟨by first | rfl | trivial, by omega, by rw [hm]; omega, ?_, ?_⟩
    · simp only [Fp.magN, Fp.frac, hre0, ↓reduceIte, hm, hfr]
      generalize 2 ^ (a.e - 1) * 2 ^ (b.e - 1) = T at *
      generalize 2 ^ (re - 1) = E at *
      generalize 2 ^ (B - 1) = F at *
      have g : sig * E * (M * F) = sig * M * T := by
        calc sig * E * (M * F) = sig * M * (E * F) := by grind
          _ = sig * M * T := by rw [eE]
      rw [g]; exact Nat.mul_le_mul_right T l1
    · simp only [Fp.magN, Fp.frac, hre0, ↓reduceIte, hm, hfr]
      generalize 2 ^ (a.e - 1) * 2 ^ (b.e - 1) = T at *
      generalize 2 ^ (re - 1) = E at *
      generalize 2 ^ (B - 1) = F at *
      have g : (sig * E + E) * (M * F) = (sig + 1) * M * T := by
        calc (sig * E + E) * (M * F) = (sig + 1) * M * (E * F) := by grind
          _ = (sig + 1) * M * T := by rw [eE]
      rw [g]; exact (Nat.mul_lt_mul_right hT).mpr l2

/-! ## 加法器 -/

/-- 对阶后的两个尾数做加 / 减得到的绝对值:{frac, 1 个保护位} 右移「到大指数的差」,移出去的丢掉。 -/
def addR (M : Nat) (a b : Fp) : Nat :=
  let X := max a.e b.e
  let aa := 2 * a.frac M / 2 ^ (X - a.e)
  let ba := 2 * b.frac M / 2 ^ (X - b.e)
  if a.s = b.s then aa + ba else if ba ≤ aa then aa - ba else ba - aa

/-- 结果的符号:取绝对值大的一方(先比指数域,再比带隐含位的尾数;都相等取 a 的)。 -/
def addSign (M : Nat) (a b : Fp) : Bool :=
  if b.e < a.e then a.s else if a.e < b.e then b.s else if b.frac M ≤ a.frac M then a.s else b.s

/-- 结果指数:大指数 + 1 − 前导零个数(和的位宽 W)。 -/
def addE (M W : Nat) (a b : Fp) : Int :=
  ((max a.e b.e : Nat) : Int) + 1 - ((W - 1 - msbIdx W (addR M a b) : Nat) : Int)

/-- appx_FPxxaddFPxx_out_FPxx 的组合逻辑。和为 0 时指数取 0,走下溢那一支(输出 {s, 0, 0},underflow = 1)。 -/
def addCore (M B W : Nat) (a b : Fp) : FpR :=
  let R := addR M a b
  let zc := W - 1 - msbIdx W R
  let e : Int := if R = 0 then 0 else addE M W a b
  let m := if R = 0 then 0 else R * 2 ^ zc % 2 ^ W / 4 % M
  let s := addSign M a b
  let unf := decide (e ≤ 0)
  let ovf := decide (2 * (B : Int) + 1 ≤ e)
  ⟨if unf then ⟨s, 0, 0⟩ else if ovf then ⟨s, 2 * B, M - 1⟩ else ⟨s, e.toNat, m⟩, ovf, unf⟩

theorem half_le {f d : Nat} (hd : 1 ≤ d) : 2 * f / 2 ^ d ≤ f := by
  have h2 : 2 ≤ 2 ^ d := by
    have := Nat.pow_le_pow_right (by omega : 0 < 2) hd
    omega
  have : 2 * f / 2 ^ d ≤ 2 * f / 2 := Nat.div_le_div_left h2 (by omega)
  omega

/-- 一个操作数对阶:右移后的值放回原来的刻度,不超过原值,差不到 2^(X−1);自己就是大指数那一方时一位不丢。 -/
theorem align1 {f e X : Nat} (he : e ≤ X) (hf : e = 0 → f = 0) :
    2 * f / 2 ^ (X - e) * 2 ^ (X - 1) ≤ 2 * (f * 2 ^ (e - 1)) ∧
    2 * (f * 2 ^ (e - 1)) ≤ 2 * f / 2 ^ (X - e) * 2 ^ (X - 1) + (2 ^ (X - 1) - 1) ∧
    (e = X → 2 * (f * 2 ^ (e - 1)) = 2 * f / 2 ^ (X - e) * 2 ^ (X - 1)) := by
  refine ⟨?_, ?_, ?_⟩
  · by_cases h0 : e = 0
    · simp [hf h0]
    · have hX : 2 ^ (X - 1) = 2 ^ (X - e) * 2 ^ (e - 1) := two_pow_eq (by omega)
      have hd := Nat.div_add_mod (2 * f) (2 ^ (X - e))
      rw [hX, ← Nat.mul_assoc 2 f]
      generalize 2 * f = q at *
      generalize q / 2 ^ (X - e) = A at *
      generalize q % 2 ^ (X - e) = r at *
      generalize 2 ^ (X - e) = d at *
      generalize 2 ^ (e - 1) = p at *
      have e1 : q * p = A * (d * p) + r * p := by rw [← hd]; grind
      omega
  · by_cases h0 : e = 0
    · simp [hf h0]
    · have hX : 2 ^ (X - 1) = 2 ^ (X - e) * 2 ^ (e - 1) := two_pow_eq (by omega)
      have hd := Nat.div_add_mod (2 * f) (2 ^ (X - e))
      have hm := Nat.mod_lt (2 * f) (Nat.two_pow_pos (X - e))
      have hp := Nat.two_pow_pos (e - 1)
      rw [hX, ← Nat.mul_assoc 2 f]
      generalize 2 * f = q at *
      generalize q / 2 ^ (X - e) = A at *
      generalize q % 2 ^ (X - e) = r at *
      generalize 2 ^ (X - e) = d at *
      generalize 2 ^ (e - 1) = p at *
      have e1 : q * p = A * (d * p) + r * p := by rw [← hd]; grind
      have e2 : r * p ≤ (d - 1) * p := Nat.mul_le_mul_right p (by omega)
      have e3 : (d - 1) * p = d * p - p := by rw [Nat.sub_mul, Nat.one_mul]
      have e4 : p ≤ d * p := Nat.le_mul_of_pos_left p (by omega)
      omega
  · intro h; subst h
    rw [Nat.sub_self, Nat.pow_zero, Nat.div_one, Nat.mul_assoc]

/-- 规格化:非 0 的 R(W 位)左移「前导零个数」位之后,最高位正好在 W−1。 -/
theorem norm_top {W R : Nat} (h0 : R ≠ 0) (hR : R < 2 ^ W) :
    msbIdx W R < W ∧ 2 ^ (W - 1) ≤ R * 2 ^ (W - 1 - msbIdx W R) ∧
    R * 2 ^ (W - 1 - msbIdx W R) < 2 ^ W := by
  obtain ⟨m1, m2⟩ := msbIdx_spec h0 hR
  generalize msbIdx W R = i at *
  have hi : i < W := Nat.lt_of_not_le (fun h => by
    have := Nat.pow_le_pow_right (by omega : 0 < 2) h; omega)
  have e1 : 2 ^ (W - 1) = 2 ^ i * 2 ^ (W - 1 - i) := two_pow_eq (by omega)
  have e2 : 2 ^ W = 2 ^ (i + 1) * 2 ^ (W - 1 - i) := two_pow_eq (by omega)
  refine ⟨hi, ?_, ?_⟩
  · rw [e1]; exact Nat.mul_le_mul_right _ m1
  · rw [e2]; exact (Nat.mul_lt_mul_right (Nat.two_pow_pos _)).mpr m2

/-- 加 / 减之后的「符号 + 绝对值」就是两个对阶后的数按各自符号相加。 -/
theorem addR_signed {M : Nat} {a b : Fp} (ha : a.m < M) (hb : b.m < M) :
    sgn (addSign M a b) (addR M a b) =
      sgn a.s (2 * a.frac M / 2 ^ (max a.e b.e - a.e)) + sgn b.s (2 * b.frac M / 2 ^ (max a.e b.e - b.e)) := by
  have fa := Fp.frac_lt (x := a) ha
  have fb := Fp.frac_lt (x := b) hb
  unfold addR addSign
  by_cases h1 : b.e < a.e
  · have hX : max a.e b.e = a.e := by omega
    have fa1 : a.frac M = M + a.m := Fp.frac_pos (by omega)
    have hb' := half_le (f := b.frac M) (d := a.e - b.e) (by omega)
    simp only [hX, h1, ↓reduceIte, Nat.sub_self, Nat.pow_zero, Nat.div_one]
    generalize 2 * b.frac M / 2 ^ (a.e - b.e) = ba at *
    cases a.s <;> cases b.s <;> simp [sgn] <;> (try split) <;> omega
  · by_cases h2 : a.e < b.e
    · have hX : max a.e b.e = b.e := by omega
      have fb1 : b.frac M = M + b.m := Fp.frac_pos (by omega)
      have ha' := half_le (f := a.frac M) (d := b.e - a.e) (by omega)
      simp only [hX, h1, h2, ↓reduceIte, Nat.sub_self, Nat.pow_zero, Nat.div_one]
      generalize 2 * a.frac M / 2 ^ (b.e - a.e) = aa at *
      cases a.s <;> cases b.s <;> simp [sgn] <;> (try split) <;> omega
    · have hE : a.e = b.e := by omega
      have hX : max a.e b.e = b.e := by omega
      simp only [hE, Nat.lt_irrefl, ↓reduceIte]
      by_cases h3 : b.frac M ≤ a.frac M
      · simp only [h3, ↓reduceIte]
        cases a.s <;> cases b.s <;> simp [sgn] <;> (try split) <;> omega
      · simp only [h3, ↓reduceIte]
        cases a.s <;> cases b.s <;> simp [sgn] <;> (try split) <;> omega

/-- ★加法器(和不为 0、结果指数在 1..2B)。两个操作数的数值按「指数域为 0 的当 0」读,X = 较大的指数域:
        | 4·(a + b) − 4·输出 |  <  2^X + 4·(输出的一个最低位)
    右边第一项是对阶时小的那个数丢掉的(除以 4 之后是 2^(X−2),即大数最低位 2^(X−1) 的一半:只有 1 个保护位,移出去的截掉),第二项是规格化时截掉的。 -/
theorem addCore_err {M B W : Nat} {a b : Fp} (hW : 2 ^ W = 8 * M)
    (ha : a.m < M) (hb : b.m < M) (hR : addR M a b ≠ 0)
    (h1 : 0 < addE M W a b) (h2 : addE M W a b ≤ 2 * (B : Int)) :
    ((addCore M B W a b).r.e : Int) = addE M W a b ∧ (addCore M B W a b).r.m < M ∧
    (addCore M B W a b).r.s = addSign M a b ∧
    -((2 ^ max a.e b.e + 4 * 2 ^ ((addCore M B W a b).r.e - 1) : Nat) : Int) <
        4 * (a.valN M + b.valN M) - 4 * (addCore M B W a b).r.valN M ∧
      4 * (a.valN M + b.valN M) - 4 * (addCore M B W a b).r.valN M <
        ((2 ^ max a.e b.e + 4 * 2 ^ ((addCore M B W a b).r.e - 1) : Nat) : Int) := by
  have hu : ¬ (addE M W a b ≤ 0) := by omega
  have ho : ¬ (2 * (B : Int) + 1 ≤ addE M W a b) := by omega
  have hr : (addCore M B W a b).r = ⟨addSign M a b, (addE M W a b).toNat,
      addR M a b * 2 ^ (W - 1 - msbIdx W (addR M a b)) % 2 ^ W / 4 % M⟩ := by
    simp only [addCore, hR, hu, ho, decide_false, Bool.false_eq_true, ↓reduceIte]
  rw [hr]
  have fa := Fp.frac_lt (x := a) ha
  have fb := Fp.frac_lt (x := b) hb
  -- 对阶后的两个数,和它们的界
  have sg := addR_signed (a := a) (b := b) ha hb
  have la : a.e ≤ max a.e b.e := by omega
  have lb : b.e ≤ max a.e b.e := by omega
  obtain ⟨a1, a2, a3⟩ := align1 (f := a.frac M) la (fun h => Fp.frac_zero h)
  obtain ⟨b1, b2, b3⟩ := align1 (f := b.frac M) lb (fun h => Fp.frac_zero h)
  have aal : 2 * a.frac M / 2 ^ (max a.e b.e - a.e) ≤ 2 * a.frac M := Nat.div_le_self _ _
  have bal : 2 * b.frac M / 2 ^ (max a.e b.e - b.e) ≤ 2 * b.frac M := Nat.div_le_self _ _
  have hRlt : addR M a b < 2 ^ W := by
    rw [hW]; unfold addR
    simp only []
    generalize 2 * a.frac M / 2 ^ (max a.e b.e - a.e) = aa at *
    generalize 2 * b.frac M / 2 ^ (max a.e b.e - b.e) = ba at *
    split
    · omega
    · split <;> omega
  obtain ⟨hi, n1, n2⟩ := norm_top hR hRlt
  have hX1 : 1 ≤ max a.e b.e := by
    apply Nat.pos_of_ne_zero
    intro h0
    have : a.frac M = 0 := Fp.frac_zero (by omega)
    have : b.frac M = 0 := Fp.frac_zero (by omega)
    apply hR
    unfold addR
    simp [*]
  unfold addE at h1 h2 hu ho ⊢
  generalize hX : max a.e b.e = X at *
  generalize hzc : W - 1 - msbIdx W (addR M a b) = zc at *
  generalize hre : ((X : Int) + 1 - (zc : Int)).toNat = re
  have hre' : re + zc = X + 1 := by omega
  have hre0 : re ≠ 0 := by omega
  rw [Nat.mod_eq_of_lt n2]
  have e4 : 2 ^ (W - 1) = 4 * M := by
    have : 2 ^ W = 2 * 2 ^ (W - 1) := by
      have hw : W ≠ 0 := by intro h; rw [h] at hW; simp at hW; omega
      rw [← Nat.pow_succ']; congr 1; omega
    omega
  obtain ⟨d1, d2⟩ := div_bracket (addR M a b * 2 ^ zc) 4 (by omega)
  have s1 : M ≤ addR M a b * 2 ^ zc / 4 := (Nat.le_div_iff_mul_le (by omega)).mpr (by omega)
  have s2 : addR M a b * 2 ^ zc / 4 < 2 * M := (Nat.div_lt_iff_lt_mul (by omega)).mpr (by omega)
  -- R·2^X = (R·2^zc)·2^(re−1)
  have eX : 2 ^ X = 2 ^ zc * 2 ^ (re - 1) := two_pow_eq (by omega)
  have eY : 2 ^ X = 2 * 2 ^ (X - 1) := by rw [← Nat.pow_succ']; congr 1; omega
  have hRX : addR M a b * 2 ^ X = addR M a b * 2 ^ zc * 2 ^ (re - 1) := by rw [eX, Nat.mul_assoc]
  generalize addR M a b * 2 ^ zc = N at *
  generalize N / 4 = sig at *
  have hm : sig % M = sig - M := by rw [Nat.mod_eq_sub_mod s1, Nat.mod_eq_of_lt (by omega)]
  have hfr : M + (sig - M) = sig := by omega
  refine ⟨?_, ?_, rfl, ?_⟩
  · show ((re : Nat) : Int) = _
    omega
  · show sig % M < M
    rw [hm]; omega
  have hv : (⟨addSign M a b, re, sig % M⟩ : Fp).valN M = sgn (addSign M a b) (sig * 2 ^ (re - 1)) := by
    simp only [Fp.valN, Fp.magN, Fp.frac, hre0, ↓reduceIte, hm, hfr]
  rw [hv]
  -- 把所有量换成整数上的线性关系
  have hZ := Nat.two_pow_pos (re - 1)
  have hY := Nat.two_pow_pos (X - 1)
  have t1 : 4 * (sig * 2 ^ (re - 1)) ≤ addR M a b * 2 ^ X := by
    rw [hRX, ← Nat.mul_assoc, Nat.mul_comm 4 sig]; exact Nat.mul_le_mul_right _ d1
  have t2 : addR M a b * 2 ^ X ≤ 4 * (sig * 2 ^ (re - 1)) + (4 * 2 ^ (re - 1) - 1) := by
    have : N * 2 ^ (re - 1) < (sig + 1) * 4 * 2 ^ (re - 1) := (Nat.mul_lt_mul_right hZ).mpr d2
    have e : (sig + 1) * 4 * 2 ^ (re - 1) = 4 * (sig * 2 ^ (re - 1)) + 4 * 2 ^ (re - 1) := by grind
    rw [hRX]; omega
  have c1 := sgn_bounds (addSign M a b) t1 t2
  have ca := sgn_bounds a.s a1 a2
  have cb := sgn_bounds b.s b1 b2
  -- 2^X · (±R) = ±(R·2^X),也等于 2·2^(X−1)·(两个对阶后的数之和)
  have k1 : sgn (addSign M a b) (addR M a b * 2 ^ X) = ((2 ^ X : Nat) : Int) * sgn (addSign M a b) (addR M a b) := by
    rw [sgn_mul]
  have k2 : sgn a.s (2 * a.frac M / 2 ^ (X - a.e) * 2 ^ (X - 1)) =
      ((2 ^ (X - 1) : Nat) : Int) * sgn a.s (2 * a.frac M / 2 ^ (X - a.e)) := by rw [sgn_mul]
  have k3 : sgn b.s (2 * b.frac M / 2 ^ (X - b.e) * 2 ^ (X - 1)) =
      ((2 ^ (X - 1) : Nat) : Int) * sgn b.s (2 * b.frac M / 2 ^ (X - b.e)) := by rw [sgn_mul]
  have k4 : sgn a.s (2 * (a.frac M * 2 ^ (a.e - 1))) = 2 * a.valN M := by
    rw [show (2 : Int) = ((2 : Nat) : Int) from rfl]
    simp only [Fp.valN, Fp.magN, sgn_mul]; congr 1; omega
  have k5 : sgn b.s (2 * (b.frac M * 2 ^ (b.e - 1))) = 2 * b.valN M := by
    rw [show (2 : Int) = ((2 : Nat) : Int) from rfl]
    simp only [Fp.valN, Fp.magN, sgn_mul]; congr 1; omega
  have k6 : sgn (addSign M a b) (4 * (sig * 2 ^ (re - 1))) = 4 * sgn (addSign M a b) (sig * 2 ^ (re - 1)) := by
    rw [show (4 : Int) = ((4 : Nat) : Int) from rfl, sgn_mul]; congr 1; omega
  have ca3 : a.e = X → sgn a.s (2 * (a.frac M * 2 ^ (a.e - 1))) =
      sgn a.s (2 * a.frac M / 2 ^ (X - a.e) * 2 ^ (X - 1)) := fun h => by rw [a3 h]
  have cb3 : b.e = X → sgn b.s (2 * (b.frac M * 2 ^ (b.e - 1))) =
      sgn b.s (2 * b.frac M / 2 ^ (X - b.e) * 2 ^ (X - 1)) := fun h => by rw [b3 h]
  rw [k1, sg, k6] at c1
  rw [k4, k2] at ca ca3
  rw [k5, k3] at cb cb3
  -- 至少有一方就是大指数,那一方一位不丢
  have exact_one : a.e = X ∨ b.e = X := by omega
  rw [eY] at c1 ⊢
  generalize sgn a.s (2 * a.frac M / 2 ^ (X - a.e)) = SA at *
  generalize sgn b.s (2 * b.frac M / 2 ^ (X - b.e)) = SB at *
  generalize sgn (addSign M a b) (sig * 2 ^ (re - 1)) = VO at *
  generalize a.valN M = VA at *
  generalize b.valN M = VB at *
  generalize 2 ^ (re - 1) = Z at *
  generalize hYY : 2 ^ (X - 1) = Y at *
  have m1 : ((2 * Y : Nat) : Int) * (SA + SB) = 2 * ((Y : Int) * SA) + 2 * ((Y : Int) * SB) := by
    rw [Int.natCast_mul]; grind
  rw [m1] at c1
  generalize (Y : Int) * SA = PA at *
  generalize (Y : Int) * SB = PB at *
  omega

/-! ## 包成位型 -/

/-- FP16 位型 → 三个域。 -/
def dec16 (x : Nat) : Fp := ⟨decide (x / 32768 % 2 = 1), x / 1024 % 32, x % 1024⟩
/-- 三个域 → FP16 位型(指数取低 5 位、尾数取低 10 位,与 RTL 的拼接一致)。 -/
def enc16 (r : Fp) : Nat := (if r.s then 32768 else 0) + r.e % 32 * 1024 + r.m % 1024
def dec20 (x : Nat) : Fp := ⟨decide (x / 524288 % 2 = 1), x / 8192 % 64, x % 8192⟩
def enc20 (r : Fp) : Nat := (if r.s then 524288 else 0) + r.e % 64 * 8192 + r.m % 8192

/-- common_fp_appx_fp16multfp16_out_fp16(_comb)。 -/
def mul16 (a b : Nat) : FpOut :=
  let r := mulCore 1024 15 (dec16 a) (dec16 b)
  ⟨enc16 r.r, r.ovf, r.unf⟩

/-- common_fp_appx_fp16addfp16_out_fp16(_comb)。 -/
def add16 (a b : Nat) : FpOut :=
  let r := addCore 1024 15 13 (dec16 a) (dec16 b)
  ⟨enc16 r.r, r.ovf, r.unf⟩

/-- common_fp_appx_fp20multfp20_out_fp20(_comb)(RTL 没有引出两个标志,这里留着只是为了和别的模型同一个类型)。 -/
def mul20 (a b : Nat) : FpOut :=
  let r := mulCore 8192 31 (dec20 a) (dec20 b)
  ⟨enc20 r.r, r.ovf, r.unf⟩

/-- common_fp_appx_fp20addfp20_out_fp20(_comb)。 -/
def add20 (a b : Nat) : FpOut :=
  let r := addCore 8192 31 16 (dec20 a) (dec20 b)
  ⟨enc20 r.r, r.ovf, r.unf⟩

/-- FP16 位型的绝对值(单位 2^-24):fp16Val = ±fp16Mag。 -/
def fp16Mag (x : Nat) : Nat := fp16Man x * 2 ^ (fp16Exp x - 1)
/-- FP20 位型的绝对值(单位 2^-43)。 -/
def fp20Mag (x : Nat) : Nat := fp20Man x * 2 ^ (fp20Exp x - 1)

theorem fp16Val_eq (x : Nat) : fp16Val x = sgn (fp16Neg x) (fp16Mag x) := rfl
theorem fp20Val_eq (x : Nat) : fp20Val x = sgn (fp20Neg x) (fp20Mag x) := fp20Val_unpack x

/-- 正规数(指数域不为 0):两种读法是同一个数。 -/
theorem dec16_magN {x : Nat} (h : x / 1024 % 32 ≠ 0) : (dec16 x).magN 1024 = fp16Mag x := by
  simp [dec16, Fp.magN, Fp.frac, fp16Mag, fp16Man, fp16Exp, h]

theorem dec20_magN {x : Nat} (h : x / 8192 % 64 ≠ 0) : (dec20 x).magN 8192 = fp20Mag x := by
  simp [dec20, Fp.magN, Fp.frac, fp20Mag, fp20Man, fp20Exp, h]

/-- 打包再读回来(指数域 1..31、尾数 10 位)。 -/
theorem enc16_read {r : Fp} (he : r.e ≠ 0) (he' : r.e < 32) (hm : r.m < 1024) :
    fp16Neg (enc16 r) = r.s ∧ fp16Exp (enc16 r) = r.e ∧ fp16Mag (enc16 r) = r.magN 1024 := by
  have e1 : enc16 r / 1024 % 32 = r.e := by unfold enc16; split <;> omega
  have e2 : enc16 r % 1024 = r.m := by unfold enc16; split <;> omega
  have e3 : fp16Neg (enc16 r) = r.s := by
    unfold fp16Neg enc16
    cases r.s <;> simp <;> omega
  refine ⟨e3, by simp [fp16Exp, e1, he], ?_⟩
  simp [fp16Mag, fp16Man, fp16Exp, e1, e2, he, Fp.magN, Fp.frac]

theorem enc20_read {r : Fp} (he : r.e ≠ 0) (he' : r.e < 64) (hm : r.m < 8192) :
    fp20Neg (enc20 r) = r.s ∧ fp20Exp (enc20 r) = r.e ∧ fp20Mag (enc20 r) = r.magN 8192 := by
  have e1 : enc20 r / 8192 % 64 = r.e := by unfold enc20; split <;> omega
  have e2 : enc20 r % 8192 = r.m := by unfold enc20; split <;> omega
  have e3 : fp20Neg (enc20 r) = r.s := by
    unfold fp20Neg enc20
    cases r.s <;> simp <;> omega
  refine ⟨e3, by simp [fp20Exp, e1, he], ?_⟩
  simp [fp20Mag, fp20Man, fp20Exp, e1, e2, he, Fp.magN, Fp.frac]

theorem dec16_m_lt (x : Nat) : (dec16 x).m < 1024 := Nat.mod_lt _ (by omega)
theorem dec20_m_lt (x : Nat) : (dec20 x).m < 8192 := Nat.mod_lt _ (by omega)

/-- ★FP16 乘法器(位型上):两个操作数都是正规数、结果指数在 1..30 时,
      符号 = 异或;  输出 ≤ |a|·|b| < 输出 + 输出的一个最低位   (单位 2^-48)。 -/
theorem mul16_val {a b : Nat} (ha : a / 1024 % 32 ≠ 0) (hb : b / 1024 % 32 ≠ 0)
    (h1 : 0 < mulE 1024 15 (dec16 a) (dec16 b)) (h2 : mulE 1024 15 (dec16 a) (dec16 b) ≤ 30) :
    fp16Neg (mul16 a b).out = (fp16Neg a != fp16Neg b) ∧
    fp16Mag (mul16 a b).out * 16777216 ≤ fp16Mag a * fp16Mag b ∧
    fp16Mag a * fp16Mag b < (fp16Mag (mul16 a b).out + 2 ^ (fp16Exp (mul16 a b).out - 1)) * 16777216 := by
  obtain ⟨r1, r2, r3, r4, r5⟩ := mulCore_val (M := 1024) (B := 15) (a := dec16 a) (b := dec16 b)
    (by omega) (by omega) (dec16_m_lt a) (dec16_m_lt b) ha hb h1 (by omega)
  obtain ⟨o1, o2, o3⟩ := enc16_read (r := (mulCore 1024 15 (dec16 a) (dec16 b)).r) (by omega) (by omega) r3
  have ek : 1024 * 2 ^ (15 - 1) = 16777216 := by decide
  rw [ek, dec16_magN ha, dec16_magN hb] at r4 r5
  simp only [mul16]
  rw [o1, o2, o3]
  exact ⟨r1, r4, r5⟩

/-- ★FP20 乘法器(位型上):同上,结果指数在 1..62,单位 2^-86。 -/
theorem mul20_val {a b : Nat} (ha : a / 8192 % 64 ≠ 0) (hb : b / 8192 % 64 ≠ 0)
    (h1 : 0 < mulE 8192 31 (dec20 a) (dec20 b)) (h2 : mulE 8192 31 (dec20 a) (dec20 b) ≤ 62) :
    fp20Neg (mul20 a b).out = (fp20Neg a != fp20Neg b) ∧
    fp20Mag (mul20 a b).out * 8796093022208 ≤ fp20Mag a * fp20Mag b ∧
    fp20Mag a * fp20Mag b < (fp20Mag (mul20 a b).out + 2 ^ (fp20Exp (mul20 a b).out - 1)) * 8796093022208 := by
  obtain ⟨r1, r2, r3, r4, r5⟩ := mulCore_val (M := 8192) (B := 31) (a := dec20 a) (b := dec20 b)
    (by omega) (by omega) (dec20_m_lt a) (dec20_m_lt b) ha hb h1 (by omega)
  obtain ⟨o1, o2, o3⟩ := enc20_read (r := (mulCore 8192 31 (dec20 a) (dec20 b)).r) (by omega) (by omega) r3
  have ek : 8192 * 2 ^ (31 - 1) = 8796093022208 := by decide
  rw [ek, dec20_magN ha, dec20_magN hb] at r4 r5
  simp only [mul20]
  rw [o1, o2, o3]
  exact ⟨r1, r4, r5⟩

/-- 加法器眼里的 FP16 数值(单位 2^-24):指数域为 0 的当 0,其余与 fp16Val 相同。 -/
def fp16ValN (x : Nat) : Int := (dec16 x).valN 1024
def fp20ValN (x : Nat) : Int := (dec20 x).valN 8192

theorem fp16ValN_eq {x : Nat} (h : x / 1024 % 32 ≠ 0) : fp16ValN x = fp16Val x := by
  simp only [fp16ValN, Fp.valN, dec16_magN h, fp16Val_eq]; rfl

theorem fp20ValN_eq {x : Nat} (h : x / 8192 % 64 ≠ 0) : fp20ValN x = fp20Val x := by
  simp only [fp20ValN, Fp.valN, dec20_magN h, fp20Val_eq]; rfl

/-- ★FP16 加法器(位型上):和不为 0、结果指数在 1..30 时(单位 2^-26,X = 较大的指数域):
        | 4·(a + b) − 4·输出 |  <  2^X + 4·(输出的一个最低位)。 -/
theorem add16_err {a b : Nat} (hR : addR 1024 (dec16 a) (dec16 b) ≠ 0)
    (h1 : 0 < addE 1024 13 (dec16 a) (dec16 b)) (h2 : addE 1024 13 (dec16 a) (dec16 b) ≤ 30) :
    -((2 ^ max (a / 1024 % 32) (b / 1024 % 32) + 4 * 2 ^ (fp16Exp (add16 a b).out - 1) : Nat) : Int) <
        4 * (fp16ValN a + fp16ValN b) - 4 * fp16Val (add16 a b).out ∧
      4 * (fp16ValN a + fp16ValN b) - 4 * fp16Val (add16 a b).out <
        ((2 ^ max (a / 1024 % 32) (b / 1024 % 32) + 4 * 2 ^ (fp16Exp (add16 a b).out - 1) : Nat) : Int) := by
  obtain ⟨r1, r2, -, r4, r5⟩ := addCore_err (M := 1024) (B := 15) (W := 13) (a := dec16 a) (b := dec16 b)
    (by decide) (dec16_m_lt a) (dec16_m_lt b) hR h1 (by omega)
  obtain ⟨o1, o2, o3⟩ := enc16_read (r := (addCore 1024 15 13 (dec16 a) (dec16 b)).r) (by omega) (by omega) r2
  have hv : fp16Val (add16 a b).out = (addCore 1024 15 13 (dec16 a) (dec16 b)).r.valN 1024 := by
    simp only [add16, fp16Val_eq, o1, o3, Fp.valN]
  have he : fp16Exp (add16 a b).out = (addCore 1024 15 13 (dec16 a) (dec16 b)).r.e := by
    simp only [add16, o2]
  rw [hv, he]
  exact ⟨r4, r5⟩

/-- ★FP20 加法器(位型上):同上,结果指数在 1..62,单位 2^-45。 -/
theorem add20_err {a b : Nat} (hR : addR 8192 (dec20 a) (dec20 b) ≠ 0)
    (h1 : 0 < addE 8192 16 (dec20 a) (dec20 b)) (h2 : addE 8192 16 (dec20 a) (dec20 b) ≤ 62) :
    -((2 ^ max (a / 8192 % 64) (b / 8192 % 64) + 4 * 2 ^ (fp20Exp (add20 a b).out - 1) : Nat) : Int) <
        4 * (fp20ValN a + fp20ValN b) - 4 * fp20Val (add20 a b).out ∧
      4 * (fp20ValN a + fp20ValN b) - 4 * fp20Val (add20 a b).out <
        ((2 ^ max (a / 8192 % 64) (b / 8192 % 64) + 4 * 2 ^ (fp20Exp (add20 a b).out - 1) : Nat) : Int) := by
  obtain ⟨r1, r2, -, r4, r5⟩ := addCore_err (M := 8192) (B := 31) (W := 16) (a := dec20 a) (b := dec20 b)
    (by decide) (dec20_m_lt a) (dec20_m_lt b) hR h1 (by omega)
  obtain ⟨o1, o2, o3⟩ := enc20_read (r := (addCore 8192 31 16 (dec20 a) (dec20 b)).r) (by omega) (by omega) r2
  have hv : fp20Val (add20 a b).out = (addCore 8192 31 16 (dec20 a) (dec20 b)).r.valN 8192 := by
    simp only [add20, fp20Val_eq, o1, o3, Fp.valN]
  have he : fp20Exp (add20 a b).out = (addCore 8192 31 16 (dec20 a) (dec20 b)).r.e := by
    simp only [add20, o2]
  rw [hv, he]
  exact ⟨r4, r5⟩

/-- 加法器打包出来的指数域只有三种:0、2B、结果指数(1..2B);到不了全 1。 -/
theorem addCore_e_le (M B W : Nat) (a b : Fp) : (addCore M B W a b).r.e ≤ 2 * B := by
  simp only [addCore]
  generalize (if addR M a b = 0 then (0 : Int) else addE M W a b) = e
  by_cases hu : e ≤ 0
  · simp [hu]
  · by_cases ho : 2 * (B : Int) + 1 ≤ e
    · simp [hu, ho]
    · simp only [hu, ho, decide_false, Bool.false_eq_true, ↓reduceIte]
      omega

/-- 所以 FP16 加法器的输出,指数域永远不会是 31(Softmax 里它后面接的是 e^x 近似,见 FpConv.lean)。 -/
theorem add16_exp_le (a b : Nat) : (add16 a b).out / 1024 % 32 ≤ 30 := by
  have key : ∀ r : Fp, r.e ≤ 30 → enc16 r / 1024 % 32 ≤ 30 := by
    intro r hr; unfold enc16; split <;> omega
  exact key _ (addCore_e_le 1024 15 13 _ _)

end Aivado
