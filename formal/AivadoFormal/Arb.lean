import AivadoFormal.Xbar
/-
  SoC 的宽位仲裁器 src/soc/axi_arb_wide.v(第二十二轮):CPU 一侧(inport0)和加速器(inport1)合到唯一的 DRAM 口。
  写:状态机 IDLE → RUN → RESP,锁定一个 owner,它的 AW、W、B 全程接到 DRAM 口,**B 握手之后**才回 IDLE —— 一次只有一笔写在途。
  读:单笔档(CNN 的 bit)一次一笔;多笔在途档(LLM 的 bit,ARB_MULTI_OUTSTANDING)加速器最多 R_MAXOUT 笔、CPU 一笔,排空之后才换 owner。

  这里证的是它给上游的保证,第二十、二十一轮那两处「潜在的问题」在交付的 SoC 里到不了靠的就是它:
  · 给上游 AWREADY 的时候没有任何写在途(连 B 都回来了)⇒ 汇流模块的写 ID 队列最多 1 项、池化访存接口里记长度的 FIFO 最多 1 项;
  · 上游的 W 只在它的 AW 握手之后才被收下(第十九轮的前提 (D));
  · 换 owner 的时候没有读在途 ⇒ 读数据不会送给另一侧。
-/
namespace Aivado

/-! ## 写通道 -/

inductive AwSt where
  | idle | run | resp
  deriving DecidableEq, Repr

structure ArbW where
  st     : AwSt
  owner  : Bool      -- false = CPU 一侧,true = 加速器
  last   : Bool      -- 上一次给了谁(两边都在请求时给另一个)
  awSent : Bool
  nAw    : Nat       -- DRAM 口上 AW 握手的次数(幽灵)
  nB     : Nat       -- DRAM 口上 B 握手的次数(幽灵)
  deriving DecidableEq, Repr

/-- 这一拍给 inport k 的 AWREADY:RUN、owner 是它、AW 还没发出去、DRAM 口 AWREADY。 -/
def arbAwReady (s : ArbW) (k : Bool) (oAwr : Bool) : Bool :=
  decide (s.st = .run) && (s.owner == k) && (!s.awSent) && oAwr

/-- 这一拍给 inport k 的 WREADY:RUN、owner 是它、AW 已经发出去、DRAM 口 WREADY。 -/
def arbWReady (s : ArbW) (k : Bool) (oWr : Bool) : Bool :=
  decide (s.st = .run) && (s.owner == k) && s.awSent && oWr

/-- 一拍。aw k / wv k / wl k / br k:inport k 的 AWVALID / WVALID / WLAST / BREADY;oAwr / oWr / oBv:DRAM 口的 AWREADY / WREADY / BVALID。 -/
def arbWStep (s : ArbW) (aw wv wl br : Bool → Bool) (oAwr oWr oBv : Bool) : ArbW :=
  let awHs := decide (s.st = .run) && (!s.awSent) && aw s.owner && oAwr
  let wLast := decide (s.st = .run) && s.awSent && wv s.owner && oWr && wl s.owner
  let bHs := decide (s.st = .resp) && oBv && br s.owner
  let pick := if aw false && aw true then !s.last else aw true
  match s.st with
  | .idle =>
    if aw false || aw true then { s with st := .run, owner := pick, last := pick, awSent := false }
    else { s with awSent := false }
  | .run =>
    { s with st := if wLast then .resp else .run, awSent := s.awSent || awHs, nAw := s.nAw + (if awHs then 1 else 0) }
  | .resp =>
    { s with st := if bHs then .idle else .resp, nB := s.nB + (if bHs then 1 else 0) }

def arbWInit : ArbW := ⟨.idle, false, false, false, 0, 0⟩

/-- 不变式:在途的写(AW 已握手、B 还没回)的笔数 = 「RUN 且 AW 已发」或「RESP」时是 1,否则是 0;RESP 时 AW 一定已发。 -/
def ArbWInv (s : ArbW) : Prop :=
  s.nAw = s.nB + (if (s.st = .run ∧ s.awSent = true) ∨ s.st = .resp then 1 else 0) ∧
  (s.st = .resp → s.awSent = true)

theorem arbw_inv_step (s : ArbW) (aw wv wl br : Bool → Bool) (oAwr oWr oBv : Bool) (h : ArbWInv s) :
    ArbWInv (arbWStep s aw wv wl br oAwr oWr oBv) := by
  obtain ⟨st, owner, last, awSent, nAw, nB⟩ := s
  obtain ⟨h1, h2⟩ := h
  simp only at h1 h2
  cases st with
  | idle =>
    cases hany : (aw false || aw true) <;> simp [arbWStep, ArbWInv, hany] at h1 ⊢ <;> omega
  | run =>
    cases awSent <;> cases haw : aw owner <;> cases oAwr <;> cases hwv : wv owner <;> cases oWr <;> cases hwl : wl owner <;>
      simp [arbWStep, ArbWInv, haw, hwv, hwl] at h1 ⊢ <;> omega
  | resp =>
    have hs := h2 rfl
    subst hs
    cases oBv <;> cases hbr : br owner <;> simp [arbWStep, ArbWInv, hbr] at h1 ⊢ <;> omega

def arbWRun (s : ArbW) : List ((Bool → Bool) × (Bool → Bool) × (Bool → Bool) × (Bool → Bool) × Bool × Bool × Bool) → ArbW
  | [] => s
  | (aw, wv, wl, br, a, w, b) :: rest => arbWRun (arbWStep s aw wv wl br a w b) rest

theorem arbw_inv_run (inp : List ((Bool → Bool) × (Bool → Bool) × (Bool → Bool) × (Bool → Bool) × Bool × Bool × Bool)) :
    ∀ s, ArbWInv s → ArbWInv (arbWRun s inp) := by
  induction inp with
  | nil => intro s h; exact h
  | cons x rest ih =>
    intro s h
    obtain ⟨aw, wv, wl, br, a, w, b⟩ := x
    exact ih _ (arbw_inv_step s aw wv wl br a w b h)

/-- ★一次只有一笔写在途:任何时刻 DRAM 口上「AW 握手数 − B 握手数」是 0 或 1。 -/
theorem arbw_one_outstanding (inp : List ((Bool → Bool) × (Bool → Bool) × (Bool → Bool) × (Bool → Bool) × Bool × Bool × Bool)) :
    let s := arbWRun arbWInit inp
    s.nAw = s.nB ∨ s.nAw = s.nB + 1 := by
  have h := (arbw_inv_run inp arbWInit ⟨by simp [arbWInit], by simp [arbWInit]⟩).1
  by_cases c : ((arbWRun arbWInit inp).st = .run ∧ (arbWRun arbWInit inp).awSent = true) ∨ (arbWRun arbWInit inp).st = .resp
  · right; simpa [c] using h
  · left; simpa [c] using h

/-- ★给上游 AWREADY 的那一拍,没有任何写在途(上一笔的 B 已经回来了)。 -/
theorem arbw_awready_idle (s : ArbW) (k oAwr : Bool) (h : ArbWInv s) (hr : arbAwReady s k oAwr = true) : s.nAw = s.nB := by
  obtain ⟨h1, _⟩ := h
  simp only [arbAwReady, Bool.and_eq_true, decide_eq_true_eq, Bool.not_eq_true'] at hr
  obtain ⟨⟨⟨hst, _⟩, hns⟩, _⟩ := hr
  simpa [hst, hns] using h1

/-- 上游的 W 只在它的 AW 握手之后才被收下:给 WREADY 的那一拍正好有一笔写在途(第十九轮的前提 (D))。 -/
theorem arbw_wready_after_aw (s : ArbW) (k oWr : Bool) (h : ArbWInv s) (hr : arbWReady s k oWr = true) : s.nAw = s.nB + 1 := by
  obtain ⟨h1, _⟩ := h
  simp only [arbWReady, Bool.and_eq_true, decide_eq_true_eq] at hr
  obtain ⟨⟨⟨hst, _⟩, hs⟩, _⟩ := hr
  simpa [hst, hs] using h1

/-- 两边都在请求时轮流:给的是上一次没拿到的那一个。 -/
theorem arbw_round_robin (s : ArbW) (aw wv wl br : Bool → Bool) (oAwr oWr oBv : Bool)
    (hi : s.st = .idle) (h0 : aw false = true) (h1 : aw true = true) :
    (arbWStep s aw wv wl br oAwr oWr oBv).owner = !s.last ∧ (arbWStep s aw wv wl br oAwr oWr oBv).st = .run := by
  obtain ⟨st, owner, last, awSent, nAw, nB⟩ := s
  simp only at hi
  subst hi
  simp [arbWStep, h0, h1]

/-! ## 接在这个仲裁器后面的汇流模块和访存接口

汇流模块的写 ID 队列 q = 它那一侧 AW 已握手、B 还没回的各笔;仲裁器给它 AWREADY 时没有写在途,所以那时 q 是空的。 -/

/-- ★下游只在「没有写在途」时给 AWREADY(仲裁器就是这样,arbw_awready_idle)⇒ 汇流模块的写 ID 队列最多 1 项,
    现在的 RTL(给上游的 AWREADY 不看队列满)也不会吃掉 AW。第二十轮那一处在这样的下游前面到不了。 -/
theorem xw_single_outstanding_safe (n depth : Nat) (hd : 2 ≤ depth) (s : XwSt)
    (cand wv wl br : Nat → Bool) (awr wr bv : Bool)
    (harb : awr = true → s.q = []) (hq : s.q.length ≤ 1) :
    (xwStep false n depth s cand wv wl br awr wr bv).lostAw = s.lostAw ∧
    (xwStep false n depth s cand wv wl br awr wr bv).q.length ≤ 1 := by
  constructor
  · have hno : ¬ (xwSAw false n depth s cand awr = true ∧ xwMAw n depth s cand awr = false) := by
      intro hc
      have h4 := (xw_rtl_lost_iff n depth s cand awr).mp hc
      omega
    cases h1 : xwSAw false n depth s cand awr with
    | false => simp [xwStep, h1]
    | true =>
      cases h2 : xwMAw n depth s cand awr with
      | true => simp [xwStep, h1, h2]
      | false => exact absurd ⟨h1, h2⟩ hno
  · cases awr with
    | false =>
      have hm : xwMAw n depth s cand false = false := by simp [xwMAw]
      cases hb : xwBHs s br bv <;> simp [xwStep, hm, hb]
      · exact hq
      · omega
    | true =>
      have hq0 := harb rfl
      have hb : xwBHs s br bv = false := by simp [xwBHs, hq0]
      cases hm : xwMAw n depth s cand true <;> simp [xwStep, hm, hb, hq0]

/-! ## 读通道

`maxout k` = owner 是 k 时最多几笔读在途:多笔在途档(LLM 的 bit)加速器是 R_MAXOUT(2)、CPU 是 1;单笔档(CNN 的 bit)相当于两边都是 1。
排空(没有读在途)而且 owner 没有新的 AR 时才回 IDLE 重新仲裁。读数据直接送给当前的 owner。 -/

structure ArbR where
  run   : Bool          -- R_RUN
  owner : Bool
  last  : Bool
  outst : Nat           -- r_outst(硬件里的计数器;IDLE → RUN 时被清 0)
  nOut  : Nat           -- 幽灵:真正在途的读的笔数(AR 握手数 − RLAST 握手数,从不清)
  deriving DecidableEq, Repr

def arbRArFire (maxout : Bool → Nat) (s : ArbR) (arv : Bool → Bool) (oArr : Bool) : Bool :=
  s.run && decide (s.outst < maxout s.owner) && arv s.owner && oArr
/-- 读数据握手:RUN、计数器不是 0、DRAM 口 RVALID、owner 的 RREADY。数据送给当前的 owner。 -/
def arbRHs (s : ArbR) (rr : Bool → Bool) (oRv : Bool) : Bool :=
  s.run && decide (s.outst ≠ 0) && oRv && rr s.owner

def arbRStep (maxout : Bool → Nat) (s : ArbR) (arv rr : Bool → Bool) (oArr oRv oRl : Bool) : ArbR :=
  let arFire := arbRArFire maxout s arv oArr
  let rDone := arbRHs s rr oRv && oRl
  let d := (if arFire then 1 else 0)
  let e := (if rDone then 1 else 0)
  match s.run with
  | false =>
    if arv false || arv true then
      { s with run := true, owner := (if arv false && arv true then !s.last else arv true),
               last := (if arv false && arv true then !s.last else arv true), outst := 0 }
    else s
  | true =>
    { s with run := !(decide (s.outst + d - e = 0) && !arv s.owner), outst := s.outst + d - e, nOut := s.nOut + d - e }

/-- 不变式:计数器 = 真正在途的笔数;IDLE 时没有读在途;在途的不超过这个 owner 的上限。 -/
def ArbRInv (maxout : Bool → Nat) (s : ArbR) : Prop :=
  s.nOut = s.outst ∧ (s.run = false → s.nOut = 0) ∧ (s.run = true → s.outst ≤ maxout s.owner)

theorem arbr_inv_step (maxout : Bool → Nat) (s : ArbR) (arv rr : Bool → Bool) (oArr oRv oRl : Bool)
    (h : ArbRInv maxout s) : ArbRInv maxout (arbRStep maxout s arv rr oArr oRv oRl) := by
  obtain ⟨run, owner, last, outst, nOut⟩ := s
  obtain ⟨h1, h2, h3⟩ := h
  simp only at h1 h2 h3
  cases run with
  | false =>
    have h0 := h2 rfl
    subst h0
    cases hany : (arv false || arv true) <;> simp [arbRStep, ArbRInv, hany] <;> omega
  | true =>
    have hle := h3 rfl
    subst h1
    cases nOut with
    | zero =>
      by_cases hlt : 0 < maxout owner <;>
        cases harv : arv owner <;> cases oArr <;> cases oRv <;> cases hrr : rr owner <;> cases oRl <;>
        simp [arbRStep, ArbRInv, arbRArFire, arbRHs, hlt, harv, hrr] <;> omega
    | succ m =>
      by_cases hlt : m + 1 < maxout owner <;>
        cases harv : arv owner <;> cases oArr <;> cases oRv <;> cases hrr : rr owner <;> cases oRl <;>
        simp [arbRStep, ArbRInv, arbRArFire, arbRHs, hlt, harv, hrr] <;> omega

/-- owner 只在 IDLE 那一拍才会换。 -/
theorem arbr_owner_stable (maxout : Bool → Nat) (s : ArbR) (arv rr : Bool → Bool) (oArr oRv oRl : Bool)
    (hrun : s.run = true) : (arbRStep maxout s arv rr oArr oRv oRl).owner = s.owner := by
  obtain ⟨run, owner, last, outst, nOut⟩ := s
  simp only at hrun
  subst hrun
  simp [arbRStep]

/-- ★换 owner 的时候没有读在途 —— 所以每一拍读数据都属于当前 owner 发的读,不会送给另一侧。 -/
theorem arbr_switch_drained (maxout : Bool → Nat) (s : ArbR) (arv rr : Bool → Bool) (oArr oRv oRl : Bool)
    (h : ArbRInv maxout s) (hsw : (arbRStep maxout s arv rr oArr oRv oRl).owner ≠ s.owner) : s.nOut = 0 := by
  cases hrun : s.run with
  | false => exact h.2.1 hrun
  | true => exact absurd (arbr_owner_stable maxout s arv rr oArr oRv oRl hrun) hsw

/-- 收一拍读数据时一定有读在途(计数器不是 0 才给 RREADY)。 -/
theorem arbr_r_needs_outstanding (maxout : Bool → Nat) (s : ArbR) (rr : Bool → Bool) (oRv : Bool)
    (h : ArbRInv maxout s) (hr : arbRHs s rr oRv = true) : 0 < s.nOut := by
  simp only [arbRHs, Bool.and_eq_true, decide_eq_true_eq] at hr
  have := h.1
  omega

end Aivado
