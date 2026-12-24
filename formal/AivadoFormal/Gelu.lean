/-
Gelu.lean —— 矩阵乘输出侧的 GELU(src/operator/ops/gemm/gemm_gelu.v;交付的 LLM bit 带 GELU_PIPE7)。
  谁在用:sdk/baremetal/examples/acc_tinystories.c 的 FFN1(gemm 的 POST.gelu_en,可连同 POST.bias_en 的硬件 bias;B4 之前是 reg15 第 24 / 25 位)。
  GPT-2 的固件(acc_gpt2.c)不用它:GPT-2 要的是 gelu_new(tanh 那个式子),而且 FC1 的 reduction 被拆成几块时硬件 GELU 用不上,
  那里是 CPU 查表算的 —— 所以板上的 GPT-2 回归不经过这个单元。

每一路(一个 FP16)互不相干:先可选地加一个 bias,再可选地过 GELU。GELU 用的是二次多项式近似
    GELU(x) ≈ x · 0.5 · (1 + L(x/√2)),   L(z) = sgn(z) · (α · (min(|z|, −β) + β)² + 1),   α = −0.2888,β = −1.769
全部用现成的两输入 FP16 乘 / 加(第六轮的 mul16 / add16)串起来:8 个运算加一个比较选择。

这里有的:
  · 一路的函数 geluLane,整个单元的函数 geluOut(bias、GELU 两个开关);
  · 流水怎么切不改变函数:5 级(gelu_stage5)和 GELU_PIPE7 的 7 级(gelu_stage7)都等于 geluLane;
  · 截断区(|z| 的位型大于 −β 的位型,也就是 |x| 大约 ≥ 2.5)的两条:
      负的一侧输出恰好是 +0(gelu_clip_neg)—— 不是「很小的数」,所以乘上多大的 x 都不会冒出东西来;
      正的一侧输出恰好等于输入(gelu_clip_pos;输入指数域是 31 时除外,那时乘法器饱和成 {30, 全 1})。
没有的:中间那一段(|x| < 2.5)离真正的 GELU 有多远 —— 那是数值问题,见 formal/README.md 里按全部 65536 个输入量出来的表;
  「输出的绝对值不超过输入」「符号不变或为 0」「输入为 0 输出为 0」这三条是 i8ref gelu-vectors 在全部输入上算出来的,不是定理。
与 RTL 的对拍(全部 65536 个输入逐位相同、5 级和 7 级、带 bias):formal/cosim/run_gelu.sh。
-/
import AivadoFormal.FpScalar

namespace Aivado

/-- 常数的 FP16 位型(gemm_gelu.v 的 localparam)。 -/
def gRsqrt2 : Nat := 0x39A8   -- 1/√2
def gAlpha  : Nat := 0xB49F   -- α = −0.2888
def gBeta   : Nat := 0xBF13   -- β = −1.769
def gNBeta  : Nat := 0x3F13   -- −β,截断的上限
def gOne    : Nat := 0x3C00
def gHalf   : Nat := 0x3800

/-- z = x · (1/√2)。 -/
def geluZ (x : Nat) : Nat := (mul16 x gRsqrt2).out
/-- t = min(|z|, −β):正数的位型是单调的,RTL 直接比低 15 位。 -/
def geluT (z : Nat) : Nat := if gNBeta < z % 32768 then gNBeta else z % 32768
/-- u = t + β,u2 = u · u。 -/
def geluU2 (t : Nat) : Nat := (mul16 (add16 t gBeta).out (add16 t gBeta).out).out
/-- Lp = α · u2 + 1。 -/
def geluLp (u2 : Nat) : Nat := (add16 (mul16 gAlpha u2).out gOne).out
/-- L = sgn(z) · Lp(z 为负时翻 Lp 的符号位),g0 = 1 + L。 -/
def geluG0 (zneg : Bool) (lp : Nat) : Nat :=
  (add16 gOne (((if zneg then 1 else 0) + lp / 32768) % 2 * 32768 + lp % 32768)).out
/-- g = 0.5 · g0,y = x · g。 -/
def geluY (x g0 : Nat) : Nat := (mul16 x (mul16 gHalf g0).out).out

/-- 一路的 GELU(gemm_gelu_comb 的一个 lane,也是 gemm_gelu 的 en = 1、bias_en = 0)。 -/
def geluLane (x : Nat) : Nat :=
  geluY x (geluG0 (decide (geluZ x / 32768 % 2 = 1)) (geluLp (geluU2 (geluT (geluZ x)))))

/-- 整个单元的一路:bias_en 时先加 bias(关着时绕过加法器,逐位等于输入),en 时再过 GELU。 -/
def geluOut (en biasEn : Bool) (bias x : Nat) : Nat :=
  let xb := if biasEn then (add16 x bias).out else x
  if en then geluLane xb else xb

/-- 两个开关都关:逐位等于输入。 -/
theorem gelu_off (bias x : Nat) : geluOut false false bias x = x := rfl

/-! ## 流水怎么切

RTL 把这串运算切成几级寄存器,每一级把「还要用的量」一起打一拍(x 一路带到最后一级)。
下面把每一级写成「上一级寄存器的内容 → 这一级寄存器的内容」,合起来应当就是 geluLane。 -/

/-- 5 级里 GELU 本体的三级:③ (x, z 的符号, u2) ④ (x, g0) ⑤ y。 -/
def gS3 (x : Nat) : Nat × Bool × Nat := (x, decide (geluZ x / 32768 % 2 = 1), geluU2 (geluT (geluZ x)))
def gS4 (r : Nat × Bool × Nat) : Nat × Nat := (r.1, geluG0 r.2.1 (geluLp r.2.2))
def gS5 (r : Nat × Nat) : Nat := geluY r.1 r.2

theorem gelu_stage5 (x : Nat) : gS5 (gS4 (gS3 x)) = geluLane x := rfl

/-- GELU_PIPE7:③ 拆成 ③a (x, t, z 的符号) → ③b (x, z 的符号, u2);④ 拆成 ④a (x, Lp, z 的符号) → ④b (x, g0)。 -/
def gS3a (x : Nat) : Nat × Nat × Bool := (x, geluT (geluZ x), decide (geluZ x / 32768 % 2 = 1))
def gS3b (r : Nat × Nat × Bool) : Nat × Bool × Nat := (r.1, r.2.2, geluU2 r.2.1)
def gS4a (r : Nat × Bool × Nat) : Nat × Nat × Bool := (r.1, geluLp r.2.2, r.2.1)
def gS4b (r : Nat × Nat × Bool) : Nat × Nat := (r.1, geluG0 r.2.2 r.2.1)

/-- ★多切的两刀不改变函数:7 级和 5 级算的是同一个东西。 -/
theorem gelu_stage7 (x : Nat) : gS5 (gS4b (gS4a (gS3b (gS3a x)))) = geluLane x := rfl

/-! ## 截断区 -/

/-- 截断之后 t 是常数 −β,后面一直到 Lp 都是常数:u = 0、u2 = 0、α·u2 = 0、Lp = 1。 -/
theorem gelu_clip_lp : geluLp (geluU2 gNBeta) = gOne := by decide +kernel

/-- z 为负:g0 = 1 + (−1),指数域是 0(这个加法器相消得 0 时输出 {s, 0, 0})。 -/
theorem gelu_clip_g0_neg : geluG0 true gOne / 1024 % 32 = 0 := by decide +kernel
/-- z 为正:g0 = 1 + 1 = 2,乘 0.5 正好是 1。 -/
theorem gelu_clip_g_pos : (mul16 gHalf (geluG0 false gOne)).out = gOne := by decide +kernel

/-- 乘法器:有一个操作数的指数域是 0,输出就是全 0(符号也清掉)。 -/
theorem mul16_zero_right (a b : Nat) (hb : b / 1024 % 32 = 0) : (mul16 a b).out = 0 := by
  simp [mul16, mulCore, dec16, hb, enc16]

theorem mul16_zero_left (a b : Nat) (ha : a / 1024 % 32 = 0) : (mul16 a b).out = 0 := by
  simp [mul16, mulCore, dec16, ha, enc16]

/-- 乘法器:乘以 1.0,正规的输入(指数域 1..30)原样出来。 -/
theorem mul16_one {x : Nat} (hx : x < 65536) (h0 : x / 1024 % 32 ≠ 0) (h31 : x / 1024 % 32 ≠ 31) :
    (mul16 x gOne).out = x := by
  have he : x / 1024 % 32 < 32 := Nat.mod_lt _ (by omega)
  have hm : x % 1024 < 1024 := Nat.mod_lt _ (by omega)
  have hP : (1024 + x % 1024) * (1024 + 0) / 1024 % 1024 = x % 1024 := by
    rw [Nat.add_zero, Nat.mul_div_cancel _ (by omega : 0 < 1024)]; omega
  have hlt : ¬ (2 * 1024 * 1024 ≤ (1024 + x % 1024) * (1024 + 0)) := by omega
  have hd : dec16 gOne = ⟨false, 15, 0⟩ := by decide
  have hxd : dec16 x = ⟨decide (x / 32768 % 2 = 1), x / 1024 % 32, x % 1024⟩ := rfl
  simp only [mul16, mulCore, mulE, hd, hxd]
  simp only [hlt, hP]
  have c1 : ¬ ((x : Int) / 1024 % 32 ≤ 0) := by omega
  have c2 : ¬ (31 ≤ (x : Int) / 1024 % 32) := by omega
  by_cases hs : x / 32768 % 2 = 1
  · simp [hs, h0, enc16, c1, c2]
    omega
  · simp [hs, h0, enc16, c1, c2]
    omega

/-- ★截断区、z 为负(x 大约 ≤ −2.5):输出恰好是 +0。 -/
theorem gelu_clip_neg {x : Nat} (hz : gNBeta < geluZ x % 32768) (hs : geluZ x / 32768 % 2 = 1) : geluLane x = 0 := by
  have ht : geluT (geluZ x) = gNBeta := by simp [geluT, hz]
  have h0 : (mul16 gHalf (geluG0 true gOne)).out = 0 := mul16_zero_right _ _ gelu_clip_g0_neg
  simp only [geluLane, ht, gelu_clip_lp, hs, decide_true, geluY, h0]
  exact mul16_zero_right _ _ (by decide)

/-- ★截断区、z 为正(x 大约 ≥ 2.5)、输入是正规数且指数域不是 31:输出恰好等于输入。 -/
theorem gelu_clip_pos {x : Nat} (hx : x < 65536) (hz : gNBeta < geluZ x % 32768) (hs : geluZ x / 32768 % 2 = 0)
    (h0 : x / 1024 % 32 ≠ 0) (h31 : x / 1024 % 32 ≠ 31) : geluLane x = x := by
  have ht : geluT (geluZ x) = gNBeta := by simp [geluT, hz]
  have hd : decide (geluZ x / 32768 % 2 = 1) = false := by simp [hs]
  simp only [geluLane, ht, gelu_clip_lp, hd, geluY, gelu_clip_g_pos]
  exact mul16_one hx h0 h31

end Aivado
