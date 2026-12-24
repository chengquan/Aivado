/-
ConvSched.lean —— INT8 卷积:硬件的循环次序和累加方式算出来的,就是卷积的定义。

「规格」convAt:输出通道 co、输出像素 (ho, wo) 的累加和 = Σ_ci Σ_ky Σ_kx 输入(ci, ho·Sy−Py+ky, wo·Sx−Px+kx) × 权重(co, ci, ky, kx),
  坐标落在图外(padding)读到 0。

「硬件模型」runGroup:照 docs/rtl/04_CONV_INT8.md 第 4、5 节写的循环 ——
  像素条(外)→ 输出通道组 → Tin 组 g → ky → kx → 条内像素 p(内);
  每个 (g, ky, kx) 叫一个 tap:Tout 路点积各算 Σ_{i<TIN} 激活(g·TIN+i) × 权重,
  累加存储按条内像素号寻址:一个通道组的第一个 tap 从 0 开始(load_new_data),之后读出旧值加上再写回。

证明的是:
  1. runGroup_eq_conv     一个(像素条, 通道组)跑完,累加存储里第 p 个像素、第 j 路的值 = convAt。
                          不管累加存储原来存着什么(上一组留下的旧值不会混进来)。
  2. stripe_decomp        每个输出像素恰好落在一条像素条的一个位置上(不重不漏)。
  3. acc_bound            累加和的范围:|卷积和| ≤ CHin·Ky·Kx·16384。
  4. layer_correct        端到端(整层右移):硬件循环 + 32 位累加 + convi8_requantize 的 RTL 模型 = sat8(relu(舍入(卷积 / 2^s)))。
                          (这个原件 B2 删了;交付树里同样的计算是 common_core_requant 的 pc_mode = 0 支路,两者相等见 Requant.lean。)
  5. layer_correct_pc     端到端(逐通道,交付的 CNN bit 用的):同上,重量化换成 common_core_requant 的 pc_mode = 1 支路。

前提都写在定理的假设里,其中两条是架构对固件的要求,不是硬件自己保证的:
  · hpad:通道数补到 TIN 的整数倍之后,多出来的通道「激活 × 权重 = 0」(固件把权重或激活补 0);
  · hsize:CHin·Ky·Kx ≤ 65535(整层右移)或 ≤ 131071(逐通道)—— 层再大,32 位累加和(或加舍入量那一步)会溢出。
-/
import AivadoFormal.Requant

namespace Aivado

/-! ## 循环和累加存储 -/

/-- `loop n body s`:i 从 0 到 n-1 依次执行 body i。 -/
def loop {σ : Type} (n : Nat) (body : Nat → σ → σ) (s : σ) : σ :=
  match n with
  | 0 => s
  | n + 1 => body n (loop n body s)

/-- 累加存储:[条内像素号][第几路] → 累加值。(RTL:conv_core_acc_i8 的 tp_memory(B2 删掉的原件 convi8_accumulation_delay2clk 相同),深 TOUT、一行 TOUT 个累加值。) -/
abbrev AccMem := Nat → Nat → Int

/-- 一拍:第 p 个像素的那一行,读出旧值(first 时当 0)加上本拍的部分和,写回。别的行不动。 -/
def pixStep (first : Bool) (psum : Nat → Nat → Int) (p : Nat) (m : AccMem) : AccMem :=
  fun p' j => if p' = p then (if first then 0 else m p j) + psum p j else m p' j

/-- 一个 tap:条内 N 个像素依次流过。 -/
def tapStep (N : Nat) (psum : Nat → Nat → Int) (first : Bool) (m : AccMem) : AccMem :=
  loop N (pixStep first psum) m

theorem tapStep_apply (N : Nat) (psum : Nat → Nat → Int) (first : Bool) (m : AccMem) (p' j : Nat) :
    tapStep N psum first m p' j =
      if p' < N then (if first then 0 else m p' j) + psum p' j else m p' j := by
  unfold tapStep
  induction N with
  | zero => simp [loop]
  | succ n ih =>
    simp only [loop, pixStep]
    by_cases h : p' = n
    · subst h
      have hn : ¬ p' < p' := Nat.lt_irrefl _
      simp [ih, hn]
    · simp only [h, ↓reduceIte]
      rw [ih]
      by_cases h2 : p' < n
      · have : p' < n + 1 := by omega
        simp [h2, this]
      · have : ¬ p' < n + 1 := by omega
        simp [h2, this]

/-- 「块」:一段操作,对条内每个像素的效果是「(first 时清零,否则保留旧值)+ S」。 -/
def IsBlock (N : Nat) (F : Bool → AccMem → AccMem) (S : Nat → Nat → Int) : Prop :=
  ∀ (b : Bool) (m : AccMem) (p j : Nat), p < N → F b m p j = (if b then 0 else m p j) + S p j

theorem tapStep_isBlock (N : Nat) (psum : Nat → Nat → Int) : IsBlock N (tapStep N psum) psum := by
  intro b m p j hp
  rw [tapStep_apply]; simp [hp]

/-- n 个块依次执行;只有第 0 个块可能带着 first。 -/
def seqBlocks (n : Nat) (F : Nat → Bool → AccMem → AccMem) : Bool → AccMem → AccMem :=
  fun b m => loop n (fun i m => F i (b && i == 0) m) m

theorem seqBlocks_apply (N n : Nat) (F : Nat → Bool → AccMem → AccMem) (S : Nat → Nat → Nat → Int)
    (h : ∀ i, i < n → IsBlock N (F i) (S i)) (b : Bool) (m : AccMem) (p j : Nat) (hp : p < N) :
    seqBlocks n F b m p j =
      (if b && decide (0 < n) then 0 else m p j) + sumTo n (fun i => S i p j) := by
  unfold seqBlocks
  induction n with
  | zero => simp [loop]
  | succ n ih =>
    have ih' := ih (fun i hi => h i (Nat.lt_succ_of_lt hi))
    simp only [loop]
    rw [h n (Nat.lt_succ_self n) _ _ p j hp, ih', sumTo_succ]
    cases b
    · simp <;> omega
    · cases n
      · simp
      · simp <;> omega

/-- ★n > 0 个块连起来还是一个块,效果是各块的 S 相加。 -/
theorem seqBlocks_isBlock (N n : Nat) (hn : 0 < n) (F : Nat → Bool → AccMem → AccMem)
    (S : Nat → Nat → Nat → Int) (h : ∀ i, i < n → IsBlock N (F i) (S i)) :
    IsBlock N (seqBlocks n F) (fun p j => sumTo n (fun i => S i p j)) := by
  intro b m p j hp
  rw [seqBlocks_apply N n F S h b m p j hp]
  simp [hn]

/-! ## 卷积的规格 -/

/-- 一层卷积的几何参数。G = Tin 组的个数(寄存器里的 CHin_div_Tin,向上取整之后)。 -/
structure ConvCfg where
  CHin : Nat
  Hin : Nat
  Win : Nat
  Wout : Nat
  Ky : Nat
  Kx : Nat
  Sy : Nat
  Sx : Nat
  Py : Nat
  Px : Nat
  TIN : Nat
  TOUT : Nat
  G : Nat

/-- 读输入特征图;坐标为负或 ≥ Hin / Win 是 padding,读到 0。
    (RTL:conv_buf_dat_ctrl,「符号位为 1 或坐标 ≥ Hin / Win 就不读 SRAM,输出 0」。) -/
def padRead (c : ConvCfg) (x : Nat → Nat → Nat → Int) (ci : Nat) (h w : Int) : Int :=
  if 0 ≤ h ∧ h < c.Hin ∧ 0 ≤ w ∧ w < c.Win then x ci h.toNat w.toNat else 0

/-- 求和里的一项:输入(ci, ho·Sy − Py + ky, wo·Sx − Px + kx) × 权重(co, ci, ky, kx)。 -/
def tapTerm (c : ConvCfg) (x : Nat → Nat → Nat → Int) (w : Nat → Nat → Nat → Nat → Int)
    (co ho wo ci ky kx : Nat) : Int :=
  padRead c x ci ((ho * c.Sy + ky : Nat) - (c.Py : Int)) ((wo * c.Sx + kx : Nat) - (c.Px : Int))
    * w co ci ky kx

/-- ★卷积的定义:输出 (co, ho, wo) 的累加和(重量化之前)。 -/
def convAt (c : ConvCfg) (x : Nat → Nat → Nat → Int) (w : Nat → Nat → Nat → Nat → Int)
    (co ho wo : Nat) : Int :=
  sumTo c.CHin fun ci => sumTo c.Ky fun ky => sumTo c.Kx fun kx => tapTerm c x w co ho wo ci ky kx

/-! ## 硬件模型 -/

/-- 一个 tap、一路的部分和:第 st 条像素条的第 p 个像素、第 cg 个通道组的第 j 路、Tin 组 g。
    输出像素按行主序编号 P = st·TOUT + p,(ho, wo) = (P / Wout, P % Wout),像素条可以跨行。 -/
def psumHW (c : ConvCfg) (x : Nat → Nat → Nat → Int) (w : Nat → Nat → Nat → Nat → Int)
    (st cg g ky kx p j : Nat) : Int :=
  sumTo c.TIN fun i =>
    tapTerm c x w (cg * c.TOUT + j) ((st * c.TOUT + p) / c.Wout) ((st * c.TOUT + p) % c.Wout)
      (g * c.TIN + i) ky kx

/-- 一个(像素条 st, 通道组 cg):Tin 组(外)→ ky → kx(内),每个 tap 流过条内 N 个像素。
    最里面那个 tap 的 first = (g = 0 且 ky = 0 且 kx = 0),即 RTL 的 load_new_data。 -/
def runGroup (c : ConvCfg) (x : Nat → Nat → Nat → Int) (w : Nat → Nat → Nat → Nat → Int)
    (st cg N : Nat) (m : AccMem) : AccMem :=
  seqBlocks c.G (fun g => seqBlocks c.Ky (fun ky => seqBlocks c.Kx (fun kx =>
    tapStep N (psumHW c x w st cg g ky kx)))) true m

/-- 跑完之后累加存储里的值(还没和卷积定义对上,只是把循环展开成求和);与原来存着什么无关。 -/
theorem runGroup_apply (c : ConvCfg) (x : Nat → Nat → Nat → Int)
    (w : Nat → Nat → Nat → Nat → Int) (st cg N : Nat) (m : AccMem) (p j : Nat)
    (hG : 0 < c.G) (hKy : 0 < c.Ky) (hKx : 0 < c.Kx) (hp : p < N) :
    runGroup c x w st cg N m p j =
      sumTo c.G fun g => sumTo c.Ky fun ky => sumTo c.Kx fun kx => psumHW c x w st cg g ky kx p j := by
  have hkx : ∀ g ky, IsBlock N (seqBlocks c.Kx (fun kx => tapStep N (psumHW c x w st cg g ky kx)))
      (fun p j => sumTo c.Kx fun kx => psumHW c x w st cg g ky kx p j) :=
    fun g ky => seqBlocks_isBlock N c.Kx hKx _ _ (fun kx _ => tapStep_isBlock N _)
  have hky : ∀ g, IsBlock N (seqBlocks c.Ky (fun ky => seqBlocks c.Kx (fun kx =>
      tapStep N (psumHW c x w st cg g ky kx))))
      (fun p j => sumTo c.Ky fun ky => sumTo c.Kx fun kx => psumHW c x w st cg g ky kx p j) :=
    fun g => seqBlocks_isBlock N c.Ky hKy _ _ (fun ky _ => hkx g ky)
  have hg := seqBlocks_isBlock N c.G hG _ _ (fun g _ => hky g)
  unfold runGroup
  rw [hg true m p j hp]; simp

/-- 四层求和换序:Σ_g Σ_ky Σ_kx Σ_{i<TIN} T(g·TIN+i, ky, kx) = Σ_{ci<G·TIN} Σ_ky Σ_kx T(ci, ky, kx)。 -/
theorem sum_reorder (G TIN Ky Kx : Nat) (T : Nat → Nat → Nat → Int) :
    (sumTo G fun g => sumTo Ky fun ky => sumTo Kx fun kx => sumTo TIN fun i => T (g * TIN + i) ky kx) =
      sumTo (G * TIN) fun ci => sumTo Ky fun ky => sumTo Kx fun kx => T ci ky kx := by
  rw [sumTo_blocks]
  apply sumTo_congr; intro g _
  have a : ∀ ky, (sumTo Kx fun kx => sumTo TIN fun i => T (g * TIN + i) ky kx) =
      sumTo TIN fun i => sumTo Kx fun kx => T (g * TIN + i) ky kx :=
    fun ky => sumTo_comm Kx TIN (fun kx i => T (g * TIN + i) ky kx)
  rw [sumTo_congr (fun ky _ => a ky)]
  exact sumTo_comm Ky TIN (fun ky i => sumTo Kx fun kx => T (g * TIN + i) ky kx)

/-- ★硬件算出来的 = 卷积的定义。
    一个(像素条, 通道组)跑完,累加存储第 p 行第 j 路 = 输出通道 cg·TOUT + j、输出像素 P = st·TOUT + p 处的卷积和。
    hpad:补齐到 G·TIN 之后多出来的通道,每一项都是 0。 -/
theorem runGroup_eq_conv (c : ConvCfg) (x : Nat → Nat → Nat → Int)
    (w : Nat → Nat → Nat → Nat → Int) (st cg N : Nat) (m : AccMem) (p j : Nat)
    (hG : 0 < c.G) (hKy : 0 < c.Ky) (hKx : 0 < c.Kx) (hp : p < N)
    (hcov : c.CHin ≤ c.G * c.TIN)
    (hpad : ∀ co ho wo ci ky kx, c.CHin ≤ ci → tapTerm c x w co ho wo ci ky kx = 0) :
    runGroup c x w st cg N m p j =
      convAt c x w (cg * c.TOUT + j) ((st * c.TOUT + p) / c.Wout) ((st * c.TOUT + p) % c.Wout) := by
  rw [runGroup_apply c x w st cg N m p j hG hKy hKx hp]
  unfold psumHW convAt
  -- 把 Σ_i 换到 ky、kx 外面,再按 TIN 个一组拼回 0 .. G·TIN - 1
  refine (sum_reorder c.G c.TIN c.Ky c.Kx (fun ci ky kx =>
    tapTerm c x w (cg * c.TOUT + j) ((st * c.TOUT + p) / c.Wout) ((st * c.TOUT + p) % c.Wout)
      ci ky kx)).trans ?_
  -- 多出来的通道都是 0
  apply sumTo_extend hcov
  intro ci hci _
  rw [← sumTo_const_zero c.Ky]
  apply sumTo_congr; intro ky _
  rw [← sumTo_const_zero c.Kx]
  apply sumTo_congr; intro kx _
  exact hpad _ _ _ ci ky kx hci

/-! ## 像素条不重不漏 -/

/-- ★每个输出像素号 P 恰好对应一个(像素条 st, 条内位置 p):P = st·TOUT + p 且 p < TOUT 只有一组解。 -/
theorem stripe_decomp (TOUT : Nat) (hT : 0 < TOUT) (P : Nat) :
    (P = (P / TOUT) * TOUT + P % TOUT ∧ P % TOUT < TOUT) ∧
    (∀ st p, p < TOUT → P = st * TOUT + p → st = P / TOUT ∧ p = P % TOUT) := by
  refine ⟨⟨?_, Nat.mod_lt _ hT⟩, ?_⟩
  · have := Nat.div_add_mod P TOUT
    rw [Nat.mul_comm] at this; omega
  · intro st p hp hP
    subst hP
    constructor
    · rw [Nat.mul_comm, Nat.mul_add_div hT, Nat.div_eq_of_lt hp]; rfl
    · rw [Nat.mul_comm, Nat.mul_add_mod, Nat.mod_eq_of_lt hp]

/-- 行主序:P = ho·Wout + wo(wo < Wout)时,P / Wout = ho,P % Wout = wo。 -/
theorem rowmajor (Wout ho wo : Nat) (hw : wo < Wout) :
    (ho * Wout + wo) / Wout = ho ∧ (ho * Wout + wo) % Wout = wo := by
  have hW : 0 < Wout := by omega
  constructor
  · rw [Nat.mul_comm, Nat.mul_add_div hW, Nat.div_eq_of_lt hw]; rfl
  · rw [Nat.mul_comm, Nat.mul_add_mod, Nat.mod_eq_of_lt hw]

/-! ## 位宽 -/

/-- 输入是 INT8 时,一项的范围(padding 读到的 0 也在里面)。 -/
theorem tapTerm_bounds (c : ConvCfg) (x : Nat → Nat → Nat → Int) (w : Nat → Nat → Nat → Nat → Int)
    (hx : ∀ ci h w', IsI8 (x ci h w')) (hw : ∀ co ci ky kx, IsI8 (w co ci ky kx))
    (co ho wo ci ky kx : Nat) :
    -16256 ≤ tapTerm c x w co ho wo ci ky kx ∧ tapTerm c x w co ho wo ci ky kx ≤ 16384 := by
  unfold tapTerm padRead
  split
  · exact i8_mul_bounds (hx _ _ _) (hw _ _ _ _)
  · simp

/-- 三层求和的界:每项在 [lo, hi] 里 ⇒ 和在 [a·b·c·lo, a·b·c·hi] 里(这里只用常数界的形式)。 -/
theorem sum3_bounds (a b d : Nat) (f : Nat → Nat → Nat → Int)
    (h : ∀ i j k, -16256 ≤ f i j k ∧ f i j k ≤ 16384) :
    ((a * b * d : Nat) : Int) * (-16256) ≤ (sumTo a fun i => sumTo b fun j => sumTo d fun k => f i j k) ∧
    (sumTo a fun i => sumTo b fun j => sumTo d fun k => f i j k) ≤ ((a * b * d : Nat) : Int) * 16384 := by
  have h1 : ∀ i j, (d : Int) * (-16256) ≤ (sumTo d fun k => f i j k) ∧
      (sumTo d fun k => f i j k) ≤ (d : Int) * 16384 :=
    fun i j => ⟨sumTo_ge d _ _ (fun k _ => (h i j k).1), sumTo_le d _ _ (fun k _ => (h i j k).2)⟩
  have h2 : ∀ i, (b : Int) * ((d : Int) * (-16256)) ≤ (sumTo b fun j => sumTo d fun k => f i j k) ∧
      (sumTo b fun j => sumTo d fun k => f i j k) ≤ (b : Int) * ((d : Int) * 16384) :=
    fun i => ⟨sumTo_ge b _ _ (fun j _ => (h1 i j).1), sumTo_le b _ _ (fun j _ => (h1 i j).2)⟩
  have h3 := sumTo_ge a _ _ (fun i _ => (h2 i).1)
  have h4 := sumTo_le a _ _ (fun i _ => (h2 i).2)
  have e1 : ((a * b * d : Nat) : Int) * (-16256) = (a : Int) * ((b : Int) * ((d : Int) * (-16256))) := by
    push_cast; grind
  have e2 : ((a * b * d : Nat) : Int) * 16384 = (a : Int) * ((b : Int) * ((d : Int) * 16384)) := by
    push_cast; grind
  rw [e1, e2]; exact ⟨h3, h4⟩

/-- ★累加和的范围:INT8 输入时,|卷积和| ≤ CHin·Ky·Kx·16384。 -/
theorem acc_bound (c : ConvCfg) (x : Nat → Nat → Nat → Int) (w : Nat → Nat → Nat → Nat → Int)
    (hx : ∀ ci h w', IsI8 (x ci h w')) (hw : ∀ co ci ky kx, IsI8 (w co ci ky kx)) (co ho wo : Nat) :
    ((c.CHin * c.Ky * c.Kx : Nat) : Int) * (-16256) ≤ convAt c x w co ho wo ∧
    convAt c x w co ho wo ≤ ((c.CHin * c.Ky * c.Kx : Nat) : Int) * 16384 :=
  sum3_bounds c.CHin c.Ky c.Kx _ (fun ci ky kx => tapTerm_bounds c x w hx hw co ho wo ci ky kx)

/-! ## 端到端 -/

/-- ★端到端(整层右移的那一版):
    硬件循环算出累加和,存进 32 位累加器,过 convi8_requantize 的 RTL 模型,
    结果 = sat8 (relu (⌊(卷积和 + 2^(s-1)) / 2^s⌋))。

    前提:输入和权重是 INT8;补齐的通道贡献 0(hpad);CHin·Ky·Kx ≤ 65535(hsize)。
    hsize 保证「累加和 + 舍入量」不超过 2^31 - 1:65535 × 16384 + 2^30 = 2147467264 < 2147483647。 -/
theorem layer_correct (c : ConvCfg) (x : Nat → Nat → Nat → Int) (w : Nat → Nat → Nat → Nat → Int)
    (st cg N : Nat) (m : AccMem) (p j : Nat) (shift : BitVec 5) (relu : Bool)
    (hG : 0 < c.G) (hKy : 0 < c.Ky) (hKx : 0 < c.Kx) (hp : p < N)
    (hcov : c.CHin ≤ c.G * c.TIN)
    (hpad : ∀ co ho wo ci ky kx, c.CHin ≤ ci → tapTerm c x w co ho wo ci ky kx = 0)
    (hx : ∀ ci h w', IsI8 (x ci h w')) (hw : ∀ co ci ky kx, IsI8 (w co ci ky kx))
    (hsize : c.CHin * c.Ky * c.Kx ≤ 65535) :
    (requantRtl (BitVec.ofInt 32 (runGroup c x w st cg N m p j)) shift relu).toInt =
      requantSpec
        (convAt c x w (cg * c.TOUT + j) ((st * c.TOUT + p) / c.Wout) ((st * c.TOUT + p) % c.Wout))
        shift.toNat relu := by
  rw [runGroup_eq_conv c x w st cg N m p j hG hKy hKx hp hcov hpad]
  obtain ⟨hb1, hb2⟩ := acc_bound c x w hx hw (cg * c.TOUT + j) ((st * c.TOUT + p) / c.Wout)
    ((st * c.TOUT + p) % c.Wout)
  generalize convAt c x w (cg * c.TOUT + j) ((st * c.TOUT + p) / c.Wout)
    ((st * c.TOUT + p) % c.Wout) = acc at hb1 hb2 ⊢
  have hsz : ((c.CHin * c.Ky * c.Kx : Nat) : Int) ≤ 65535 := by omega
  have hnn : (0 : Int) ≤ ((c.CHin * c.Ky * c.Kx : Nat) : Int) := Int.natCast_nonneg _
  generalize ((c.CHin * c.Ky * c.Kx : Nat) : Int) = T at hb1 hb2 hsz hnn
  have hs := shift_lt shift
  have hr1 := roundBias_le ⟨shift.toNat, hs⟩
  simp only at hr1
  have hto : (BitVec.ofInt 32 acc).toInt = acc := by
    rw [BitVec.toInt_ofInt]
    apply Int.bmod_eq_of_le <;> omega
  have := requantRtl_eq_spec (BitVec.ofInt 32 acc) shift relu (by rw [hto]; omega)
  rw [this, hto]

/-- ★端到端(逐通道那一版,交付的 CNN bit 用的):
    硬件循环 + 32 位累加器 + common_core_requant(pc_mode = 1)的 RTL 模型
    = sat8 (relu (⌊(卷积和·mult + 2^(s-1)) / 2^s⌋ + bias))。

    这里只要求累加和装得进 32 位:CHin·Ky·Kx ≤ 131071(131071 × 16384 = 2147467264 < 2^31)。
    乘数、bias、右移位数取什么值都成立 —— 50 位的中间量不会溢出。 -/
theorem layer_correct_pc (c : ConvCfg) (x : Nat → Nat → Nat → Int)
    (w : Nat → Nat → Nat → Nat → Int) (st cg N : Nat) (m : AccMem) (p j : Nat)
    (shift : BitVec 5) (relu : Bool) (mult : BitVec 18) (bias : BitVec 16)
    (hG : 0 < c.G) (hKy : 0 < c.Ky) (hKx : 0 < c.Kx) (hp : p < N)
    (hcov : c.CHin ≤ c.G * c.TIN)
    (hpad : ∀ co ho wo ci ky kx, c.CHin ≤ ci → tapTerm c x w co ho wo ci ky kx = 0)
    (hx : ∀ ci h w', IsI8 (x ci h w')) (hw : ∀ co ci ky kx, IsI8 (w co ci ky kx))
    (hsize : c.CHin * c.Ky * c.Kx ≤ 131071) :
    (requantPcRtl (BitVec.ofInt 32 (runGroup c x w st cg N m p j)) shift relu true mult bias).toInt =
      requantPcSpec
        (convAt c x w (cg * c.TOUT + j) ((st * c.TOUT + p) / c.Wout) ((st * c.TOUT + p) % c.Wout))
        mult.toInt bias.toInt shift.toNat relu := by
  rw [runGroup_eq_conv c x w st cg N m p j hG hKy hKx hp hcov hpad]
  obtain ⟨hb1, hb2⟩ := acc_bound c x w hx hw (cg * c.TOUT + j) ((st * c.TOUT + p) / c.Wout)
    ((st * c.TOUT + p) % c.Wout)
  generalize convAt c x w (cg * c.TOUT + j) ((st * c.TOUT + p) / c.Wout)
    ((st * c.TOUT + p) % c.Wout) = acc at hb1 hb2 ⊢
  have hsz : ((c.CHin * c.Ky * c.Kx : Nat) : Int) ≤ 131071 := by omega
  have hnn : (0 : Int) ≤ ((c.CHin * c.Ky * c.Kx : Nat) : Int) := Int.natCast_nonneg _
  generalize ((c.CHin * c.Ky * c.Kx : Nat) : Int) = T at hb1 hb2 hsz hnn
  have hto : (BitVec.ofInt 32 acc).toInt = acc := by
    rw [BitVec.toInt_ofInt]
    apply Int.bmod_eq_of_le <;> omega
  rw [requantPcRtl_mode1_eq_spec, hto]

end Aivado
