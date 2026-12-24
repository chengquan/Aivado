/-
  加速器顶层的汇流模块 common/axi/axi_xbar_Nto1.v(第二十轮):N 个算子的 AXI 主口并成一路。
  平铺顶层的 u_data_xbar(所有交付的 bit)和融合壳的 u_op_xbar(只用读)都是它。

  写:固定优先级选一个「AW 和 W 同时有效」的口,AW 握手后锁定到 WLAST;每次 AW 握手把来源口号压进 16 深的队列,B 按队头送回。
  读:每拍按固定优先级选一个有 AR 的口(不锁定);每次 AR 握手压队列,R 按队头送回,RLAST 握手弹出。

  这里的模型只留控制:哪一个口、握没握手、队列里是谁。数据、地址、ID 的低位不在模型里。
-/
namespace Aivado

/-! ## 写通道 -/

/-- 写侧的状态。q = 已发 AW、B 还没回的各笔的来源口号(队头最老);lostAw = 上游以为握了手、下游其实没收到的 AW 的个数;
    awSrc / bDst = 到现在为止下游 AW 握手的来源口号、B 送给了哪些口(都按时间顺序),用来说「B 送对了口」。 -/
structure XwSt where
  busy : Bool
  cur  : Nat
  q    : List Nat
  lostAw : Nat
  awSrc : List Nat
  bDst  : List Nat
  deriving DecidableEq, Repr

/-- 固定优先级:编号最小的「AW 和 W 同时有效」的口(cand k = 口 k 是候选)。n = 口数。 -/
def xwGrant (n : Nat) (cand : Nat → Bool) : Option Nat := (List.range n).find? cand

/-- 下游 AW 握手:空闲、有候选、队列未满、下游 AWREADY。 -/
def xwMAw (n depth : Nat) (s : XwSt) (cand : Nat → Bool) (awr : Bool) : Bool :=
  (!s.busy) && (xwGrant n cand).isSome && (!decide (s.q.length = depth)) && awr

/-- 上游(被选中的口)看到的 AW 握手。RTL 里是「空闲 & 有候选 & 下游 AWREADY」—— 没有「队列未满」(fixed = false);
    候选改法加上它(fixed = true)。 -/
def xwSAw (fixed : Bool) (n depth : Nat) (s : XwSt) (cand : Nat → Bool) (awr : Bool) : Bool :=
  (!s.busy) && (xwGrant n cand).isSome && awr && (!fixed || !decide (s.q.length = depth))

/-- B 握手:下游 BVALID,而且队头记的那个口 BREADY。 -/
def xwBHs (s : XwSt) (br : Nat → Bool) (bv : Bool) : Bool :=
  bv && (match s.q with | h :: _ => br h | [] => false)

/-- 一拍。cand k:口 k 的 AWVALID ∧ WVALID;wv k / wl k:口 k 的 WVALID / WLAST;awr / wr / bv:下游的 AWREADY / WREADY / BVALID;
    br k:口 k 的 BREADY。 -/
def xwStep (fixed : Bool) (n depth : Nat) (s : XwSt)
    (cand wv wl br : Nat → Bool) (awr wr bv : Bool) : XwSt :=
  let g := (xwGrant n cand).getD 0
  let mAw := xwMAw n depth s cand awr
  let sAw := xwSAw fixed n depth s cand awr
  let wLast := s.busy && wv s.cur && wr && wl s.cur      -- W 只在锁定期间从锁定口转发
  let bHs := xwBHs s br bv
  { busy := if mAw then true else if wLast then false else s.busy
    cur  := if mAw then g else s.cur
    q    := (if bHs then s.q.tail else s.q) ++ (if mAw then [g] else [])
    lostAw := s.lostAw + (if sAw && !mAw then 1 else 0)
    awSrc := s.awSrc ++ (if mAw then [g] else [])
    bDst  := s.bDst ++ (if bHs then [s.q.headD 0] else []) }

def xwInit : XwSt := ⟨false, 0, [], 0, [], []⟩

def xwRun (fixed : Bool) (n depth : Nat) (s : XwSt) :
    List ((Nat → Bool) × (Nat → Bool) × (Nat → Bool) × (Nat → Bool) × Bool × Bool × Bool) → XwSt
  | [] => s
  | (cand, wv, wl, br, awr, wr, bv) :: rest => xwRun fixed n depth (xwStep fixed n depth s cand wv wl br awr wr bv) rest

/-- 不变式:到现在为止 AW 的来源序列 = 已经送出去的 B 的去向 ++ 队列里还没回的;队列不超过深度。 -/
def XwInv (depth : Nat) (s : XwSt) : Prop := s.awSrc = s.bDst ++ s.q ∧ s.q.length ≤ depth

theorem xw_inv_step (fixed : Bool) (n depth : Nat) (s : XwSt) (cand wv wl br : Nat → Bool) (awr wr bv : Bool)
    (h : XwInv depth s) : XwInv depth (xwStep fixed n depth s cand wv wl br awr wr bv) := by
  obtain ⟨h1, h2⟩ := h
  have hq_of_b : xwBHs s br bv = true → ∃ hd tl, s.q = hd :: tl := by
    intro hb
    unfold xwBHs at hb
    cases hq : s.q with
    | nil => simp [hq] at hb
    | cons hd tl => exact ⟨hd, tl, rfl⟩
  have hnf : xwMAw n depth s cand awr = true → s.q.length ≠ depth := by
    intro hm he
    simp [xwMAw, he] at hm
  cases hm : xwMAw n depth s cand awr <;> cases hb : xwBHs s br bv
  · simp [xwStep, XwInv, hm, hb]
    exact ⟨h1, h2⟩
  · obtain ⟨hd, tl, hq⟩ := hq_of_b hb
    rw [hq] at h1 h2
    simp only [List.length_cons] at h2
    simp [xwStep, XwInv, hm, hb, hq, h1]
    omega
  · have := hnf hm
    simp [xwStep, XwInv, hm, hb, h1]
    omega
  · obtain ⟨hd, tl, hq⟩ := hq_of_b hb
    have := hnf hm
    rw [hq] at h1 h2 this
    simp only [List.length_cons] at h2 this
    simp [xwStep, XwInv, hm, hb, hq, h1]
    omega

theorem xw_inv_run (fixed : Bool) (n depth : Nat)
    (inp : List ((Nat → Bool) × (Nat → Bool) × (Nat → Bool) × (Nat → Bool) × Bool × Bool × Bool)) :
    ∀ s, XwInv depth s → XwInv depth (xwRun fixed n depth s inp) := by
  induction inp with
  | nil => intro s h; exact h
  | cons x rest ih =>
    intro s h
    obtain ⟨cand, wv, wl, br, awr, wr, bv⟩ := x
    exact ih _ (xw_inv_step fixed n depth s cand wv wl br awr wr bv h)

/-- ★B 送对了口:只要下游按 AW 握手的先后回 B(这是模块的前提),第 i 个 B 就送给发第 i 个 AW 的那个口 ——
    到任何时刻,「B 的去向」是「AW 的来源」的前缀;队列永远不超过深度(不会把还没回的记录冲掉)。 -/
theorem xw_b_route (fixed : Bool) (n depth : Nat)
    (inp : List ((Nat → Bool) × (Nat → Bool) × (Nat → Bool) × (Nat → Bool) × Bool × Bool × Bool)) :
    let s := xwRun fixed n depth xwInit inp
    s.awSrc = s.bDst ++ s.q ∧ s.q.length ≤ depth :=
  xw_inv_run fixed n depth inp xwInit ⟨rfl, Nat.zero_le _⟩

/-- 候选改法下,上游看到的 AW 握手与下游的 AW 握手是同一件事:不会有 AW 被吃掉。 -/
theorem xw_fixed_no_lost (n depth : Nat) (s : XwSt) (cand : Nat → Bool) (awr : Bool) :
    xwSAw true n depth s cand awr = xwMAw n depth s cand awr := by
  unfold xwSAw xwMAw
  cases s.busy <;> cases (xwGrant n cand).isSome <;> cases awr <;> cases decide (s.q.length = depth) <;> rfl

/-- 现在的 RTL:两者只在「队列满」时不同 —— 那时上游以为握了手,下游没有。 -/
theorem xw_rtl_lost_iff (n depth : Nat) (s : XwSt) (cand : Nat → Bool) (awr : Bool) :
    (xwSAw false n depth s cand awr = true ∧ xwMAw n depth s cand awr = false) ↔
    (s.busy = false ∧ (xwGrant n cand).isSome = true ∧ awr = true ∧ s.q.length = depth) := by
  unfold xwSAw xwMAw
  cases s.busy <;> cases (xwGrant n cand).isSome <;> cases awr <;> by_cases hd : s.q.length = depth <;> simp [hd]

/-- 进入锁定的那一拍,下游正好握了一个 AW,锁定的口就是被选中的那个;W 只在锁定期间从锁定口转发 ——
    所以上游某个口的 W 被收下时,它的 AW 一定已经在下游握过手(公共访存接口那一轮的前提 (D) 由这个模块提供)。 -/
theorem xw_lock_enter (fixed : Bool) (n depth : Nat) (s : XwSt) (cand wv wl br : Nat → Bool) (awr wr bv : Bool)
    (hb : s.busy = false) (h : (xwStep fixed n depth s cand wv wl br awr wr bv).busy = true) :
    xwMAw n depth s cand awr = true ∧
    (xwStep fixed n depth s cand wv wl br awr wr bv).cur = (xwGrant n cand).getD 0 := by
  cases hm : xwMAw n depth s cand awr
  · simp [xwStep, hm, hb] at h
  · simp [xwStep, hm]

/-- 一笔单拍的写(口 0):先 AW 握手,再 W 的最后一拍握手;B 一直不回。 -/
def xwAwBeat : (Nat → Bool) × (Nat → Bool) × (Nat → Bool) × (Nat → Bool) × Bool × Bool × Bool :=
  (fun k => k == 0, fun _ => true, fun _ => true, fun _ => false, true, false, false)
def xwWBeat : (Nat → Bool) × (Nat → Bool) × (Nat → Bool) × (Nat → Bool) × Bool × Bool × Bool :=
  (fun _ => false, fun _ => true, fun _ => true, fun _ => false, false, true, false)
def xwSixteen : List ((Nat → Bool) × (Nat → Bool) × (Nat → Bool) × (Nat → Bool) × Bool × Bool × Bool) :=
  (List.replicate 16 [xwAwBeat, xwWBeat]).flatten

/-- ★现在的 RTL 走得到「吃掉一个 AW」:16 笔写的 W 都发完了而 B 一个都没回(队列 16 项,满;写通道空闲),
    第 17 笔的 AW 和 W 都有效、下游 AWREADY = 1 —— 上游那个口看到 AWREADY 以为握了手,下游的 AWVALID 却是 0。
    那一笔的 W 之后再也没有人收(没有进入锁定)。 -/
theorem xw_lost_reachable :
    let s := xwRun false 2 16 xwInit xwSixteen
    s.busy = false ∧ s.q.length = 16 ∧ s.lostAw = 0 ∧
    (xwStep false 2 16 s xwAwBeat.1 xwAwBeat.2.1 xwAwBeat.2.2.1 xwAwBeat.2.2.2.1 true false false).lostAw = 1 ∧
    (xwStep false 2 16 s xwAwBeat.1 xwAwBeat.2.1 xwAwBeat.2.2.1 xwAwBeat.2.2.2.1 true false false).busy = false := by
  decide

/-- 同一条次序在候选改法下:第 17 笔的 AW 等着,没有被吃掉。 -/
theorem xw_fixed_same_trace :
    let s := xwRun true 2 16 xwInit xwSixteen
    (xwStep true 2 16 s xwAwBeat.1 xwAwBeat.2.1 xwAwBeat.2.2.1 xwAwBeat.2.2.2.1 true false false).lostAw = 0 := by
  decide

/-! ## 读通道

每拍按固定优先级选一个有 AR 的口,没有锁定;给上游的 ARREADY = 被选中 ∧ 下游 AR 握手(这里带着「队列未满」,和写侧不一样),
所以读侧没有「吃掉」的问题。R 按队头送回,RLAST 握手时弹出。 -/

structure XrSt where
  q : List Nat
  arSrc : List Nat
  rDst : List Nat       -- 每一笔读(在它的 RLAST 握手时记)送给了哪个口
  deriving DecidableEq, Repr

def xrMAr (n depth : Nat) (s : XrSt) (arv : Nat → Bool) (arr : Bool) : Bool :=
  (xwGrant n arv).isSome && (!decide (s.q.length = depth)) && arr

def xrRLast (s : XrSt) (rr : Nat → Bool) (rv rl : Bool) : Bool :=
  rv && rl && (match s.q with | h :: _ => rr h | [] => false)

def xrStep (n depth : Nat) (s : XrSt) (arv rr : Nat → Bool) (arr rv rl : Bool) : XrSt :=
  let g := (xwGrant n arv).getD 0
  let mAr := xrMAr n depth s arv arr
  let pop := xrRLast s rr rv rl
  { q := (if pop then s.q.tail else s.q) ++ (if mAr then [g] else [])
    arSrc := s.arSrc ++ (if mAr then [g] else [])
    rDst := s.rDst ++ (if pop then [s.q.headD 0] else []) }

def xrRun (n depth : Nat) (s : XrSt) : List ((Nat → Bool) × (Nat → Bool) × Bool × Bool × Bool) → XrSt
  | [] => s
  | (arv, rr, arr, rv, rl) :: rest => xrRun n depth (xrStep n depth s arv rr arr rv rl) rest

def XrInv (depth : Nat) (s : XrSt) : Prop := s.arSrc = s.rDst ++ s.q ∧ s.q.length ≤ depth

theorem xr_inv_step (n depth : Nat) (s : XrSt) (arv rr : Nat → Bool) (arr rv rl : Bool) (h : XrInv depth s) :
    XrInv depth (xrStep n depth s arv rr arr rv rl) := by
  obtain ⟨h1, h2⟩ := h
  have hq_of_p : xrRLast s rr rv rl = true → ∃ hd tl, s.q = hd :: tl := by
    intro hb
    unfold xrRLast at hb
    cases hq : s.q with
    | nil => simp [hq] at hb
    | cons hd tl => exact ⟨hd, tl, rfl⟩
  have hnf : xrMAr n depth s arv arr = true → s.q.length ≠ depth := by
    intro hm he
    simp [xrMAr, he] at hm
  cases hm : xrMAr n depth s arv arr <;> cases hb : xrRLast s rr rv rl
  · simp [xrStep, XrInv, hm, hb]
    exact ⟨h1, h2⟩
  · obtain ⟨hd, tl, hq⟩ := hq_of_p hb
    rw [hq] at h1 h2
    simp only [List.length_cons] at h2
    simp [xrStep, XrInv, hm, hb, hq, h1]
    omega
  · have := hnf hm
    simp [xrStep, XrInv, hm, hb, h1]
    omega
  · obtain ⟨hd, tl, hq⟩ := hq_of_p hb
    have := hnf hm
    rw [hq] at h1 h2 this
    simp only [List.length_cons] at h2 this
    simp [xrStep, XrInv, hm, hb, hq, h1]
    omega

/-- ★R 送对了口(前提同写侧:下游按 AR 握手的先后、一笔一笔地回 R):第 i 笔读的数据送给发第 i 个 AR 的口。 -/
theorem xr_r_route (n depth : Nat) (inp : List ((Nat → Bool) × (Nat → Bool) × Bool × Bool × Bool)) :
    let s := xrRun n depth ⟨[], [], []⟩ inp
    s.arSrc = s.rDst ++ s.q ∧ s.q.length ≤ depth := by
  have key : ∀ (l : List ((Nat → Bool) × (Nat → Bool) × Bool × Bool × Bool)) (s : XrSt),
      XrInv depth s → XrInv depth (xrRun n depth s l) := by
    intro l
    induction l with
    | nil => intro s h; exact h
    | cons x rest ih =>
      intro s h
      obtain ⟨arv, rr, arr, rv, rl⟩ := x
      exact ih _ (xr_inv_step n depth s arv rr arr rv rl h)
  exact key inp ⟨[], [], []⟩ ⟨rfl, Nat.zero_le _⟩

/-- 仲裁没有锁定:只有口 1 在请求时选的是口 1;下一拍口 0 也来了,选的就换成口 0 —— 如果上一拍下游没有 READY,
    AR(写侧握手前的 AW 也一样)的内容就在 VALID 期间换了,不满足 AXI「握手前保持」的要求。 -/
theorem xb_grant_not_stable :
    xwGrant 2 (fun k => k == 1) = some 1 ∧ xwGrant 2 (fun _ => true) = some 0 := by decide

/-- 固定优先级:口 0 只要在请求,选中的永远是口 0(别的口在这期间轮不到)。 -/
theorem xb_port0_wins (n : Nat) (req : Nat → Bool) (h0 : req 0 = true) : xwGrant (n + 1) req = some 0 := by
  unfold xwGrant
  rw [List.range_succ_eq_map]
  simp [List.find?, h0]

end Aivado
