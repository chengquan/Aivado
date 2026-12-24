/-
  位宽转换器 common/axi/axi_width_resizer.v(第三十四轮)。平铺顶层里每个算子主口前一个(u_rsz_N),
  另有 u_rsz_out、u_dma_wide;SoC 里 CPU 一侧的 u_cpu_upsizer 也是它 —— 每一颗交付的 bit 都例化。

  三个 generate 分支:等宽直通(没有逻辑,不在这里)、降宽(一个宽拍拆成 R 个窄拍)、升宽(R 个窄拍攒成一个宽拍)。
  这里的模型只留控制:状态机、子格计数、握手、各通道握了几次手。数据和地址的内容由对拍守(formal/cosim/tb_rsz_lean.v)。

  这一轮的起因:降宽 / 升宽分支的写响应 B 原来是「下游一来就收下」,不看上游的 BREADY(2026-11-24 修)。
  第 1 节把修之前、修之后两种写法放进同一个模型(fixed = false / true),说清楚哪一种上游会丢 B。
-/
namespace Aivado

/-! ## 1. 写通道:AW → W → B,一次一笔 -/

/-- 写状态机。wdat = 降宽的 WLATCH / 升宽的 WACC(收上游的 W);wemit = 向下游吐 W;wb = 等 B。 -/
inductive RzW where
  | wa | wdat | wemit | wb
  deriving DecidableEq, Repr

/-- 写侧的状态。sub = 子格计数;last = 已收的上游 W 是这一笔的最后一拍;awDone = 这一笔的 AW 已经在下游握过手;
    prevBV = 上一拍上游看到的 BVALID(给「看到 BVALID 的下一拍才给 BREADY」的上游用);
    n* = 到现在为止各通道握手的次数(S = 上游一侧,M = 下游一侧)。 -/
structure RzwSt where
  st : RzW
  sub : Nat
  last : Bool
  awDone : Bool
  prevBV : Bool
  nSAw : Nat
  nMAw : Nat
  nSW : Nat
  nMW : Nat
  nSB : Nat
  nMB : Nat
  deriving DecidableEq, Repr

/-- 一拍的输入。startSub 只有升宽用(起始地址落在宽拍里的第几个子格)。 -/
structure RzwIn where
  sAwV : Bool
  startSub : Nat
  sWV : Bool
  sWLast : Bool
  mAwR : Bool
  mWR : Bool
  mBV : Bool
  sBR : Bool
  deriving DecidableEq, Repr

/-- 给上游的 BVALID:WB 态而且下游 BVALID。 -/
def rzSBV (s : RzwSt) (i : RzwIn) : Bool := decide (s.st = .wb) && i.mBV

/-- 给下游的 BREADY。修之前(fixed = false):WB 态就给;修之后:WB 态而且上游 BREADY。 -/
def rzMBR (fixed : Bool) (s : RzwSt) (i : RzwIn) : Bool := decide (s.st = .wb) && (!fixed || i.sBR)

/-- 上游一侧的 B 握手。 -/
def rzSBHs (s : RzwSt) (i : RzwIn) : Bool := rzSBV s i && i.sBR

/-- 下游一侧的 B 握手。 -/
def rzMBHs (fixed : Bool) (s : RzwSt) (i : RzwIn) : Bool := i.mBV && rzMBR fixed s i

/-- 下游一侧的 AW 握手:收下上游 AW 之后(wdat / wemit)、这一笔还没发过。 -/
def rzMAwHs (s : RzwSt) (i : RzwIn) : Bool :=
  (decide (s.st = .wdat) || decide (s.st = .wemit)) && !s.awDone && i.mAwR

/-- 一拍。up = false 降宽,true 升宽;R = 两侧位宽之比。 -/
def rzwStep (fixed up : Bool) (R : Nat) (s : RzwSt) (i : RzwIn) : RzwSt :=
  let base : RzwSt :=
    { s with awDone := if s.st = .wa then false else if rzMAwHs s i then true else s.awDone
             prevBV := rzSBV s i
             nMAw := s.nMAw + (if rzMAwHs s i then 1 else 0)
             nSB := s.nSB + (if rzSBHs s i then 1 else 0)
             nMB := s.nMB + (if rzMBHs fixed s i then 1 else 0) }
  match s.st with
  | .wa =>
    if i.sAwV then { base with st := .wdat, sub := if up then i.startSub else 0, nSAw := s.nSAw + 1 } else base
  | .wdat =>
    if i.sWV then
      (if up then
        (if s.sub + 1 = R || i.sWLast then { base with st := .wemit, last := i.sWLast, nSW := s.nSW + 1 }
         else { base with sub := s.sub + 1, last := i.sWLast, nSW := s.nSW + 1 })
       else { base with st := .wemit, sub := 0, last := i.sWLast, nSW := s.nSW + 1 })
    else base
  | .wemit =>
    if s.awDone && i.mWR then
      (if up then { base with sub := 0, st := if s.last then .wb else .wdat, nMW := s.nMW + 1 }
       else if s.sub + 1 = R then { base with sub := 0, st := if s.last then .wb else .wdat, nMW := s.nMW + 1 }
       else { base with sub := s.sub + 1, nMW := s.nMW + 1 })
    else base
  | .wb => if rzMBHs fixed s i then { base with st := .wa } else base

def rzwInit : RzwSt := ⟨.wa, 0, false, false, false, 0, 0, 0, 0, 0, 0⟩

def rzwRun (fixed up : Bool) (R : Nat) (s : RzwSt) : List RzwIn → RzwSt
  | [] => s
  | i :: rest => rzwRun fixed up R (rzwStep fixed up R s i) rest

/-- 收尾:线性算术,必要时先化简、再按 if 分情况。 -/
local macro "rz_fin" : tactic =>
  `(tactic| first
    | omega
    | (simp <;> omega)
    | (split <;> (first | omega | (simp <;> omega) | (split <;> (first | omega | (simp <;> omega))))))

/-! ### 1.1 B 握手 -/

/-- ★修之后:下游的 B 握手和上游的 B 握手是同一拍的同一件事 —— 不会有 B 在转换器里被收下却没交给上游。 -/
theorem rz_b_fixed_same (s : RzwSt) (i : RzwIn) : rzMBHs true s i = rzSBHs s i := by
  unfold rzMBHs rzMBR rzSBHs rzSBV
  cases i.mBV <;> cases i.sBR <;> cases decide (s.st = .wb) <;> rfl

/-- 修之前:两者只在「WB 态、下游 BVALID、上游还没 BREADY」的那一拍不同 —— 下游的 B 被收下,上游没有拿到。 -/
theorem rz_b_rtl_lost_iff (s : RzwSt) (i : RzwIn) :
    (rzMBHs false s i = true ∧ rzSBHs s i = false) ↔ (s.st = .wb ∧ i.mBV = true ∧ i.sBR = false) := by
  unfold rzMBHs rzMBR rzSBHs rzSBV
  cases i.mBV <;> cases i.sBR <;> by_cases h : s.st = .wb <;> simp [h]

/-- 修之后的不变式:下游握了几个 B,上游就握了几个;上游发的每一笔 AW,要么 B 已经交给上游,要么就是正在处理的这一笔。 -/
def RzwInv (s : RzwSt) : Prop :=
  s.nMB = s.nSB ∧ s.nSAw = s.nSB + (if s.st = .wa then 0 else 1)

theorem rzw_inv_step (up : Bool) (R : Nat) (s : RzwSt) (i : RzwIn) (h : RzwInv s) :
    RzwInv (rzwStep true up R s i) := by
  obtain ⟨h1, h2⟩ := h
  have hb := rz_b_fixed_same s i
  unfold RzwInv rzwStep
  cases hst : s.st <;> simp [hst] at h2
  · have hs : rzSBHs s i = false := by simp [rzSBHs, rzSBV, hst]
    by_cases ha : i.sAwV = true <;> simp [hb, hs, ha, h1, h2]
  · have hs : rzSBHs s i = false := by simp [rzSBHs, rzSBV, hst]
    by_cases hw : i.sWV = true <;> cases up <;> simp [hb, hs, hw, h1, h2]
    all_goals rz_fin
  · have hs : rzSBHs s i = false := by simp [rzSBHs, rzSBV, hst]
    by_cases hw : (s.awDone && i.mWR) = true <;> cases up <;> simp [hb, hs, hw, h1, h2]
    all_goals rz_fin
  · by_cases hs : rzSBHs s i = true
    · simp [hb, hs, h1, h2]
    · have hs' : rzSBHs s i = false := by simpa using hs
      simp [hb, hs', h1, h2]

theorem rzw_inv_run (up : Bool) (R : Nat) (inp : List RzwIn) :
    ∀ s, RzwInv s → RzwInv (rzwRun true up R s inp) := by
  induction inp with
  | nil => intro s h; exact h
  | cons x rest ih => intro s h; exact ih _ (rzw_inv_step up R s x h)

/-- ★修之后,任何输入序列:上游收到的 B 的个数 = 下游回的 B 的个数,而且上游的 AW 笔数最多比它多一笔(正在处理的那一笔)。 -/
theorem rz_b_conserved (up : Bool) (R : Nat) (inp : List RzwIn) :
    let s := rzwRun true up R rzwInit inp
    s.nMB = s.nSB ∧ s.nSAw = s.nSB + (if s.st = .wa then 0 else 1) :=
  rzw_inv_run up R inp rzwInit ⟨rfl, rfl⟩

/-! ### 1.2 「看到 BVALID 的下一拍才给 BREADY」的上游(mcif_wr_1w)

AXI 允许 READY 等 VALID。公共访存接口的写口就是这样:这一拍看到 BVALID,下一拍才拉 BREADY。
把这个习惯写进输入:上游的 BREADY 只有在上一拍看到过 BVALID 时才可能是 1(别的拍一律是 0)。 -/

/-- 把输入里的 sBR 换成「上一拍看到过 BVALID 才算数」。 -/
def rzMcif (s : RzwSt) (i : RzwIn) : RzwIn := { i with sBR := i.sBR && s.prevBV }

def rzwRunMcif (fixed up : Bool) (R : Nat) (s : RzwSt) : List RzwIn → RzwSt
  | [] => s
  | i :: rest => rzwRunMcif fixed up R (rzwStep fixed up R s (rzMcif s i)) rest

/-- 修之前:上一拍如果给过上游 BVALID,那一拍下游的 B 已经被收下,状态机这一拍已经回到 WA。 -/
def RzwOldInv (s : RzwSt) : Prop := (s.prevBV = true → s.st = .wa) ∧ s.nSB = 0

theorem rzw_old_step (up : Bool) (R : Nat) (s : RzwSt) (i : RzwIn) (h : RzwOldInv s) :
    RzwOldInv (rzwStep false up R s (rzMcif s i)) := by
  obtain ⟨h1, h2⟩ := h
  have hs : rzSBHs s (rzMcif s i) = false := by
    unfold rzSBHs rzSBV rzMcif
    by_cases hp : s.prevBV = true
    · simp [h1 hp]
    · have hp' : s.prevBV = false := by simpa using hp
      simp [hp']
  generalize rzMcif s i = j at hs ⊢
  unfold RzwOldInv rzwStep
  cases hst : s.st
  · by_cases ha : j.sAwV = true <;> simp [hs, ha, h2, rzSBV, hst]
  · by_cases hw : j.sWV = true <;> cases up <;> simp [hs, hw, h2, rzSBV, hst]
    all_goals (split <;> simp)
  · by_cases hw : (s.awDone && j.mWR) = true <;> cases up <;> simp [hs, hw, h2, rzSBV, hst]
    all_goals (first | (split <;> simp) | (split <;> split <;> simp))
  · by_cases hv : j.mBV = true
    · simp [hs, h2, rzSBV, hst, rzMBHs, rzMBR, hv]
    · have hv' : j.mBV = false := by simpa using hv
      simp [hs, h2, rzSBV, hst, rzMBHs, rzMBR, hv']

/-- ★修之前,接这种上游:不管下游怎么回、回多少个 B,上游一个都收不到(每一个都在转换器里被收下、丢掉)。
    汇流模块的写 ID 队列(16 深)靠 B 弹出,所以第 17 笔写发不出去 —— 导出的默认示例工程 filter / chpool 挂死就是这个。 -/
theorem rz_rtl_mcif_no_b (up : Bool) (R : Nat) (inp : List RzwIn) :
    (rzwRunMcif false up R rzwInit inp).nSB = 0 := by
  have key : ∀ (l : List RzwIn) (s : RzwSt), RzwOldInv s → RzwOldInv (rzwRunMcif false up R s l) := by
    intro l
    induction l with
    | nil => intro s h; exact h
    | cons x rest ih => intro s h; exact ih _ (rzw_old_step up R s x h)
  exact (key inp rzwInit ⟨by simp [rzwInit], rfl⟩).2

/-- 修之后,同一种上游:WB 态下游举着 BVALID(AXI 要求握手前保持),第一拍上游还没 READY —— 不握手、状态不动;
    第二拍上游 READY —— 上下游同拍握手,回到 WA。 -/
theorem rz_fixed_mcif_two_cycles (up : Bool) (R : Nat) (s : RzwSt) (i1 i2 : RzwIn)
    (hst : s.st = .wb) (hp : s.prevBV = false) (hv1 : i1.mBV = true) (hv2 : i2.mBV = true) (hr2 : i2.sBR = true) :
    let s1 := rzwStep true up R s (rzMcif s i1)
    let s2 := rzwStep true up R s1 (rzMcif s1 i2)
    s1.st = .wb ∧ s1.nSB = s.nSB ∧ s1.nMB = s.nMB ∧ s2.st = .wa ∧ s2.nSB = s.nSB + 1 ∧ s2.nMB = s.nMB + 1 := by
  simp [rzwStep, rzMcif, rzMBHs, rzMBR, rzSBHs, rzSBV, hst, hp, hv1, hv2, hr2]

/-- 修之前的一条具体的次序(降宽 R = 4,一笔单拍的写):AW、W、4 个窄拍、B。上游按上面的习惯等 BVALID。
    结束时下游握了 1 个 B,上游握了 0 个,状态机已经回到 WA 等下一笔。 -/
def rzOneWrite : List RzwIn :=
  [ ⟨true, 0, false, false, false, false, false, false⟩,     -- 上游 AW
    ⟨false, 0, true, true, true, false, false, false⟩,       -- 上游 W(最后一拍),下游 AW
    ⟨false, 0, false, false, false, true, false, false⟩,     -- 窄拍 0
    ⟨false, 0, false, false, false, true, false, false⟩,
    ⟨false, 0, false, false, false, true, false, false⟩,
    ⟨false, 0, false, false, false, true, false, false⟩,     -- 窄拍 3(WLAST)
    ⟨false, 0, false, false, false, false, true, true⟩,      -- 下游 BVALID;上游想 READY 也得等下一拍
    ⟨false, 0, false, false, false, false, false, true⟩ ]    -- 上游 BREADY 来了,BVALID 已经没了

theorem rz_rtl_one_write_lost :
    let s := rzwRunMcif false false 4 rzwInit rzOneWrite
    s.st = .wa ∧ s.nSAw = 1 ∧ s.nMAw = 1 ∧ s.nSW = 1 ∧ s.nMW = 4 ∧ s.nMB = 1 ∧ s.nSB = 0 := by
  decide

/-- 同一条次序在修之后:第 7 拍不握手,第 8 拍下游还举着 BVALID(这里把第 8 拍的 mBV 也置 1)—— 上下游各握 1 个。 -/
def rzOneWriteHeld : List RzwIn :=
  rzOneWrite.take 7 ++ [⟨false, 0, false, false, false, false, true, true⟩]

theorem rz_fixed_one_write_ok :
    let s := rzwRunMcif true false 4 rzwInit rzOneWriteHeld
    s.st = .wa ∧ s.nSAw = 1 ∧ s.nMW = 4 ∧ s.nMB = 1 ∧ s.nSB = 1 := by
  decide

/-! ### 1.3 W 不抢在 AW 前面 -/

/-- 上游的 W 只在 wdat 态被收下 —— 也就是这一笔的 AW 已经被转换器收下之后(公共访存接口的前提 (D))。 -/
theorem rz_sw_after_aw (fixed up : Bool) (R : Nat) (s : RzwSt) (i : RzwIn)
    (h : (rzwStep fixed up R s i).nSW = s.nSW + 1) : s.st = .wdat := by
  unfold rzwStep at h
  cases hst : s.st <;> simp only [hst] at h
  · by_cases ha : i.sAwV = true <;> simp [ha] at h
  · rfl
  · by_cases hw : (s.awDone && i.mWR) = true <;> cases up <;> simp [hw] at h
    all_goals (split at h <;> simp at h)
  · by_cases hb : rzMBHs fixed s i = true
    · simp [hb] at h
    · have hb' : rzMBHs fixed s i = false := by simpa using hb
      simp [hb'] at h

/-- 下游的 W 只在这一笔的 AW 已经在下游握过手之后才发。 -/
theorem rz_mw_after_aw (fixed up : Bool) (R : Nat) (s : RzwSt) (i : RzwIn)
    (h : (rzwStep fixed up R s i).nMW = s.nMW + 1) : s.st = .wemit ∧ s.awDone = true := by
  unfold rzwStep at h
  cases hst : s.st <;> simp only [hst] at h
  · by_cases ha : i.sAwV = true <;> simp [ha] at h
  · by_cases hw : i.sWV = true <;> cases up <;> simp [hw] at h
    all_goals (split at h <;> simp at h)
  · by_cases hw : (s.awDone && i.mWR) = true
    · simp at hw; exact ⟨rfl, hw.1⟩
    · have hw' : (s.awDone && i.mWR) = false := by simpa using hw
      simp [hw'] at h
  · by_cases hb : rzMBHs fixed s i = true
    · simp [hb] at h
    · have hb' : rzMBHs fixed s i = false := by simpa using hb
      simp [hb'] at h

/-! ## 2. 长度的折算 -/

/-- 降宽:窄侧申报的 AxLEN(RTL 里 `((len + 1) * RATIO) - 1` 赋给 8 位的线)。len = 上游的 AxLEN。 -/
def rzdLenQ (R len : Nat) : Nat := ((len + 1) * R - 1) % 256

/-- 折算后不超过 256 拍时,申报的拍数就是实际的拍数。 -/
theorem rzd_len_exact (R len : Nat) (hR : 0 < R) (h : (len + 1) * R ≤ 256) :
    rzdLenQ R len + 1 = (len + 1) * R := by
  unfold rzdLenQ
  have hp : 0 < (len + 1) * R := Nat.mul_pos (Nat.succ_pos len) hR
  rw [Nat.mod_eq_of_lt (by omega)]
  omega

/-- ★超过 256 拍时,申报的比实际的少 —— 下游按申报的长度提前回 RLAST / 收够 WLAST,上游还在等:配置非法。
    (128 拍的读突发经 128 → 32 是 512 拍:矩阵类算子的 layernorm / mvm / mvmtrp 在 DRAM 32 位时就是这样。) -/
theorem rzd_len_short (R len : Nat) (h : 256 < (len + 1) * R) :
    rzdLenQ R len + 1 < (len + 1) * R := by
  unfold rzdLenQ
  have := Nat.mod_lt ((len + 1) * R - 1) (by decide : 0 < 256)
  omega

theorem rzd_len_128_to_32 : rzdLenQ 4 127 + 1 = 256 ∧ (127 + 1) * 4 = 512 := by decide

/-! ## 2b. 拆段(2026-12-09,tracker 27):折算后超过 256 拍时拆成每段 ≤ 256 拍的几笔

  RTL(降宽的写 / 两种读):窄侧总拍数 n = (len + 1) × R;每段 min(256, 剩下的) 拍(w_cur / r_cur / iss_cur),
  地址顺延 256 拍;中间段的 B 在转换器里收掉,上游的 RLAST 只在最后一段。上面 rzd_len_short 说的「截断 = 挂死」从此不会发生:
  每一段申报的长度都装得进 8 位(rzd_split_fits),各段加起来正好是 n(rzd_split_sum),
  R 整除 256 时段界落在宽拍边界上(rzd_split_dvd),n ≤ 256 时只有一段、就是原来那一笔(rzd_split_short)。 -/

/-- 自然数列表的和(不用 Mathlib)。 -/
def natSum : List Nat → Nat
  | [] => 0
  | x :: xs => x + natSum xs

/-- 降宽拆段:n 拍拆成的各段拍数。 -/
def rzdSplit (n : Nat) : List Nat :=
  if h0 : n = 0 then [] else if h1 : n ≤ 256 then [n] else 256 :: rzdSplit (n - 256)
termination_by n
decreasing_by omega

/-- 各段加起来正好是总拍数:一拍不多、一拍不少。 -/
theorem rzd_split_sum (n : Nat) : natSum (rzdSplit n) = n := by
  rw [rzdSplit]
  by_cases h0 : n = 0
  · simp [h0, natSum]
  · by_cases h1 : n ≤ 256
    · simp [h0, h1, natSum]
    · simp only [h0, h1, dite_false, natSum]
      have := rzd_split_sum (n - 256)
      omega
termination_by n
decreasing_by omega

/-- 每一段都在 1 ~ 256 拍之间。 -/
theorem rzd_split_range (n : Nat) : ∀ c, c ∈ rzdSplit n → 0 < c ∧ c ≤ 256 := by
  intro c hc
  rw [rzdSplit] at hc
  by_cases h0 : n = 0
  · simp [h0] at hc
  · by_cases h1 : n ≤ 256
    · simp [h0, h1] at hc; omega
    · simp only [h0, h1, dite_false, List.mem_cons] at hc
      rcases hc with hc | hc
      · omega
      · exact rzd_split_range (n - 256) c hc
termination_by n
decreasing_by omega

/-- ★每一段申报的长度(段拍数 − 1,取低 8 位)再加 1 就是这一段的实际拍数:截断不再发生(对照 rzd_len_short)。 -/
theorem rzd_split_fits (n : Nat) : ∀ c, c ∈ rzdSplit n → (c - 1) % 256 + 1 = c := by
  intro c hc
  have h := rzd_split_range n c hc
  rw [Nat.mod_eq_of_lt (by omega)]
  omega

/-- 不超过 256 拍时只有一段,就是原来那一笔(拆段对合法的突发不改任何东西)。 -/
theorem rzd_split_short (n : Nat) (h0 : 0 < n) (h1 : n ≤ 256) : rzdSplit n = [n] := by
  rw [rzdSplit]
  simp [show n ≠ 0 by omega, h1]

/-- R 整除 256、也整除总拍数(n = (len + 1) × R)时,每一段都是 R 的倍数:段界正好落在宽拍的边界上,
    拼宽拍(读)/ 拆宽拍(写)不会跨段。 -/
theorem rzd_split_dvd (R n : Nat) (hR : 256 % R = 0) (hn : n % R = 0) : ∀ c, c ∈ rzdSplit n → c % R = 0 := by
  intro c hc
  rw [rzdSplit] at hc
  by_cases h0 : n = 0
  · simp [h0] at hc
  · by_cases h1 : n ≤ 256
    · simp [h0, h1] at hc; subst hc; exact hn
    · simp only [h0, h1, dite_false, List.mem_cons] at hc
      rcases hc with hc | hc
      · subst hc; exact hR
      · have hn' : (n - 256) % R = 0 := by
          have e : n = (n - 256) + 256 := by omega
          rw [e, Nat.add_mod, hR, Nat.add_zero, Nat.mod_mod] at hn
          exact hn
        exact rzd_split_dvd R (n - 256) hR hn' c hc
termination_by n
decreasing_by omega

/-- 例:128 拍 × R = 4(128 → 32 位)= 512 拍,拆成两段各 256 拍;以前截成 256 拍、挂死(rzd_len_128_to_32)。 -/
theorem rzd_split_128_to_32 : rzdSplit ((127 + 1) * 4) = [256, 256] := by
  rw [rzdSplit]; simp; rw [rzdSplit]; simp

/-- 升宽:子格怎么走。窄拍一拍占一个子格,子格到顶(sub + 1 = R)就换下一个宽拍、子格回 0。
    返回每个窄拍落在(第几个宽拍,第几个子格)。sub = 当前子格,wide = 当前宽拍号,第三个参数 = 还剩几个窄拍。
    写(攒拍)和读(拆拍)的子格计数是同一个走法。 -/
def rzuWalk (R : Nat) : Nat → Nat → Nat → List (Nat × Nat)
  | _, _, 0 => []
  | sub, wide, n + 1 =>
    (wide, sub) :: (if sub + 1 = R then rzuWalk R 0 (wide + 1) n else rzuWalk R (sub + 1) wide n)

theorem rzuWalk_length (R : Nat) : ∀ (n sub wide : Nat), (rzuWalk R sub wide n).length = n := by
  intro n
  induction n with
  | zero => intro sub wide; rfl
  | succ n ih =>
    intro sub wide
    unfold rzuWalk
    split <;> simp [ih]

/-- ★第 i 个窄拍(从 0 数)落在宽拍 wide + (sub + i) / R 的第 (sub + i) % R 个子格 ——
    就是「按地址落位」:起始子格 s0 = 起始地址在宽拍里的偏移,之后每拍前进一个窄拍的宽度。 -/
theorem rzuWalk_get (R : Nat) (hR : 0 < R) : ∀ (n sub wide i : Nat), sub < R → i < n →
    (rzuWalk R sub wide n)[i]? = some (wide + (sub + i) / R, (sub + i) % R) := by
  intro n
  induction n with
  | zero => intro sub wide i _ hi; omega
  | succ n ih =>
    intro sub wide i hs hi
    unfold rzuWalk
    cases i with
    | zero =>
      simp [Nat.div_eq_of_lt hs, Nat.mod_eq_of_lt hs]
    | succ j =>
      have hj : j < n := by omega
      by_cases htop : sub + 1 = R
      · simp only [htop, ↓reduceIte, List.getElem?_cons_succ]
        rw [ih 0 (wide + 1) j hR hj]
        have e : sub + (j + 1) = j + R := by omega
        rw [e, Nat.add_div_right j hR, Nat.add_mod_right]
        simp
        omega
      · simp only [htop, ↓reduceIte, List.getElem?_cons_succ]
        rw [ih (sub + 1) wide j (by omega) hj]
        have e : sub + (j + 1) = sub + 1 + j := by omega
        rw [e]

/-- 一笔 n 个窄拍、起始子格 s0 的突发要用几个宽拍:最后一个窄拍所在的宽拍号 + 1 = ⌈(s0 + n) / R⌉。
    RTL 里就是 `(total + start_sub + RATIO - 1) >> SUB_W`(R 是 2 的幂,右移 = 除)。 -/
theorem rzu_wide_beats (R s0 n : Nat) (hR : 0 < R) (hn : 0 < n) :
    (s0 + (n - 1)) / R + 1 = (s0 + n + R - 1) / R := by
  have e : s0 + n + R - 1 = s0 + (n - 1) + R := by omega
  rw [e, Nat.add_div_right _ hR]

/-- 宽拍数不超过 256:申报的宽侧 AxLEN(取低 8 位再减 1)不会截断。 -/
theorem rzu_len_fits (R s0 n : Nat) (hR : 0 < R) (hs : s0 < R) (hn : n ≤ 256) :
    (s0 + n + R - 1) / R ≤ 256 := by
  have : (s0 + n + R - 1) / R < 257 := (Nat.div_lt_iff_lt_mul hR).mpr (by omega)
  omega

/-- 右移 = 除以 2 的幂(RTL 的写法和上面的算式是同一个数)。 -/
theorem rzu_shift (x k : Nat) : x >>> k = x / 2 ^ k := Nat.shiftRight_eq_div_pow x k

/-! ## 3. 降宽的读:R 个窄拍拼一个宽拍,经 1 深的输出寄存器交给上游 -/

/-- sub = 已经拼了几个窄拍;vld = 输出寄存器里有一个宽拍没被上游取走;
    nTake / nGather / nOut = 下游取了几个窄拍、拼成了几个宽拍、上游取走了几个宽拍。 -/
structure RzrSt where
  sub : Nat
  vld : Bool
  nTake : Nat
  nGather : Nat
  nOut : Nat
  deriving DecidableEq, Repr

/-- 给下游的 RREADY:有读在途(active),而且不是「最后一个窄拍、输出寄存器还占着又没人取」。 -/
def rzrMReady (R : Nat) (s : RzrSt) (active sRR : Bool) : Bool :=
  active && (decide (s.sub + 1 ≠ R) || !s.vld || sRR)

def rzrStep (R : Nat) (s : RzrSt) (active mRV sRR : Bool) : RzrSt :=
  let take := mRV && rzrMReady R s active sRR
  let complete := take && decide (s.sub + 1 = R)
  let drain := s.vld && sRR
  { sub := if take then (if s.sub + 1 = R then 0 else s.sub + 1) else s.sub
    vld := if complete then true else if drain then false else s.vld
    nTake := s.nTake + (if take then 1 else 0)
    nGather := s.nGather + (if complete then 1 else 0)
    nOut := s.nOut + (if drain then 1 else 0) }

/-- 不变式:拼成的宽拍 = 上游取走的 + 输出寄存器里的那一个(不丢、不被覆盖);窄拍数 = 宽拍数 × R + 正在拼的。 -/
def RzrInv (R : Nat) (s : RzrSt) : Prop :=
  s.nGather = s.nOut + (if s.vld then 1 else 0) ∧ s.nTake = s.nGather * R + s.sub ∧ s.sub < R

theorem rzr_inv_step (R : Nat) (s : RzrSt) (active mRV sRR : Bool) (h : RzrInv R s) :
    RzrInv R (rzrStep R s active mRV sRR) := by
  obtain ⟨h1, h2, h3⟩ := h
  unfold RzrInv rzrStep rzrMReady
  by_cases htop : s.sub + 1 = R
  · cases active <;> cases mRV <;> cases sRR <;> cases hv : s.vld <;>
      simp [htop, hv] at h1 ⊢ <;> (try rw [Nat.add_mul]) <;> omega
  · cases active <;> cases mRV <;> cases sRR <;> cases hv : s.vld <;>
      simp [htop, hv] at h1 ⊢ <;> omega

def rzrRun (R : Nat) (s : RzrSt) : List (Bool × Bool × Bool) → RzrSt
  | [] => s
  | (a, v, r) :: rest => rzrRun R (rzrStep R s a v r) rest

/-- ★任何输入序列:输出寄存器不会在上游还没取走时被下一个宽拍覆盖;下游每取 R 个窄拍,正好拼出一个宽拍。 -/
theorem rzr_no_loss (R : Nat) (hR : 0 < R) (inp : List (Bool × Bool × Bool)) :
    let s := rzrRun R ⟨0, false, 0, 0, 0⟩ inp
    s.nGather = s.nOut + (if s.vld then 1 else 0) ∧ s.nTake = s.nGather * R + s.sub ∧ s.sub < R := by
  have key : ∀ (l : List (Bool × Bool × Bool)) (s : RzrSt), RzrInv R s → RzrInv R (rzrRun R s l) := by
    intro l
    induction l with
    | nil => intro s h; exact h
    | cons x rest ih =>
      intro s h
      obtain ⟨a, v, r⟩ := x
      exact ih _ (rzr_inv_step R s a v r h)
  exact key inp ⟨0, false, 0, 0, 0⟩ ⟨rfl, by simp, hR⟩

/-! ## 4. 降宽的读,RD_PIPE = 1:4 深的 AR 队列,三个 3 位指针 -/

/-- wr / issue / rd = 已收下的、已发给下游的、已读完的 AR 笔数(不回绕的计数;RTL 里各取低 3 位)。 -/
structure RzpSt where
  wr : Nat
  issue : Nat
  rd : Nat
  deriving DecidableEq, Repr

/-- RTL 的「满」:最高位不同、低 2 位相同。 -/
def rzpFull (s : RzpSt) : Bool := decide (s.wr % 8 / 4 ≠ s.rd % 8 / 4) && decide (s.wr % 4 = s.rd % 4)
/-- RTL 的「有已收未发的」「有已发未读完的」:3 位指针不相等。 -/
def rzpUnissued (s : RzpSt) : Bool := decide (s.issue % 8 ≠ s.wr % 8)
def rzpInflight (s : RzpSt) : Bool := decide (s.rd % 8 ≠ s.issue % 8)

/-- 一拍。arV = 上游 ARVALID;mArR = 下游 ARREADY;last = 下游这一拍交来了一笔读的最后一个窄拍
    (只有 inflight 时 RREADY 才可能是 1,所以这里与上 inflight)。 -/
def rzpStep (s : RzpSt) (arV mArR last : Bool) : RzpSt :=
  { wr := s.wr + (if arV && !rzpFull s then 1 else 0)
    issue := s.issue + (if rzpUnissued s && mArR then 1 else 0)
    rd := s.rd + (if last && rzpInflight s then 1 else 0) }

def RzpInv (s : RzpSt) : Prop := s.rd ≤ s.issue ∧ s.issue ≤ s.wr ∧ s.wr ≤ s.rd + 4

/-- 在不变式下,三个用 3 位指针算出来的标志就是它们的本意。 -/
theorem rzp_flags (s : RzpSt) (h : RzpInv s) :
    (rzpFull s = true ↔ s.wr = s.rd + 4) ∧ (rzpUnissued s = true ↔ s.issue < s.wr) ∧
    (rzpInflight s = true ↔ s.rd < s.issue) := by
  obtain ⟨h1, h2, h3⟩ := h
  unfold rzpFull rzpUnissued rzpInflight
  simp only [Bool.and_eq_true, decide_eq_true_eq]
  refine ⟨?_, ?_, ?_⟩ <;> omega

/-- ★指针的次序和队列深度:读完的 ≤ 发出的 ≤ 收下的 ≤ 读完的 + 4 —— 不会发一笔没收下的 AR,
    不会在没有在途读的时候收数据,队列里的 4 项不会被还没读完的冲掉。 -/
theorem rzp_inv_step (s : RzpSt) (arV mArR last : Bool) (h : RzpInv s) : RzpInv (rzpStep s arV mArR last) := by
  obtain ⟨hf, hu, hi⟩ := rzp_flags s h
  obtain ⟨h1, h2, h3⟩ := h
  unfold RzpInv rzpStep
  cases arV <;> cases mArR <;> cases last <;>
    cases hF : rzpFull s <;> cases hU : rzpUnissued s <;> cases hI : rzpInflight s <;>
    simp [hF, hU, hI] at hf hu hi ⊢ <;> omega

/-! ## 5. 升宽的读(2026-12-02 改写):AR 描述符队列 + 宽拍锁存

  RTL(axi_width_resizer.v 3.2):收下的 AR 入队(id、起始子格……),按入队次序发下游 AR,
  队头那一笔吐完窄拍就出队;UP_RD_PIPE=1 时最多 4 笔在途(UQ_MAX = 4 = 队列深度),否则 1 笔。
  ★只收与队里各笔同 ID 的 AR —— AXI 只保证同 ID 按序返回,本件按入队次序吐数据(s_rid = 队头的 ID)。
  宽拍锁存:当前宽拍用完(吐了它最后一个子格,或者这一笔最后一个窄拍)的同一拍就收下一个宽拍。 -/

/-- q = 队里各笔的 (ID, 起始子格),队头在前;icnt = 其中已发下游 AR 的笔数;
    rsub = 下一个要吐的窄拍在宽拍里的子格;nc = 队头这一笔已吐的窄拍数。 -/
structure RzqSt where
  q : List (Nat × Nat)
  icnt : Nat
  rsub : Nat
  nc : Nat
  deriving Repr

/-- 一拍的输入:上游 AR(VALID、ID、按地址算出的起始子格),下游 ARREADY,
    上游这一拍是否取走一个窄拍(emit)、它是不是这一笔的最后一拍(lastE)、是不是宽拍的最后一个子格(subTop)。 -/
structure RzqIn where
  arV : Bool
  arId : Nat
  sub0 : Nat
  mArR : Bool
  emit : Bool
  lastE : Bool
  subTop : Bool

/-- RTL 的 s_arready & ARVALID:没满,而且队列空或者 ID 与队头相同。 -/
def rzqPush (qmax : Nat) (s : RzqSt) (i : RzqIn) : Bool :=
  i.arV && decide (s.q.length < qmax) && (match s.q with | [] => true | h :: _ => decide (i.arId = h.1))
/-- RTL 的 m_arvalid & ARREADY:还有收下没发的。 -/
def rzqIssue (s : RzqSt) (i : RzqIn) : Bool := decide (s.icnt < s.q.length) && i.mArR
/-- 上游取走一个窄拍:只有锁存里有宽拍时 s_rvalid 才是 1,而宽拍只在有已发的读时才收(见第 6 节),
    所以这里与上「队不空、有已发的」。 -/
def rzqEmit (s : RzqSt) (i : RzqIn) : Bool := i.emit && !s.q.isEmpty && decide (0 < s.icnt)
def rzqPop (s : RzqSt) (i : RzqIn) : Bool := rzqEmit s i && i.lastE

/-- 照 RTL 的 always 块写的一拍。 -/
def rzqStep (qmax : Nat) (s : RzqSt) (i : RzqIn) : RzqSt :=
  let push := rzqPush qmax s i
  let pop := rzqPop s i
  { q := (if pop then s.q.tail else s.q) ++ (if push then [(i.arId, i.sub0)] else [])
    icnt := s.icnt + (if rzqIssue s i then 1 else 0) - (if pop then 1 else 0)
    rsub := if pop then (match s.q with
                         | _ :: n :: _ => n.2
                         | _ => if push then i.sub0 else s.rsub)
            else if push && s.q.isEmpty then i.sub0
            else if rzqEmit s i then (if i.subTop then 0 else s.rsub + 1) else s.rsub
    nc := if pop then 0 else if push && s.q.isEmpty then 0
          else if rzqEmit s i then s.nc + 1 else s.nc }

/-- 不变式:① 队里不超过 qmax 笔、已发的不超过收下的;② 队里各笔同一个 ID;
    ③ 队头还没吐任何窄拍时,rsub 就是队头的起始子格。 -/
def RzqInv (qmax : Nat) (s : RzqSt) : Prop :=
  s.q.length ≤ qmax ∧ s.icnt ≤ s.q.length ∧
  (∃ k, ∀ e ∈ s.q, e.1 = k) ∧
  (∀ h t, s.q = h :: t → s.nc = 0 → s.rsub = h.2)

/-- 入队 / 出队 / 发 AR 三个标志各自蕴含的前提(拆开证,免得一次把所有布尔量都展开)。 -/
theorem rzq_push_pre (qmax : Nat) (s : RzqSt) (i : RzqIn) (h : rzqPush qmax s i = true) :
    s.q.length < qmax ∧ ∀ a t, s.q = a :: t → i.arId = a.1 := by
  unfold rzqPush at h
  cases hq : s.q with
  | nil => simp_all
  | cons a t => simp_all
theorem rzq_pop_pre (s : RzqSt) (i : RzqIn) (h : rzqPop s i = true) : s.q ≠ [] ∧ 0 < s.icnt := by
  unfold rzqPop rzqEmit at h
  cases hq : s.q with
  | nil => simp_all
  | cons a t => simp_all
theorem rzq_iss_pre (s : RzqSt) (i : RzqIn) (h : rzqIssue s i = true) : s.icnt < s.q.length := by
  unfold rzqIssue at h; simp_all

/-- ① 笔数。 -/
theorem rzq_len_step (qmax : Nat) (s : RzqSt) (i : RzqIn) (hl : s.q.length ≤ qmax) (hi : s.icnt ≤ s.q.length) :
    (rzqStep qmax s i).q.length ≤ qmax ∧ (rzqStep qmax s i).icnt ≤ (rzqStep qmax s i).q.length := by
  have hp := rzq_push_pre qmax s i
  have hd := rzq_pop_pre s i
  have hs := rzq_iss_pre s i
  simp only [rzqStep]
  cases hP : rzqPush qmax s i <;> cases hD : rzqPop s i <;> cases hS : rzqIssue s i <;>
    simp only [hP, hD, hS, ite_true, ite_false, Bool.false_eq_true, true_implies, List.length_append,
      List.length_tail, List.length_nil, List.length_cons] at hp hd hs ⊢ <;>
    (try obtain ⟨hp1, _⟩ := hp) <;> (try obtain ⟨hd1, hd2⟩ := hd) <;>
    (try have : s.q.length ≠ 0 := fun h0 => hd1 (List.eq_nil_of_length_eq_zero h0)) <;> omega

/-- 一拍之后队里的项:要么原来就在队里,要么是这一拍入队的那一项。 -/
theorem rzq_mem_step (qmax : Nat) (s : RzqSt) (i : RzqIn) (e : Nat × Nat)
    (he : e ∈ (rzqStep qmax s i).q) : e ∈ s.q ∨ (rzqPush qmax s i = true ∧ e = (i.arId, i.sub0)) := by
  simp only [rzqStep, List.mem_append] at he
  rcases he with he | he
  · left
    by_cases hD : rzqPop s i = true
    · simp only [eq_true hD, ite_true] at he; exact List.mem_of_mem_tail he
    · simp only [eq_false hD, ite_false] at he; exact he
  · by_cases hP : rzqPush qmax s i = true
    · simp only [eq_true hP, ite_true, List.mem_singleton] at he; exact Or.inr ⟨hP, he⟩
    · simp only [eq_false hP, ite_false] at he; simp at he

/-- ② 队里只有一个 ID。 -/
theorem rzq_id_step (qmax : Nat) (s : RzqSt) (i : RzqIn) (h : ∃ k, ∀ e ∈ s.q, e.1 = k) :
    ∃ k, ∀ e ∈ (rzqStep qmax s i).q, e.1 = k := by
  obtain ⟨k, hk⟩ := h
  have hp := rzq_push_pre qmax s i
  cases hq : s.q with
  | nil =>
    refine ⟨i.arId, fun e he => ?_⟩
    rcases rzq_mem_step qmax s i e he with hm | ⟨_, rfl⟩
    · rw [hq] at hm; simp at hm
    · rfl
  | cons a t =>
    refine ⟨k, fun e he => ?_⟩
    rcases rzq_mem_step qmax s i e he with hm | ⟨hP, rfl⟩
    · exact hk e hm
    · have h1 := (hp hP).2 a t hq
      have h2 := hk a (by rw [hq]; simp)
      simp only; omega

/-- ③ 队头还没吐窄拍时,rsub 是它的起始子格。 -/
theorem rzq_sub_step (qmax : Nat) (s : RzqSt) (i : RzqIn)
    (h : ∀ a t, s.q = a :: t → s.nc = 0 → s.rsub = a.2) :
    ∀ a t, (rzqStep qmax s i).q = a :: t → (rzqStep qmax s i).nc = 0 → (rzqStep qmax s i).rsub = a.2 := by
  intro a' t' hq' hn'
  simp only [rzqStep] at hq' hn' ⊢
  cases hq : s.q with
  | nil =>
    cases hP : rzqPush qmax s i <;> cases hD : rzqPop s i <;>
      simp_all [List.isEmpty] <;> (obtain ⟨rfl, -⟩ := hq'; rfl)
  | cons a t =>
    have hE : rzqEmit s i = true ∨ rzqEmit s i = false := by cases rzqEmit s i <;> simp
    cases t with
    | nil =>
      cases hP : rzqPush qmax s i <;> cases hD : rzqPop s i <;> rcases hE with hE | hE <;>
        simp_all [List.isEmpty] <;> (obtain ⟨rfl, -⟩ := hq'; rfl)
    | cons b t =>
      cases hP : rzqPush qmax s i <;> cases hD : rzqPop s i <;> rcases hE with hE | hE <;>
        simp_all [List.isEmpty]

theorem rzq_inv_step (qmax : Nat) (s : RzqSt) (i : RzqIn) (h : RzqInv qmax s) :
    RzqInv qmax (rzqStep qmax s i) := by
  obtain ⟨hl, hi, hid, hsub⟩ := h
  obtain ⟨h1, h2⟩ := rzq_len_step qmax s i hl hi
  exact ⟨h1, h2, rzq_id_step qmax s i hid, rzq_sub_step qmax s i hsub⟩

def rzqRun (qmax : Nat) (s : RzqSt) : List RzqIn → RzqSt
  | [] => s
  | i :: rest => rzqRun qmax (rzqStep qmax s i) rest

/-- ★任何输入序列(上游 / 下游任意握手):队列不超过 qmax 笔(RTL:UQ_MAX = 4 = 队列深度,不会溢出)、
    不会发一笔没收下的 AR、队里永远只有一个 ID(所以下游按 AXI 规则只能按发出次序还数据,
    本件按入队次序吐、s_rid 取队头的 ID 是对的)、每一笔开始吐时子格正好是它的起始子格。 -/
theorem rzq_safe (qmax : Nat) (inp : List RzqIn) :
    RzqInv qmax (rzqRun qmax ⟨[], 0, 0, 0⟩ inp) := by
  have key : ∀ (l : List RzqIn) (s : RzqSt), RzqInv qmax s → RzqInv qmax (rzqRun qmax s l) := by
    intro l
    induction l with
    | nil => intro s h; exact h
    | cons x rest ih => intro s h; exact ih _ (rzq_inv_step qmax s x h)
  exact key inp _ ⟨by simp, by simp, by simp, by simp⟩

/-! ## 6. 升宽读的宽拍锁存:收下的每个宽拍正好用一次(不被覆盖) -/

/-- vld = 锁存里有宽拍;nAcc / nUsed = 收下的、用完的宽拍数。 -/
structure RzlSt where
  vld : Bool
  nAcc : Nat
  nUsed : Nat
  deriving Repr

/-- 一拍。mRV = 下游 RVALID;issued = 有已发的读(uq_icnt ≠ 0);dIn = 上游这一拍取走的是当前宽拍的
    最后一个子格或者这一笔的最后一拍(RTL r_beat_done 去掉 s_rvalid 那一项)。
    RTL:m_rready = issued ∧ (¬vld ∨ done),done = vld ∧ dIn。 -/
def rzlStep (s : RzlSt) (mRV issued dIn : Bool) : RzlSt :=
  let done := s.vld && dIn
  let acc := mRV && issued && (!s.vld || done)
  { vld := if acc then true else if done then false else s.vld
    nAcc := s.nAcc + (if acc then 1 else 0)
    nUsed := s.nUsed + (if done then 1 else 0) }

def RzlInv (s : RzlSt) : Prop := s.nAcc = s.nUsed + (if s.vld then 1 else 0)

theorem rzl_inv_step (s : RzlSt) (mRV issued dIn : Bool) (h : RzlInv s) : RzlInv (rzlStep s mRV issued dIn) := by
  obtain ⟨vld, nAcc, nUsed⟩ := s
  unfold RzlInv rzlStep at *
  cases vld <;> cases mRV <;> cases issued <;> cases dIn <;> simp_all <;> omega

def rzlRun (s : RzlSt) : List (Bool × Bool × Bool) → RzlSt
  | [] => s
  | (a, b, c) :: rest => rzlRun (rzlStep s a b c) rest

/-- ★任何输入序列:收下的宽拍 = 用完的 + 锁存里那一个 —— 一个宽拍没用完之前不会被下一个覆盖
    (反向对照 UPOVR:把 m_rready 的「¬vld ∨ done」去掉,co-sim 全部 FAIL)。 -/
theorem rzl_no_overwrite (inp : List (Bool × Bool × Bool)) :
    RzlInv (rzlRun ⟨false, 0, 0⟩ inp) := by
  have key : ∀ (l : List (Bool × Bool × Bool)) (s : RzlSt), RzlInv s → RzlInv (rzlRun s l) := by
    intro l
    induction l with
    | nil => intro s h; exact h
    | cons x rest ih =>
      intro s h
      obtain ⟨a, b, c⟩ := x
      exact ih _ (rzl_inv_step s a b c h)
  exact key inp _ (by simp [RzlInv])

/-- 反面例子:如果不限同 ID(把 rzqPush 里的 ID 比较去掉),两笔不同 ID 的读可以同时在队里。 -/
def rzqPushNoId (qmax : Nat) (s : RzqSt) (i : RzqIn) : Bool := i.arV && decide (s.q.length < qmax)
theorem rzq_noid_mixes :
    let s0 : RzqSt := ⟨[(1, 0)], 0, 0, 0⟩
    let i : RzqIn := ⟨true, 2, 0, false, false, false, false⟩
    rzqPushNoId 4 s0 i = true ∧ rzqPush 4 s0 i = false := by decide

end Aivado
