/-
WtSwitch.lean —— INT8 卷积:进 MAC 的每一拍激活,乘的一定是它那个 tap 的那一套权重。

硬件(docs/rtl/04_CONV_INT8.md 第 5 节):
  · 权重和激活由两个互相独立的 FSM 各自去 SRAM 取:conv_fsm_wt(B2 之前还有非逐通道的 convi8_fsm_wt,循环相同)一行一行取权重(一个 tap 一套,一套 R 行),
    conv_fsm_dat 一个像素一个像素取激活(一个 tap 扫一遍像素条,N 个像素)。两边各走各的 vld/rdy,
    谁先谁后取决于 DMA 把数据搬到哪了、信用还剩多少 —— 次序是不固定的。
  · 取数侧的闸门(conv_buf_pace 的 wt_group_ahead_cnt,2 位):
      权重整套取完 +1,激活扫完一个 tap −1;不为 0 才放行激活读,小于 2 才放行权重读。
  · 请求握手后,权重过 Lw 拍、激活过 Ld 拍到 MAC(RTL 里都是 TOTAL_BUF_RD_LATENCY = 4)。
  · MAC 侧(conv_core_array)权重有两级:到达的行先进暂存级 wt_reg1[行号],
    wt_load_reg2 = (wt_load_cnt == 1) & (新一套的第一行到了 | 一个 tap 的第一个像素到了) 时整套拷进生效级 wt_reg2;
    wt_load_cnt(2 位):新一套的第一行到 +1,一个 tap 的第一个像素到 −1。
  · 激活到达的那个时钟沿被锁进 dat_to_mac,下一拍和 wt_reg2 相乘。

模型里每一行权重带着「它是第几套」的标签,每一拍激活带着「它是第几个 tap」的标签。
要证的是:每一拍激活到达的那个沿之后,wt_reg2 里(这一套有的那几行)标签全等于这拍激活的 tap 号。

证明的是:
  1. pairing_correct      Lw = Ld 时,对任意的握手次序(任意 wOK / aOK 序列)、任意的每套行数和每个 tap 像素数,
                          永远不会配错。顺带:两个 2 位计数器都不会超过 2(不会回绕)。
  2. pairing_needs_equal_latency_wt_late / _wt_early
                          两条读通路的延迟差 1 拍就能配错(各给一个具体的握手序列)。
                          所以「权重读和激活读延迟相等」是这套握手成立的必要条件,不是巧合。

没有覆盖的:列组之间错一拍那一层(wt_to_mac / 输出补拍),只有两个列组,靠对拍守;
  信用和「数据搬到了没有」对握手的影响都折进了任意的 wOK / aOK 里。
-/
namespace Aivado

/-! ## 请求侧:两个 FSM 的位置 + 闸门计数器 -/

/-- 每套权重有几行(R j)、每个 tap 有几个像素(N j)。最后一个通道组行数可以少,最后一条像素条像素可以少。 -/
structure PairCfg where
  R : Nat → Nat
  N : Nat → Nat

/-- 请求侧状态。 -/
structure Req where
  S : Nat      -- 已经整套请求完的权重套数(当前在请求第 S 套)
  r : Nat      -- 第 S 套已经请求了几行
  T : Nat      -- 已经整个扫完的 tap 数(当前在扫第 T 个)
  p : Nat      -- 第 T 个 tap 已经请求了几个像素
  ahead : Nat  -- wt_group_ahead_cnt(RTL 是 2 位,这里按模 4 加减)

/-- 权重读请求握手:FSM 有请求且别的条件都满足(wOK),并且 wt_ch_go = ~cnt[1]。 -/
@[reducible] def Req.wHs (q : Req) (wOK : Bool) : Prop := wOK = true ∧ q.ahead < 2

/-- 激活读请求握手:aOK,并且 dat_ch_go = |cnt。 -/
@[reducible] def Req.aHs (q : Req) (aOK : Bool) : Prop := aOK = true ∧ q.ahead ≠ 0

/-- 这次握手读的是一套的最后一行(rd_wt_last_comb)。 -/
@[reducible] def Req.wLast (c : PairCfg) (q : Req) (wOK : Bool) : Prop := q.wHs wOK ∧ q.r + 1 = c.R q.S

/-- 这次握手读的是一个 tap 的最后一个像素(rd_stripe_pix_loop_end_comb)。 -/
@[reducible] def Req.aLast (c : PairCfg) (q : Req) (aOK : Bool) : Prop := q.aHs aOK ∧ q.p + 1 = c.N q.T

def Req.step (c : PairCfg) (q : Req) (wOK aOK : Bool) : Req :=
  { S := if q.wLast c wOK then q.S + 1 else q.S,
    r := if q.wLast c wOK then 0 else if q.wHs wOK then q.r + 1 else q.r,
    T := if q.aLast c aOK then q.T + 1 else q.T,
    p := if q.aLast c aOK then 0 else if q.aHs aOK then q.p + 1 else q.p,
    ahead :=
      if q.wLast c wOK ∧ ¬ q.aLast c aOK then (q.ahead + 1) % 4
      else if ¬ q.wLast c wOK ∧ q.aLast c aOK then (q.ahead + 3) % 4
      else q.ahead }

/-- 一拍权重事件:vld、第几套、第几行。 -/
structure WEv where
  vld : Bool
  set : Nat
  row : Nat

/-- 一拍激活事件:vld、第几个 tap、是不是这个 tap 的第一个像素。 -/
structure AEv where
  vld : Bool
  tap : Nat
  first : Bool

def Req.wEv (q : Req) (wOK : Bool) : WEv := ⟨decide (q.wHs wOK), q.S, q.r⟩
def Req.aEv (q : Req) (aOK : Bool) : AEv := ⟨decide (q.aHs aOK), q.T, decide (q.p = 0)⟩

def reqInit : Req := ⟨0, 0, 0, 0, 0⟩

/-- 请求侧从复位起跑 n 拍;inp n = (wOK, aOK)。 -/
def reqRun (c : PairCfg) (inp : Nat → Bool × Bool) : Nat → Req
  | 0 => reqInit
  | n + 1 => (reqRun c inp n).step c (inp n).1 (inp n).2

/-- 第 n 拍发出的权重 / 激活请求。 -/
def wAt (c : PairCfg) (inp : Nat → Bool × Bool) (n : Nat) : WEv := (reqRun c inp n).wEv (inp n).1
def aAt (c : PairCfg) (inp : Nat → Bool × Bool) (n : Nat) : AEv := (reqRun c inp n).aEv (inp n).2

/-! ## MAC 侧:两级权重寄存器 -/

structure Mac where
  cnt  : Nat               -- wt_load_cnt(2 位,按模 4 加减)
  reg1 : Nat → Option Nat  -- wt_reg1[i] 里是第几套的行(none = 复位后还没写过)
  reg2 : Nat → Option Nat  -- wt_reg2 的第 i 行是第几套的
  bad  : Bool              -- 出现过「激活到了,生效级里不是它那一套」

/-- 新一套权重的第一行到了(wt_vld & wt_cnt == 0)。 -/
@[reducible] def WEv.isNew (w : WEv) : Prop := w.vld = true ∧ w.row = 0

/-- 一个 tap 的第一个像素到了(stripe_pix_loop_start)。 -/
@[reducible] def AEv.isStart (a : AEv) : Prop := a.vld = true ∧ a.first = true

/-- wt_load_reg2。 -/
@[reducible] def Mac.copy (m : Mac) (w : WEv) (a : AEv) : Prop := m.cnt = 1 ∧ (w.isNew ∨ a.isStart)

/-- 这个沿之后的 wt_reg2。 -/
def Mac.reg2' (m : Mac) (w : WEv) (a : AEv) : Nat → Option Nat := if m.copy w a then m.reg1 else m.reg2

def Mac.step (c : PairCfg) (m : Mac) (w : WEv) (a : AEv) : Mac :=
  { cnt :=
      if w.isNew ∧ ¬ a.isStart then (m.cnt + 1) % 4
      else if ¬ w.isNew ∧ a.isStart then (m.cnt + 3) % 4
      else m.cnt,
    reg1 := fun i => if w.vld = true ∧ i = w.row then some w.set else m.reg1 i,
    reg2 := m.reg2' w a,
    bad := m.bad || (a.vld && !decide (∀ i, i < c.R a.tap → m.reg2' w a i = some a.tap)) }

def macInit : Mac := ⟨0, fun _ => none, fun _ => none, false⟩

/-- MAC 从复位起,按到达的事件流跑 n 拍。 -/
def macRun (c : PairCfg) (w : Nat → WEv) (a : Nat → AEv) : Nat → Mac
  | 0 => macInit
  | n + 1 => (macRun c w a n).step c (w n) (a n)

/-! ## 延迟线和整个系统 -/

/-- 延迟 L 拍(复位后头 L 拍出来的是「没有事件」)。 -/
def delayW (L : Nat) (w : Nat → WEv) (t : Nat) : WEv := if t < L then ⟨false, 0, 0⟩ else w (t - L)
def delayA (L : Nat) (a : Nat → AEv) (t : Nat) : AEv := if t < L then ⟨false, 0, false⟩ else a (t - L)

/-- 整个系统第 n 拍时 MAC 的状态:权重读延迟 Lw 拍、激活读延迟 Ld 拍。 -/
def pairSys (c : PairCfg) (Lw Ld : Nat) (inp : Nat → Bool × Bool) (n : Nat) : Mac :=
  macRun c (delayW Lw (wAt c inp)) (delayA Ld (aAt c inp)) n

/-! ## 延迟相等时:等价于没有延迟 -/

theorem Mac.step_idle (c : PairCfg) (m : Mac) : m.step c ⟨false, 0, 0⟩ ⟨false, 0, false⟩ = m := by
  cases m
  simp [Mac.step, Mac.reg2', Mac.copy, WEv.isNew, AEv.isStart]

theorem macRun_delay_init (c : PairCfg) (L : Nat) (w : Nat → WEv) (a : Nat → AEv) :
    ∀ k, k ≤ L → macRun c (delayW L w) (delayA L a) k = macInit := by
  intro k
  induction k with
  | zero => intro _; rfl
  | succ k ih =>
    intro hk
    have hlt : k < L := by omega
    simp only [macRun, ih (by omega), delayW, delayA, hlt, ↓reduceIte]
    exact Mac.step_idle c macInit

/-- 两条延迟线一样长:MAC 在第 n + L 拍的状态 = 没有延迟时第 n 拍的状态。 -/
theorem macRun_delay (c : PairCfg) (L : Nat) (w : Nat → WEv) (a : Nat → AEv) (n : Nat) :
    macRun c (delayW L w) (delayA L a) (n + L) = macRun c w a n := by
  induction n with
  | zero => rw [Nat.zero_add]; exact macRun_delay_init c L w a L (Nat.le_refl _)
  | succ n ih =>
    have e : n + 1 + L = (n + L) + 1 := by omega
    have hnl : ¬ (n + L < L) := by omega
    rw [e]
    simp only [macRun, ih, delayW, delayA, hnl, ↓reduceIte, Nat.add_sub_cancel]

/-! ## 没有延迟时的不变式 -/

/-- 请求侧位置和 MAC 状态之间的关系。 -/
structure PairInv (c : PairCfg) (q : Req) (m : Mac) : Prop where
  ahead : q.ahead + q.T = q.S
  hi    : q.S ≤ q.T + 2
  full  : q.S = q.T + 2 → q.r = 0
  act   : 0 < q.p → q.T < q.S
  rlt   : q.r < c.R q.S
  plt   : q.p < c.N q.T
  cnt   : m.cnt + q.T + (if 0 < q.p then 1 else 0) = q.S + (if 0 < q.r then 1 else 0)
  r1new : ∀ i, i < q.r → m.reg1 i = some q.S
  r1old : ∀ i, 0 < q.S → q.r ≤ i → i < c.R (q.S - 1) → m.reg1 i = some (q.S - 1)
  r2    : (0 < q.p ∨ q.T + 2 ≤ q.S + (if 0 < q.r then 1 else 0)) →
            ∀ i, i < c.R q.T → m.reg2 i = some q.T
  ok    : m.bad = false

theorem PairInv.step {c : PairCfg} {q : Req} {m : Mac} (hR : ∀ j, 0 < c.R j) (hN : ∀ j, 0 < c.N j)
    (h : PairInv c q m) (wOK aOK : Bool) :
    PairInv c (q.step c wOK aOK) (m.step c (q.wEv wOK) (q.aEv aOK)) := by
  obtain ⟨hahead, hhi, hfull, hact, hrlt, hplt, hcnt, hr1n, hr1o, hr2, hok⟩ := h
  have hRS := hR q.S
  have hRS1 := hR (q.S + 1)
  have hNT := hN q.T
  have hNT1 := hN (q.T + 1)
  constructor <;>
    simp only [Req.step, Mac.step, Mac.reg2', Mac.copy, Req.wEv, Req.aEv, Req.wLast, Req.aLast,
      Req.wHs, Req.aHs, WEv.isNew, AEv.isStart] <;>
    grind

theorem PairInv.init (c : PairCfg) (hR : ∀ j, 0 < c.R j) (hN : ∀ j, 0 < c.N j) :
    PairInv c reqInit macInit := by
  have := hR 0
  have := hN 0
  constructor <;> simp [reqInit, macInit] <;> omega

/-- 没有延迟的系统:不变式一直成立。 -/
theorem pairInv_run (c : PairCfg) (hR : ∀ j, 0 < c.R j) (hN : ∀ j, 0 < c.N j)
    (inp : Nat → Bool × Bool) (n : Nat) :
    PairInv c (reqRun c inp n) (macRun c (wAt c inp) (aAt c inp) n) := by
  induction n with
  | zero => exact PairInv.init c hR hN
  | succ n ih => exact ih.step hR hN (inp n).1 (inp n).2

/-! ## 结论 -/

/-- 1. 两条读通路延迟相等(都是 L 拍)时,永远不会配错:
    每一拍激活到达的那个沿之后,生效级 wt_reg2 里这一套的每一行都属于这拍激活的 tap。
    对任意握手次序 inp、任意的每套行数 R(≥1)和每个 tap 像素数 N(≥1)成立。 -/
theorem pairing_correct (c : PairCfg) (hR : ∀ j, 0 < c.R j) (hN : ∀ j, 0 < c.N j)
    (L : Nat) (inp : Nat → Bool × Bool) (n : Nat) :
    (pairSys c L L inp n).bad = false := by
  by_cases h : n ≤ L
  · simp [pairSys, macRun_delay_init c L _ _ n h, macInit]
  · have e : n = (n - L) + L := by omega
    rw [e, pairSys, macRun_delay]
    exact (pairInv_run c hR hN inp (n - L)).ok

/-- 闸门计数器 wt_group_ahead_cnt 不超过 2:2 位够用,不会回绕。 -/
theorem ahead_le_two (c : PairCfg) (hR : ∀ j, 0 < c.R j) (hN : ∀ j, 0 < c.N j)
    (inp : Nat → Bool × Bool) (n : Nat) : (reqRun c inp n).ahead ≤ 2 := by
  have h := pairInv_run c hR hN inp n
  have h1 := h.ahead
  have h2 := h.hi
  omega

/-- MAC 侧的 wt_load_cnt 不超过 2:2 位够用,不会回绕。 -/
theorem wt_load_cnt_le_two (c : PairCfg) (hR : ∀ j, 0 < c.R j) (hN : ∀ j, 0 < c.N j)
    (L : Nat) (inp : Nat → Bool × Bool) (n : Nat) : (pairSys c L L inp n).cnt ≤ 2 := by
  by_cases h : n ≤ L
  · simp [pairSys, macRun_delay_init c L _ _ n h, macInit]
  · have e : n = (n - L) + L := by omega
    rw [e, pairSys, macRun_delay]
    have hI := pairInv_run c hR hN inp (n - L)
    have h1 := hI.cnt
    have h2 := hI.hi
    have h3 := hI.full
    have h4 := hI.act
    grind

/-! ## 延迟不相等就会配错 -/

/-- 每套 2 行、每个 tap 2 个像素。 -/
def cfg22 : PairCfg := ⟨fun _ => 2, fun _ => 2⟩

/-- 两个 FSM 都一直想取(DMA 早就搬完、信用充足)。 -/
def eager : Nat → Bool × Bool := fun _ => (true, true)

/-- 2a. 权重读比激活读慢 1 拍(5 对 4):第 0 个 tap 的第一个像素到达时,第 0 套的最后一行还没进暂存级,
    拷进生效级的是半套。 -/
theorem pairing_needs_equal_latency_wt_late : (pairSys cfg22 5 4 eager 7).bad = true := by decide

/-- 2b. 权重读比激活读快 1 拍(4 对 5):第 2 套的第一行到达时把第 1 套拷进了生效级,
    而第 0 个 tap 的最后一个像素这一拍才到。 -/
theorem pairing_needs_equal_latency_wt_early : (pairSys cfg22 4 5 eager 9).bad = true := by decide

/-- 对照:同样的握手序列,延迟相等(4 对 4)时前 40 拍都没有配错(这只是上面定理的一个实例)。 -/
example : (pairSys cfg22 4 4 eager 40).bad = false :=
  pairing_correct cfg22 (fun _ => by simp [cfg22]) (fun _ => by simp [cfg22]) 4 eager 40

end Aivado
