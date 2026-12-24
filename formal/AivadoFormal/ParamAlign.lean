/-
ParamAlign.lean —— 逐通道重量化:每一拍结果用的是不是它自己那个输出通道组的参数(mult / bias / shift)。

硬件(docs/rtl/04_CONV_INT8-per_channel_pc.md 第 4、5 节):
  · 参数表 conv_buf_param 一组一行。读哪一行由 pc_rd_chout_base 决定,它有两个来源,由宏 I8_PC_GRP_FROM_DAT 选:
      新支路(交付的 bit):激活 FSM 的组号 chout,和送给 MAC 的标志走同一条延迟线;
      旧支路(宏不定义,默认仿真和几个老的构建脚本):权重 FSM 组号的「上一个不同值」pc_chb_prev。
  · 读出的行寄存 1 拍,再过 param_delay(MAC_LATENCY − 1 拍)进累加模块;数据那边的控制位过 MAC_LATENCY 拍。
  · 参数表由参数 DMA 写,读侧不知道这一行写过没有;宏 I8_PC_PARAM_INTERLOCK 把 FSM 的起始压到参数装完之后。

沿用 WtSwitch.lean 的请求侧模型(两个 FSM + 闸门),再加上「第几组、组内第几个 tap」的计数。
一个输出通道组有 K 个 tap(K = Ky·Kx·Tin 组数),一条像素条有 G 个组。只有每组最后一个 tap 的那些拍出结果。

证明的是:
  1. param_path_aligned     延迟对得上:参数这一路 1 + (MAC_LATENCY − 1) 拍,数据那一路 MAC_LATENCY 拍,
                            到累加模块的那一行就是「这一拍数据到 MAC 入口时读的那一行」。
  2. new_index_correct      新支路:这一行的组号就是这一拍数据的组号。对任意握手次序、任意 K、G 成立。
  3. old_tracker_correct    旧支路:K ≥ 2、每套权重至少 3 行、G ≥ 2 时,出结果的每一拍读到的都是自己那一组。
     old_tracker_single_group  G = 1(整个 op 只有一个组)时也对。
  4. old_tracker_bugA       旧支路:K = 1(每组只有一个 tap,例如 1×1 卷积且 CHin ≤ Tin)时会读到别的组 ——
                            这就是 docs/archive/交接-MobileNetV2-2026-09-08.md 里的 Bug A,给了一个具体的握手序列。
     old_tracker_few_rows   旧支路:每套只有 2 行时 K = 2 也会错,所以第 3 条里的「至少 3 行」不能再放宽。
                            (这是模型里的情形:测试台把输出通道补齐到 Tout 的整数倍,每套总是 Tout 行,RTL 仿真里没有出现过。)
  5. interlock_no_early_start  起始互锁:放给 FSM 的起始一定出现在「等待中收到参数 DMA 的 done」的下一拍,不会更早。
     interlock_forwards / interlock_drops_late_start  两个实例:等待期间到的起始恰好放行一次;放行那一拍才到的起始被丢掉。
-/
import AivadoFormal.WtSwitch

namespace Aivado

/-! ## 延迟线 -/

/-- 把一路信号延迟 L 拍;头 L 拍出来的是 init。 -/
def delayed {α : Type} (L : Nat) (init : α) (f : Nat → α) (t : Nat) : α :=
  if t < L then init else f (t - L)

theorem delayed_apply {α : Type} (L : Nat) (init : α) (f : Nat → α) (t : Nat) :
    delayed L init f (t + L) = f t := by
  have h : ¬ (t + L < L) := by omega
  simp [delayed, h]

/-- 1. 参数通路和数据通路的延迟对得上。
    idx:读索引(第 a 拍读哪一组);mem a g:第 a 拍参数表里第 g 组那一行。
    读出的行寄存 1 拍,再延迟 D 拍;数据的控制位延迟 ML 拍。只要 D + 1 = ML,
    数据在第 a 拍到 MAC 入口,它在第 a + ML 拍到累加模块时,同时到的参数行就是第 a 拍按 idx a 读出的那一行。
    (RTL:D = MAC_LATENCY − 1,两处常数各写各的,conv_core_top.v 的文件头注明「本文件不检查」。) -/
theorem param_path_aligned {Row : Type} (init : Row) (idx : Nat → Nat) (mem : Nat → Nat → Row)
    (D ML : Nat) (hD : D + 1 = ML) (a : Nat) :
    delayed D init (delayed 1 init (fun t => mem t (idx t))) (a + ML) = mem a (idx a) := by
  have e : a + ML = (a + 1) + D := by omega
  rw [e, delayed_apply, delayed_apply]

/-! ## 请求侧:加上「第几组、组内第几个 tap」 -/

/-- 请求侧状态 + 组计数。组号不回绕地往上数;RTL 里的组号是它对 G 取余(每条像素条从 0 重新数)。 -/
structure GReq where
  q  : Req
  wg : Nat   -- 权重 FSM 正在取的那一组(RTL:conv_fsm_wt 的 chout / chout_bias)
  wk : Nat   -- 组内第几套
  ag : Nat   -- 激活 FSM 正在扫的那一组(RTL:conv_fsm_dat 的 chout)
  ak : Nat   -- 组内第几个 tap

def GReq.step (c : PairCfg) (K : Nat) (s : GReq) (wOK aOK : Bool) : GReq :=
  { q  := s.q.step c wOK aOK,
    wg := if s.q.wLast c wOK ∧ s.wk + 1 = K then s.wg + 1 else s.wg,
    wk := if s.q.wLast c wOK then (if s.wk + 1 = K then 0 else s.wk + 1) else s.wk,
    ag := if s.q.aLast c aOK ∧ s.ak + 1 = K then s.ag + 1 else s.ag,
    ak := if s.q.aLast c aOK then (if s.ak + 1 = K then 0 else s.ak + 1) else s.ak }

def gInit : GReq := ⟨reqInit, 0, 0, 0, 0⟩

def gRun (c : PairCfg) (K : Nat) (inp : Nat → Bool × Bool) : Nat → GReq
  | 0 => gInit
  | n + 1 => (gRun c K inp n).step c K (inp n).1 (inp n).2

theorem gRun_q (c : PairCfg) (K : Nat) (inp : Nat → Bool × Bool) (n : Nat) :
    (gRun c K inp n).q = reqRun c inp n := by
  induction n with
  | zero => rfl
  | succ n ih => simp [gRun, GReq.step, reqRun, ih]

/-- 往前走一个 tap:组内计数加 1,到头就进下一组。 -/
def advK (K k : Nat) : Nat := if k + 1 = K then 0 else k + 1
def advG (K g k : Nat) : Nat := if k + 1 = K then g + 1 else g

/-- 权重侧的位置 = 激活侧的位置往前走 ahead 个 tap。 -/
structure GrpInv (K : Nat) (s : GReq) : Prop where
  kw : s.wk < K
  ka : s.ak < K
  h0 : s.q.ahead = 0 → s.wg = s.ag ∧ s.wk = s.ak
  h1 : s.q.ahead = 1 → s.wg = advG K s.ag s.ak ∧ s.wk = advK K s.ak
  h2 : s.q.ahead = 2 → s.wg = advG K (advG K s.ag s.ak) (advK K s.ak) ∧ s.wk = advK K (advK K s.ak)

theorem GrpInv.step {c : PairCfg} {K : Nat} {s : GReq} {m : Mac} (hK : 0 < K)
    (hp : PairInv c s.q m) (h : GrpInv K s) (wOK aOK : Bool) :
    GrpInv K (s.step c K wOK aOK) := by
  obtain ⟨kw, ka, h0, h1, h2⟩ := h
  have hahead := hp.ahead
  have hhi := hp.hi
  have h3 : s.q.ahead = 0 ∨ s.q.ahead = 1 ∨ s.q.ahead = 2 := by omega
  by_cases hw : s.q.wLast c wOK <;> by_cases ha : s.q.aLast c aOK <;>
    (have hw' := hw; have ha' := ha
     simp only [Req.wLast, Req.aLast, Req.wHs, Req.aHs] at hw' ha'
     rcases h3 with h3 | h3 | h3 <;>
       (constructor <;>
          simp only [GReq.step, Req.step, hw, ha, h3, advK, advG, and_true, and_false, true_and,
            false_and, not_false_eq_true, ↓reduceIte] at * <;>
          grind))

theorem grpInv_run (c : PairCfg) (K : Nat) (hK : 0 < K) (hR : ∀ j, 0 < c.R j) (hN : ∀ j, 0 < c.N j)
    (inp : Nat → Bool × Bool) (n : Nat) : GrpInv K (gRun c K inp n) := by
  induction n with
  | zero => constructor <;> simp [gRun, gInit, reqInit, advK, advG] <;> omega
  | succ n ih =>
    have hp := pairInv_run c hR hN inp n
    rw [← gRun_q c K inp n] at hp
    exact ih.step hK hp _ _

/-! ## 新支路:组号取激活侧 -/

/-- 新支路的读索引:激活 FSM 的组号,和数据走同一条 Ld 拍的延迟线。 -/
def newIdx (c : PairCfg) (K G Ld : Nat) (inp : Nat → Bool × Bool) : Nat → Nat :=
  delayed Ld 0 (fun t => (gRun c K inp t).ag % G)

/-- 2. 新支路:第 t 拍请求的那一拍数据,在第 t + Ld 拍到 MAC 入口,这时的读索引就是它自己的组号。
    没有任何前提:两个 FSM 怎么握手、每组几个 tap、几个组都一样。 -/
theorem new_index_correct (c : PairCfg) (K G Ld : Nat) (inp : Nat → Bool × Bool) (t : Nat) :
    newIdx c K G Ld inp (t + Ld) = (gRun c K inp t).ag % G := by
  simp [newIdx, delayed_apply]

/-! ## 旧支路:权重侧组号的「上一个不同值」 -/

/-- pc_chb_cur / pc_chb_prev。 -/
structure Trk where
  cur  : Nat
  prev : Nat

/-- 一拍:权重侧组号 v 和 cur 不同,就把 cur 挪进 prev、cur 记成 v。 -/
def Trk.step (k : Trk) (v : Nat) : Trk := if v ≠ k.cur then ⟨v, k.cur⟩ else k

def trkRun (c : PairCfg) (K G : Nat) (inp : Nat → Bool × Bool) : Nat → Trk
  | 0 => ⟨0, 0⟩
  | n + 1 => (trkRun c K G inp n).step ((gRun c K inp n).wg % G)

theorem succ_mod_ne {G : Nat} (hG : 2 ≤ G) (x : Nat) : (x + 1) % G ≠ x % G := by
  intro h
  have h1 := Nat.sub_mod_eq_zero_of_mod_eq h
  have h2 : x + 1 - x = 1 := by omega
  rw [h2, Nat.mod_eq_of_lt (by omega)] at h1
  omega

theorem gRun_wg_step (c : PairCfg) (K : Nat) (inp : Nat → Bool × Bool) (n : Nat) :
    (gRun c K inp (n + 1)).wg = (gRun c K inp n).wg ∨
    (gRun c K inp (n + 1)).wg = (gRun c K inp n).wg + 1 := by
  simp only [gRun, GReq.step]
  split <;> simp

/-- 追踪器比权重 FSM 晚一拍:cur = 上一拍的组号,prev = 再往前一个组。 -/
theorem trk_follows (c : PairCfg) (K G : Nat) (hG : 2 ≤ G) (inp : Nat → Bool × Bool) (n : Nat) :
    (trkRun c K G inp (n + 1)).cur = (gRun c K inp n).wg % G ∧
    (trkRun c K G inp (n + 1)).prev = ((gRun c K inp n).wg - 1) % G := by
  induction n with
  | zero => simp [trkRun, Trk.step, gRun, gInit]
  | succ n ih =>
    obtain ⟨hc, hp⟩ := ih
    have hs := gRun_wg_step c K inp n
    show ((trkRun c K G inp (n + 1)).step ((gRun c K inp (n + 1)).wg % G)).cur = _ ∧
         ((trkRun c K G inp (n + 1)).step ((gRun c K inp (n + 1)).wg % G)).prev = _
    rcases hs with hs | hs
    · rw [hs]
      simp [Trk.step, hc, hp]
    · have hne := succ_mod_ne hG (gRun c K inp n).wg
      rw [hs]
      simp [Trk.step, hc, hne]

/-- 窗口不变式:请求之后第 i 拍,权重 FSM 还在 g + 1 这一组;如果它正在取这一组的最后一套,取了不到 i 行。 -/
def Win (K g i : Nat) (s : GReq) : Prop := s.wg = g + 1 ∧ (s.wk + 1 = K → s.q.r + 1 ≤ i)

theorem Win.step {c : PairCfg} {K g i : Nat} {s : GReq} (h : Win K g i s)
    (hR : ∀ j, i + 1 ≤ c.R j) (wOK aOK : Bool) : Win K g (i + 1) (s.step c K wOK aOK) := by
  obtain ⟨hg, hr⟩ := h
  have := hR s.q.S
  simp only [Win, GReq.step, Req.step, Req.wLast, Req.wHs] at *
  grind

/-- 3. 旧支路在这些条件下是对的:每组至少 2 个 tap(K ≥ 2)、每套权重至少 3 行、至少 2 个组。
    出结果的每一拍(组内最后一个 tap,第 t 拍请求)在第 t + 4 拍到 MAC 入口,这时 pc_chb_prev 就是它自己的组号。
    对任意握手次序成立。4 = 读通路的拍数(TOTAL_BUF_RD_LATENCY);「至少 3 行」= 4 − 1。 -/
theorem old_tracker_correct (c : PairCfg) (K G : Nat) (hK : 2 ≤ K) (hG : 2 ≤ G)
    (hR : ∀ j, 3 ≤ c.R j) (hN : ∀ j, 0 < c.N j) (inp : Nat → Bool × Bool) (t : Nat)
    (ha : (gRun c K inp t).q.aHs (inp t).2) (hlast : (gRun c K inp t).ak + 1 = K) :
    (trkRun c K G inp (t + 4)).prev = (gRun c K inp t).ag % G := by
  have hR0 : ∀ j, 0 < c.R j := fun j => by have := hR j; omega
  have hgi := grpInv_run c K (by omega) hR0 hN inp t
  have hpi := pairInv_run c hR0 hN inp t
  rw [← gRun_q c K inp t] at hpi
  obtain ⟨_, hane⟩ := ha
  -- 请求那一拍:权重 FSM 在 g + 1 组;如果已经在取这一组的最后一套(K = 2 且领先两套),一行都还没取,而且这一拍不放行
  have hw1 : Win K (gRun c K inp t).ag 1 (gRun c K inp (t + 1)) := by
    have hahead := hpi.ahead
    have hhi := hpi.hi
    have hfull := hpi.full
    obtain ⟨kw, ka, h0, h1, h2⟩ := hgi
    have := hR0 (gRun c K inp t).q.S
    show Win K _ 1 ((gRun c K inp t).step c K (inp t).1 (inp t).2)
    simp only [Win, GReq.step, Req.step, Req.wLast, Req.wHs, advK, advG] at *
    grind
  have hw2 := hw1.step (c := c) (fun j => by have := hR j; omega) (inp (t + 1)).1 (inp (t + 1)).2
  have hw3 := hw2.step (c := c) (fun j => by have := hR j; omega) (inp (t + 2)).1 (inp (t + 2)).2
  have e3 : (gRun c K inp (t + 3)).wg = (gRun c K inp t).ag + 1 := hw3.1
  have htr := (trk_follows c K G hG inp (t + 3)).2
  rw [htr, e3]
  simp

/-- 只有一个组(G = 1)时旧支路也对:组号恒为 0,追踪器不动。 -/
theorem old_tracker_single_group (c : PairCfg) (K : Nat) (inp : Nat → Bool × Bool) (n : Nat) :
    (trkRun c K 1 inp n).prev = 0 ∧ (trkRun c K 1 inp n).cur = 0 := by
  induction n with
  | zero => simp [trkRun]
  | succ n ih => simp [trkRun, Trk.step, Nat.mod_one, ih]

/-! ## 旧支路出错的两种情形 -/

/-- 第 t 拍请求的那一拍(如果是出结果的拍)读错了组:握手成立、是组内最后一个 tap,而 4 拍之后 prev ≠ 自己的组号。 -/
def oldWrongAt (c : PairCfg) (K G : Nat) (inp : Nat → Bool × Bool) (t : Nat) : Prop :=
  (gRun c K inp t).q.aHs (inp t).2 ∧ (gRun c K inp t).ak + 1 = K ∧
  (trkRun c K G inp (t + 4)).prev ≠ (gRun c K inp t).ag % G

instance (c : PairCfg) (K G : Nat) (inp : Nat → Bool × Bool) (t : Nat) :
    Decidable (oldWrongAt c K G inp t) := by unfold oldWrongAt; infer_instance

/-- 每套 8 行、每个 tap 8 个像素(默认档 Tout = 8 的一条满像素条)。 -/
def cfg88 : PairCfg := ⟨fun _ => 8, fun _ => 8⟩

/-- 4a. Bug A:每组只有一个 tap(K = 1)、两个组、两个 FSM 都有就取。第 13 拍请求的那一拍读到的是另一组的参数。
    (同一个序列里第 13、14、15、21、22、23…拍都错:每个 tap 8 个像素里的后 3 个。) -/
theorem old_tracker_bugA : oldWrongAt cfg88 1 2 eager 13 := by decide

/-- 4b. 每套权重只有 2 行、每组 2 个 tap:第 17 拍请求的那一拍读错。所以「每套至少 3 行」是紧的。 -/
theorem old_tracker_few_rows : oldWrongAt ⟨fun _ => 2, fun _ => 8⟩ 2 2 eager 17 := by decide

/-! ## 起始互锁(I8_PC_PARAM_INTERLOCK,pc_mode = 1) -/

/-- pc_param_wait_q、pc_start_release_q、pc_pend_fsm_dat_q(另外两个 pend 位写法相同)。 -/
structure Ilk where
  wait : Bool
  rel  : Bool
  pend : Bool

/-- 一拍的输入:eng_dma_WT_start、eng_fsm_dat_start、pc_dma_done。 -/
structure IlkIn where
  wtStart  : Bool
  fsmStart : Bool
  done     : Bool

def Ilk.step (k : Ilk) (i : IlkIn) : Ilk :=
  { wait := if i.wtStart then true else if k.wait && i.done then false else k.wait,
    rel  := !i.wtStart && k.wait && i.done,
    pend := if k.rel then false else if (k.wait || i.wtStart) && i.fsmStart then true else k.pend }

/-- 放给 FSM 的起始(eng_fsm_dat_start_gated)。 -/
def Ilk.gated (k : Ilk) : Bool := k.rel && k.pend

def ilkRun (inp : Nat → IlkIn) : Nat → Ilk
  | 0 => ⟨false, false, false⟩
  | n + 1 => (ilkRun inp n).step (inp n)

/-- 5. 放行只可能出现在「正在等参数时收到 done」的下一拍。
    等待是由权重 DMA 的起始置位的(参数 DMA 也是它起的),done 是参数 DMA 写完最后一行的那一拍,
    所以 FSM 起来的时候参数表已经装完。对任意输入序列成立。 -/
theorem interlock_no_early_start (inp : Nat → IlkIn) (n : Nat) (h : (ilkRun inp n).gated = true) :
    ∃ m, n = m + 1 ∧ (ilkRun inp m).wait = true ∧ (inp m).done = true ∧ (inp m).wtStart = false := by
  cases n with
  | zero => simp [ilkRun, Ilk.gated] at h
  | succ m =>
    refine ⟨m, rfl, ?_⟩
    simp only [ilkRun, Ilk.step, Ilk.gated] at h
    cases hw : (ilkRun inp m).wait <;> cases hd : (inp m).done <;> cases hs : (inp m).wtStart <;>
      simp [hw, hd, hs] at h ⊢

/-- 一次 op:第 s 拍权重 DMA 起始,第 f 拍 FSM 起始,第 d 拍参数装完。 -/
def opInp (s f d : Nat) : Nat → IlkIn := fun n => ⟨n == s, n == f, n == d⟩

/-- 实例:FSM 起始和权重 DMA 起始同拍(固件一次 CTRL.start、mode.launch 里两位都置的情形),或在等待期间才到 —— 都恰好在 done 的下一拍放行一次。 -/
theorem interlock_forwards :
    (∀ n, n < 16 → (ilkRun (opInp 1 1 6) n).gated = (n == 7)) ∧
    (∀ n, n < 16 → (ilkRun (opInp 1 4 6) n).gated = (n == 7)) ∧
    (∀ n, n < 16 → (ilkRun (opInp 1 6 6) n).gated = (n == 7)) := by decide

/-- 实例:起始晚到一拍(放行那一拍才到),或者这次 op 根本没有权重 DMA 起始 —— 不会被放行(看了 24 拍)。
    conv_top.v 那段注释里「读代码得出」的使用约束,在模型里是这样。 -/
theorem interlock_drops_late_start :
    (∀ n, n < 24 → (ilkRun (opInp 1 7 6) n).gated = false) ∧
    (∀ n, n < 24 → (ilkRun (opInp 99 1 6) n).gated = false) := by decide

end Aivado
