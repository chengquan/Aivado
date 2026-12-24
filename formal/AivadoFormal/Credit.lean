/-
Credit.lean —— 信用流控:入口不接 rdy 的 FIFO 为什么不会溢出,FIFO 至少要多深。

硬件(INT8 卷积,见 docs/rtl/04_CONV_INT8.md 第 5 节;别的算子里同一种写法见 formal/README.md):
  · 取数侧有一个信用计数器 credit_cnt,复位值 C(conv_buf_pace 的 FSM_CREDIT_NUM,默认 TOUT+1);
  · 每放行一个「会产生一拍输出」的读请求,信用减 1;信用为 0 时不放行;
  · 这一拍输出经过固定 L 拍的流水线(BUF 4 拍 + MAC + 累加 2 拍)之后写进输出 FIFO。
    这一段没有反压:FIFO 的 data_in_rdy 没有接,满了再写就是丢;
  · FIFO 每出队一拍(data_out_vld & data_out_rdy),信用加 1(RTL 里有一个「到 C 不再加」的保护)。

模型 step 就是照上面写的一拍。输入 want(上游这一拍想不想发、别的条件是否满足)和 rdy(下游这一拍收不收)
都是任意的 —— 定理对所有输入序列成立。

证明的是:
  1. conservation        信用 + 流水线里在途的 + FIFO 里的 + 被丢掉的 = C,任何时刻都成立。
  2. fifo_never_overflows FIFO 深度 D ≥ C 时,一拍都不会丢。与流水线多长(L)无关。
  3. depth_tight         D < C 时一定能丢:上游一直发、下游一直不收,C + L 拍之后至少丢了 C − D 拍。
                          所以「不丢」的充要条件就是 D ≥ C。
  4. sat_guard_dead      「信用到 C 不再加」那个保护永远不会起作用(出队时信用一定 < C)。
  5. inflight_bound      任何一拍:本拍放行的 + 流水线里在途的 ≤ C。
                          流水线里装的就是最近 L 拍的放行,所以任意连续 L+1 拍里最多放行 C 个。
  6. credit_returns      信用用完之后,只要下游连续收,最多 L + 1 拍信用一定回来(不会卡死)。
-/
namespace Aivado

/-! ## 模型 -/

/-- 一条移位寄存器里 1 的个数。 -/
def ones : List Bool → Nat
  | [] => 0
  | b :: l => (if b then 1 else 0) + ones l

theorem ones_append (l m : List Bool) : ones (l ++ m) = ones l + ones m := by
  induction l with
  | nil => simp [ones]
  | cons b l ih => simp [ones, ih]; omega

/-- 延迟线的出口那一级(空表当 0)。 -/
def outBit : List Bool → Bool
  | [] => false
  | b :: _ => b

/-- 延迟线去掉出口那一级。 -/
def rest : List Bool → List Bool
  | [] => []
  | _ :: l => l

theorem ones_out_rest (l : List Bool) :
    ones l = (if outBit l = true then 1 else 0) + ones (rest l) := by
  cases l with
  | nil => rfl
  | cons b l => cases b <;> simp [ones, outBit, rest]

theorem ones_replicate_false (n : Nat) : ones (List.replicate n false) = 0 := by
  induction n with
  | zero => simp [ones]
  | succ n ih => simp [List.replicate_succ, ones, ih]

/-- 参数:信用数 C、FIFO 深度 D。 -/
structure CreditCfg where
  C : Nat
  D : Nat

/-- 状态。pipe 是「放行 → 写 FIFO」之间的那条延迟线,表头是出口(这一拍要写 FIFO 的那一级)。 -/
structure CreditState where
  credit : Nat        -- credit_cnt
  pipe   : List Bool  -- 在途的输出拍
  fifo   : Nat        -- FIFO 里的项数
  lost   : Nat        -- FIFO 满了还写、被丢掉的拍数

/-- 这一拍放行:上游想发,且信用不为 0。(RTL:credit_cnt_decrease) -/
@[reducible] def CreditState.grant (s : CreditState) (want : Bool) : Prop := want = true ∧ s.credit ≠ 0

/-- 这一拍出队:FIFO 非空,且下游在收。(RTL:credit_vld) -/
@[reducible] def CreditState.pop (s : CreditState) (rdy : Bool) : Prop := rdy = true ∧ s.fifo ≠ 0

/-- 这一拍有输出到达 FIFO 入口。(RTL:data_in_vld) -/
@[reducible] def CreditState.push (s : CreditState) : Prop := outBit s.pipe = true

/-- 一拍。 -/
def CreditState.step (P : CreditCfg) (s : CreditState) (want rdy : Bool) : CreditState :=
  { credit :=
      if s.grant want ∧ ¬ s.pop rdy then s.credit - 1
      else if ¬ s.grant want ∧ s.pop rdy then (if s.credit ≠ P.C then s.credit + 1 else s.credit)
      else s.credit,
    pipe := rest s.pipe ++ [decide (s.grant want)],
    -- common_misc_hs_fifo:满的时候即使同拍在读也不收
    fifo := (if s.push ∧ s.fifo < P.D then s.fifo + 1 else s.fifo) - (if s.pop rdy then 1 else 0),
    lost := s.lost + (if s.push ∧ ¬ s.fifo < P.D then 1 else 0) }

/-- 复位后的状态:信用满、流水线(L 级)和 FIFO 都空。 -/
def CreditState.init (P : CreditCfg) (L : Nat) : CreditState :=
  { credit := P.C, pipe := List.replicate L false, fifo := 0, lost := 0 }

/-- 从复位起跑 n 拍;inp n = (want, rdy) 是第 n 拍的输入。 -/
def creditRun (P : CreditCfg) (L : Nat) (inp : Nat → Bool × Bool) : Nat → CreditState
  | 0 => CreditState.init P L
  | n + 1 => (creditRun P L inp n).step P (inp n).1 (inp n).2

/-! ## 守恒 -/

/-- 不变式:四个去处加起来是 C,FIFO 不超过深度。 -/
structure CreditInv (P : CreditCfg) (s : CreditState) : Prop where
  cons : s.credit + ones s.pipe + s.fifo + s.lost = P.C
  cap  : s.fifo ≤ P.D

theorem CreditInv.step {P : CreditCfg} {s : CreditState} (h : CreditInv P s) (want rdy : Bool) :
    CreditInv P (s.step P want rdy) := by
  obtain ⟨hc, hd⟩ := h
  rw [ones_out_rest] at hc
  constructor
  · simp only [CreditState.step, CreditState.grant, CreditState.pop, CreditState.push, ones_append, ones]
    grind
  · simp only [CreditState.step, CreditState.pop, CreditState.push]
    grind

/-- 1. 守恒:任何时刻 信用 + 在途 + FIFO 里的 + 丢掉的 = C。对任意 C、D、L 和任意输入成立。 -/
theorem conservation (P : CreditCfg) (L : Nat) (inp : Nat → Bool × Bool) (n : Nat) :
    CreditInv P (creditRun P L inp n) := by
  induction n with
  | zero => constructor <;> simp [creditRun, CreditState.init, ones_replicate_false]
  | succ n ih => exact ih.step _ _

/-! ## 不溢出 -/

/-- 2. FIFO 深度 ≥ 信用数时,一拍都不会丢。 -/
theorem fifo_never_overflows (P : CreditCfg) (L : Nat) (inp : Nat → Bool × Bool) (hD : P.C ≤ P.D)
    (n : Nat) : (creditRun P L inp n).lost = 0 := by
  induction n with
  | zero => simp [creditRun, CreditState.init]
  | succ n ih =>
    have h := (conservation P L inp n).cons
    rw [ones_out_rest] at h
    simp only [creditRun, CreditState.step, CreditState.push, ih]
    by_cases hu : outBit (creditRun P L inp n).pipe = true
    · have hf : (creditRun P L inp n).fifo < P.D := by simp [hu] at h; omega
      simp [hf]
    · simp [hu]

/-- FIFO 里的项数 + 在途的 ≤ C − 信用;特别地 FIFO 里最多 C 项。 -/
theorem fifo_le_credit (P : CreditCfg) (L : Nat) (inp : Nat → Bool × Bool) (n : Nat) :
    (creditRun P L inp n).fifo + ones (creditRun P L inp n).pipe ≤ P.C := by
  have h := (conservation P L inp n).cons
  omega

/-- 4. 出队的那一拍信用一定 < C:RTL 里 `if (credit_cnt != FSM_CREDIT_NUM)` 这个保护永远为真。 -/
theorem sat_guard_dead (P : CreditCfg) (L : Nat) (inp : Nat → Bool × Bool) (n : Nat) (rdy : Bool)
    (hp : (creditRun P L inp n).pop rdy) : (creditRun P L inp n).credit ≠ P.C := by
  have h := (conservation P L inp n).cons
  obtain ⟨_, hf⟩ := hp
  omega

/-- 5. 本拍放行的 + 流水线里在途的 ≤ C。 -/
theorem inflight_bound (P : CreditCfg) (L : Nat) (inp : Nat → Bool × Bool) (n : Nat) (want : Bool) :
    (if (creditRun P L inp n).grant want then 1 else 0) + ones (creditRun P L inp n).pipe ≤ P.C := by
  have h := (conservation P L inp n).cons
  by_cases hg : (creditRun P L inp n).grant want
  · obtain ⟨_, hc⟩ := hg
    simp [CreditState.grant, *]; omega
  · simp [hg]; omega

/-! ## 没有放行时,延迟线怎么排空 -/

/-- 连续 k 拍没有放行:每拍出口移走一级、入口补一个 0。 -/
def drain : Nat → List Bool → List Bool
  | 0, l => l
  | k + 1, l => rest (drain k l) ++ [false]

theorem drain_decomp : ∀ (k : Nat) (l : List Bool), k ≤ l.length →
    ∃ m, drain k l = m ++ List.replicate k false ∧ m.length + k = l.length := by
  intro k
  induction k with
  | zero => intro l _; exact ⟨l, by simp [drain], by simp⟩
  | succ k ih =>
    intro l hk
    obtain ⟨m, hm, hlen⟩ := ih l (by omega)
    cases m with
    | nil => simp at hlen; omega
    | cons a m' =>
      refine ⟨m', ?_, by simp at hlen; omega⟩
      simp [drain, hm, rest, List.replicate_succ']

/-- 排空 L 拍之后,L 级的延迟线里一个 1 都没有了。 -/
theorem ones_drain_full (l : List Bool) : ones (drain l.length l) = 0 := by
  obtain ⟨m, hm, hlen⟩ := drain_decomp l.length l (Nat.le_refl _)
  have : m = [] := by
    cases m with
    | nil => rfl
    | cons a m' => simp at hlen
  rw [hm, this]
  simp [ones_replicate_false]

theorem pipe_length (P : CreditCfg) (L : Nat) (inp : Nat → Bool × Bool) (hL : 0 < L) (n : Nat) :
    (creditRun P L inp n).pipe.length = L := by
  induction n with
  | zero => simp [creditRun, CreditState.init]
  | succ n ih =>
    simp only [creditRun, CreditState.step]
    cases h : (creditRun P L inp n).pipe with
    | nil => rw [h] at ih; simp at ih; omega
    | cons a l => rw [h] at ih; simp [rest] at ih ⊢; omega

/-- 信用为 0 的一拍:没有放行,延迟线排空一级。 -/
theorem pipe_step_no_credit (P : CreditCfg) (L : Nat) (inp : Nat → Bool × Bool) (n : Nat)
    (h0 : (creditRun P L inp n).credit = 0) :
    (creditRun P L inp (n + 1)).pipe = rest (creditRun P L inp n).pipe ++ [false] := by
  simp [creditRun, CreditState.step, CreditState.grant, h0]

/-- 从第 n 拍起连续 k 拍信用都是 0,延迟线就排空了 k 级。 -/
theorem pipe_drain (P : CreditCfg) (L : Nat) (inp : Nat → Bool × Bool) (n k : Nat)
    (h0 : ∀ j, j < k → (creditRun P L inp (n + j)).credit = 0) :
    (creditRun P L inp (n + k)).pipe = drain k (creditRun P L inp n).pipe := by
  induction k with
  | zero => rfl
  | succ k ih =>
    have e : n + (k + 1) = (n + k) + 1 := by omega
    rw [e, pipe_step_no_credit P L inp (n + k) (h0 k (by omega)), ih (fun j hj => h0 j (by omega))]
    rfl

/-! ## 深度不能再小 -/

/-- 上游一直想发、下游一直不收。 -/
def stallInp : Nat → Bool × Bool := fun _ => (true, false)

theorem stall_credit (P : CreditCfg) (L : Nat) (n : Nat) :
    (creditRun P L stallInp n).credit = P.C - n := by
  induction n with
  | zero => simp [creditRun, CreditState.init]
  | succ n ih =>
    simp only [creditRun, CreditState.step, CreditState.grant, CreditState.pop, stallInp, ih]
    grind

/-- 3. FIFO 深度 D < 信用数 C 时一定能丢:上游一直发、下游一直不收,C + L 拍之后至少丢了 C − D 拍。 -/
theorem depth_tight (P : CreditCfg) (L : Nat) (hL : 0 < L) :
    P.C - P.D ≤ (creditRun P L stallInp (P.C + L)).lost := by
  have hc := stall_credit P L (P.C + L)
  have hp := pipe_drain P L stallInp P.C L (fun j _ => by rw [stall_credit]; omega)
  have hlen := pipe_length P L stallInp hL P.C
  have hz : ones (creditRun P L stallInp (P.C + L)).pipe = 0 := by
    rw [hp]
    have := ones_drain_full (creditRun P L stallInp P.C).pipe
    rw [hlen] at this
    exact this
  have inv := conservation P L stallInp (P.C + L)
  have h1 := inv.cons
  have h2 := inv.cap
  omega

/-! ## 不会卡死 -/

/-- 6. 信用回得来:FIFO 够深(D ≥ C)、C > 0 时,从任何时刻起只要下游连续 L + 1 拍都在收,
    这 L + 1 拍之内一定有一拍信用不为 0。(上游这几拍想不想发都一样。)
    反过来,FIFO 不够深而丢了数据,被丢的那几拍的信用永远回不来。 -/
theorem credit_returns (P : CreditCfg) (L : Nat) (inp : Nat → Bool × Bool) (hL : 0 < L)
    (hC : 0 < P.C) (hD : P.C ≤ P.D) (n : Nat)
    (hrdy : ∀ j, j < L + 1 → (inp (n + j)).2 = true) :
    ∃ k, k ≤ L + 1 ∧ (creditRun P L inp (n + k)).credit ≠ 0 := by
  apply Classical.byContradiction
  intro hno
  have hz : ∀ k, k ≤ L + 1 → (creditRun P L inp (n + k)).credit = 0 := by
    intro k hk
    apply Classical.byContradiction
    intro h
    exact hno ⟨k, hk, h⟩
  -- FIFO 一直是空的:不然下一拍就出队、信用加 1
  have hf : ∀ j, j ≤ L → (creditRun P L inp (n + j)).fifo = 0 := by
    intro j hj
    apply Classical.byContradiction
    intro hne
    have h1 := hz (j + 1) (by omega)
    have e : n + (j + 1) = (n + j) + 1 := by omega
    rw [e] at h1
    simp only [creditRun, CreditState.step, CreditState.grant, CreditState.pop,
      hz j (by omega), hrdy j (by omega)] at h1
    grind
  have hp := pipe_drain P L inp n L (fun j hj => hz j (by omega))
  have hlen := pipe_length P L inp hL n
  have hz' : ones (creditRun P L inp (n + L)).pipe = 0 := by
    rw [hp]
    have := ones_drain_full (creditRun P L inp n).pipe
    rw [hlen] at this
    exact this
  have h1 := (conservation P L inp (n + L)).cons
  have h2 := fifo_never_overflows P L inp hD (n + L)
  have h3 := hz L (by omega)
  have h4 := hf L (by omega)
  omega

end Aivado
