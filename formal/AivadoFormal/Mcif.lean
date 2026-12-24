/-
  公共的访存接口 common/mcif(第十九轮):写侧 mcif_wr_1w 的三个 FIFO 怎么配平、读侧的 4 路轮转仲裁。

  写侧(mcif_wr_1w.v):使用方在一个口上分时送「命令包」和「数据包」。命令进命令 FIFO(深 4)、数据进数据 FIFO(深 4);
  AW 握手时把这一笔的长度压进 wlen FIFO(深 8),W 通道靠它知道当前突发多长,最后一拍 W 握手时弹出。
  RTL 的头注里有两条没有核实过的 ⚠:
    ① 命令 FIFO 的弹出只看 AWREADY,而 AWVALID 还要求 wlen FIFO 未满 —— wlen FIFO 满的那一拍命令会被弹掉而 AW 没有握手(丢一笔写);
    ② wlen FIFO 是不带保护的 common_misc_fifo_dff,空的时候弹指针照走。
  这里证明:只要 (U) 使用方「发一条命令、发完它的全部数据、再发下一条命令」,(D) 下游不在某一笔 AW 握手之前收它的 W,
  wlen FIFO 里最多 5 项(< 8),① 走不到;② 也走不到(弹的时候一定非空,或者同拍正在压)。5 是紧的。
  去掉 (U)(命令可以连着发)时 ① 走得到 —— 给了一条具体的次序。
  再用一个带长度的模型证明:同样两条前提下,硬件数出来的 WLAST 永远落在每一笔的最后一拍(每笔正好 AWLEN + 1 拍);去掉 (D) 时会错。
  读侧:每个口的 credit 计数器守恒;4 路轮转仲裁独热、握手前不动、公平。
-/
namespace Aivado

/-! ## 写侧:计数层面的模型 -/

/-- 使用方这一拍想做的事。 -/
inductive MwUser where
  | idle
  | cmd                 -- 一条命令包
  | dat (last : Bool)   -- 一拍数据;last = 这一笔的最后一拍
  deriving DecidableEq, Repr

structure MwSt where
  mid  : Bool        -- 使用方在一笔突发中间(命令发了,最后一拍数据还没发)
  cq   : Nat         -- 命令 FIFO 里的项数(深 4)
  dq   : List Bool   -- 数据 FIFO:每一拍是不是它那一笔的最后一拍(深 4)
  wq   : Nat         -- wlen FIFO 里的项数(深 8):AW 已握手、最后一拍 W 还没握手的笔数
  lost : Nat         -- 被弹掉而没有握手的命令数(⚠ ①)
  under : Nat        -- wlen FIFO 空的时候被弹、同拍又没有压的次数(⚠ ②)
  deriving DecidableEq, Repr

def mwLasts (dq : List Bool) : Nat := (dq.filter id).length

/-- 一拍。strict = true 时使用方守规矩 (U):在一笔中间不发命令、不在一笔中间时不发数据(不守规矩的那一拍当成没发);
    strict = false 时命令随时可以发。awr / wr = 下游这一拍的 AWREADY / WREADY。
    规矩 (D) 写进模型:W 只在「wlen FIFO 非空,或者这一拍 AW 正在握手」时才被收下(下游不会更早收)。 -/
def mwStep (strict : Bool) (s : MwSt) (u : MwUser) (awr wr : Bool) : MwSt :=
  -- AXI 侧(都看这一拍开始时的状态)
  let awv   := decide (0 < s.cq) && decide (s.wq < 8)          -- AWVALID = 命令 FIFO 非空 且 wlen FIFO 未满
  let awhs  := awv && awr
  let cpop  := decide (0 < s.cq) && awr                         -- 命令 FIFO 的弹出只看 AWREADY
  let whs   := (!s.dq.isEmpty) && wr && (decide (0 < s.wq) || awhs)   -- (D)
  let wlast := whs && s.dq.headD false
  -- 使用方一侧(rdy = 对应的 FIFO 未满)
  let ucmd  := (match u with | .cmd => true | _ => false) && decide (s.cq < 4) && (!strict || !s.mid)
  let udat  := (match u with | .dat _ => true | _ => false) && decide (s.dq.length < 4) && (!strict || s.mid)
  let ulast := match u with | .dat l => l | _ => false
  { mid  := if ucmd then true else if udat && ulast then false else s.mid
    cq   := s.cq + (if ucmd then 1 else 0) - (if cpop then 1 else 0)
    dq   := (if whs then s.dq.tail else s.dq) ++ (if udat then [ulast] else [])
    wq   := s.wq + (if awhs then 1 else 0) - (if wlast then 1 else 0)
    lost := s.lost + (if cpop && !awhs then 1 else 0)
    under := s.under + (if wlast && decide (s.wq = 0) && !awhs then 1 else 0) }

def mwInit : MwSt := ⟨false, 0, [], 0, 0, 0⟩

def mwRun (strict : Bool) (s : MwSt) : List (MwUser × Bool × Bool) → MwSt
  | [] => s
  | (u, a, w) :: rest => mwRun strict (mwStep strict s u a w) rest

/-- 不变式:每一笔「最后一拍 W 还没握手」的突发,要么命令还在命令 FIFO 里,要么长度在 wlen FIFO 里 ——
    而这样的突发就是「最后一拍还在数据 FIFO 里的」加上「使用方正发到一半的那一笔」。 -/
def MwInv (s : MwSt) : Prop :=
  s.cq + s.wq = mwLasts s.dq + (if s.mid then 1 else 0) ∧ s.dq.length ≤ 4 ∧ s.cq ≤ 4 ∧ s.lost = 0 ∧ s.under = 0

private theorem mwLasts_le (dq : List Bool) : mwLasts dq ≤ dq.length := by
  unfold mwLasts; exact List.length_filter_le _ _

private theorem mwLasts_append (a b : List Bool) : mwLasts (a ++ b) = mwLasts a + mwLasts b := by
  unfold mwLasts; rw [List.filter_append, List.length_append]

private theorem mwLasts_cons (x : Bool) (t : List Bool) : mwLasts (x :: t) = (if x then 1 else 0) + mwLasts t := by
  unfold mwLasts; cases x <;> simp [List.filter] <;> omega

private theorem mwLasts_nil : mwLasts [] = 0 := rfl

private theorem mwLasts_single (l : Bool) : mwLasts [l] = (if l then 1 else 0) := by
  cases l <;> rfl

/-- 不变式成立时 wlen FIFO 里最多 5 项。 -/
theorem mw_wq_le_5 (s : MwSt) (h : MwInv s) : s.wq ≤ 5 := by
  obtain ⟨h1, h2, _, _, _⟩ := h
  have := mwLasts_le s.dq
  by_cases hm : s.mid = true <;> simp [hm] at h1 <;> omega

set_option maxHeartbeats 4000000 in
/-- ★守规矩 (U)、(D) 时,不变式每一拍都保持 —— 于是没有命令被白白弹掉,wlen FIFO 也不会在空的时候被弹。 -/
theorem mw_inv_step (s : MwSt) (u : MwUser) (awr wr : Bool) (h : MwInv s) : MwInv (mwStep true s u awr wr) := by
  have hw := mw_wq_le_5 s h
  obtain ⟨h1, h2, h3, h4, h5⟩ := h
  obtain ⟨mid, cq, dq, wq, lost, under⟩ := s
  simp only at h1 h2 h3 h4 h5 hw
  subst h4; subst h5
  have e8 : decide (wq < 8) = true := decide_eq_true (by omega)
  cases dq with
  | nil =>
    simp only [mwLasts_nil] at h1
    cases u with
    | idle =>
      cases mid <;> cases awr <;> cases wr <;> by_cases hc : 0 < cq <;>
        simp [mwStep, MwInv, mwLasts_nil, e8, hc] at h1 ⊢ <;> omega
    | cmd =>
      cases mid <;> cases awr <;> cases wr <;> by_cases hc : 0 < cq <;> by_cases hc4 : cq < 4 <;>
        simp [mwStep, MwInv, mwLasts_nil, e8, hc, hc4] at h1 ⊢ <;> omega
    | dat l =>
      cases mid <;> cases awr <;> cases wr <;> cases l <;> by_cases hc : 0 < cq <;>
        simp [mwStep, MwInv, mwLasts_nil, mwLasts_single, e8, hc] at h1 ⊢ <;> omega
  | cons x t =>
    rw [mwLasts_cons] at h1
    have ht := mwLasts_le t
    simp only [List.length_cons] at h2
    cases u with
    | idle =>
      cases mid <;> cases awr <;> cases wr <;> cases x <;> by_cases hc : 0 < cq <;> by_cases hq : 0 < wq <;>
        simp [mwStep, MwInv, mwLasts_cons, e8, hc, hq] at h1 ⊢ <;> omega
    | cmd =>
      cases mid <;> cases awr <;> cases wr <;> cases x <;> by_cases hc : 0 < cq <;> by_cases hq : 0 < wq <;> by_cases hc4 : cq < 4 <;>
        simp [mwStep, MwInv, mwLasts_cons, e8, hc, hq, hc4] at h1 ⊢ <;> omega
    | dat l =>
      cases mid <;> cases awr <;> cases wr <;> cases x <;> cases l <;> by_cases hc : 0 < cq <;> by_cases hq : 0 < wq <;>
        by_cases hd4 : t.length + 1 < 4 <;>
        simp [mwStep, MwInv, mwLasts_cons, mwLasts_append, mwLasts_nil, e8, hc, hq, hd4] at h1 ⊢ <;> omega

theorem mw_inv_run (inp : List (MwUser × Bool × Bool)) : ∀ s, MwInv s → MwInv (mwRun true s inp) := by
  induction inp with
  | nil => intro s h; exact h
  | cons x rest ih =>
    intro s h
    obtain ⟨u, a, w⟩ := x
    exact ih _ (mw_inv_step s u a w h)

/-- ★从复位开始,任何输入:wlen FIFO 里最多 5 项,没有命令丢,没有在空的时候弹。 -/
theorem mw_safe (inp : List (MwUser × Bool × Bool)) :
    (mwRun true mwInit inp).wq ≤ 5 ∧ (mwRun true mwInit inp).lost = 0 ∧ (mwRun true mwInit inp).under = 0 := by
  have h := mw_inv_run inp mwInit (by simp [MwInv, mwInit, mwLasts])
  exact ⟨mw_wq_le_5 _ h, h.2.2.2.1, h.2.2.2.2⟩

/-- 5 是紧的:单拍的突发连着发、下游收 AW 而不收 W,数据 FIFO 里攒 4 笔的最后一拍,第 5 笔的命令也握了手。 -/
theorem mw_wq_reaches_5 :
    (mwRun true mwInit
      [(.cmd, true, false), (.dat true, true, false), (.cmd, true, false), (.dat true, true, false),
       (.cmd, true, false), (.dat true, true, false), (.cmd, true, false), (.dat true, true, false),
       (.cmd, true, false), (.idle, true, false)]).wq = 5 := by decide

/-- 不守 (U) 时 ⚠ ① 走得到:命令连着发 9 条、下游只收 AW,第 9 条被弹掉而 AW 没有握手。 -/
theorem mw_lost_without_discipline :
    (mwRun false mwInit
      [(.cmd, true, false), (.cmd, true, false), (.cmd, true, false), (.cmd, true, false), (.cmd, true, false),
       (.cmd, true, false), (.cmd, true, false), (.cmd, true, false), (.cmd, true, false), (.idle, true, false),
       (.idle, true, false)]).lost = 1 := by decide

/-! ## 写侧计数模型的带参数版本(第二十一轮):命令 FIFO 深 cd、数据 FIFO 深 dd、wlen FIFO 深 wd

`mcif_wr_1w` 是 (4, 4, 8);ops/pool 原来自己的 `mcif_wr_2w` 每个口是 (8, 8, 8)—— 数据 FIFO 加深了,记长度的 FIFO 没有跟着加
(B3 起池化改用 `mcif_wr_1w`、命令 / 数据 FIFO 8 深,深度组合不变;B5 起所有实例的命令弹出都看 wlen FIFO 满,即只在 AW 真握手时弹)。
`lock = true`:下游一次只收一笔写的 AW(上一笔的最后一拍 W 握手之后才收下一笔)—— 顶层的汇流模块 axi_xbar_Nto1 就是这样(xw_lock_enter)。 -/

def mwStepG (cd dd wd : Nat) (lock : Bool) (s : MwSt) (u : MwUser) (awr wr : Bool) : MwSt :=
  let awrE  := awr && (!lock || decide (s.wq = 0))             -- 下游的 AWREADY(带锁定时:没有写在途才给)
  let awv   := decide (0 < s.cq) && decide (s.wq < wd)
  let awhs  := awv && awrE
  let cpop  := decide (0 < s.cq) && awrE
  let whs   := (!s.dq.isEmpty) && wr && (decide (0 < s.wq) || awhs)
  let wlast := whs && s.dq.headD false
  let ucmd  := (match u with | .cmd => true | _ => false) && decide (s.cq < cd) && !s.mid
  let udat  := (match u with | .dat _ => true | _ => false) && decide (s.dq.length < dd) && s.mid
  let ulast := match u with | .dat l => l | _ => false
  { mid  := if ucmd then true else if udat && ulast then false else s.mid
    cq   := s.cq + (if ucmd then 1 else 0) - (if cpop then 1 else 0)
    dq   := (if whs then s.dq.tail else s.dq) ++ (if udat then [ulast] else [])
    wq   := s.wq + (if awhs then 1 else 0) - (if wlast then 1 else 0)
    lost := s.lost + (if cpop && !awhs then 1 else 0)
    under := s.under + (if wlast && decide (s.wq = 0) && !awhs then 1 else 0) }

def mwRunG (cd dd wd : Nat) (lock : Bool) (s : MwSt) : List (MwUser × Bool × Bool) → MwSt
  | [] => s
  | (u, a, w) :: rest => mwRunG cd dd wd lock (mwStepG cd dd wd lock s u a w) rest

/-- 带锁定的下游:wlen FIFO 里最多 1 项,所以只要它的深度不小于 2 就不丢命令 —— 不管数据 FIFO 多深。 -/
theorem mwg_lock_step (cd dd wd : Nat) (hwd : 2 ≤ wd) (s : MwSt) (u : MwUser) (awr wr : Bool)
    (h : s.wq ≤ 1 ∧ s.lost = 0) :
    (mwStepG cd dd wd true s u awr wr).wq ≤ 1 ∧ (mwStepG cd dd wd true s u awr wr).lost = 0 := by
  obtain ⟨h1, h2⟩ := h
  obtain ⟨mid, cq, dq, wq, lost, under⟩ := s
  simp only at h1 h2
  subst h2
  have e : decide (wq < wd) = true := decide_eq_true (by omega)
  have hwd0 : 0 < wd := by omega
  cases dq with
  | nil =>
    cases awr <;> cases wr <;> by_cases hc : 0 < cq <;> by_cases hq : wq = 0 <;>
      simp [mwStepG, e, hc, hq, hwd0] <;> omega
  | cons x t =>
    cases x <;> cases awr <;> cases wr <;> by_cases hc : 0 < cq <;> by_cases hq : wq = 0 <;>
      simp [mwStepG, e, hc, hq, hwd0] <;> omega

theorem mwg_lock_safe (cd dd wd : Nat) (hwd : 2 ≤ wd) (inp : List (MwUser × Bool × Bool)) :
    (mwRunG cd dd wd true mwInit inp).wq ≤ 1 ∧ (mwRunG cd dd wd true mwInit inp).lost = 0 := by
  have key : ∀ (l : List (MwUser × Bool × Bool)) (s : MwSt), (s.wq ≤ 1 ∧ s.lost = 0) →
      ((mwRunG cd dd wd true s l).wq ≤ 1 ∧ (mwRunG cd dd wd true s l).lost = 0) := by
    intro l
    induction l with
    | nil => intro s h; exact h
    | cons x rest ih =>
      intro s h
      obtain ⟨u, a, w⟩ := x
      exact ih _ (mwg_lock_step cd dd wd hwd s u a w h)
  exact key inp mwInit ⟨by decide, rfl⟩

/-- 九笔单拍的写连着发,下游收 AW 而不收 W。 -/
def mwNineSingles : List (MwUser × Bool × Bool) :=
  (List.replicate 9 [(MwUser.cmd, true, false), (MwUser.dat true, true, false)]).flatten ++ [(MwUser.idle, true, false)]

/-- ★池化那一份的深度 (8, 8, 8)、下游允许 AW 排队:八笔单拍写的最后一拍都还在数据 FIFO 里,wlen FIFO 满(8 项);
    第九笔的命令被弹掉而 AW 没有握手。同一条次序在 `mcif_wr_1w` 的深度 (4, 4, 8) 下不丢(数据 FIFO 只装得下 4 拍),
    在带锁定的下游后面也不丢。 -/
theorem mwg_pool_lost :
    (mwRunG 8 8 8 false mwInit mwNineSingles).lost = 1 ∧
    (mwRunG 4 4 8 false mwInit mwNineSingles).lost = 0 ∧
    (mwRunG 8 8 8 true mwInit mwNineSingles).lost = 0 := by decide

/-- 深度参数与原来的模型对得上:(4, 4, 8)、不带锁定时,带参数的这一步就是 mwStep true。 -/
theorem mwStepG_eq (s : MwSt) (u : MwUser) (awr wr : Bool) :
    mwStepG 4 4 8 false s u awr wr = mwStep true s u awr wr := by
  obtain ⟨mid, cq, dq, wq, lost, under⟩ := s
  cases mid <;> cases awr <;> cases wr <;> cases u <;> simp [mwStepG, mwStep]

/-! ## B5(2026-12-06):命令只在 AW 真握手时弹出 —— `mcif_wr_1w` 现在的写法

上面的 `mwStep` / `mwStepG` 是 B5 之前的弹出条件(命令 FIFO 非空且 AWREADY,不看 wlen FIFO 满)。
B5 把池化那一份的写法推广成了默认:`wr_cmd_fifo_0_data_out_rdy = M_AXI_AWVALID & M_AXI_AWREADY`,
AWVALID 里本来就含「wlen FIFO 未满」。下面的 `mwStepF` 就是这一条,其余与 `mwStepG` 相同,另带 `strict`(使用方守不守 (U))。
结论:不管 FIFO 多深、使用方守不守 (U)、下游锁不锁,都不丢命令,wlen FIFO 也不会超过它的深度;
而在 wlen FIFO 未满的每一拍,新旧两种写法走的是同一步 —— 所以 `mw_safe` 成立的地方(交付的使用方式)行为逐拍不变。 -/

def mwStepF (cd dd wd : Nat) (lock strict : Bool) (s : MwSt) (u : MwUser) (awr wr : Bool) : MwSt :=
  let awrE  := awr && (!lock || decide (s.wq = 0))
  let awv   := decide (0 < s.cq) && decide (s.wq < wd)
  let awhs  := awv && awrE
  let cpop  := awhs                                             -- B5:AW 真握手才弹
  let whs   := (!s.dq.isEmpty) && wr && (decide (0 < s.wq) || awhs)
  let wlast := whs && s.dq.headD false
  let ucmd  := (match u with | .cmd => true | _ => false) && decide (s.cq < cd) && (!strict || !s.mid)
  let udat  := (match u with | .dat _ => true | _ => false) && decide (s.dq.length < dd) && (!strict || s.mid)
  let ulast := match u with | .dat l => l | _ => false
  { mid  := if ucmd then true else if udat && ulast then false else s.mid
    cq   := s.cq + (if ucmd then 1 else 0) - (if cpop then 1 else 0)
    dq   := (if whs then s.dq.tail else s.dq) ++ (if udat then [ulast] else [])
    wq   := s.wq + (if awhs then 1 else 0) - (if wlast then 1 else 0)
    lost := s.lost + (if cpop && !awhs then 1 else 0)
    under := s.under + (if wlast && decide (s.wq = 0) && !awhs then 1 else 0) }

def mwRunF (cd dd wd : Nat) (lock strict : Bool) (s : MwSt) : List (MwUser × Bool × Bool) → MwSt
  | [] => s
  | (u, a, w) :: rest => mwRunF cd dd wd lock strict (mwStepF cd dd wd lock strict s u a w) rest

/-- 一步不会让「丢的命令数」变:弹出就是握手。 -/
theorem mwf_step_lost (cd dd wd : Nat) (lock strict : Bool) (s : MwSt) (u : MwUser) (awr wr : Bool) :
    (mwStepF cd dd wd lock strict s u awr wr).lost = s.lost := by
  simp only [mwStepF, Bool.and_not_self]
  simp

/-- 任何深度、任何使用方、任何下游:一条命令都不丢。 -/
theorem mwf_never_lost (cd dd wd : Nat) (lock strict : Bool) (inp : List (MwUser × Bool × Bool)) :
    (mwRunF cd dd wd lock strict mwInit inp).lost = 0 := by
  have key : ∀ (l : List (MwUser × Bool × Bool)) (s : MwSt), s.lost = 0 →
      (mwRunF cd dd wd lock strict s l).lost = 0 := by
    intro l
    induction l with
    | nil => intro s h; exact h
    | cons x rest ih =>
      intro s h
      obtain ⟨u, a, w⟩ := x
      exact ih _ (by rw [mwf_step_lost]; exact h)
  exact key inp mwInit rfl

/-- wlen FIFO 不会超过它的深度(AW 只在未满时握手)。 -/
theorem mwf_step_wq (cd dd wd : Nat) (lock strict : Bool) (s : MwSt) (u : MwUser) (awr wr : Bool)
    (h : s.wq ≤ wd) : (mwStepF cd dd wd lock strict s u awr wr).wq ≤ wd := by
  obtain ⟨mid, cq, dq, wq, lost, under⟩ := s
  simp only at h
  by_cases hw : wq < wd <;> simp [mwStepF, hw] <;> split <;> omega

/-- wlen FIFO 未满的那一拍,新写法和 B5 之前的写法(`mwStepG`,使用方守 (U))走的是同一步。
    交付的使用方式下 wlen FIFO 最多 5 项(`mw_safe`,深 8),所以每一拍都落在这条定理里:行为逐拍不变。 -/
theorem mwf_eq_old_when_room (cd dd wd : Nat) (lock : Bool) (s : MwSt) (u : MwUser) (awr wr : Bool)
    (h : s.wq < wd) : mwStepF cd dd wd lock true s u awr wr = mwStepG cd dd wd lock s u awr wr := by
  obtain ⟨mid, cq, dq, wq, lost, under⟩ := s
  simp only at h
  have e : decide (wq < wd) = true := decide_eq_true h
  simp [mwStepF, mwStepG, e]

/-- B5 之前丢命令的那两条次序(使用方不守 (U)、池化那一份的深度),换成新写法都不丢。 -/
theorem mwf_old_counterexamples_fixed :
    (mwRunF 4 4 8 false false mwInit
      [(.cmd, true, false), (.cmd, true, false), (.cmd, true, false), (.cmd, true, false), (.cmd, true, false),
       (.cmd, true, false), (.cmd, true, false), (.cmd, true, false), (.cmd, true, false), (.idle, true, false),
       (.idle, true, false)]).lost = 0 ∧
    (mwRunF 8 8 8 false true mwInit mwNineSingles).lost = 0 := by decide

/-! ## 写侧:WLAST 落在每一笔的最后一拍(带长度的模型) -/

/-- 一笔突发从第 c 拍起还没发的那些拍:len − c 个「不是最后一拍」再加一个「最后一拍」。 -/
def wlBurst (c len : Nat) : List Bool := List.replicate (len - c) false ++ [true]

/-- 待发的突发(长度的列表,队头那一笔已经发了 c 拍)展开成逐拍的「是不是最后一拍」。 -/
def wlFlags (c : Nat) : List Nat → List Bool
  | [] => []
  | len :: rest => wlBurst c len ++ wlFlags 0 rest

structure WlSt where
  cur  : Option (Nat × Nat)   -- 使用方正在发的那一笔:(len, 已经发了几拍);none = 不在一笔中间
  cq   : List Nat             -- 命令 FIFO:各笔的 len(AWLEN)
  dq   : List Bool            -- 数据 FIFO:每一拍「按使用方自己数的,是不是最后一拍」(幽灵标记,硬件里没有这一位)
  wq   : List Nat             -- wlen FIFO:AW 已握手的各笔的 len
  wcnt : Nat                  -- wlen_cnt:当前这一笔已经发了几拍
  bad  : Nat                  -- WLAST 与幽灵标记不一致的次数
  deriving Repr

/-- 使用方这一拍的动作。 -/
inductive WlUser where
  | idle
  | cmd (len : Nat)     -- 一条命令包,AWLEN = len(这一笔 len + 1 拍)
  | dat                 -- 一拍数据
  deriving Repr

def wlAwhs (s : WlSt) (awr : Bool) : Bool := (!s.cq.isEmpty) && awr
/-- d = true 时下游守 (D):W 只在「wlen FIFO 非空,或者这一拍 AW 正在握手」时被收下;d = false 时随时可以收。 -/
def wlWhs (d : Bool) (s : WlSt) (awr wr : Bool) : Bool :=
  (!s.dq.isEmpty) && wr && (!d || (!s.wq.isEmpty) || wlAwhs s awr)
/-- RTL:当前这一笔的长度取 wlen FIFO 队头;空的时候取当拍正在发的 AWLEN(命令 FIFO 队头;没有则 0)。 -/
def wlCurLen (s : WlSt) : Nat :=
  match s.wq with
  | l :: _ => l
  | [] => (match s.cq with | l :: _ => l | [] => 0)
def wlLast (s : WlSt) : Bool := decide (s.wcnt = wlCurLen s)

/-- 一拍(使用方守规矩 (U):不在一笔中间才发命令、在一笔中间才发数据,发满 len + 1 拍;下游守 (D)。
    FIFO 的深度在这里不起作用 —— 满了不收只是少一种动作,由输入里的 idle / awr / wr 覆盖)。 -/
def wlStep (d : Bool) (s : WlSt) (u : WlUser) (awr wr : Bool) : WlSt :=
  let awhs := wlAwhs s awr
  let whs  := wlWhs d s awr wr
  let wlast := wlLast s
  let wq1 := if awhs then s.wq ++ [s.cq.headD 0] else s.wq
  let cq1 := if awhs then s.cq.tail else s.cq
  let dq1 := if whs then s.dq.tail else s.dq
  let wq2 := if whs && wlast then wq1.tail else wq1
  let wcnt2 := if whs then (if wlast then 0 else s.wcnt + 1) else s.wcnt
  let bad2 := s.bad + (if whs && (wlast != s.dq.headD false) then 1 else 0)
  match u, s.cur with
  | .cmd len, none =>
    { cur := some (len, 0), cq := cq1 ++ [len], dq := dq1, wq := wq2, wcnt := wcnt2, bad := bad2 }
  | .dat, some (len, k) =>
    { cur := if k = len then none else some (len, k + 1), cq := cq1, dq := dq1 ++ [decide (k = len)],
      wq := wq2, wcnt := wcnt2, bad := bad2 }
  | _, _ =>
    { cur := s.cur, cq := cq1, dq := dq1, wq := wq2, wcnt := wcnt2, bad := bad2 }

/-- 使用方还没发出来的那些拍(正在发的那一笔剩下的)。 -/
def wlRest (cur : Option (Nat × Nat)) : List Bool :=
  match cur with
  | some (len, k) => wlBurst k len
  | none => []

/-- 不变式的核心,只看「数据 FIFO、使用方的位置、待发的各笔 P = wlen FIFO ++ 命令 FIFO、wlen_cnt」:
    数据 FIFO 里的拍 ++ 使用方还没发的拍 = P 里各笔按顺序展开(队头那一笔从 wcnt 起)。 -/
def WlCore (dq : List Bool) (cur : Option (Nat × Nat)) (p : List Nat) (wcnt : Nat) : Prop :=
  dq ++ wlRest cur = wlFlags wcnt p ∧
  (match p with | [] => wcnt = 0 | l :: _ => wcnt ≤ l) ∧
  (match cur with | some (len, k) => k ≤ len | none => True)

def WlInv (s : WlSt) : Prop := WlCore s.dq s.cur (s.wq ++ s.cq) s.wcnt ∧ s.bad = 0

theorem wlBurst_lt (c len : Nat) (h : c < len) : wlBurst c len = false :: wlBurst (c + 1) len := by
  unfold wlBurst
  have e : len - c = (len - (c + 1)) + 1 := by omega
  rw [e, List.replicate_succ]
  rfl

theorem wlBurst_eq (len : Nat) : wlBurst len len = [true] := by
  unfold wlBurst
  simp

theorem wlFlags_append (c : Nat) (p : List Nat) (len : Nat) (hp : p ≠ []) :
    wlFlags c (p ++ [len]) = wlFlags c p ++ wlBurst 0 len := by
  induction p generalizing c with
  | nil => exact absurd rfl hp
  | cons x t ih =>
    cases t with
    | nil => simp [wlFlags]
    | cons y t' =>
      have := ih 0 (by simp)
      simp only [List.cons_append, wlFlags] at this ⊢
      rw [this]
      simp only [List.append_assoc]

/-- 数据 FIFO 非空时一定有待发的突发。 -/
theorem wlCore_nil (b : Bool) (dq : List Bool) (cur : Option (Nat × Nat)) (wcnt : Nat) :
    ¬ WlCore (b :: dq) cur [] wcnt := by
  intro h
  have h1 := h.1
  simp [wlFlags] at h1

/-- 队头那一拍的幽灵标记就是「wcnt = 队头那一笔的长度」;收下它之后核心照样成立。 -/
theorem wlCore_w (b : Bool) (dq : List Bool) (cur : Option (Nat × Nat)) (l : Nat) (ps : List Nat) (wcnt : Nat)
    (h : WlCore (b :: dq) cur (l :: ps) wcnt) :
    b = decide (wcnt = l) ∧
    (wcnt = l → WlCore dq cur ps 0) ∧ (wcnt ≠ l → WlCore dq cur (l :: ps) (wcnt + 1)) := by
  obtain ⟨h1, h2, h3⟩ := h
  simp only at h2
  by_cases e : wcnt = l
  · subst e
    simp only [wlFlags, wlBurst_eq, List.cons_append, List.nil_append, List.cons.injEq] at h1
    refine ⟨by simp [h1.1], fun _ => ⟨h1.2, ?_, h3⟩, fun hne => absurd rfl hne⟩
    cases ps <;> simp
  · have hlt : wcnt < l := by omega
    simp only [wlFlags, wlBurst_lt wcnt l hlt, List.cons_append, List.cons.injEq] at h1
    refine ⟨by simp [h1.1, e], fun he => absurd he e, fun _ => ⟨?_, ?_, h3⟩⟩
    · simp only [wlFlags]; exact h1.2
    · show wcnt + 1 ≤ l; omega

/-- 使用方发一条命令。 -/
theorem wlCore_cmd (dq : List Bool) (p : List Nat) (wcnt len : Nat) (h : WlCore dq none p wcnt) :
    WlCore dq (some (len, 0)) (p ++ [len]) wcnt := by
  obtain ⟨h1, h2, _⟩ := h
  simp only [wlRest, List.append_nil] at h1
  cases p with
  | nil =>
    simp only at h2
    subst h2
    simp only [wlFlags] at h1
    subst h1
    exact ⟨by simp [wlRest, wlFlags], by show (0 : Nat) ≤ len; omega, by show (0 : Nat) ≤ len; omega⟩
  | cons l ps =>
    refine ⟨?_, h2, by show (0 : Nat) ≤ len; omega⟩
    rw [wlFlags_append wcnt (l :: ps) len (by simp), ← h1]
    rfl

/-- 使用方发一拍数据。 -/
theorem wlCore_dat (dq : List Bool) (p : List Nat) (wcnt len k : Nat) (h : WlCore dq (some (len, k)) p wcnt) :
    WlCore (dq ++ [decide (k = len)]) (if k = len then none else some (len, k + 1)) p wcnt := by
  obtain ⟨h1, h2, h3⟩ := h
  simp only at h3
  simp only [wlRest] at h1
  by_cases e : k = len
  · subst e
    rw [wlBurst_eq] at h1
    refine ⟨?_, h2, by simp⟩
    simp [wlRest, h1]
  · have hlt : k < len := by omega
    rw [wlBurst_lt k len hlt] at h1
    refine ⟨?_, h2, ?_⟩
    · simp only [e, ite_false, decide_false, wlRest, List.append_assoc, List.singleton_append]
      exact h1
    · simp only [e, ite_false]
      show k + 1 ≤ len
      omega

/-- AXI 一侧走一拍(使用方不动):不变式保持,而且 WLAST 与幽灵标记一致(bad 不增加)。 -/
theorem wl_inv_axi (s : WlSt) (awr wr : Bool) (h : WlInv s) : WlInv (wlStep true s .idle awr wr) := by
  obtain ⟨cur, cq, dq, wq, wcnt, bad⟩ := s
  obtain ⟨hc, hb⟩ := h
  simp only at hc hb
  subst hb
  cases dq with
  | nil =>
    cases cq with
    | nil => cases awr <;> cases wr <;> simpa [wlStep, wlAwhs, wlWhs, WlInv] using hc
    | cons c cs => cases awr <;> cases wr <;> simpa [wlStep, wlAwhs, wlWhs, WlInv] using hc
  | cons b ds =>
    cases wq with
    | nil =>
      cases cq with
      | nil => exact absurd hc (wlCore_nil b ds cur wcnt)
      | cons c cs =>
        simp only [List.nil_append] at hc
        obtain ⟨hb1, hlast, hnot⟩ := wlCore_w b ds cur c cs wcnt hc
        subst hb1
        cases awr <;> cases wr <;> by_cases e : wcnt = c <;>
          simp [wlStep, wlAwhs, wlWhs, wlLast, wlCurLen, WlInv, e] <;>
          first
            | exact hc
            | exact hlast e
            | exact hnot e
            | (simpa [e] using hc)
    | cons l ws =>
      simp only [List.cons_append] at hc
      obtain ⟨hb1, hlast, hnot⟩ := wlCore_w b ds cur l (ws ++ cq) wcnt hc
      subst hb1
      cases cq with
      | nil =>
        cases awr <;> cases wr <;> by_cases e : wcnt = l <;>
          simp [wlStep, wlAwhs, wlWhs, wlLast, wlCurLen, WlInv, e] <;>
          first
            | exact hc
            | (simpa using hlast e)
            | (simpa using hnot e)
            | (simpa [e] using hc)
      | cons c cs =>
        cases awr <;> cases wr <;> by_cases e : wcnt = l <;>
          simp [wlStep, wlAwhs, wlWhs, wlLast, wlCurLen, WlInv, e] <;>
          first
            | exact hc
            | (simpa using hlast e)
            | (simpa using hnot e)
            | (simpa [e] using hc)

/-- ★守 (U)、(D) 时,任何一拍不变式都保持。 -/
theorem wl_inv_step (s : WlSt) (u : WlUser) (awr wr : Bool) (h : WlInv s) : WlInv (wlStep true s u awr wr) := by
  have ha := wl_inv_axi s awr wr h
  obtain ⟨cur, cq, dq, wq, wcnt, bad⟩ := s
  cases u with
  | idle => exact ha
  | cmd len =>
    cases cur with
    | some lk => obtain ⟨l, k⟩ := lk; exact ha
    | none =>
      obtain ⟨hc, hb⟩ := ha
      refine ⟨?_, hb⟩
      have hcmd := wlCore_cmd _ _ _ len hc
      simpa [wlStep, List.append_assoc] using hcmd
  | dat =>
    cases cur with
    | none => exact ha
    | some lk =>
      obtain ⟨l, k⟩ := lk
      obtain ⟨hc, hb⟩ := ha
      refine ⟨?_, hb⟩
      have hdat := wlCore_dat _ _ _ l k hc
      simpa [wlStep] using hdat

def wlInit : WlSt := ⟨none, [], [], [], 0, 0⟩

def wlRun (d : Bool) (s : WlSt) : List (WlUser × Bool × Bool) → WlSt
  | [] => s
  | (u, a, w) :: rest => wlRun d (wlStep d s u a w) rest

theorem wl_inv_run (inp : List (WlUser × Bool × Bool)) : ∀ s, WlInv s → WlInv (wlRun true s inp) := by
  induction inp with
  | nil => intro s h; exact h
  | cons x rest ih =>
    intro s h
    obtain ⟨u, a, w⟩ := x
    exact ih _ (wl_inv_step s u a w h)

/-- ★从复位开始,任何输入:每一拍 W 握手时,硬件算出来的 WLAST 都等于「按使用方的命令数,这是不是那一笔的最后一拍」。
    也就是每一笔写突发在 W 通道上正好 AWLEN + 1 拍,而且与 AW 的次序一一对应。 -/
theorem wl_wlast_ok (inp : List (WlUser × Bool × Bool)) : (wlRun true wlInit inp).bad = 0 :=
  (wl_inv_run inp wlInit ⟨⟨rfl, rfl, trivial⟩, rfl⟩).2

/-- 前提 (D) 去不掉:下游在 AW 握手之前就把一笔(2 拍)的 W 全收了,那一笔的长度随后才进 wlen FIFO、再也没有人弹;
    下一笔(4 拍)就拿它当长度,第 2 拍就给了 WLAST。 -/
theorem wl_bad_without_D :
    (wlRun false wlInit
      [(.cmd 1, false, false), (.dat, false, false), (.dat, false, true), (.idle, false, true),   -- 第一笔:W 先走完
       (.idle, true, false),                                                                         -- AW 这才握手
       (.cmd 3, false, false), (.dat, true, false), (.dat, false, true), (.dat, false, true),
       (.dat, false, true), (.idle, false, true)]).bad > 0 := by decide

/-! ## 读侧:每个口的 credit 计数器(mcif_rd_1r / 2r / 4r 里每口一份,写法相同)

复位值 = 上限 cmax。AR 握手(要求 len < credit)那拍减 len + 1;归还一个(rd_fifo_pop)加 1,到上限不再加;两者同拍减 len。 -/

structure MrSt where
  credit : Nat
  out    : Nat      -- 已发 AR、还没归还的拍数
  deriving DecidableEq, Repr

/-- 一拍。ar = some len:命令 FIFO 队头的长度是 len 且下游 ARREADY(握不握手还要看 credit);pop = 使用方这一拍归还一个。
    guard = true 时使用方只归还借走的(out > 0 才还);false 时照 RTL 原样(多还的由「到上限不再加」处理)。 -/
def mrStep (guard : Bool) (cmax : Nat) (s : MrSt) (ar : Option Nat) (pop : Bool) : MrSt :=
  let hs := match ar with | some len => decide (len < s.credit) | none => false
  let len := ar.getD 0
  let p := pop && (!guard || decide (0 < s.out))
  { credit := if hs && p then s.credit - len
              else if hs then s.credit - len - 1
              else if p then (if s.credit = cmax then s.credit else s.credit + 1)
              else s.credit
    out := s.out + (if hs then len + 1 else 0) - (if p then 1 else 0) }

/-- ★使用方只归还借走的 ⇒ credit + 在途 = 上限,每一拍都保持。于是在途的拍数永远不超过上限(使用方的缓冲不会被订超)。 -/
theorem mr_inv (cmax : Nat) (s : MrSt) (ar : Option Nat) (pop : Bool) (h : s.credit + s.out = cmax) :
    (mrStep true cmax s ar pop).credit + (mrStep true cmax s ar pop).out = cmax := by
  obtain ⟨c, o⟩ := s
  simp only at h
  cases ar with
  | none =>
    cases pop <;> by_cases ho : 0 < o <;> simp [mrStep, ho] <;> (try split) <;> omega
  | some len =>
    cases pop <;> by_cases ho : 0 < o <;> by_cases hl : len < c <;>
      simp [mrStep, ho, hl] <;> (try split) <;> omega

/-- 多还一个的时候:计数器在上限(没有在途)时被「到上限不再加」吃掉,不出事;
    还有在途时多还一个,credit + 在途 就比上限多 1 —— 下一笔 AR 可以把使用方的缓冲订超一拍。硬件分不出这两种。 -/
theorem mr_extra_pop :
    (mrStep false 128 ⟨128, 0⟩ none true) = ⟨128, 0⟩ ∧
    (let s := mrStep false 128 (mrStep false 128 (mrStep false 128 ⟨128, 0⟩ (some 15) false) none true) none true
     s.credit + (16 - 1) = 128 + 1) := by decide

/-! ## 读侧:4 路轮转仲裁(common_mcif_arb_comb4 + common_mcif_rr_arb4)

`arbNext en cur req` 就是 common_mcif_arb_comb4 的那张表:en = 1 时从 cur 的下一个口起找第一个有请求的口,en = 0 时保持 cur。
请求用 4 位表示(`req.testBit i` = 口 i 想发)。 -/

def arbNext (en : Bool) (cur : Fin 4) (req : Fin 16) : Fin 4 :=
  if en then
    let r := fun (i : Fin 4) => req.val.testBit i.val
    if r (cur + 1) then cur + 1
    else if r (cur + 2) then cur + 2
    else if r (cur + 3) then cur + 3
    else if r cur then cur
    else if cur = 1 then 1 else 0          -- 没有请求:cur = 1 保持 1,其余回 0(RTL 的 default)
  else cur

/-- 授权 = 选中的口有请求(common_mcif_rr_arb4:arb_gnt[i] = (nxt == i) & arb_req[i])。 -/
def arbGnt (en : Bool) (cur : Fin 4) (req : Fin 16) (i : Fin 4) : Bool :=
  decide (arbNext en cur req = i) && req.val.testBit i.val

/-- 授权独热或全 0,而且只给有请求的口。 -/
theorem arb_onehot (en : Bool) (cur : Fin 4) (req : Fin 16) (i j : Fin 4)
    (hi : arbGnt en cur req i = true) (hj : arbGnt en cur req j = true) : i = j := by
  simp only [arbGnt, Bool.and_eq_true, decide_eq_true_eq] at hi hj
  rw [← hi.1, ← hj.1]

theorem arb_gnt_requested (en : Bool) (cur : Fin 4) (req : Fin 16) (i : Fin 4)
    (h : arbGnt en cur req i = true) : req.val.testBit i.val = true := by
  simp only [arbGnt, Bool.and_eq_true] at h
  exact h.2

/-- 放开仲裁(en = 1)时只要有请求就一定有授权。 -/
theorem arb_work_conserving : ∀ (cur : Fin 4) (req : Fin 16), req ≠ 0 →
    ∃ i, arbGnt true cur req i = true := by decide

/-- 握手之前授权不动:上一拍选中了口 i 而没有握手(下一拍 en = 0、cur = i),只要口 i 的请求还在,授权还是口 i —— AXI 要求 AR 在握手前保持。 -/
theorem arb_hold : ∀ (i : Fin 4) (req : Fin 16), req.val.testBit i.val = true →
    arbGnt false i req i = true ∧ ∀ j, arbGnt false i req j = true → j = i := by decide

/-- 刚服务完口 c 之后,轮转次序里排在口 i 前面的口数(c = i − 1 时是 0)。 -/
def arbDist (c i : Fin 4) : Nat := (i.val + 4 - c.val - 1) % 4

/-- 每握手一次,一直在请求的口 i 要么这次就拿到,要么排在它前面的口少至少一个。 -/
theorem arb_progress : ∀ (cur i : Fin 4) (req : Fin 16), req.val.testBit i.val = true →
    arbNext true cur req = i ∨ arbDist (arbNext true cur req) i < arbDist cur i := by decide

/-- 轮转的公平性:口 i 一直在请求,那么不管别的口怎么请求,连着 4 次握手里至少有一次授给它(最多让别人 3 次)。
    每次握手之后 cur = 刚服务完的口。 -/
theorem arb_fair (cur i : Fin 4) (r1 r2 r3 r4 : Fin 16)
    (h1 : r1.val.testBit i.val = true) (h2 : r2.val.testBit i.val = true)
    (h3 : r3.val.testBit i.val = true) (h4 : r4.val.testBit i.val = true) :
    arbNext true cur r1 = i ∨ arbNext true (arbNext true cur r1) r2 = i ∨
    arbNext true (arbNext true (arbNext true cur r1) r2) r3 = i ∨
    arbNext true (arbNext true (arbNext true (arbNext true cur r1) r2) r3) r4 = i := by
  have d0 : arbDist cur i ≤ 3 := by unfold arbDist; omega
  rcases arb_progress cur i r1 h1 with e | l1
  · exact Or.inl e
  rcases arb_progress _ i r2 h2 with e | l2
  · exact Or.inr (Or.inl e)
  rcases arb_progress _ i r3 h3 with e | l3
  · exact Or.inr (Or.inr (Or.inl e))
  rcases arb_progress _ i r4 h4 with e | l4
  · exact Or.inr (Or.inr (Or.inr e))
  omega

end Aivado
