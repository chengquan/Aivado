/-
FpSum.lean —— 浮点库(src/operator/common/fp)里「N 路并行输入 → 一个 FP20 和」的那副骨架。

FP16FP16_mac(矩阵乘阵列)、FP16FP16_mac_21ACC(21 抽头)、Tout_FP16_acc、Tout_FP16_square_acc、Tout_FP20_acc
五个子库是同一套做法,只差几个常数:
    每路 = 符号 + 无符号尾数 mag(W 位)+ 指数 ex,代表的数是 ±mag · 2^ex(单位由各子库定)
    求最大指数 X、每路的差                    (比较树,FpCompare.lean)
    尾数右侧补 G 个 0,逻辑右移「差」位,移出去的丢掉   (对阶)
    按符号转补码,二叉加法树求和 S             (位宽 W+1+G+L,L = 树的层数)
    取绝对值,数前导零,左移到最高位,取最高位下面 13 位当尾数(截断)
    结果指数 = X + C − 前导零个数(8 位里算,按有符号数比大小);≥ 63 饱和,≤ 0 清零
这里把这副骨架写成一个模型(Sk.run),证明:
  · 加法树不会溢出(sumWith_bound);
  · 对阶丢掉的量:每路不到最大指数那一档的一个最低位(align_err);
  · 输出是什么:三种情况(下溢 / 正常 / 饱和)各自的位型(pack_cases);
  · 正常情况下输出代表的数 = 和 S 只保留最高 14 位(pack_mid_val);
  · 合起来:输出与「不丢任何位的精确和」之差 < 路数 × 对阶的一档 + 输出自己的一个最低位(run_err)。
各子库的常数和对应的定理在 FpLib.lean。模型和 RTL 是否一致靠 formal/cosim/run_fp.sh 逐拍对拍。
-/
import AivadoFormal.Sum
import AivadoFormal.FpCompare

namespace Aivado

/-- 带符号的自然数:neg 为真时取负。 -/
def sgn (neg : Bool) (m : Nat) : Int := if neg then -(m : Int) else (m : Int)

theorem sgn_mul (b : Bool) (u c : Nat) : ((c : Nat) : Int) * sgn b u = sgn b (u * c) := by
  cases b
  · simp only [sgn, Bool.false_eq_true, ↓reduceIte]
    rw [Int.natCast_mul, Int.mul_comm]
  · simp only [sgn, ↓reduceIte]
    rw [Int.natCast_mul, Int.mul_neg, Int.mul_comm]

theorem sgn_mul_right (b : Bool) (u c : Nat) : sgn b u * ((c : Nat) : Int) = sgn b (u * c) := by
  rw [Int.mul_comm, sgn_mul]

theorem sgn_bounds (b : Bool) {u v B : Nat} (h1 : v ≤ u) (h2 : u ≤ v + B) :
    -(B : Int) ≤ sgn b u - sgn b v ∧ sgn b u - sgn b v ≤ B := by
  cases b <;> simp only [sgn, ↓reduceIte, Bool.false_eq_true] <;> omega

theorem two_pow_split {i j : Nat} (h : j ≤ i) : 2 ^ i = 2 ^ j * 2 ^ (i - j) := by
  rw [← Nat.pow_add]; congr 1; omega

/-- 一路输入:符号、无符号尾数、指数。代表的数是 ±mag · 2^ex。 -/
structure Lane where
  neg : Bool
  mag : Nat
  ex  : Nat

/-- 骨架的常数。 -/
structure Sk where
  W : Nat            -- 每路尾数的位宽
  G : Nat            -- 对阶前右侧补的保护位数
  L : Nat            -- 加法树增长的位数(路数 ≤ 2^L)
  D : Nat            -- 结果指数 = 和的最高位位置 + 最大指数 − D
  C : Nat            -- RTL 指数公式里的常数:结果指数 = 最大指数 + C − 前导零个数
  lzaZeroTop : Bool  -- 和为 0 时前导零计数给「位宽 − 1」(common_fp_lza)还是 0(common_fp_ta_lza);只影响两个标志

/-- 加法树输出 / 规格化那一级的位宽。 -/
def Sk.OW (k : Sk) : Nat := k.W + 1 + k.G + k.L

/-- 对阶:尾数右侧补 G 个 0,逻辑右移 sh 位。 -/
def Sk.aligned (k : Sk) (sh : Nat) (l : Lane) : Nat := (l.mag * 2 ^ k.G) >>> sh

/-- 各路的指数。 -/
def exs (ls : Nat → Lane) : Nat → Nat := fun i => (ls i).ex

/-- 加法树的输出:各路对阶后按符号求和。右移量取自比较树 c。 -/
def Sk.sumWith (k : Sk) (n : Nat) (ls : Nat → Lane) (c : CmpOut) : Int :=
  sumTo n (fun i => sgn (ls i).neg (k.aligned (c.sh i) (ls i)))

/-- 理想的比较树:最大值和减法。 -/
def idealCmp (n : Nat) (ls : Nat → Lane) : CmpOut :=
  ⟨maxTo n (exs ls), fun i => maxTo n (exs ls) - (ls i).ex⟩

def Sk.sum (k : Sk) (n : Nat) (ls : Nat → Lane) : Int := k.sumWith n ls (idealCmp n ls)

/-- 不丢任何位的精确和(单位:各路 mag 的最低位在指数 0 时的权)。 -/
def exact (n : Nat) (ls : Nat → Lane) : Int :=
  sumTo n (fun i => sgn (ls i).neg ((ls i).mag * 2 ^ (ls i).ex))

/-! ## 对阶丢掉了多少 -/

/-- 一路:对阶后的值放回原来的刻度,不超过原值,差不到最大指数那一档的一个最低位。 -/
theorem Sk.lane_err (k : Sk) {X : Nat} (l : Lane) (h : l.ex ≤ X) :
    k.aligned (X - l.ex) l * 2 ^ X ≤ l.mag * 2 ^ l.ex * 2 ^ k.G ∧
    l.mag * 2 ^ l.ex * 2 ^ k.G ≤ k.aligned (X - l.ex) l * 2 ^ X + (2 ^ X - 1) := by
  have hX : 2 ^ X = 2 ^ (X - l.ex) * 2 ^ l.ex := by rw [← Nat.pow_add]; congr 1; omega
  have hd := Nat.div_add_mod (l.mag * 2 ^ k.G) (2 ^ (X - l.ex))
  have hm := Nat.mod_lt (l.mag * 2 ^ k.G) (Nat.two_pow_pos (X - l.ex))
  have hp := Nat.two_pow_pos l.ex
  unfold Sk.aligned
  rw [Nat.shiftRight_eq_div_pow, hX, Nat.mul_right_comm l.mag]
  generalize l.mag * 2 ^ k.G = q at *
  generalize q / 2 ^ (X - l.ex) = A at *
  generalize q % 2 ^ (X - l.ex) = r at *
  generalize 2 ^ (X - l.ex) = d at *
  generalize 2 ^ l.ex = p at *
  have e1 : q * p = A * (d * p) + r * p := by rw [← hd]; grind
  have e2 : r * p ≤ (d - 1) * p := Nat.mul_le_mul_right p (by omega)
  have e3 : (d - 1) * p = d * p - p := by rw [Nat.sub_mul, Nat.one_mul]
  omega

/-- ★对阶的总误差:|2^G · 精确和 − 2^X · 加法树的和| ≤ 路数 × (2^X − 1)。
    X 是最大指数。也就是每一路丢掉的不到「最大指数那一路的保护位下面的一个最低位」。 -/
theorem Sk.align_err (k : Sk) (n : Nat) (ls : Nat → Lane) :
    -((n * (2 ^ maxTo n (exs ls) - 1) : Nat) : Int) ≤
        ((2 ^ k.G : Nat) : Int) * exact n ls - ((2 ^ maxTo n (exs ls) : Nat) : Int) * k.sum n ls ∧
      ((2 ^ k.G : Nat) : Int) * exact n ls - ((2 ^ maxTo n (exs ls) : Nat) : Int) * k.sum n ls ≤
        ((n * (2 ^ maxTo n (exs ls) - 1) : Nat) : Int) := by
  have hle : ∀ i, i < n → (ls i).ex ≤ maxTo n (exs ls) := fun i hi => le_maxTo (e := exs ls) hi
  have key : ((2 ^ k.G : Nat) : Int) * exact n ls - ((2 ^ maxTo n (exs ls) : Nat) : Int) * k.sum n ls =
      sumTo n (fun i => sgn (ls i).neg ((ls i).mag * 2 ^ (ls i).ex * 2 ^ k.G) -
        sgn (ls i).neg (k.aligned (maxTo n (exs ls) - (ls i).ex) (ls i) * 2 ^ maxTo n (exs ls))) := by
    simp only [exact, Sk.sum, Sk.sumWith, idealCmp, sumTo_mul_left, sumTo_sub, sgn_mul]
  rw [key]
  generalize maxTo n (exs ls) = X at *
  have hb : ∀ i, i < n →
      -((2 ^ X - 1 : Nat) : Int) ≤ sgn (ls i).neg ((ls i).mag * 2 ^ (ls i).ex * 2 ^ k.G) -
          sgn (ls i).neg (k.aligned (X - (ls i).ex) (ls i) * 2 ^ X) ∧
        sgn (ls i).neg ((ls i).mag * 2 ^ (ls i).ex * 2 ^ k.G) -
          sgn (ls i).neg (k.aligned (X - (ls i).ex) (ls i) * 2 ^ X) ≤ ((2 ^ X - 1 : Nat) : Int) :=
    fun i hi => sgn_bounds _ (k.lane_err (ls i) (hle i hi)).1 (k.lane_err (ls i) (hle i hi)).2
  constructor
  · have := sumTo_ge n _ (-((2 ^ X - 1 : Nat) : Int)) (fun i hi => (hb i hi).1)
    rw [Int.mul_neg] at this
    rw [Int.natCast_mul]; exact this
  · have := sumTo_le n _ ((2 ^ X - 1 : Nat) : Int) (fun i hi => (hb i hi).2)
    rw [Int.natCast_mul]; exact this

/-- 所有右移量都不超过保护位数时,对阶一位都不丢。 -/
theorem Sk.align_exact (k : Sk) (n : Nat) (ls : Nat → Lane)
    (h : ∀ i, i < n → maxTo n (exs ls) - (ls i).ex ≤ k.G) :
    ((2 ^ k.G : Nat) : Int) * exact n ls = ((2 ^ maxTo n (exs ls) : Nat) : Int) * k.sum n ls := by
  simp only [exact, Sk.sum, Sk.sumWith, idealCmp, sumTo_mul_left, sgn_mul]
  apply sumTo_congr
  intro i hi
  congr 1
  have hle : (ls i).ex ≤ maxTo n (exs ls) := le_maxTo (e := exs ls) hi
  have hs := h i hi
  generalize maxTo n (exs ls) = X at *
  unfold Sk.aligned
  rw [Nat.shiftRight_eq_div_pow]
  have e1 : 2 ^ k.G = 2 ^ (X - (ls i).ex) * 2 ^ (k.G - (X - (ls i).ex)) := two_pow_split hs
  have e2 : 2 ^ X = 2 ^ (X - (ls i).ex) * 2 ^ (ls i).ex := by rw [← Nat.pow_add]; congr 1; omega
  have hp := Nat.two_pow_pos (X - (ls i).ex)
  have e3 : (ls i).mag * 2 ^ k.G / 2 ^ (X - (ls i).ex) = (ls i).mag * 2 ^ (k.G - (X - (ls i).ex)) := by
    rw [e1, Nat.mul_comm (2 ^ (X - (ls i).ex)), ← Nat.mul_assoc, Nat.mul_div_cancel _ hp]
  rw [e3, e2]
  generalize 2 ^ (X - (ls i).ex) = d at *
  generalize 2 ^ (k.G - (X - (ls i).ex)) = q at *
  rw [e1]; grind

/-! ## 加法树不溢出 -/

theorem Sk.aligned_le (k : Sk) (sh : Nat) (l : Lane) (h : l.mag < 2 ^ k.W) :
    k.aligned sh l ≤ 2 ^ (k.W + k.G) - 1 := by
  have h1 : k.aligned sh l ≤ l.mag * 2 ^ k.G := by
    unfold Sk.aligned; rw [Nat.shiftRight_eq_div_pow]; exact Nat.div_le_self _ _
  have h2 : l.mag * 2 ^ k.G ≤ (2 ^ k.W - 1) * 2 ^ k.G := Nat.mul_le_mul_right _ (by omega)
  have h3 : (2 ^ k.W - 1) * 2 ^ k.G = 2 ^ (k.W + k.G) - 2 ^ k.G := by
    rw [Nat.sub_mul, Nat.pow_add, Nat.one_mul]
  have := Nat.two_pow_pos k.G
  omega

/-- ★任意 m ≤ 2^j 路(不管右移量是多少)的部分和,绝对值小于 2^(W+G+j):
    加法树第 j 层的节点是 W+G+1+j 位补码,装得下;取 j = L 就是树的输出,最高位(符号位)之外不会再进位。 -/
theorem Sk.sumWith_bound (k : Sk) (m j : Nat) (ls : Nat → Lane) (c : CmpOut)
    (hm : ∀ i, i < m → (ls i).mag < 2 ^ k.W) (hn : m ≤ 2 ^ j) :
    (k.sumWith m ls c).natAbs < 2 ^ (k.W + k.G + j) := by
  have hhi := sumTo_le m (fun i => sgn (ls i).neg (k.aligned (c.sh i) (ls i)))
    ((2 ^ (k.W + k.G) - 1 : Nat) : Int) (fun i hi => by
      have := k.aligned_le (c.sh i) (ls i) (hm i hi)
      show sgn (ls i).neg (k.aligned (c.sh i) (ls i)) ≤ _
      unfold sgn; split <;> omega)
  have hlo := sumTo_ge m (fun i => sgn (ls i).neg (k.aligned (c.sh i) (ls i)))
    (-((2 ^ (k.W + k.G) - 1 : Nat) : Int)) (fun i hi => by
      have := k.aligned_le (c.sh i) (ls i) (hm i hi)
      show _ ≤ sgn (ls i).neg (k.aligned (c.sh i) (ls i))
      unfold sgn; split <;> omega)
  rw [Int.mul_neg, ← Int.natCast_mul] at hlo
  rw [← Int.natCast_mul] at hhi
  have h1 : m * (2 ^ (k.W + k.G) - 1) ≤ 2 ^ j * (2 ^ (k.W + k.G) - 1) := Nat.mul_le_mul_right _ hn
  have h2 : 2 ^ j * (2 ^ (k.W + k.G) - 1) + 2 ^ j = 2 ^ (k.W + k.G + j) := by
    have e : 2 ^ (k.W + k.G + j) = 2 ^ (k.W + k.G) * 2 ^ j := Nat.pow_add 2 (k.W + k.G) j
    rw [e, ← Nat.mul_succ, Nat.succ_eq_add_one, Nat.sub_add_cancel (Nat.two_pow_pos _), Nat.mul_comm]
  have := Nat.two_pow_pos j
  unfold Sk.sumWith
  omega

/-! ## 前导零计数和规格化 -/

/-- 最高的 1 在第几位:RTL 是从低位到高位扫一遍、后面的覆盖前面的;一个 1 都没有时给 0。 -/
def msbIdx : Nat → Nat → Nat
  | 0, _ => 0
  | w + 1, a => if a / 2 ^ w % 2 = 1 then w else msbIdx w a

theorem msbIdx_spec {w a : Nat} (h0 : a ≠ 0) (hw : a < 2 ^ w) :
    2 ^ msbIdx w a ≤ a ∧ a < 2 ^ (msbIdx w a + 1) := by
  induction w with
  | zero => rw [Nat.pow_zero] at hw; omega
  | succ w ih =>
    have hp := Nat.two_pow_pos w
    have hd := Nat.div_add_mod a (2 ^ w)
    have hm := Nat.mod_lt a hp
    have hq : a / 2 ^ w < 2 := Nat.div_lt_of_lt_mul (by rw [Nat.pow_succ] at hw; omega)
    generalize hqd : a / 2 ^ w = q at hd hq
    generalize a % 2 ^ w = r at hd hm
    rcases (by omega : q = 0 ∨ q = 1) with h | h
    · rw [h, Nat.mul_zero, Nat.zero_add] at hd
      have : msbIdx (w + 1) a = msbIdx w a := by simp [msbIdx, hqd, h]
      rw [this]; exact ih (by omega)
    · rw [h, Nat.mul_one] at hd
      have : msbIdx (w + 1) a = w := by simp [msbIdx, hqd, h]
      rw [this]; exact ⟨by omega, hw⟩

/-- 前导零个数。和为 0 时两种写法给的值不同(只影响两个标志)。 -/
def Sk.zc (k : Sk) (a : Nat) : Nat :=
  if a = 0 then (if k.lzaZeroTop then k.OW - 1 else 0) else k.OW - 1 - msbIdx k.OW a

/-- 左移规格化之后,取最高位下面的 13 位。 -/
def Sk.man (k : Sk) (a : Nat) : Nat := a * 2 ^ k.zc a % 2 ^ k.OW / 2 ^ (k.OW - 14) % 8192

/-- a 的最高 14 位(最高的 1 在第 i 位):不够 14 位时低位补 0。 -/
def top14 (i a : Nat) : Nat := if 13 ≤ i then a / 2 ^ (i - 13) else a * 2 ^ (13 - i)

theorem top14_range {i a : Nat} (h1 : 2 ^ i ≤ a) (h2 : a < 2 ^ (i + 1)) :
    8192 ≤ top14 i a ∧ top14 i a < 16384 := by
  unfold top14
  by_cases h : 13 ≤ i
  · have e1 : 2 ^ i = 8192 * 2 ^ (i - 13) := two_pow_split (i := i) (j := 13) h
    have e2 : 2 ^ (i + 1) = 16384 * 2 ^ (i + 1 - 14) := two_pow_split (i := i + 1) (j := 14) (by omega)
    have e3 : i + 1 - 14 = i - 13 := by omega
    rw [e3] at e2
    have hp := Nat.two_pow_pos (i - 13)
    simp only [h, ↓reduceIte]
    exact ⟨(Nat.le_div_iff_mul_le hp).mpr (by omega), (Nat.div_lt_iff_lt_mul hp).mpr (by omega)⟩
  · have e1 : 2 ^ 13 = 2 ^ i * 2 ^ (13 - i) := two_pow_split (by omega)
    have e2 : 2 ^ 14 = 2 ^ (i + 1) * 2 ^ (14 - (i + 1)) := two_pow_split (by omega)
    have e3 : 14 - (i + 1) = 13 - i := by omega
    rw [e3] at e2
    have hp := Nat.two_pow_pos (13 - i)
    have l1 := Nat.mul_le_mul_right (2 ^ (13 - i)) h1
    have l2 := (Nat.mul_lt_mul_right hp).mpr h2
    simp only [h, ↓reduceIte]
    omega

/-- 和不为 0 时:前导零个数、最高位的位置、取出来的尾数。 -/
theorem Sk.man_eq (k : Sk) {a : Nat} (h0 : a ≠ 0) (ha : a < 2 ^ (k.W + k.G + k.L))
    (ow : 13 ≤ k.W + k.G + k.L) :
    k.zc a = k.W + k.G + k.L - msbIdx k.OW a ∧ msbIdx k.OW a < k.W + k.G + k.L ∧
    2 ^ msbIdx k.OW a ≤ a ∧ a < 2 ^ (msbIdx k.OW a + 1) ∧
    k.man a = top14 (msbIdx k.OW a) a - 8192 := by
  have hOW : k.OW = k.W + k.G + k.L + 1 := by simp only [Sk.OW]; omega
  have ha' : a < 2 ^ k.OW := by rw [hOW, Nat.pow_succ]; omega
  obtain ⟨m1, m2⟩ := msbIdx_spec h0 ha'
  have hz : k.zc a = k.W + k.G + k.L - msbIdx k.OW a := by
    simp only [Sk.zc, h0, ↓reduceIte, hOW]; omega
  generalize msbIdx k.OW a = i at *
  unfold Sk.man
  rw [hz, hOW]
  generalize k.W + k.G + k.L = M at *
  have hi : i < M := Nat.lt_of_not_le (fun hmi => by
    have := Nat.pow_le_pow_right (by omega : 0 < 2) hmi; omega)
  have hN : a * 2 ^ (M - i) < 2 ^ (M + 1) := by
    have e : 2 ^ (M + 1) = 2 ^ (i + 1) * 2 ^ (M + 1 - (i + 1)) := two_pow_split (by omega)
    have e' : M + 1 - (i + 1) = M - i := by omega
    rw [e'] at e
    rw [e]; exact (Nat.mul_lt_mul_right (Nat.two_pow_pos (M - i))).mpr m2
  obtain ⟨t1, t2⟩ := top14_range m1 m2
  refine ⟨rfl, hi, m1, m2, ?_⟩
  rw [Nat.mod_eq_of_lt hN]
  have hq : a * 2 ^ (M - i) / 2 ^ (M + 1 - 14) = top14 i a := by
    unfold top14
    by_cases h : 13 ≤ i
    · have e : 2 ^ (M + 1 - 14) = 2 ^ (i - 13) * 2 ^ (M + 1 - 14 - (i - 13)) := two_pow_split (by omega)
      have e' : M + 1 - 14 - (i - 13) = M - i := by omega
      rw [e'] at e
      rw [e, Nat.mul_div_mul_right _ _ (Nat.two_pow_pos (M - i))]
      simp only [h, ↓reduceIte]
    · have e : 2 ^ (M - i) = 2 ^ (13 - i) * 2 ^ (M - i - (13 - i)) := two_pow_split (by omega)
      have e' : M - i - (13 - i) = M + 1 - 14 := by omega
      rw [e'] at e
      rw [e, ← Nat.mul_assoc, Nat.mul_div_cancel _ (Nat.two_pow_pos (M + 1 - 14))]
      simp only [h, ↓reduceIte]
  rw [hq]; omega

/-! ## 打包成 FP20 -/

/-- 输出:20 位的 FP20 和两个标志。 -/
structure FpOut where
  out : Nat
  ovf : Bool
  unf : Bool
  deriving DecidableEq, Repr

/-- RTL 的 8 位指数:最大指数 + C − 前导零个数,在 8 位里回绕。 -/
def Sk.e8 (k : Sk) (X a : Nat) : Nat := (X + k.C + 256 - k.zc a) % 256

/-- 规格化 + 饱和 + 打包。X 是最大指数,S 是加法树的和。
    $signed(e) ≥ 63 ⇔ 63 ≤ e < 128;$signed(e) ≤ 0 ⇔ e = 0 或 e ≥ 128。 -/
def Sk.pack (k : Sk) (X : Nat) (S : Int) : FpOut :=
  let a := S.natAbs
  let s := if S < 0 then 524288 else 0
  let e := k.e8 X a
  let ovf := decide (63 ≤ e ∧ e < 128)
  let unf := decide (e = 0 ∨ 128 ≤ e)
  let r := if unf then s else if ovf then s + 62 * 8192 + 8191 else s + e % 64 * 8192 + k.man a
  ⟨if a = 0 then 0 else r, ovf, unf⟩

/-- 整条通路,右移量取自比较树 c。 -/
def Sk.runWith (k : Sk) (n : Nat) (ls : Nat → Lane) (c : CmpOut) : FpOut :=
  k.pack c.mx (k.sumWith n ls c)

/-- 整条通路(用最大值和减法写的右移量)。 -/
def Sk.run (k : Sk) (n : Nat) (ls : Nat → Lane) : FpOut := k.runWith n ls (idealCmp n ls)

/-- 比较树是对的 ⇒ 用它和用「最大值、减法」算出来的输出一样。 -/
theorem Sk.runWith_eq (k : Sk) (n : Nat) (ls : Nat → Lane) (c : CmpOut) (h : c.Ok n (exs ls)) :
    k.runWith n ls c = k.run n ls := by
  obtain ⟨hm, hs⟩ := h
  have e : k.sumWith n ls c = k.sumWith n ls (idealCmp n ls) := by
    unfold Sk.sumWith
    apply sumTo_congr
    intro i hi
    simp only [idealCmp, hs i hi, exs]
  simp only [Sk.run, Sk.runWith, e, hm, idealCmp]

/-- 和为 0:输出 +0。 -/
theorem Sk.pack_zero (k : Sk) (X : Nat) : (k.pack X 0).out = 0 := by simp [Sk.pack]

/-- ★输出的三种情况。i 是和的最高位的位置,真正的结果指数是 X + i − D:
      ≤ 0     下溢:只剩符号位,指数尾数全 0;
      1..62   正常:{符号, 指数, 和的最高 14 位去掉最前面的 1};
      ≥ 63    饱和:{符号, 62, 全 1}。
    前提里的 X + C < 128、D ≤ 128 保证 8 位有符号的指数算术没有回绕。 -/
theorem Sk.pack_cases (k : Sk) {X : Nat} {S : Int} (cd : k.C + k.D = k.W + k.G + k.L)
    (ow : 13 ≤ k.W + k.G + k.L) (hx : X + k.C < 128) (hd : k.D ≤ 128)
    (h0 : S ≠ 0) (hS : S.natAbs < 2 ^ (k.W + k.G + k.L)) :
    (X + msbIdx k.OW S.natAbs ≤ k.D →
        k.pack X S = ⟨if S < 0 then 524288 else 0, false, true⟩) ∧
    (k.D < X + msbIdx k.OW S.natAbs → X + msbIdx k.OW S.natAbs < k.D + 63 →
        k.pack X S = ⟨(if S < 0 then 524288 else 0) + (X + msbIdx k.OW S.natAbs - k.D) * 8192 +
          (top14 (msbIdx k.OW S.natAbs) S.natAbs - 8192), false, false⟩) ∧
    (k.D + 63 ≤ X + msbIdx k.OW S.natAbs →
        k.pack X S = ⟨(if S < 0 then 524288 else 0) + 62 * 8192 + 8191, true, false⟩) := by
  have ha0 : S.natAbs ≠ 0 := by omega
  obtain ⟨hz, hi, -, -, hman⟩ := k.man_eq ha0 hS ow
  simp only [Sk.pack, Sk.e8, hz, hman, ha0, ↓reduceIte]
  generalize msbIdx k.OW S.natAbs = i at *
  generalize top14 i S.natAbs = t at *
  generalize he : (X + k.C + 256 - (k.W + k.G + k.L - i)) % 256 = e
  refine ⟨fun h => ?_, fun h1 h2 => ?_, fun h => ?_⟩
  · have u : e = 0 ∨ 128 ≤ e := by omega
    have o : ¬(63 ≤ e ∧ e < 128) := by omega
    simp only [u, o, decide_true, decide_false, ↓reduceIte]
  · have ee : e = X + i - k.D := by omega
    subst ee
    have u : ¬(X + i - k.D = 0 ∨ 128 ≤ X + i - k.D) := by omega
    have o : ¬(63 ≤ X + i - k.D ∧ X + i - k.D < 128) := by omega
    have m : (X + i - k.D) % 64 = X + i - k.D := by omega
    simp only [u, o, m, decide_false, ↓reduceIte, Bool.false_eq_true]
  · have u : ¬(e = 0 ∨ 128 ≤ e) := by omega
    have o : 63 ≤ e ∧ e < 128 := by omega
    simp only [u, o, decide_true, decide_false, ↓reduceIte, Bool.false_eq_true, and_self]

/-! ## 输出代表的数 -/

/-- 一个 FP20 位型代表的数,单位 2^-43:{s[19], e[18:13], m[12:0]},指数偏置 31。
    指数域为 0 时按次正规数读(隐含位 0、指数按 1)。指数域 63 不特殊对待 —— 这个库里它就是普通的数。 -/
def fp20Val (x : Nat) : Int :=
  sgn (decide (x / 524288 % 2 = 1))
    (if x / 8192 % 64 = 0 then x % 8192 else (8192 + x % 8192) * 2 ^ (x / 8192 % 64 - 1))

theorem fp20Val_mid {s e t : Nat} (hs : s = 0 ∨ s = 524288) (he : 0 < e) (he' : e < 64)
    (ht1 : 8192 ≤ t) (ht2 : t < 16384) :
    fp20Val (s + e * 8192 + (t - 8192)) = sgn (decide (s = 524288)) (t * 2 ^ (e - 1)) := by
  have e1 : (s + e * 8192 + (t - 8192)) / 8192 % 64 = e := by omega
  have e2 : (s + e * 8192 + (t - 8192)) % 8192 = t - 8192 := by omega
  have e3 : decide ((s + e * 8192 + (t - 8192)) / 524288 % 2 = 1) = decide (s = 524288) :=
    decide_eq_decide.mpr (by omega)
  have e4 : ¬ e = 0 := by omega
  have e5 : 8192 + (t - 8192) = t := by omega
  simp only [fp20Val, e1, e2, e3, e4, e5, ↓reduceIte]

/-- a 只保留最高 14 位(最高的 1 在第 i 位),低位清 0。 -/
def trunc14 (i a : Nat) : Nat := if 13 ≤ i then a / 2 ^ (i - 13) * 2 ^ (i - 13) else a

theorem trunc14_le (i a : Nat) : trunc14 i a ≤ a := by
  unfold trunc14; split
  · exact Nat.div_mul_le_self _ _
  · omega

theorem lt_trunc14_add (i a : Nat) : a < trunc14 i a + 2 ^ (i - 13) := by
  have hp := Nat.two_pow_pos (i - 13)
  unfold trunc14; split
  · have hd := Nat.div_add_mod a (2 ^ (i - 13))
    have hm := Nat.mod_lt a hp
    rw [Nat.mul_comm] at hd
    omega
  · omega

/-- ★正常情况下输出代表的数:2^D · 输出 = ±(和只保留最高 14 位)· 2^(X+12)。
    即:输出 = 加法树的和按截断保留 14 位有效数字;指数公式里的常数是对的。 -/
theorem Sk.pack_mid_val (k : Sk) {X : Nat} {S : Int} (cd : k.C + k.D = k.W + k.G + k.L)
    (ow : 13 ≤ k.W + k.G + k.L) (hx : X + k.C < 128) (hd : k.D ≤ 128)
    (h0 : S ≠ 0) (hS : S.natAbs < 2 ^ (k.W + k.G + k.L))
    (h1 : k.D < X + msbIdx k.OW S.natAbs) (h2 : X + msbIdx k.OW S.natAbs < k.D + 63) :
    fp20Val (k.pack X S).out * ((2 ^ k.D : Nat) : Int) =
      sgn (decide (S < 0)) (trunc14 (msbIdx k.OW S.natAbs) S.natAbs * 2 ^ (X + 12)) := by
  have ha0 : S.natAbs ≠ 0 := by omega
  obtain ⟨-, hi, m1, m2, -⟩ := k.man_eq ha0 hS ow
  obtain ⟨t1, t2⟩ := top14_range m1 m2
  rw [((k.pack_cases cd ow hx hd h0 hS).2.1) h1 h2]
  generalize msbIdx k.OW S.natAbs = i at *
  generalize S.natAbs = a at *
  have hs : decide ((if S < 0 then 524288 else 0) = 524288) = decide (S < 0) :=
    decide_eq_decide.mpr (by split <;> omega)
  rw [fp20Val_mid (by split <;> omega) (by omega) (by omega) t1 t2, hs, sgn_mul_right]
  congr 1
  have ex1 : 2 ^ (X + i - 1) = 2 ^ (X + i - k.D - 1) * 2 ^ (X + i - 1 - (X + i - k.D - 1)) :=
    two_pow_split (by omega)
  have ex1' : X + i - 1 - (X + i - k.D - 1) = k.D := by omega
  rw [ex1'] at ex1
  rw [Nat.mul_assoc, ← ex1]
  unfold top14 trunc14
  by_cases h : 13 ≤ i
  · have ex2 : 2 ^ (X + i - 1) = 2 ^ (i - 13) * 2 ^ (X + i - 1 - (i - 13)) := two_pow_split (by omega)
    have ex2' : X + i - 1 - (i - 13) = X + 12 := by omega
    rw [ex2'] at ex2
    simp only [h, ↓reduceIte]
    rw [Nat.mul_assoc, ← ex2]
  · have ex2 : 2 ^ (X + 12) = 2 ^ (13 - i) * 2 ^ (X + 12 - (13 - i)) := two_pow_split (by omega)
    have ex2' : X + 12 - (13 - i) = X + i - 1 := by omega
    rw [ex2'] at ex2
    simp only [h, ↓reduceIte]
    rw [Nat.mul_assoc, ← ex2]

/-! ## 合起来 -/

/-- 骨架的常数和输入要满足的条件。 -/
structure Sk.WF (k : Sk) (n : Nat) (ls : Nat → Lane) : Prop where
  mag : ∀ i, i < n → (ls i).mag < 2 ^ k.W      -- 尾数装得进 W 位
  cnt : n ≤ 2 ^ k.L                            -- 路数不超过 2^L
  cd  : k.C + k.D = k.W + k.G + k.L            -- 指数公式里的常数与位宽对得上
  ow  : 13 ≤ k.W + k.G + k.L                   -- 规格化那一级至少 14 位
  ex  : ∀ i, i < n → (ls i).ex + k.C ≤ 127      -- 8 位有符号的指数算术不回绕
  c8  : k.C ≤ 127
  d8  : k.D ≤ 128

theorem Sk.WF.hx {k : Sk} {n : Nat} {ls : Nat → Lane} (wf : k.WF n ls) :
    maxTo n (exs ls) + k.C < 128 := by
  have := maxTo_le (n := n) (e := exs ls) (B := 127 - k.C) (fun i hi => by
    have := wf.ex i hi
    show (ls i).ex ≤ 127 - k.C
    omega)
  have := wf.c8
  omega

/-- 加法树的输出装得下:最高位(符号位)之外不会再进位。 -/
theorem Sk.WF.sum_lt {k : Sk} {n : Nat} {ls : Nat → Lane} (wf : k.WF n ls) :
    (k.sum n ls).natAbs < 2 ^ (k.W + k.G + k.L) :=
  k.sumWith_bound n k.L ls _ wf.mag wf.cnt

/-- 和不为 0 时前导零至少 1 个:规格化左移不会把最高的 1 移出去。 -/
theorem Sk.WF.zc_pos {k : Sk} {n : Nat} {ls : Nat → Lane} (wf : k.WF n ls) (h0 : k.sum n ls ≠ 0) :
    1 ≤ k.zc (k.sum n ls).natAbs := by
  obtain ⟨hz, hi, -⟩ := k.man_eq (by omega) wf.sum_lt wf.ow
  omega

/-- ★端到端的误差界(正常情况:结果指数在 1..62 之间)。
    记 X = 最大指数,i = 和的最高位位置,精确和 = 不丢任何位的 Σ ±mag·2^ex:
        | 2^(G+12) · 精确和 − 2^D · 输出 |  <  2^(X+12) · (路数 + 2^(i−13))
    右边第一项是对阶丢的(每路不到最大指数那一档保护位下面的一个最低位),
    第二项正好是输出自己的一个最低位(规格化时截断)。 -/
theorem Sk.run_err (k : Sk) (n : Nat) (ls : Nat → Lane) (wf : k.WF n ls) (h0 : k.sum n ls ≠ 0)
    (h1 : k.D < maxTo n (exs ls) + msbIdx k.OW (k.sum n ls).natAbs)
    (h2 : maxTo n (exs ls) + msbIdx k.OW (k.sum n ls).natAbs < k.D + 63) :
    -((2 ^ (maxTo n (exs ls) + 12) * (n + 2 ^ (msbIdx k.OW (k.sum n ls).natAbs - 13)) : Nat) : Int) <
        ((2 ^ (k.G + 12) : Nat) : Int) * exact n ls -
          ((2 ^ k.D : Nat) : Int) * fp20Val (k.run n ls).out ∧
      ((2 ^ (k.G + 12) : Nat) : Int) * exact n ls -
          ((2 ^ k.D : Nat) : Int) * fp20Val (k.run n ls).out <
        ((2 ^ (maxTo n (exs ls) + 12) * (n + 2 ^ (msbIdx k.OW (k.sum n ls).natAbs - 13)) : Nat) : Int) := by
  obtain ⟨a1, a2⟩ := k.align_err n ls
  have hv := k.pack_mid_val wf.cd wf.ow wf.hx wf.d8 h0 wf.sum_lt h1 h2
  have hrun : (k.run n ls).out = (k.pack (maxTo n (exs ls)) (k.sum n ls)).out := rfl
  rw [hrun, Int.mul_comm ((2 ^ k.D : Nat) : Int), hv]
  have tl := trunc14_le (msbIdx k.OW (k.sum n ls).natAbs) (k.sum n ls).natAbs
  have tu := lt_trunc14_add (msbIdx k.OW (k.sum n ls).natAbs) (k.sum n ls).natAbs
  generalize msbIdx k.OW (k.sum n ls).natAbs = i at *
  generalize maxTo n (exs ls) = X at *
  generalize hS : k.sum n ls = S at *
  generalize exact n ls = V at *
  have hSs : S = sgn (decide (S < 0)) S.natAbs := by
    simp only [sgn, decide_eq_true_eq]; split <;> omega
  -- 2^X · S = ±(|S| · 2^X)
  have hTS : ((2 ^ X : Nat) : Int) * S = sgn (decide (S < 0)) (S.natAbs * 2 ^ X) := by
    rw [← sgn_mul]; rw [← hSs]
  have e12 : (2 : Nat) ^ 12 = 4096 := by decide
  have eX : 2 ^ (X + 12) = 2 ^ X * 4096 := by rw [Nat.pow_add, e12]
  have eG : 2 ^ (k.G + 12) = 2 ^ k.G * 4096 := by rw [Nat.pow_add, e12]
  rw [eX, eG]
  have hT : 0 < 2 ^ X := Nat.two_pow_pos X
  have hQ : 0 < 2 ^ (i - 13) := Nat.two_pow_pos (i - 13)
  generalize S.natAbs = a at *
  generalize trunc14 i a = t at *
  generalize 2 ^ (i - 13) = Q at *
  generalize 2 ^ X = T at *
  -- 截断那一项:±(a·T·4096) − ±(t·T·4096)
  have b := sgn_bounds (decide (S < 0)) (u := a * T * 4096) (v := t * (T * 4096))
    (B := (Q - 1) * T * 4096)
    (by rw [← Nat.mul_assoc]; exact Nat.mul_le_mul_right _ (Nat.mul_le_mul_right _ tl))
    (by
      have : a * T ≤ t * T + (Q - 1) * T := by
        rw [← Nat.add_mul]; exact Nat.mul_le_mul_right _ (by omega)
      rw [← Nat.mul_assoc, ← Nat.add_mul]; exact Nat.mul_le_mul_right _ this)
  have hTS' : sgn (decide (S < 0)) (a * T * 4096) = 4096 * (((T : Nat) : Int) * S) := by
    rw [hTS, ← sgn_mul]; rfl
  rw [hTS'] at b
  have c1 : ((2 ^ k.G * 4096 : Nat) : Int) * V = 4096 * (((2 ^ k.G : Nat) : Int) * V) := by
    rw [Int.natCast_mul]; grind
  rw [c1]
  have n1 : n * (T - 1) = n * T - n := Nat.mul_sub_one n T
  have n2 : (Q - 1) * T * 4096 = (Q * T - T) * 4096 := by rw [Nat.sub_mul, Nat.one_mul]
  have n3 : T * 4096 * (n + Q) = (n * T + Q * T) * 4096 := by grind
  have n4 : n ≤ n * T := Nat.le_mul_of_pos_right n hT
  have n5 : T ≤ Q * T := Nat.le_mul_of_pos_left T hQ
  rw [n1] at a1 a2
  rw [n2] at b
  rw [n3]
  omega

end Aivado
