/-
Requant.lean —— INT32 累加和 → INT8 的重量化。

对着两份 RTL:
  · 04_CONV_INT8/MAC/convi8_requantize.v                  (整层一个右移位数;B2 / 2026-12-05 随非逐通道树删了,模型留着,
                                                           requantPcRtl_mode0 说 pc 版 pc_mode = 0 支路处处等于它)
  · common/core/common_core_requant.v    (逐通道:乘数、bias、右移位数;交付的 CNN bit 用这份)

这里有两层东西:
  「规格」  用不限位宽的整数写的式子(requantSpec / requantPcSpec)—— 设计想算的是什么;
  「RTL 模型」把 Verilog 的每一行照原样写成定宽位向量(requantRtl / requantPcRtl)—— 电路实际算的是什么。
然后证明:
  1. requantRtl_eq_spec        整层版:只要「累加和 + 舍入量」不超过 32 位有符号数,RTL = 规格;
  2. requantRtl_overflow       这个前提去不掉:累加和 = 2^31 - 1、shift = 1 时 RTL 给 -128,规格给 127;
  3. requantPcRtl_mode1_eq_spec  逐通道支路:对【所有】输入 RTL = 规格(50 位中间量不会溢出);
  4. requantPcRtl_mode0          pc 版的 pc_mode=0 支路对所有输入等于原件(tb_requant.v 用 20 万组随机数测的那件事);
  5. requantSpec_range / requantSpec_error  结果一定在 [-128, 127];没饱和、没 ReLU 时,舍入误差不超过半个最低位。

⚠ RTL 模型是照着 Verilog 手写的,不是工具从 .v 文件翻出来的。它和真正的 RTL 是否一致,靠仿真对拍
  (formal/cosim/)来守,不在这里证。
-/
import AivadoFormal.Int8Mac

namespace Aivado

/-! ## 规格(不限位宽的整数) -/

/-- 就近舍入要加的量:右移 s 位之前加 2^(s-1);s = 0 时不加。 -/
def roundBias (s : Nat) : Int := if s = 0 then 0 else 2 ^ (s - 1)

/-- 饱和到 INT8。 -/
def sat8 (v : Int) : Int := if 127 < v then 127 else if v < -128 then -128 else v

/-- 可选的 ReLU:relu 为真时负数变 0。 -/
def reluIf (relu : Bool) (v : Int) : Int := if relu && decide (v < 0) then 0 else v

/-- 整层重量化的规格:q = sat8 (relu (⌊(acc + 2^(s-1)) / 2^s⌋))。 -/
def requantSpec (acc : Int) (s : Nat) (relu : Bool) : Int :=
  sat8 (reluIf relu ((acc + roundBias s) / 2 ^ s))

/-- 逐通道重量化的规格:q = sat8 (relu (⌊(acc·mult + 2^(s-1)) / 2^s⌋ + bias))。bias 加在移位之后。 -/
def requantPcSpec (acc mult bias : Int) (s : Nat) (relu : Bool) : Int :=
  sat8 (reluIf relu ((acc * mult + roundBias s) / 2 ^ s + bias))

/-! ## RTL 模型(定宽位向量,逐行对应 Verilog) -/

/-- `(shift == 0) ? 0 : (1 <<< (shift - 1))`,结果宽 w 位。 -/
def rtlRound (w : Nat) (n : Nat) : BitVec w := if n = 0 then 0#w else (1#w) <<< (n - 1)

/-- `(relued > QMAX) ? QMAX : (relued < QMIN) ? QMIN : relued[7:0]`(有符号比较)。 -/
def sat8Rtl {w : Nat} (v : BitVec w) : BitVec 8 :=
  if (127#w).slt v then 127#8 else if v.slt (-128#w) then -128#8 else v.setWidth 8

/-- `(relu && x[msb]) ? 0 : x`。 -/
def reluRtl {w : Nat} (relu : Bool) (v : BitVec w) : BitVec w := if relu && v.msb then 0#w else v

/-- convi8_requantize(IN_DW = 32,OUT_DW = 8;RTL 文件 B2 已删,见文件头)。
```
wire signed [31:0] round_bias = (shift == 0) ? 0 : (1 <<< (shift - 1));
wire signed [31:0] biased     = acc_i + round_bias;
wire signed [31:0] shifted    = biased >>> shift;
wire signed [31:0] relued     = (relu && shifted[31]) ? 0 : shifted;
assign q_o = (relued > QMAX) ? QMAX : (relued < QMIN) ? QMIN : relued[7:0];
``` -/
def requantRtl (acc : BitVec 32) (shift : BitVec 5) (relu : Bool) : BitVec 8 :=
  let biased := acc + rtlRound 32 shift.toNat
  let shifted := biased.sshiftRight shift.toNat
  sat8Rtl (reluRtl relu shifted)

/-- common_core_requant(IN_DW = 32,MULT_DW = 18,BIAS_DW = 16,PROD_DW = 50)。
```
wire signed [31:0] shifted_m0 = (acc_i + round_m0) >>> shift;
wire signed [49:0] prod       = acc_i * mult;
wire signed [49:0] affine_m1  = ((prod + round_m1) >>> shift) + $signed(bias);
wire signed [49:0] pre_relu   = pc_mode ? affine_m1 : {{18{shifted_m0[31]}}, shifted_m0};
wire signed [49:0] relued     = (relu && pre_relu[49]) ? 0 : pre_relu;
assign q_o = (relued > QMAX) ? QMAX : (relued < QMIN) ? QMIN : relued[7:0];
``` -/
def requantPcRtl (acc : BitVec 32) (shift : BitVec 5) (relu pcMode : Bool)
    (mult : BitVec 18) (bias : BitVec 16) : BitVec 8 :=
  let shiftedM0 := (acc + rtlRound 32 shift.toNat).sshiftRight shift.toNat
  let prod : BitVec 50 := acc.signExtend 50 * mult.signExtend 50
  let affineM1 := (prod + rtlRound 50 shift.toNat).sshiftRight shift.toNat + bias.signExtend 50
  let preRelu := if pcMode then affineM1 else shiftedM0.signExtend 50
  sat8Rtl (reluRtl relu preRelu)

/-! ## 小引理 -/

theorem roundBias_nonneg (s : Nat) : 0 ≤ roundBias s := by
  unfold roundBias; split
  · omega
  · exact Int.le_of_lt (Int.pow_pos (by omega))

/-- 舍入量的位向量值就是 2^(n-1)(n ≤ 31,32 位和 50 位都装得下)。逐个 n 算出来的。 -/
theorem rtlRound32_toInt : ∀ n : Fin 32, (rtlRound 32 n.val).toInt = roundBias n.val := by decide

theorem rtlRound50_toInt : ∀ n : Fin 32, (rtlRound 50 n.val).toInt = roundBias n.val := by decide

/-- 舍入量最大是 2^30。 -/
theorem roundBias_le : ∀ n : Fin 32, roundBias n.val ≤ 1073741824 := by decide

theorem shift_lt (shift : BitVec 5) : shift.toNat < 32 := shift.isLt

/-- 截到 8 位:值本来就在 [-128, 127] 里时不变。 -/
theorem toInt_trunc8 {w : Nat} (x : BitVec w) (hw : 8 ≤ w)
    (h1 : -128 ≤ x.toInt) (h2 : x.toInt ≤ 127) : (x.setWidth 8).toInt = x.toInt := by
  rw [← BitVec.signExtend_eq_setWidth_of_le x hw, BitVec.toInt_signExtend, Nat.min_eq_left hw]
  apply Int.bmod_eq_of_le <;> omega

theorem sat8Rtl32_toInt (x : BitVec 32) : (sat8Rtl x).toInt = sat8 x.toInt := by
  have e1 : (127#32).toInt = 127 := by decide
  have e2 : (-128#32).toInt = -128 := by decide
  unfold sat8Rtl sat8
  simp only [BitVec.slt_eq_decide, e1, e2, decide_eq_true_eq]
  split
  · decide
  · split
    · decide
    · exact toInt_trunc8 x (by omega) (by omega) (by omega)

theorem sat8Rtl50_toInt (x : BitVec 50) : (sat8Rtl x).toInt = sat8 x.toInt := by
  have e1 : (127#50).toInt = 127 := by decide
  have e2 : (-128#50).toInt = -128 := by decide
  unfold sat8Rtl sat8
  simp only [BitVec.slt_eq_decide, e1, e2, decide_eq_true_eq]
  split
  · decide
  · split
    · decide
    · exact toInt_trunc8 x (by omega) (by omega) (by omega)

theorem reluRtl_toInt {w : Nat} (relu : Bool) (x : BitVec w) :
    (reluRtl relu x).toInt = reluIf relu x.toInt := by
  unfold reluRtl reluIf
  rw [BitVec.msb_eq_toInt]
  split <;> simp

/-- 除以正数不会让数跑出 [lo, hi](lo ≤ 0 ≤ hi)。 -/
theorem ediv_bounds {x lo hi d : Int} (hd : 0 < d) (hlo : lo ≤ 0) (hhi : 0 ≤ hi)
    (h1 : lo ≤ x) (h2 : x ≤ hi) : lo ≤ x / d ∧ x / d ≤ hi := by
  by_cases hx : 0 ≤ x
  · have a := Int.ediv_nonneg hx (Int.le_of_lt hd)
    have b := Int.ediv_le_self d hx
    constructor <;> omega
  · have hx' : x < 0 := by omega
    have a := Int.ediv_neg_of_neg_of_pos hx' hd
    have b : x ≤ x / d := by
      apply Int.le_ediv_of_mul_le hd
      have : x * d ≤ x * 1 := Int.mul_le_mul_of_nonpos_left (by omega) (by omega)
      omega
    constructor <;> omega

/-- |a| ≤ 2^31、|m| ≤ 2^17 ⇒ |a·m| ≤ 2^48。 -/
theorem mul_bounds_32_18 {a m : Int} (ha1 : -2147483648 ≤ a) (ha2 : a ≤ 2147483648)
    (hm1 : -131072 ≤ m) (hm2 : m ≤ 131072) :
    -281474976710656 ≤ a * m ∧ a * m ≤ 281474976710656 := by
  have h1 : 0 ≤ (2147483648 + a) * (131072 + m) := Int.mul_nonneg (by omega) (by omega)
  have h2 : 0 ≤ (2147483648 - a) * (131072 - m) := Int.mul_nonneg (by omega) (by omega)
  have h3 : 0 ≤ (2147483648 + a) * (131072 - m) := Int.mul_nonneg (by omega) (by omega)
  have h4 : 0 ≤ (2147483648 - a) * (131072 + m) := Int.mul_nonneg (by omega) (by omega)
  have e1 : (2147483648 + a) * (131072 + m) = 281474976710656 + 2147483648 * m + 131072 * a + a * m := by grind
  have e2 : (2147483648 - a) * (131072 - m) = 281474976710656 - 2147483648 * m - 131072 * a + a * m := by grind
  have e3 : (2147483648 + a) * (131072 - m) = 281474976710656 - 2147483648 * m + 131072 * a - a * m := by grind
  have e4 : (2147483648 - a) * (131072 + m) = 281474976710656 + 2147483648 * m - 131072 * a - a * m := by grind
  rw [e1] at h1; rw [e2] at h2; rw [e3] at h3; rw [e4] at h4
  constructor <;> omega

/-! ## 定理 -/

/-- ★整层版:RTL = 规格,前提是「累加和 + 舍入量」没有超过 32 位有符号数的上限。
    RTL 里 `acc_i + round_bias` 是在 32 位里做的,超了会回绕。 -/
theorem requantRtl_eq_spec (acc : BitVec 32) (shift : BitVec 5) (relu : Bool)
    (h : acc.toInt + roundBias shift.toNat ≤ 2147483647) :
    (requantRtl acc shift relu).toInt = requantSpec acc.toInt shift.toNat relu := by
  have hs := shift_lt shift
  have hr := rtlRound32_toInt ⟨shift.toNat, hs⟩
  have hr0 := roundBias_nonneg shift.toNat
  have hlo := BitVec.le_toInt acc
  simp only at hr
  have hb : (acc + rtlRound 32 shift.toNat).toInt = acc.toInt + roundBias shift.toNat := by
    rw [BitVec.toInt_add, hr]
    apply Int.bmod_eq_of_le <;> omega
  unfold requantRtl requantSpec
  simp only [sat8Rtl32_toInt, reluRtl_toInt, BitVec.toInt_sshiftRight, hb,
    Int.shiftRight_eq_div_pow, Int.natCast_pow]
  rfl

/-- ★前提去不掉的见证:acc = 2^31 - 1、shift = 1、不开 ReLU。
    规格:(2^31 - 1 + 1) / 2 = 2^30,饱和成 127;RTL:加 1 回绕成 -2^31,右移成 -2^30,饱和成 -128。 -/
theorem requantRtl_overflow :
    (requantRtl 0x7FFFFFFF#32 1#5 false).toInt = -128 ∧
    requantSpec (0x7FFFFFFF#32).toInt 1 false = 127 := by decide

/-- ★逐通道支路:对所有输入 RTL = 规格。50 位足够装下「32 位 × 18 位 + 舍入量」再加 16 位 bias,没有前提。 -/
theorem requantPcRtl_mode1_eq_spec (acc : BitVec 32) (shift : BitVec 5) (relu : Bool)
    (mult : BitVec 18) (bias : BitVec 16) :
    (requantPcRtl acc shift relu true mult bias).toInt =
      requantPcSpec acc.toInt mult.toInt bias.toInt shift.toNat relu := by
  have hs := shift_lt shift
  have hr := rtlRound50_toInt ⟨shift.toNat, hs⟩
  have hr0 := roundBias_nonneg shift.toNat
  have hr1 := roundBias_le ⟨shift.toNat, hs⟩
  simp only at hr hr1
  have ha1 := BitVec.le_toInt acc
  have ha2 := BitVec.toInt_le (x := acc)
  have hm1 := BitVec.le_toInt mult
  have hm2 := BitVec.toInt_le (x := mult)
  have hb1 := BitVec.le_toInt bias
  have hb2 := BitVec.toInt_le (x := bias)
  obtain ⟨hp1, hp2⟩ := mul_bounds_32_18 (a := acc.toInt) (m := mult.toInt)
    (by omega) (by omega) (by omega) (by omega)
  -- 乘积不溢出
  have hprod : (acc.signExtend 50 * mult.signExtend 50).toInt = acc.toInt * mult.toInt := by
    rw [BitVec.toInt_mul, BitVec.toInt_signExtend_of_le (by omega),
      BitVec.toInt_signExtend_of_le (by omega)]
    apply Int.bmod_eq_of_le <;> omega
  -- 加舍入量不溢出
  have hsum : (acc.signExtend 50 * mult.signExtend 50 + rtlRound 50 shift.toNat).toInt =
      acc.toInt * mult.toInt + roundBias shift.toNat := by
    rw [BitVec.toInt_add, hprod, hr]
    apply Int.bmod_eq_of_le <;> omega
  -- 右移之后仍在原来的范围里
  have hd : (0 : Int) < 2 ^ shift.toNat := Int.pow_pos (by omega)
  obtain ⟨hq1, hq2⟩ := ediv_bounds (x := acc.toInt * mult.toInt + roundBias shift.toNat)
    (lo := -281474976710656) (hi := 281476050452480) hd (by omega) (by omega) (by omega) (by omega)
  have hshift : ((acc.signExtend 50 * mult.signExtend 50 + rtlRound 50 shift.toNat).sshiftRight
      shift.toNat).toInt = (acc.toInt * mult.toInt + roundBias shift.toNat) / 2 ^ shift.toNat := by
    rw [BitVec.toInt_sshiftRight, hsum, Int.shiftRight_eq_div_pow, Int.natCast_pow]; rfl
  -- 加 bias 不溢出
  have haff : ((acc.signExtend 50 * mult.signExtend 50 + rtlRound 50 shift.toNat).sshiftRight
      shift.toNat + bias.signExtend 50).toInt =
      (acc.toInt * mult.toInt + roundBias shift.toNat) / 2 ^ shift.toNat + bias.toInt := by
    rw [BitVec.toInt_add, hshift, BitVec.toInt_signExtend_of_le (by omega)]
    apply Int.bmod_eq_of_le <;> omega
  unfold requantPcRtl requantPcSpec
  simp only [ite_true, sat8Rtl50_toInt, reluRtl_toInt, haff]

/-- 符号扩展之后再做 ReLU + 饱和,与直接在 32 位上做相同。 -/
theorem sat_relu_signExtend (relu : Bool) (x : BitVec 32) :
    sat8Rtl (reluRtl relu (x.signExtend 50)) = sat8Rtl (reluRtl relu x) := by
  apply BitVec.toInt_inj.mp
  rw [sat8Rtl50_toInt, sat8Rtl32_toInt, reluRtl_toInt, reluRtl_toInt,
    BitVec.toInt_signExtend_of_le (by omega)]

/-- ★pc 版的 pc_mode = 0 支路,对所有输入等于原件 convi8_requantize(mult / bias 是什么都不影响)。 -/
theorem requantPcRtl_mode0 (acc : BitVec 32) (shift : BitVec 5) (relu : Bool)
    (mult : BitVec 18) (bias : BitVec 16) :
    requantPcRtl acc shift relu false mult bias = requantRtl acc shift relu := by
  unfold requantPcRtl requantRtl
  simp only [Bool.false_eq_true, ite_false]
  exact sat_relu_signExtend relu _

/-! ## 规格本身的性质 -/

theorem sat8_range (v : Int) : IsI8 (sat8 v) := by
  unfold sat8 IsI8; split
  · omega
  · split <;> omega

/-- 输出一定是 INT8。 -/
theorem requantSpec_range (acc : Int) (s : Nat) (relu : Bool) : IsI8 (requantSpec acc s relu) :=
  sat8_range _

theorem requantPcSpec_range (acc mult bias : Int) (s : Nat) (relu : Bool) :
    IsI8 (requantPcSpec acc mult bias s relu) := sat8_range _

/-- 开了 ReLU,输出一定不是负数。 -/
theorem requantSpec_relu_nonneg (acc : Int) (s : Nat) : 0 ≤ requantSpec acc s true := by
  unfold requantSpec sat8 reluIf
  by_cases h : (acc + roundBias s) / 2 ^ s < 0
  · simp [h]
  · simp only [h, decide_false, Bool.and_false, Bool.false_eq_true, ite_false]
    split
    · omega
    · split <;> omega

/-- ★就近舍入的误差:不开 ReLU、没有饱和(结果就是商本身)时,q·2^s 与 acc 相差不超过半个最低位:
    -2^(s-1) < q·2^s - acc ≤ 2^(s-1)(s ≥ 1)。恰好在中间时往大的方向舍。 -/
theorem requantSpec_error (acc : Int) (s : Nat) (hs : 0 < s) :
    -(2 : Int) ^ (s - 1) < (acc + roundBias s) / 2 ^ s * 2 ^ s - acc ∧
      (acc + roundBias s) / 2 ^ s * 2 ^ s - acc ≤ 2 ^ (s - 1) := by
  generalize hq : (acc + roundBias s) / 2 ^ s = q
  have hd : (0 : Int) < 2 ^ s := Int.pow_pos (by omega)
  have hrb : roundBias s = 2 ^ (s - 1) := by unfold roundBias; simp; omega
  have hpow : (2 : Int) ^ s = 2 * 2 ^ (s - 1) := by
    have : s = (s - 1) + 1 := by omega
    rw [this, Int.pow_succ]; simp; omega
  have h1 : q * 2 ^ s ≤ acc + roundBias s := by rw [← hq]; exact Int.ediv_mul_le _ (by omega)
  have h2 : acc + roundBias s < (q + 1) * 2 ^ s := by
    rw [← hq]; exact Int.lt_ediv_add_one_mul_self _ hd
  have e : (q + 1) * 2 ^ s = q * 2 ^ s + 2 ^ s := by rw [Int.add_mul]; simp
  rw [e] at h2
  rw [hrb] at h1 h2
  clear e hq
  generalize q * 2 ^ s = Q at h1 h2 ⊢
  rw [hpow] at h2
  constructor <;> omega

end Aivado
