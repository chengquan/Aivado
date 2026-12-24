/-
Mvm.lean —— 矩阵乘算子(src/operator/ops/gemm,MVM 的脉动阵列)。

这个算子的骨架和 INT8 卷积是同一份(BUF / FSM / MAC 都从 ops/conv 分叉出来):两个各走各的读循环、信用流控、
权重两级暂存、按输入通道组一遍一遍累加。所以前四轮的定理哪些能直接搬过来、哪些要补,是这一轮要回答的问题。
这个文件放的是要补的三样:

  1. 累加那一级(gemm_accumulation_delay2clk)的逐拍模型:地址计数器、load_new_data 标志、stripe 暂存;
     acc_stripe —— 对任意的二元运算,一个 stripe 跑完 G 遍之后,最后一遍第 p 拍送出去的就是
     「从 z 起依次并上第 0..G−1 遍第 p 拍的输入」,与暂存里原来存着什么无关;stripe 结束时状态回到起点。
     (INT8 卷积那边的 runGroup_eq_conv 是对整数加法证的;浮点加法不满足结合律,所以这里对任意运算再证一遍,
      结论是「硬件的累加次序 = 按输入通道组的次序依次相加」。)
  2. 一个 token、一个输出通道算出来的是什么(mvmOut):每个输入通道组一次 16 路乘加(第五轮的 ffmHw),
     用 FP20 加法器依次累加(第六轮的 add20),乘 FP20_rsqrt(mul20),转回 FP16(f20to16)。
     add20_zero_left:第一遍「从 0 加起」对正规数就是原样装入。
  3. 信用计数器多了一个 buf_init 重装(这个算子比 INT8 卷积多出来的):
     reload_quiet —— 在流水线和 FIFO 都空、这一拍没有放行的时候重装,守恒式重新成立(哪怕之前信用漏过);
     reload_noop —— 守恒本来就成立时,这样的重装什么都不改;
     reload_inflight_overflows —— 还有在途的拍时重装,FIFO 深度 ≥ 信用数也会丢拍(具体的握手序列)。
     creditRunI_eq —— 每次重装都在安静的时候 ⇒ 与不带重装的运行逐拍相同(第二轮的结论原样适用)。
整个算子的输出和 RTL 的对拍、握手监视器(lean_mvm_monitor.v)见 formal/cosim/run_mvm.sh。
-/
import AivadoFormal.Credit
import AivadoFormal.FpCint

namespace Aivado

/-! ## 1. 累加级 -/

/-- 累加级的状态:stripe 内的地址、「这一遍从头加起」的标志、每个 token 一项的暂存。 -/
structure AccState (α : Type) where
  addr : Nat
  loadNew : Bool
  mem : Nat → α

/-- dat_vld = 1 的一拍。d 是阵列送来的这一拍;pixEnd / loopEnd 是同拍的两根旁带
    (stripe_pix_loop_end:本遍最后一个 token;CHinKyKx_loop_end:最后一遍的最后一个 token)。
    返回(新状态, 加法器的输出)。 -/
def accStep {α : Type} (op : α → α → α) (z : α) (s : AccState α) (d : α) (pixEnd loopEnd : Bool) :
    AccState α × α :=
  let sum := op (if s.loadNew then z else s.mem s.addr) d
  ({ addr := if pixEnd then 0 else s.addr + 1,
     loadNew := if loopEnd then true else if pixEnd then false else s.loadNew,
     mem := fun i => if i = s.addr then sum else s.mem i }, sum)

/-- 一遍(一个输入通道组)的前 k 拍。P = 这个 stripe 的 token 数,last = 是不是最后一遍。 -/
def passRun {α : Type} (op : α → α → α) (z : α) (D : Nat → α) (P : Nat) (last : Bool) :
    Nat → AccState α → AccState α
  | 0, s => s
  | k + 1, s => (accStep op z (passRun op z D P last k s) (D k) (decide (k + 1 = P))
      (last && decide (k + 1 = P))).1

/-- 这一遍第 k 拍加法器的输出。 -/
def passOut {α : Type} (op : α → α → α) (z : α) (D : Nat → α) (P : Nat) (last : Bool) (k : Nat)
    (s : AccState α) : α :=
  (accStep op z (passRun op z D P last k s) (D k) (decide (k + 1 = P)) (last && decide (k + 1 = P))).2

/-- 一遍跑了 k 拍(k ≤ P)之后:地址、标志、暂存各是什么。 -/
theorem passRun_spec {α : Type} (op : α → α → α) (z : α) (D : Nat → α) (P : Nat) (last : Bool) (hP : 0 < P)
    (s : AccState α) (h0 : s.addr = 0) (k : Nat) (hk : k ≤ P) :
    (passRun op z D P last k s).addr = (if k = P then 0 else k) ∧
    (passRun op z D P last k s).loadNew = (if k = P then last else s.loadNew) ∧
    ∀ i, (passRun op z D P last k s).mem i =
      if i < k then op (if s.loadNew then z else s.mem i) (D i) else s.mem i := by
  induction k with
  | zero =>
    have : ¬ (0 = P) := by omega
    simp [passRun, h0, this]
  | succ k ih =>
    obtain ⟨a, l, m⟩ := ih (by omega)
    have hkP : ¬ (k = P) := by omega
    simp only [hkP, ↓reduceIte] at a l
    refine ⟨?_, ?_, ?_⟩
    · simp only [passRun, accStep, a]
      by_cases h : k + 1 = P <;> simp [h]
    · simp only [passRun, accStep, l]
      by_cases h : k + 1 = P <;> cases last <;> simp [h]
    · intro i
      simp only [passRun, accStep, a, l, m]
      by_cases hi : i = k
      · subst hi; simp
      · by_cases hlt : i < k
        · have : i < k + 1 := by omega
          simp [hi, hlt, this]
        · have : ¬ (i < k + 1) := by omega
          simp [hi, hlt, this]

/-- 这一遍第 k 拍(k < P)加法器的输出 = 旧值(第一遍是 z)并上这一拍的输入。 -/
theorem passOut_spec {α : Type} (op : α → α → α) (z : α) (D : Nat → α) (P : Nat) (last : Bool)
    (s : AccState α) (h0 : s.addr = 0) (k : Nat) (hk : k < P) :
    passOut op z D P last k s = op (if s.loadNew then z else s.mem k) (D k) := by
  obtain ⟨a, l, m⟩ := passRun_spec op z D P last (by omega) s h0 k (by omega)
  have hkP : ¬ (k = P) := by omega
  simp only [hkP, ↓reduceIte] at a l
  simp only [passOut, accStep, a, l, m, Nat.lt_irrefl, ↓reduceIte]

/-- 第 g 遍之后暂存里该有的值:从 z 起依次并上第 0..g−1 遍的输入。D g p = 第 g 遍第 p 拍阵列送来的数。 -/
def accum {α : Type} (op : α → α → α) (z : α) (D : Nat → Nat → α) : Nat → Nat → α
  | 0, _ => z
  | g + 1, p => op (accum op z D g p) (D g p)

/-- 一个 stripe 的前 g 遍(一共 G 遍)。 -/
def stripeRun {α : Type} (op : α → α → α) (z : α) (D : Nat → Nat → α) (P G : Nat) :
    Nat → AccState α → AccState α
  | 0, s => s
  | g + 1, s => passRun op z (D g) P (decide (g + 1 = G)) P (stripeRun op z D P G g s)

/-- 跑完 g 遍(g ≤ G)之后的状态:地址回 0;没跑完时标志为「不是第一遍」、暂存里是前 g 遍的累加;跑完时标志回到 1。 -/
theorem stripeRun_spec {α : Type} (op : α → α → α) (z : α) (D : Nat → Nat → α) (P G : Nat) (hP : 0 < P)
    (s : AccState α) (h0 : s.addr = 0) (hl : s.loadNew = true) (g : Nat) (hg : g ≤ G) :
    (stripeRun op z D P G g s).addr = 0 ∧
    (stripeRun op z D P G g s).loadNew = decide (g = 0 ∨ g = G) ∧
    (0 < g → ∀ p, p < P → (stripeRun op z D P G g s).mem p = accum op z D g p) := by
  induction g with
  | zero => simp [stripeRun, h0, hl]
  | succ g ih =>
    obtain ⟨a, l, m⟩ := ih (by omega)
    obtain ⟨a', l', m'⟩ := passRun_spec op z (D g) P (decide (g + 1 = G)) hP (stripeRun op z D P G g s) a P
      (Nat.le_refl P)
    simp only [↓reduceIte] at a' l'
    refine ⟨by simp only [stripeRun]; exact a', ?_, ?_⟩
    · simp only [stripeRun, l']
      apply decide_eq_decide.mpr
      omega
    · intro _ p hp
      simp only [stripeRun, m' p, hp, ↓reduceIte, l, accum]
      by_cases hg0 : g = 0
      · subst hg0; simp [accum]
      · have hgG : ¬ (g = 0 ∨ g = G) := by omega
        simp only [hgG, decide_false, Bool.false_eq_true, ↓reduceIte, m (by omega) p hp]

/-- ★一个 stripe:从「地址 0、标志为 1」出发(暂存里是什么都行),跑 G 遍、每遍 P 拍:
      · 最后一遍第 p 拍加法器的输出 = 从 z 起依次并上第 0 .. G−1 遍第 p 拍的输入;
      · 跑完之后地址回 0、标志回 1 —— 下一个 stripe 又从同样的起点开始。
    对任意的二元运算成立(浮点加法不结合,所以结论里的次序就是硬件的次序)。 -/
theorem acc_stripe {α : Type} (op : α → α → α) (z : α) (D : Nat → Nat → α) (P G : Nat) (hP : 0 < P)
    (hG : 0 < G) (s : AccState α) (h0 : s.addr = 0) (hl : s.loadNew = true) :
    (∀ p, p < P → passOut op z (D (G - 1)) P true p (stripeRun op z D P G (G - 1) s) = accum op z D G p) ∧
    (stripeRun op z D P G G s).addr = 0 ∧ (stripeRun op z D P G G s).loadNew = true := by
  obtain ⟨a, l, m⟩ := stripeRun_spec op z D P G hP s h0 hl (G - 1) (by omega)
  obtain ⟨a', l', -⟩ := stripeRun_spec op z D P G hP s h0 hl G (Nat.le_refl G)
  refine ⟨?_, a', by simp [l']⟩
  intro p hp
  rw [passOut_spec op z (D (G - 1)) P true _ a p hp, l]
  have e : accum op z D G p = op (accum op z D (G - 1) p) (D (G - 1) p) := by
    have : G = (G - 1) + 1 := by omega
    rw [this]; simp [accum]
  rw [e]
  by_cases hg1 : G - 1 = 0
  · simp [hg1, accum]
  · have hgG : ¬ (G - 1 = 0 ∨ G - 1 = G) := by omega
    simp only [hgG, decide_false, Bool.false_eq_true, ↓reduceIte, m (by omega) p hp]

/-! ## 2. 一个 token、一个输出通道算出来的是什么 -/

/-- 最高位位置的唯一性:2^i ≤ a < 2^(i+1) ⇒ msbIdx 给出的就是 i。 -/
theorem msbIdx_unique {w a i : Nat} (hw : a < 2 ^ w) (h1 : 2 ^ i ≤ a) (h2 : a < 2 ^ (i + 1)) :
    msbIdx w a = i := by
  obtain ⟨m1, m2⟩ := msbIdx_spec (w := w) (a := a) (by
    have := Nat.two_pow_pos i; omega) hw
  have := pow_lt_imp m1 h2
  have := pow_lt_imp h1 m2
  omega

/-- ★累加的第一遍是「0 + x」:x 是正规数(指数域 1..62)时,FP20 加法器原样给出 x,两个标志都是 0。
    (阵列的输出饱和在指数域 62,所以到不了 63;x 是 ±0 或次正规数时结果是 +0。) -/
theorem add20_zero_left (x : Nat) (hx : x < 1048576) (he1 : x / 8192 % 64 ≠ 0) (he2 : x / 8192 % 64 ≠ 63) :
    add20 0 x = ⟨x, false, false⟩ := by
  have hm : x % 8192 < 8192 := by omega
  have he : x / 8192 % 64 < 64 := by omega
  have d0 : dec20 0 = ⟨false, 0, 0⟩ := by decide
  have ex : (dec20 x).e = x / 8192 % 64 := rfl
  have hpos : ¬ (2 * (8192 + x % 8192) ≤ 0) := by omega
  have hR : addR 8192 ⟨false, 0, 0⟩ (dec20 x) = 2 * (8192 + x % 8192) := by
    simp only [addR, Fp.frac, dec20, he1, ↓reduceIte, Nat.zero_max, Nat.sub_self, Nat.sub_zero, Nat.pow_zero,
      Nat.div_one, Nat.mul_zero, Nat.zero_div, Nat.zero_add]
    by_cases hs : x / 524288 % 2 = 1
    · simp [hs, hpos]
    · simp [hs]
  have hmsb : msbIdx 16 (2 * (8192 + x % 8192)) = 14 :=
    msbIdx_unique (by omega) (by omega) (by omega)
  have hE : addE 8192 16 ⟨false, 0, 0⟩ (dec20 x) = ((x / 8192 % 64 : Nat) : Int) := by
    simp only [addE, hR, hmsb, ex, Nat.zero_max]
    omega
  have hsg : addSign 8192 ⟨false, 0, 0⟩ (dec20 x) = decide (x / 524288 % 2 = 1) := by
    have h1 : ¬ (x / 8192 % 64 < 0) := by omega
    have h2 : 0 < x / 8192 % 64 := by omega
    simp only [addSign, dec20, h1, h2, ↓reduceIte]
  have hR0 : ¬ (addR 8192 ⟨false, 0, 0⟩ (dec20 x) = 0) := by rw [hR]; omega
  have hu : ¬ (((x / 8192 % 64 : Nat) : Int) ≤ 0) := by omega
  have ho : ¬ (2 * ((31 : Nat) : Int) + 1 ≤ ((x / 8192 % 64 : Nat) : Int)) := by omega
  simp only [add20, d0, addCore, hR0, hE, hu, ho, hsg, ↓reduceIte, decide_false, Bool.false_eq_true, enc20]
  rw [hR, hmsb]
  have hman : 2 * (8192 + x % 8192) * 2 ^ (16 - 1 - 14) % 2 ^ 16 / 4 % 8192 = x % 8192 := by
    have : (2 : Nat) ^ (16 - 1 - 14) = 2 := by decide
    have : (2 : Nat) ^ 16 = 65536 := by decide
    omega
  rw [hman]
  have hout : (if decide (x / 524288 % 2 = 1) = true then 524288 else 0) +
      ((x / 8192 % 64 : Nat) : Int).toNat % 64 * 8192 + x % 8192 % 8192 = x := by
    by_cases hs : x / 524288 % 2 = 1 <;> simp [hs] <;> omega
  rw [hout]

/-- 一个 token、一个输出通道在 G 个输入通道组上累加出来的 FP20 值。
    act g i / wt g i = 第 g 个输入通道组第 i 路的激活 / 权重(FP16 位型);每组一次 16 路乘加,再用 FP20 加法器依次加。 -/
def mvmAcc (G : Nat) (act wt : Nat → Nat → Nat) : Nat :=
  accum (fun x y => (add20 x y).out) 0 (fun g _ => (ffmHw 4 16 true (act g) (wt g)).out) G 0

/-- 整个算子对这个 token、这个输出通道的输出(FP16 位型):累加和 × FP20_rsqrt,再转回 FP16。 -/
def mvmOut (G : Nat) (act wt : Nat → Nat → Nat) (rsqrt : Nat) : Nat :=
  f20to16 (mul20 (mvmAcc G act wt) rsqrt).out

/-- 一拍 T 路的版本(2026-12-02):matrix 的输入并行度恒等于 Tout(gemm_top 的 S_TIN = TOUT),
    每个输入通道组一次 T 路乘加(log2 T 层的加法树)。T = 16 时和上面逐字相同。 -/
def mvmAccT (T G : Nat) (act wt : Nat → Nat → Nat) : Nat :=
  accum (fun x y => (add20 x y).out) 0 (fun g _ => (ffmHw (Nat.log2 T) T true (act g) (wt g)).out) G 0

def mvmOutT (T G : Nat) (act wt : Nat → Nat → Nat) (rsqrt : Nat) : Nat :=
  f20to16 (mul20 (mvmAccT T G act wt) rsqrt).out

theorem mvmOutT_16 (G : Nat) (act wt : Nat → Nat → Nat) (rsqrt : Nat) :
    mvmOutT 16 G act wt rsqrt = mvmOut G act wt rsqrt := by
  have h : Nat.log2 16 = 4 := by decide
  simp only [mvmOutT, mvmOut, mvmAccT, mvmAcc, h]

/-! ## 3. 信用计数器的重装(buf_init) -/

/-- 带重装的一拍:init = 1 时 credit_cnt 直接置成 C(这一拍的加减都不算),流水线和 FIFO 照常走。 -/
def CreditState.stepI (P : CreditCfg) (s : CreditState) (want rdy init : Bool) : CreditState :=
  if init then { s.step P want rdy with credit := P.C } else s.step P want rdy

/-- ★在安静的时候重装(流水线里没有在途的拍、FIFO 空、这一拍没有放行):
    重装之后 信用 + 在途 + FIFO = C,不管重装之前信用计数器是多少。 -/
theorem reload_quiet (P : CreditCfg) (s : CreditState) (want rdy : Bool)
    (hp : ones s.pipe = 0) (hf : s.fifo = 0) (hg : ¬ s.grant want) :
    (s.stepI P want rdy true).credit + ones (s.stepI P want rdy true).pipe + (s.stepI P want rdy true).fifo
      = P.C ∧ (s.stepI P want rdy true).fifo = 0 := by
  have ho := ones_out_rest s.pipe
  have hr : ones (rest s.pipe) = 0 := by omega
  have hob : ¬ (outBit s.pipe = true) := by
    intro h; simp [h] at ho; omega
  simp only [CreditState.stepI, CreditState.step, CreditState.push, CreditState.pop, ↓reduceIte,
    ones_append, ones, hr, hf, hob, hg, decide_false, Bool.false_eq_true]
  simp

/-- 守恒本来就成立、没有丢过拍时,安静时刻的重装和不重装一样。 -/
theorem reload_noop (P : CreditCfg) (s : CreditState) (want rdy : Bool) (hi : CreditInv P s)
    (hl : s.lost = 0) (hp : ones s.pipe = 0) (hf : s.fifo = 0) (hg : ¬ s.grant want) :
    s.stepI P want rdy true = s.stepI P want rdy false := by
  have hc : s.credit = P.C := by have := hi.cons; omega
  simp only [CreditState.stepI, ↓reduceIte, Bool.false_eq_true]
  have hpop : ¬ s.pop rdy := by simp [CreditState.pop, hf]
  have : (s.step P want rdy).credit = P.C := by
    simp only [CreditState.step, hg, hpop, hc]; simp
  rw [← this]

/-- 带重装的运行:inp n = (want, rdy, init)。 -/
def creditRunI (P : CreditCfg) (L : Nat) (inp : Nat → Bool × Bool × Bool) : Nat → CreditState
  | 0 => CreditState.init P L
  | n + 1 => (creditRunI P L inp n).stepI P (inp n).1 (inp n).2.1 (inp n).2.2

/-- 安静:流水线里没有在途的拍、FIFO 空、这一拍没有放行。 -/
def CreditState.quiet (s : CreditState) (want : Bool) : Prop :=
  ones s.pipe = 0 ∧ s.fifo = 0 ∧ ¬ s.grant want

/-- ★每一次重装都发生在安静的时候、FIFO 深度 ≥ 信用数 ⇒ 带重装的运行和不带重装的运行逐拍相同。
    所以第二轮对「没有重装」证的那些结论(守恒、不溢出、不卡死、在途上限)原样适用于这个算子;
    前提「重装时安静」由 formal/cosim/lean_mvm_monitor.v 在仿真里逐次核对。 -/
theorem creditRunI_eq (P : CreditCfg) (L : Nat) (inp : Nat → Bool × Bool × Bool) (hD : P.C ≤ P.D)
    (hq : ∀ k, (inp k).2.2 = true →
      (creditRun P L (fun j => ((inp j).1, (inp j).2.1)) k).quiet (inp k).1) (n : Nat) :
    creditRunI P L inp n = creditRun P L (fun j => ((inp j).1, (inp j).2.1)) n := by
  induction n with
  | zero => rfl
  | succ n ih =>
    simp only [creditRunI, creditRun, ih]
    by_cases hi : (inp n).2.2 = true
    · obtain ⟨hp, hf, hg⟩ := hq n hi
      have hinv := conservation P L (fun j => ((inp j).1, (inp j).2.1)) n
      have hl := fifo_never_overflows P L (fun j => ((inp j).1, (inp j).2.1)) hD n
      rw [hi, reload_noop P _ (inp n).1 (inp n).2.1 hinv hl hp hf hg]
      simp [CreditState.stepI]
    · have : (inp n).2.2 = false := by simpa using hi
      simp [CreditState.stepI, this]

/-- ★还有在途的拍时重装,FIFO 深度 ≥ 信用数也会丢拍。
    信用 2、FIFO 深 2、流水线 1 级,下游一直不收:放行 2 拍 → 重装 → 再放行 2 拍,后两个输出到 FIFO 时已经满了,丢 2 拍。 -/
theorem reload_inflight_overflows :
    (creditRunI ⟨2, 2⟩ 1 (fun n => (decide (n = 0 ∨ n = 1 ∨ n = 3 ∨ n = 4), false, decide (n = 2))) 7).lost = 2 := by
  decide

/-! ## 4. 宽装载:阵列一拍装两行权重(GEMM_WT_RD_DW = 两行,2026-12-09)

gemm_systolic_control.v 的 wt_reg1 写口:一拍一行时写 wt_row 那一行(数据 wt);宽装载时同拍再写 wt_row | 1 那一行(数据 wt2,
WT BUF 奇 bank 读出的下一行)。wt_row 在宽装载时恒为偶数(GemmSched.lean 的 wt2_row_even),所以 wt_row | 1 = wt_row + 1,
两个写口不会写同一行。下面证:按对写 j 次之后的暂存 = 按行写 2j 次之后的暂存(loadPairs_eq);一块 T 行(T 偶)装完时两者相同,
于是 wt_reg2 拿到的块、阵列算的东西都和一拍一行时逐位相同(第 1–3 节、WtSwitch.lean 原样适用)。 -/

/-- 一拍写一行。 -/
def reg1Write {α : Type} (r : Nat → α) (row : Nat) (d : α) : Nat → α := fun i => if i = row then d else r i

/-- 一拍写两行(row 那一行 = d0,row + 1 那一行 = d1)。 -/
def reg1Write2 {α : Type} (r : Nat → α) (row : Nat) (d0 d1 : α) : Nat → α :=
  fun i => if i = row then d0 else if i = row + 1 then d1 else r i

theorem reg1Write2_eq {α : Type} (r : Nat → α) (row : Nat) (d0 d1 : α) :
    reg1Write2 r row d0 d1 = reg1Write (reg1Write r row d0) (row + 1) d1 := by
  funext i
  unfold reg1Write2 reg1Write
  by_cases h0 : i = row
  · have : ¬ i = row + 1 := by omega
    simp [h0]
  · by_cases h1 : i = row + 1 <;> simp [h0, h1]

/-- 一拍一行地装 n 行(第 i 拍写第 i 行 D i)。 -/
def loadRows {α : Type} (r : Nat → α) (D : Nat → α) : Nat → (Nat → α)
  | 0 => r
  | n + 1 => reg1Write (loadRows r D n) n (D n)

/-- 一拍两行地装 j 对(第 j 拍写第 2j、2j+1 行)。 -/
def loadPairs {α : Type} (r : Nat → α) (D : Nat → α) : Nat → (Nat → α)
  | 0 => r
  | j + 1 => reg1Write2 (loadPairs r D j) (2 * j) (D (2 * j)) (D (2 * j + 1))

/-- ★按对装 j 拍 = 按行装 2j 拍。 -/
theorem loadPairs_eq {α : Type} (r : Nat → α) (D : Nat → α) (j : Nat) :
    loadPairs r D j = loadRows r D (2 * j) := by
  induction j with
  | zero => rfl
  | succ j ih =>
    have e : 2 * (j + 1) = 2 * j + 1 + 1 := by omega
    rw [e]
    simp only [loadPairs, loadRows, ih, reg1Write2_eq]

/-- ★一块 T 行(T 偶数)按对装 T/2 拍,和按行装 T 拍得到的暂存相同。 -/
theorem load_block_pairs {α : Type} (r : Nat → α) (D : Nat → α) (T : Nat) (hT : T % 2 = 0) :
    loadPairs r D (T / 2) = loadRows r D T := by
  rw [loadPairs_eq]
  congr 1
  omega

end Aivado
