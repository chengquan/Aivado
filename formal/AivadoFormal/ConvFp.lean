/-
  浮点卷积 ops/conv(第三十七轮):FP16 的特征图 × INT4 的权重 → FP16。

  一个 tap(输入通道组 g、ky、kx)上 16 个通道的点积由 common_fp_fpcint_mac_top 做成 FP20(第六轮的 fimHw,scale 写死成 1.0);
  同一个输出像素的各个 tap 用 FP20 加法器(第六轮的 add20)按「输入通道组在外、ky、kx 在里」的次序累加,第一项从 0 加起;
  最后一个 tap 加完之后转回 FP16(f20to16),可选 ReLU。这里把它写成函数 cfPix,和 RTL 写回 DRAM 的输出逐位比
  (formal/cosim/run_convfp.sh)。浮点加法不结合,所以次序就是硬件的次序。

  累加级 conv_core_acc_fp(tp_memory、load_new_data、addr)和矩阵乘的是同一个骨架,第七轮的 acc_stripe 对任意二元运算成立,这里直接用。
-/
import AivadoFormal.Mvm
import AivadoFormal.FpConv

namespace Aivado

/-- FP20 加法器(common_fp_appx_fp20addfp20_out_fp20_comb)。 -/
def cfAdd (a b : Nat) : Nat := (add20 a b).out

/-- 一个 tap 的点积:16 个 FP16 × 16 个 INT4(4 位补码)→ FP20。Systolic 阵列里点积单元的 scale 写死成 FP16 的 1.0。 -/
def cfDot (a b : Nat → Nat) : Nat := (fimHw 4 16 true a b 0x3C00).out

/-- 任意 Tin 档的点积(第四十轮):Tin 路的 common_fp_fpcint_mac_top,L = log2 Tin。Tin = 16 时就是 cfDot。 -/
def cfDotT (tin : Nat) (a b : Nat → Nat) : Nat := (fimHw (Nat.log2 tin) tin true a b 0x3C00).out

theorem cfDotT_16 (a b : Nat → Nat) : cfDotT 16 a b = cfDot a b := by
  have h : Nat.log2 16 = 4 := by decide
  unfold cfDotT cfDot
  rw [h]

/-- 出口:FP20 → FP16,可选 ReLU(负数截成 0)。 -/
def cfFinish (relu : Bool) (acc : Nat) : Nat :=
  if relu && decide (f20to16 acc / 32768 % 2 = 1) then 0 else f20to16 acc

/-- 形状。G = 输入通道组数(每组 Tin 个通道;Tin 缺省 16)。输出一侧的并行度 Tout 不出现在这里:
    它只决定特征图在 DRAM 里怎么切片、一次算几个输出通道,不改变任何一个输出的值(见文件末尾的排布一节)。 -/
structure CfShape where
  G : Nat
  Hin : Nat
  Win : Nat
  Ky : Nat
  Kx : Nat
  Sy : Nat
  Sx : Nat
  Py : Nat
  Px : Nat
  Tin : Nat := 16
  deriving DecidableEq, Repr

/-- tap 的总数。 -/
def CfShape.taps (s : CfShape) : Nat := s.G * s.Ky * s.Kx

/-- 第 t 个 tap 是哪个输入通道组、哪个 ky、kx:t = (g·Ky + ky)·Kx + kx(conv_fsm_dat 的循环:kx 最里,然后 ky,然后输入通道组)。 -/
def CfShape.tapG (s : CfShape) (t : Nat) : Nat := t / (s.Ky * s.Kx)
def CfShape.tapKy (s : CfShape) (t : Nat) : Nat := t / s.Kx % s.Ky
def CfShape.tapKx (s : CfShape) (t : Nat) : Nat := t % s.Kx

/-- 带 padding 的取数:坐标落在特征图外面时是 0(RTL 不读 RAM,给全 0)。act ch h w = 特征图。 -/
def cfActAt (s : CfShape) (act : Nat → Nat → Nat → Nat) (ch ho wo ky kx : Nat) : Nat :=
  if s.Py ≤ ho * s.Sy + ky ∧ ho * s.Sy + ky - s.Py < s.Hin ∧ s.Px ≤ wo * s.Sx + kx ∧ wo * s.Sx + kx - s.Px < s.Win
  then act ch (ho * s.Sy + ky - s.Py) (wo * s.Sx + kx - s.Px) else 0

/-- 输出通道 co、输出像素 (ho, wo) 在第 t 个 tap 上的点积。wt co ch ky kx = 权重(4 位码)。 -/
def cfTapDot (s : CfShape) (act : Nat → Nat → Nat → Nat) (wt : Nat → Nat → Nat → Nat → Nat) (co ho wo t : Nat) : Nat :=
  cfDotT s.Tin (fun i => cfActAt s act (s.tapG t * s.Tin + i) ho wo (s.tapKy t) (s.tapKx t))
        (fun i => wt co (s.tapG t * s.Tin + i) (s.tapKy t) (s.tapKx t))

/-- ★一个输出:从 0 起按 tap 的次序用 FP20 加法器累加,再转回 FP16。 -/
def cfPix (relu : Bool) (s : CfShape) (act : Nat → Nat → Nat → Nat) (wt : Nat → Nat → Nat → Nat → Nat)
    (co ho wo : Nat) : Nat :=
  cfFinish relu (accum cfAdd 0 (fun t _ => cfTapDot s act wt co ho wo t) s.taps 0)

/-- tap 的拆法是一一对应的:t ↔ (g, ky, kx)。 -/
theorem cf_tap_decomp (s : CfShape) (g ky kx : Nat) (hky : ky < s.Ky) (hkx : kx < s.Kx) :
    s.tapG ((g * s.Ky + ky) * s.Kx + kx) = g ∧ s.tapKy ((g * s.Ky + ky) * s.Kx + kx) = ky ∧
    s.tapKx ((g * s.Ky + ky) * s.Kx + kx) = kx := by
  have hKx : 0 < s.Kx := by omega
  have hKy : 0 < s.Ky := by omega
  have e1 : ((g * s.Ky + ky) * s.Kx + kx) / s.Kx = g * s.Ky + ky := by
    rw [Nat.mul_comm, Nat.mul_add_div hKx, Nat.div_eq_of_lt hkx, Nat.add_zero]
  have e2 : ((g * s.Ky + ky) * s.Kx + kx) % s.Kx = kx := by
    rw [Nat.mul_comm, Nat.mul_add_mod, Nat.mod_eq_of_lt hkx]
  refine ⟨?_, ?_, ?_⟩
  · unfold CfShape.tapG
    rw [Nat.mul_comm s.Ky s.Kx, ← Nat.div_div_eq_div_mul, e1]
    rw [Nat.mul_comm, Nat.mul_add_div hKy, Nat.div_eq_of_lt hky, Nat.add_zero]
  · unfold CfShape.tapKy
    rw [e1, Nat.mul_comm, Nat.mul_add_mod, Nat.mod_eq_of_lt hky]
  · unfold CfShape.tapKx
    exact e2

/-- ★累加级按硬件的走法(每遍 = 一个 tap 扫一条 stripe 的 P 个像素,部分和存在 tp_memory 里)跑下来,
    最后一遍第 p 拍加法器的输出 = 第 p 个像素从 0 起按 tap 的次序累加的结果;跑完之后回到起点。
    D t p = 第 t 个 tap、条内第 p 个像素的点积。就是第七轮的 acc_stripe,运算换成 FP20 加法器。 -/
theorem cf_stripe (D : Nat → Nat → Nat) (P T : Nat) (hP : 0 < P) (hT : 0 < T) (st : AccState Nat)
    (h0 : st.addr = 0) (hl : st.loadNew = true) :
    (∀ p, p < P → passOut cfAdd 0 (D (T - 1)) P true p (stripeRun cfAdd 0 D P T (T - 1) st) = accum cfAdd 0 D T p) ∧
    (stripeRun cfAdd 0 D P T T st).addr = 0 ∧ (stripeRun cfAdd 0 D P T T st).loadNew = true :=
  acc_stripe cfAdd 0 D P T hP hT st h0 hl

/-- accum 只看自己那个像素那一列:第 p 个像素的累加值和别的像素无关。 -/
theorem cf_accum_col (D D' : Nat → Nat → Nat) (p : Nat) (h : ∀ t, D t p = D' t p) :
    ∀ T, accum cfAdd 0 D T p = accum cfAdd 0 D' T p := by
  intro T
  induction T with
  | zero => rfl
  | succ T ih => simp [accum, ih, h T]

/-- ReLU 之后的输出不是负数(符号位是 0)。 -/
theorem cfFinish_relu_nonneg (acc : Nat) : cfFinish true acc / 32768 % 2 = 0 := by
  unfold cfFinish
  by_cases h : f20to16 acc / 32768 % 2 = 1
  · simp [h]
  · have : decide (f20to16 acc / 32768 % 2 = 1) = false := by simpa using h
    simp only [this, Bool.and_false, Bool.false_eq_true, ↓reduceIte]
    omega

/-! ## 两级可选的后处理(第三十九轮):BN 和残差

卷积的输出(已经做过可选的 ReLU)之后可以再接 BN(每通道 x·w + b)和残差(与另一张 FP16 特征图逐元素相加或相乘),各自带一个可选的 ReLU。
用的是 FP16 的乘法器 / 加法器(第六轮的 mul16 / add16)。 -/

/-- BN:x·w + b,可选 ReLU。 -/
def cfBn (relu : Bool) (x w b : Nat) : Nat :=
  if relu && decide ((add16 (mul16 x w).out b).out / 32768 % 2 = 1) then 0 else (add16 (mul16 x w).out b).out

/-- 残差:mul = false 相加,true 相乘;可选 ReLU。 -/
def cfRes (mul relu : Bool) (x r : Nat) : Nat :=
  if relu && decide ((if mul then (mul16 x r).out else (add16 x r).out) / 32768 % 2 = 1) then 0
  else (if mul then (mul16 x r).out else (add16 x r).out)

/-- 整条路:卷积 →(可选)BN →(可选)残差。bn / res = none 表示那一级不走。 -/
def cfPost (bn : Option (Bool × Nat × Nat)) (res : Option (Bool × Bool × Nat)) (x : Nat) : Nat :=
  let y := match bn with
    | some (relu, w, b) => cfBn relu x w b
    | none => x
  match res with
  | some (mul, relu, r) => cfRes mul relu y r
  | none => y

theorem cfPost_none (x : Nat) : cfPost none none x = x := rfl

/-- 开了 ReLU 的 BN / 残差,输出的符号位是 0。 -/
theorem cfBn_relu_nonneg (x w b : Nat) : cfBn true x w b / 32768 % 2 = 0 := by
  unfold cfBn
  by_cases h : (add16 (mul16 x w).out b).out / 32768 % 2 = 1
  · simp [h]
  · have : decide ((add16 (mul16 x w).out b).out / 32768 % 2 = 1) = false := by simpa using h
    simp only [this, Bool.and_false, Bool.false_eq_true, ↓reduceIte]
    omega

theorem cfRes_relu_nonneg (mul : Bool) (x r : Nat) : cfRes mul true x r / 32768 % 2 = 0 := by
  unfold cfRes
  by_cases h : (if mul then (mul16 x r).out else (add16 x r).out) / 32768 % 2 = 1
  · simp [h]
  · have : decide ((if mul then (mul16 x r).out else (add16 x r).out) / 32768 % 2 = 1) = false := by simpa using h
    simp only [this, Bool.and_false, Bool.false_eq_true, ↓reduceIte]
    omega

/-! ## 排布(第四十轮):特征图按 Tout 切片存在 DRAM 里,点积按 Tin 分组取;权重一行 Tin 个 4 位码

Tout 换档(8 / 16 / 32)时变的只有这一节的东西:一个像素占 2·Tout 字节、通道按 Tout 切片、一次出 Tout 个输出通道。
每个输出的值(cfPix)里没有 Tout。下面的几条说的是:这套排布不重叠(每个 FP16 / 每个 4 位码有自己的位置),
Tin 组和 Tout 片之间的换算是对的。对拍的生成器(formal/Main.lean 的 genConvFp)就是按这几个函数写 DRAM 的。 -/

/-- 通道 c、行 h、列 w 的那个 FP16 在特征图区里的字节偏移:片号 c / T 在最外,片内 lane = c % T,一个像素 2T 字节。 -/
def cfFeatOff (T H W c h w : Nat) : Nat := (((c / T) * H + h) * W + w) * (2 * T) + (c % T) * 2

/-- a·n + b(b < n)除以 n 的商和余数。 -/
theorem cf_mad (a b n : Nat) (hb : b < n) : (a * n + b) / n = a ∧ (a * n + b) % n = b := by
  have hn : 0 < n := by omega
  constructor
  · rw [Nat.mul_comm, Nat.mul_add_div hn, Nat.div_eq_of_lt hb, Nat.add_zero]
  · rw [Nat.mul_comm, Nat.mul_add_mod, Nat.mod_eq_of_lt hb]

/-- ★特征图的排布不重叠:偏移相同 → 是同一个通道、同一行、同一列。对任意 Tout 成立。 -/
theorem cfFeatOff_inj (T H W c h w c' h' w' : Nat) (hT : 0 < T) (hh : h < H) (hw : w < W) (hh' : h' < H) (hw' : w' < W)
    (e : cfFeatOff T H W c h w = cfFeatOff T H W c' h' w') : c = c' ∧ h = h' ∧ w = w' := by
  unfold cfFeatOff at e
  have l1 : c % T * 2 < 2 * T := by have := Nat.mod_lt c hT; omega
  have l2 : c' % T * 2 < 2 * T := by have := Nat.mod_lt c' hT; omega
  obtain ⟨d1, m1⟩ := cf_mad (((c / T) * H + h) * W + w) (c % T * 2) (2 * T) l1
  obtain ⟨d2, m2⟩ := cf_mad (((c' / T) * H + h') * W + w') (c' % T * 2) (2 * T) l2
  rw [e] at d1 m1
  have eA := d1.symm.trans d2
  have eL : c % T * 2 = c' % T * 2 := m1.symm.trans m2
  obtain ⟨d3, m3⟩ := cf_mad ((c / T) * H + h) w W hw
  obtain ⟨d4, m4⟩ := cf_mad ((c' / T) * H + h') w' W hw'
  rw [eA] at d3 m3
  have eB := d3.symm.trans d4
  have eW : w = w' := m3.symm.trans m4
  obtain ⟨d5, m5⟩ := cf_mad (c / T) h H hh
  obtain ⟨d6, m6⟩ := cf_mad (c' / T) h' H hh'
  rw [eB] at d5 m5
  have eS : c / T = c' / T := d5.symm.trans d6
  have eH : h = h' := m5.symm.trans m6
  have eM : c % T = c' % T := by omega
  refine ⟨?_, eH, eW⟩
  calc c = T * (c / T) + c % T := (Nat.div_add_mod c T).symm
    _ = T * (c' / T) + c' % T := by rw [eS, eM]
    _ = c' := Nat.div_add_mod c' T

/-- ★Tin 组和 Tout 片的换算:Tin = k·T 时,第 g 个 Tin 组的第 i 个通道在第 g·k + i / T 片、片内第 i % T 条 lane。
    也就是搬运一侧(conv_dma_dat2buf)把连续的 k 片拼成一个 Tin 组。 -/
theorem cf_group_slice (T k g i : Nat) (hT : 0 < T) :
    (g * (k * T) + i) / T = g * k + i / T ∧ (g * (k * T) + i) % T = i % T := by
  have e : g * (k * T) + i = T * (g * k) + i := by rw [← Nat.mul_assoc, Nat.mul_comm (g * k) T]
  rw [e]
  exact ⟨Nat.mul_add_div hT _ _, Nat.mul_add_mod _ _ _⟩

/-- 权重的行号:输出通道组 → 输入通道组 → ky → kx → 组内输出通道(T 个)。一行是 Tin 个 4 位码。 -/
def cfWtRow (T Gin Ky Kx cog cig ky kx tout : Nat) : Nat := (((cog * Gin + cig) * Ky + ky) * Kx + kx) * T + tout

/-- 第 r 行第 l 条 lane(组内第 l 个输入通道)的 4 位码在权重区里的位偏移。 -/
def cfWtBit (Tin r l : Nat) : Nat := r * (4 * Tin) + l * 4

/-- ★权重的行号不重复。 -/
theorem cfWtRow_inj (T Gin Ky Kx cog cig ky kx tout cog' cig' ky' kx' tout' : Nat)
    (h1 : cig < Gin) (h2 : ky < Ky) (h3 : kx < Kx) (h4 : tout < T)
    (h1' : cig' < Gin) (h2' : ky' < Ky) (h3' : kx' < Kx) (h4' : tout' < T)
    (e : cfWtRow T Gin Ky Kx cog cig ky kx tout = cfWtRow T Gin Ky Kx cog' cig' ky' kx' tout') :
    cog = cog' ∧ cig = cig' ∧ ky = ky' ∧ kx = kx' ∧ tout = tout' := by
  unfold cfWtRow at e
  obtain ⟨d1, m1⟩ := cf_mad (((cog * Gin + cig) * Ky + ky) * Kx + kx) tout T h4
  obtain ⟨d2, m2⟩ := cf_mad (((cog' * Gin + cig') * Ky + ky') * Kx + kx') tout' T h4'
  rw [e] at d1 m1
  have eA := d1.symm.trans d2
  have e5 : tout = tout' := m1.symm.trans m2
  obtain ⟨d3, m3⟩ := cf_mad ((cog * Gin + cig) * Ky + ky) kx Kx h3
  obtain ⟨d4, m4⟩ := cf_mad ((cog' * Gin + cig') * Ky + ky') kx' Kx h3'
  rw [eA] at d3 m3
  have eB := d3.symm.trans d4
  have e4 : kx = kx' := m3.symm.trans m4
  obtain ⟨d5, m5⟩ := cf_mad (cog * Gin + cig) ky Ky h2
  obtain ⟨d6, m6⟩ := cf_mad (cog' * Gin + cig') ky' Ky h2'
  rw [eB] at d5 m5
  have eC := d5.symm.trans d6
  have e3 : ky = ky' := m5.symm.trans m6
  obtain ⟨d7, m7⟩ := cf_mad cog cig Gin h1
  obtain ⟨d8, m8⟩ := cf_mad cog' cig' Gin h1'
  rw [eC] at d7 m7
  exact ⟨d7.symm.trans d8, m7.symm.trans m8, e3, e4, e5⟩

/-- ★权重的 4 位码不重叠:位偏移相同 → 同一行、同一条 lane。 -/
theorem cfWtBit_inj (Tin r l r' l' : Nat) (hl : l < Tin) (hl' : l' < Tin)
    (e : cfWtBit Tin r l = cfWtBit Tin r' l') : r = r' ∧ l = l' := by
  unfold cfWtBit at e
  obtain ⟨d1, m1⟩ := cf_mad r (l * 4) (4 * Tin) (by omega)
  obtain ⟨d2, m2⟩ := cf_mad r' (l' * 4) (4 * Tin) (by omega)
  rw [e] at d1 m1
  have eL : l * 4 = l' * 4 := m1.symm.trans m2
  exact ⟨d1.symm.trans d2, by omega⟩

/-! ## 最后一个 Tin 组里要搬几个 Tout 切片(第四十轮)

CHin 不是 Tin 的整数倍时,最后一个 Tin 组只有 r = CHin % Tin 个通道(1 ≤ r < Tin),搬运一侧只搬盖得住它们的那几个切片,
其余的切片填 0。conv_top.v 里算「切片数 − 1」的式子原来是 ceil((r − 1) / T) − 1,RTL 的注释里记着「疑似差一,未验证」。 -/

/-- 需要的切片数 − 1:最后一个通道(组内第 r − 1 个)在第 (r − 1) / T 片。修过的 RTL 就是这个式子。 -/
def cfSliceNeed (T r : Nat) : Nat := (r - 1) / T

/-- RTL 原来的式子:((r − 1) + T − 1) / T − 1。减法按整数算(结果是 −1 时寄存器里是全 1)。 -/
def cfSliceOld (T r : Nat) : Int := ((((r - 1 + T - 1) / T : Nat) : Int)) - 1

/-- (r − 1) 不是 T 的整数倍时,原来的式子是对的。 -/
theorem cfSliceOld_ok (T r : Nat) (hT : 0 < T) (h : (r - 1) % T ≠ 0) :
    cfSliceOld T r = (cfSliceNeed T r : Int) := by
  unfold cfSliceOld cfSliceNeed
  have hm := Nat.div_add_mod (r - 1) T
  have hlt := Nat.mod_lt (r - 1) hT
  have e : r - 1 + T - 1 = T * ((r - 1) / T + 1) + ((r - 1) % T - 1) := by
    rw [Nat.mul_add, Nat.mul_one]; omega
  rw [e, Nat.mul_add_div hT, Nat.div_eq_of_lt (by omega : (r - 1) % T - 1 < T), Nat.add_zero]
  omega

/-- ★(r − 1) 是 T 的整数倍时(r = 1、T + 1、2T + 1 …),原来的式子少一:少搬一个切片,那个切片里的通道按 0 算;
    r = 1 时得 −1。对拍里 Tout 8 / Tin 16 下 CHin = 1、9、17、25 全错,别的值都对,和这一条一致。 -/
theorem cfSliceOld_short (T r : Nat) (hT : 0 < T) (h : (r - 1) % T = 0) :
    cfSliceOld T r = (cfSliceNeed T r : Int) - 1 := by
  unfold cfSliceOld cfSliceNeed
  have hm := Nat.div_add_mod (r - 1) T
  rw [h, Nat.add_zero] at hm
  have e : r - 1 + T - 1 = T * ((r - 1) / T) + (T - 1) := by omega
  rw [e, Nat.mul_add_div hT, Nat.div_eq_of_lt (by omega : T - 1 < T), Nat.add_zero]

/-- 改过的式子够用:cfSliceNeed + 1 个切片盖得住全部 r 个通道。 -/
theorem cfSliceNeed_covers (T r : Nat) (hT : 0 < T) : r ≤ (cfSliceNeed T r + 1) * T := by
  unfold cfSliceNeed
  have hm := Nat.div_add_mod (r - 1) T
  have hlt := Nat.mod_lt (r - 1) hT
  rw [Nat.add_mul, Nat.one_mul, Nat.mul_comm]
  omega

/-- 也不多搬:少一个切片就盖不住最后一个通道(r ≥ 1)。 -/
theorem cfSliceNeed_tight (T r : Nat) (hr : 1 ≤ r) : cfSliceNeed T r * T < r := by
  unfold cfSliceNeed
  have hm := Nat.div_add_mod (r - 1) T
  rw [Nat.mul_comm]
  omega

example : cfSliceOld 8 9 = 0 ∧ cfSliceNeed 8 9 = 1 := by decide
example : cfSliceOld 8 1 = -1 ∧ cfSliceNeed 8 1 = 0 := by decide
example : cfSliceOld 8 3 = 0 ∧ cfSliceNeed 8 3 = 0 := by decide

/-! ## reuse(第四十轮):沿用缓存里上一次装载的特征图 / 权重

CSR mode.reuse(B4 之前的 reg25)的 bit1(特征图)、bit0(权重)置 1 时,这一次 op 不重新搬,直接用 SRAM 里上一次的内容。RTL 里做这件事的是两个
应答模块 conv_buf_dat_ack / conv_buf_wt_ack:各记一个「缓存里已有数据」和「已经写到哪」;启动时的 buf_init 脉冲本来要把它们清掉,
reuse = 1 时不清。下面是这两个模块的逐拍模型。 -/

/-- 应答模块的状态:exist = 缓存里已有数据;now = 已写完的最新行号(特征图)/ 最高地址(权重)。 -/
structure CfAck where
  exist : Bool
  now : Nat
  deriving DecidableEq, Repr

/-- 一拍。init = buf_init 脉冲,reuse = mode.reuse 的那一位,updt = 搬运一侧报进度,v = 报的行号 / 地址。
    清零优先于记进度(RTL 的 if / else if)。 -/
def cfAckStep (s : CfAck) (init reuse updt : Bool) (v : Nat) : CfAck :=
  if init && !reuse then ⟨false, 0⟩ else if updt then ⟨true, v⟩ else s

/-- 特征图的读请求能不能放行(不算 dat_ch_go 那一路信用):行号是整数,负的或 ≥ Hin 的是 padding,不用读 RAM。 -/
def cfDatAvail (s : CfAck) (Hin : Nat) (row : Int) : Bool :=
  s.exist && (decide (row < 0) || decide ((Hin : Int) ≤ row) || decide (row ≤ (s.now : Int)))

/-- 权重的读请求能不能放行(不算 wt_ch_go)。 -/
def cfWtAvail (s : CfAck) (addr : Nat) : Bool := s.exist && decide (addr ≤ s.now)

/-- 一串拍。每拍 (init, reuse, updt, v)。 -/
def cfAckRun (s : CfAck) : List (Bool × Bool × Bool × Nat) → CfAck
  | [] => s
  | (i, r, u, v) :: es => cfAckRun (cfAckStep s i r u v) es

/-- reuse = 1 时 buf_init 不动状态:上一次装载的进度原样留着。 -/
theorem cfAck_reuse_keeps (s : CfAck) (v : Nat) : cfAckStep s true true false v = s := by
  simp [cfAckStep]

/-- reuse = 0 时 buf_init 清掉。 -/
theorem cfAck_init_clears (s : CfAck) (u : Bool) (v : Nat) : cfAckStep s true false u v = ⟨false, 0⟩ := by
  simp [cfAckStep]

/-- ★reuse 的 op 立刻就能读全部的行:上一次装到了最后一行(now + 1 ≥ Hin)→ 任何行号都放行,不用等搬运。 -/
theorem cfAck_reuse_all_rows (s : CfAck) (Hin : Nat) (row : Int) (he : s.exist = true) (hn : Hin ≤ s.now + 1) :
    cfDatAvail s Hin row = true := by
  simp only [cfDatAvail, he, Bool.true_and, Bool.or_eq_true, decide_eq_true_eq]
  omega

/-- 没有搬运进度(updt 一直是 0)的一串拍之后,「没有数据」还是「没有数据」。 -/
theorem cfAckRun_no_updt (s : CfAck) (es : List (Bool × Bool × Bool × Nat)) (he : s.exist = false)
    (hu : ∀ e, e ∈ es → e.2.2.1 = false) : (cfAckRun s es).exist = false := by
  induction es generalizing s with
  | nil => exact he
  | cons e es ih =>
    obtain ⟨i, r, u, v⟩ := e
    have hu0 : u = false := hu (i, r, u, v) (List.mem_cons_self ..)
    apply ih
    · subst hu0
      unfold cfAckStep
      by_cases c : (i && !r) = true
      · simp [c]
      · simp [c, he]
    · intro e' he'
      exact hu e' (List.mem_cons_of_mem _ he')

/-- ★前提:reuse 之前必须真的装载过一次。复位之后(或者上一次是被清掉的)第一个 op 就开 reuse:搬运被挡掉,不会有进度,
    于是任何一行、任何一个权重地址都永远不放行 —— op 不结束。(连 padding 的行也不放行:放行要先有「已有数据」。) -/
theorem cfAck_reuse_never_loaded (s : CfAck) (es : List (Bool × Bool × Bool × Nat)) (he : s.exist = false)
    (hu : ∀ e, e ∈ es → e.2.2.1 = false) (Hin : Nat) (row : Int) (addr : Nat) :
    cfDatAvail (cfAckRun s es) Hin row = false ∧ cfWtAvail (cfAckRun s es) addr = false := by
  have h := cfAckRun_no_updt s es he hu
  simp [cfDatAvail, cfWtAvail, h]

/-- ★前提:reuse 的 op 的 Hin 不能比上一次装载的大。大了的话,第 now + 1 行不是 padding、也没有装过,不放行;
    搬运被挡掉,这个状态不会变 —— op 不结束。 -/
theorem cfAck_reuse_short (s : CfAck) (Hin : Nat) (hn : s.now + 1 < Hin) :
    cfDatAvail s Hin ((s.now : Int) + 1) = false := by
  simp only [cfDatAvail, Bool.and_eq_false_iff, Bool.or_eq_false_iff, decide_eq_false_iff_not]
  right
  omega

/-- ★前提:不 reuse 的启动必须带 buf_init。不带的话状态原样留着,新的数据还没搬进来,上一次装过的行就已经放行了
    —— 读到的是上一次的内容。(固件的启动字 0x11F 带了 bit2。) -/
theorem cfAck_no_init_stale (s : CfAck) (reuse : Bool) (v : Nat) (Hin : Nat) (row : Int)
    (he : s.exist = true) (hr : row ≤ (s.now : Int)) :
    cfDatAvail (cfAckStep s false reuse false v) Hin row = true := by
  simp only [cfAckStep, Bool.false_and, Bool.false_eq_true, ↓reduceIte, cfDatAvail, he, Bool.true_and,
    Bool.or_eq_true, decide_eq_true_eq]
  omega

/-- 权重一侧同样:装到了 addr 以上 → 放行。 -/
theorem cfAck_wt_avail (s : CfAck) (addr : Nat) (he : s.exist = true) (hn : addr ≤ s.now) : cfWtAvail s addr = true := by
  simp [cfWtAvail, he, hn]

/-- 整个 op 的说法:缓存里上一次的特征图 / 权重是 pa / pw;这一次 DRAM 里放的是 act / wt。
    reuse 的那一边用上一次的,不 reuse 的那一边用这一次的。 -/
def cfPixReuse (reuseDat reuseWt relu : Bool) (s : CfShape) (pa act : Nat → Nat → Nat → Nat)
    (pw wt : Nat → Nat → Nat → Nat → Nat) (co ho wo : Nat) : Nat :=
  cfPix relu s (if reuseDat then pa else act) (if reuseWt then pw else wt) co ho wo

/-- reuse 特征图时,输出和这一次 DRAM 输入区里放了什么无关。 -/
theorem cfPixReuse_dat_indep (reuseWt relu : Bool) (s : CfShape) (pa act act' : Nat → Nat → Nat → Nat)
    (pw wt : Nat → Nat → Nat → Nat → Nat) (co ho wo : Nat) :
    cfPixReuse true reuseWt relu s pa act pw wt co ho wo = cfPixReuse true reuseWt relu s pa act' pw wt co ho wo := rfl

/-- reuse 权重时,输出和这一次 DRAM 权重区里放了什么无关。 -/
theorem cfPixReuse_wt_indep (reuseDat relu : Bool) (s : CfShape) (pa act : Nat → Nat → Nat → Nat)
    (pw wt wt' : Nat → Nat → Nat → Nat → Nat) (co ho wo : Nat) :
    cfPixReuse reuseDat true relu s pa act pw wt co ho wo = cfPixReuse reuseDat true relu s pa act pw wt' co ho wo := rfl

end Aivado
