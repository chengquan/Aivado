/-
WtFetch.lean —— 卷积的权重取数计数器(src/operator/ops/conv/fsm/conv_fsm_wt.v,INT8 / FP16 两档共用):每次权重读请求握手前进一步,
  决定读权重 SRAM 的哪一行(第五十轮)。激活侧是 ConvFetch.lean。

「硬件模型」step:照 RTL 逐字写一次握手。四层(内 → 外):
  · t:组内第几个输出通道,0 … len(co) − 1(前面的组 T 个;最后一组 chout_max_chan_in − chout_bias + 1 = CHout − (Co − 1)·T 个);
  · j:第几个 tap(Ky·Kx·⌈CHin/TIN⌉ 个,RTL 的 KyKxCHin_div_Tin);
  · co:第几个输出通道组;st:第几条像素条(每条把全部权重重读一遍)。
  地址 addr:每次握手 + 1,换条时回 0(addr_bias 恒 0)。

证明的是:
  1. wt_inv_step     不变式:计数都在范围内,且 addr = co·R·T + j·len(co) + t —— 这一行就是第 co 组、第 j 个 tap、组内第 t 个输出通道的权重。
                     这是对权重打包的要求(组按 R·T 行一段;一个 tap 的 len(co) 行连续;最后一组紧凑地放 R·lenLast 行)。
  2. wt_rank_step    编号 = st·W + addr(W = 一条要读的行数 = (Co − 1)·R·T + R·lenLast)每次握手 + 1;最后一次回到全 0(wt_last_step)。
     wt_done_iff     RTL 的 done 恰在编号 = S·W − 1 的那次握手。
  3. wt_addr_lt      地址 < W:SRAM 至少要 W 行(写进权重缓存的那一段不比这多)。
  4. wt_row_inj      同一条里地址相同 ⇒ (co, j, t) 相同 —— 每一行恰好读一次。
-/
namespace WtFetch

structure Cfg where
  T  : Nat   -- TOUT
  R  : Nat   -- Ky·Kx·⌈CHin / TIN⌉(tap 数)
  Co : Nat   -- 这一趟的输出通道组数
  LL : Nat   -- 最后一组的通道数(1 … T)
  S  : Nat   -- 像素条数

def Cfg.Ok (c : Cfg) : Prop := 0 < c.T ∧ 0 < c.R ∧ 0 < c.Co ∧ 0 < c.LL ∧ c.LL ≤ c.T ∧ 0 < c.S
def Cfg.len (c : Cfg) (co : Nat) : Nat := if co + 1 = c.Co then c.LL else c.T
def Cfg.W (c : Cfg) : Nat := (c.Co - 1) * (c.R * c.T) + c.R * c.LL

structure St where
  t : Nat
  j : Nat
  co : Nat
  st : Nat
  addr : Nat

def init : St := ⟨0, 0, 0, 0, 0⟩

def step (c : Cfg) (s : St) : St :=
  if s.t + 1 = c.len s.co then
    if s.j + 1 = c.R then
      if s.co + 1 = c.Co then
        -- 换条:addr 回 addr_bias = 0
        ⟨0, 0, 0, if s.st + 1 = c.S then 0 else s.st + 1, 0⟩
      else ⟨0, 0, s.co + 1, s.st, s.addr + 1⟩
    else ⟨0, s.j + 1, s.co, s.st, s.addr + 1⟩
  else ⟨s.t + 1, s.j, s.co, s.st, s.addr + 1⟩

def Inv (c : Cfg) (s : St) : Prop :=
  s.t < c.len s.co ∧ s.j < c.R ∧ s.co < c.Co ∧ s.st < c.S ∧
  s.addr = s.co * (c.R * c.T) + s.j * c.len s.co + s.t

theorem len_pos (c : Cfg) (h : c.Ok) (co : Nat) : 0 < c.len co := by
  obtain ⟨hT, _, _, hL, _⟩ := h
  simp only [Cfg.len]; split <;> omega

theorem inv_init (c : Cfg) (h : c.Ok) : Inv c init := by
  obtain ⟨_, hR, hC, _, _, hS⟩ := h
  exact ⟨len_pos c ⟨by omega, hR, hC, by omega, by omega, hS⟩ 0, hR, hC, hS, by simp [init]⟩

theorem wt_inv_step (c : Cfg) (h : c.Ok) (s : St) (hi : Inv c s) : Inv c (step c s) := by
  obtain ⟨ht, hj, hco, hst, ha⟩ := hi
  have hL := len_pos c h
  obtain ⟨hT, hR, hC, hLL, _, hS⟩ := h
  simp only [step]
  split
  · rename_i htl
    split
    · rename_i hjl
      split
      · exact ⟨hL 0, hR, hC, show (if s.st + 1 = c.S then 0 else s.st + 1) < c.S by split <;> omega, by simp⟩
      · rename_i hcl
        -- 不是最后一组:len(co) = T;下一组从 (co + 1)·R·T 开始
        have hlenT : c.len s.co = c.T := by simp [Cfg.len, hcl]
        refine ⟨hL _, hR, show s.co + 1 < c.Co by omega, hst, ?_⟩
        show s.addr + 1 = (s.co + 1) * (c.R * c.T) + 0 * c.len (s.co + 1) + 0
        rw [ha, hlenT, Nat.succ_mul, Nat.zero_mul]
        rw [hlenT] at htl
        have : (s.j + 1) * c.T = c.R * c.T := by rw [hjl]
        rw [Nat.succ_mul] at this
        omega
    · rename_i hjl
      refine ⟨hL _, show s.j + 1 < c.R by omega, hco, hst, ?_⟩
      show s.addr + 1 = s.co * (c.R * c.T) + (s.j + 1) * c.len s.co + 0
      rw [ha, Nat.succ_mul]; omega
  · rename_i htl
    exact ⟨by show s.t + 1 < c.len s.co; omega, hj, hco, hst, by show s.addr + 1 = s.co * (c.R * c.T) + s.j * c.len s.co + (s.t + 1); rw [ha]; omega⟩

def rank (c : Cfg) (s : St) : Nat := s.st * c.W + s.addr

def Last (c : Cfg) (s : St) : Prop := s.t + 1 = c.len s.co ∧ s.j + 1 = c.R ∧ s.co + 1 = c.Co ∧ s.st + 1 = c.S

/-- 一条的最后一行(三层都到头)地址 = W − 1。 -/
theorem addr_last_of_stripe (c : Cfg) (s : St) (hi : Inv c s)
    (ht : s.t + 1 = c.len s.co) (hj : s.j + 1 = c.R) (hc : s.co + 1 = c.Co) : s.addr + 1 = c.W := by
  obtain ⟨_, _, _, _, ha⟩ := hi
  have hlen : c.len s.co = c.LL := by simp [Cfg.len, hc]
  rw [hlen] at ht ha
  simp only [Cfg.W]
  have hco : s.co = c.Co - 1 := by omega
  have hRL : c.R * c.LL = s.j * c.LL + c.LL := by rw [← hj, Nat.succ_mul]
  rw [ha, hco, hRL]
  omega

theorem wt_rank_step (c : Cfg) (_h : c.Ok) (s : St) (hi : Inv c s) (hl : ¬ Last c s) :
    rank c (step c s) = rank c s + 1 := by
  have hW := addr_last_of_stripe c s hi
  obtain ⟨ht, hj, hco, hst, ha⟩ := hi
  simp only [step, rank]
  split
  · rename_i htl
    split
    · rename_i hjl
      split
      · rename_i hcl
        have hsl : ¬ s.st + 1 = c.S := fun e => hl ⟨htl, hjl, hcl, e⟩
        simp only [hsl, ↓reduceIte, Nat.add_zero, Nat.succ_mul]
        have := hW htl hjl hcl
        omega
      · simp only; omega
    · simp only; omega
  · simp only; omega

theorem wt_last_step (c : Cfg) (s : St) (hl : Last c s) : step c s = init := by
  obtain ⟨ht, hj, hc, hs⟩ := hl
  simp [step, ht, hj, hc, hs, init]

/-- 地址 < W。 -/
theorem wt_addr_lt (c : Cfg) (h : c.Ok) (s : St) (hi : Inv c s) : s.addr < c.W := by
  obtain ⟨ht, hj, hco, hst, ha⟩ := hi
  obtain ⟨hT, hR, hC, hLL, hLT, _⟩ := h
  simp only [Cfg.W]
  rw [ha]
  -- co·RT + j·len + t < co·RT + R·len ≤ W
  have hin : s.j * c.len s.co + s.t < c.R * c.len s.co := by
    have : (s.j + 1) * c.len s.co ≤ c.R * c.len s.co := Nat.mul_le_mul_right _ (by omega)
    rw [Nat.succ_mul] at this; omega
  by_cases hcl : s.co + 1 = c.Co
  · have hlen : c.len s.co = c.LL := by simp [Cfg.len, hcl]
    rw [hlen] at hin ⊢
    have : s.co = c.Co - 1 := by omega
    rw [this]; omega
  · have hlen : c.len s.co = c.T := by simp [Cfg.len, hcl]
    rw [hlen] at hin ⊢
    have h1 : (s.co + 1) * (c.R * c.T) ≤ (c.Co - 1) * (c.R * c.T) := Nat.mul_le_mul_right _ (by omega)
    rw [Nat.succ_mul] at h1
    omega

/-- 同一条里,地址相同 ⇒ (co, j, t) 相同:每一行恰好读一次。 -/
theorem wt_row_inj (c : Cfg) (h : c.Ok) (s s' : St) (hi : Inv c s) (hi' : Inv c s') (he : s.addr = s'.addr) :
    s.co = s'.co ∧ s.j = s'.j ∧ s.t = s'.t := by
  obtain ⟨ht, hj, hco, _, ha⟩ := hi
  obtain ⟨ht', hj', hco', _, ha'⟩ := hi'
  obtain ⟨hT, hR, _, _, hLT, _⟩ := h
  -- 组内偏移 < R·T,所以 co = addr / (R·T)
  have hlenle : ∀ co, c.len co ≤ c.T := by intro co; simp only [Cfg.len]; split <;> omega
  have hin : ∀ (j t co : Nat), j < c.R → t < c.len co → j * c.len co + t < c.R * c.T := by
    intro j t co hj ht
    have : (j + 1) * c.len co ≤ c.R * c.len co := Nat.mul_le_mul_right _ (by omega)
    have : c.R * c.len co ≤ c.R * c.T := Nat.mul_le_mul_left _ (hlenle co)
    rw [Nat.succ_mul] at *; omega
  have hRT : 0 < c.R * c.T := Nat.mul_pos hR hT
  have hcoeq : s.co = s'.co := by
    have e1 : s.addr / (c.R * c.T) = s.co := by
      rw [ha, Nat.mul_comm, Nat.add_assoc, Nat.mul_add_div hRT, Nat.div_eq_of_lt (by have := hin s.j s.t s.co hj ht; omega)]; simp
    have e2 : s'.addr / (c.R * c.T) = s'.co := by
      rw [ha', Nat.mul_comm, Nat.add_assoc, Nat.mul_add_div hRT, Nat.div_eq_of_lt (by have := hin s'.j s'.t s'.co hj' ht'; omega)]; simp
    rw [← e1, ← e2, he]
  refine ⟨hcoeq, ?_⟩
  rw [← hcoeq] at ht' ha'
  have hq : s.j * c.len s.co + s.t = s'.j * c.len s.co + s'.t := by omega
  have hL : 0 < c.len s.co := by omega
  have e1 : (s.j * c.len s.co + s.t) / c.len s.co = s.j := by
    rw [Nat.mul_comm, Nat.mul_add_div hL, Nat.div_eq_of_lt ht]; simp
  have e2 : (s'.j * c.len s.co + s'.t) / c.len s.co = s'.j := by
    rw [Nat.mul_comm, Nat.mul_add_div hL, Nat.div_eq_of_lt ht']; simp
  have hjj : s.j = s'.j := by rw [← e1, ← e2, hq]
  exact ⟨hjj, by rw [hjj] at hq; omega⟩

/-- RTL 的 done 恰在编号 = S·W − 1。 -/
theorem wt_done_iff (c : Cfg) (h : c.Ok) (s : St) (hi : Inv c s) : Last c s ↔ rank c s + 1 = c.S * c.W := by
  have hal := wt_addr_lt c h s hi
  obtain ⟨ht, hj, hco, hst, ha⟩ := hi
  constructor
  · rintro ⟨htl, hjl, hcl, hsl⟩
    have := addr_last_of_stripe c s ⟨ht, hj, hco, hst, ha⟩ htl hjl hcl
    simp only [rank]
    rw [← hsl, Nat.succ_mul]; omega
  · intro he
    simp only [rank] at he
    -- st·W + addr + 1 = S·W、addr < W ⇒ st = S − 1、addr = W − 1
    have hst' : s.st + 1 = c.S := by
      rcases Nat.lt_or_ge (s.st + 1) c.S with h1 | h1
      · have : (s.st + 2) * c.W ≤ c.S * c.W := Nat.mul_le_mul_right _ h1
        rw [Nat.succ_mul, Nat.succ_mul] at this; omega
      · omega
    rw [← hst', Nat.succ_mul] at he
    have haW : s.addr + 1 = c.W := by omega
    -- addr = W − 1 ⇒ 三层都到头(地址单射:拿「三层都到头」的那个状态比)
    let s' : St := ⟨c.LL - 1, c.R - 1, c.Co - 1, s.st, (c.Co - 1) * (c.R * c.T) + (c.R - 1) * c.LL + (c.LL - 1)⟩
    obtain ⟨hT, hR, hC, hLL, hLT, hS⟩ := h
    have hlenL : c.len (c.Co - 1) = c.LL := by simp [Cfg.len]; omega
    have hi' : Inv c s' := ⟨by show c.LL - 1 < c.len (c.Co - 1); omega, by show c.R - 1 < c.R; omega,
      by show c.Co - 1 < c.Co; omega, by show s.st < c.S; omega, by show _ = _; rw [hlenL]⟩
    have ha' : s'.addr + 1 = c.W := by
      show (c.Co - 1) * (c.R * c.T) + (c.R - 1) * c.LL + (c.LL - 1) + 1 = (c.Co - 1) * (c.R * c.T) + c.R * c.LL
      have : (c.R - 1) * c.LL + c.LL = c.R * c.LL := by
        have : c.R = (c.R - 1) + 1 := by omega
        conv => rhs; rw [this]
        rw [Nat.succ_mul]
      omega
    obtain ⟨e1, e2, e3⟩ := wt_row_inj c ⟨hT, hR, hC, hLL, hLT, hS⟩ s s' ⟨ht, hj, hco, hst, ha⟩ hi' (by omega)
    simp only [s'] at e1 e2 e3
    refine ⟨?_, by omega, by omega, hst'⟩
    rw [e1, hlenL]; omega

/-! ## 例子:T = 4、R = 2、Co = 2、最后一组 3 个通道、S = 2:每条读 2·4 + 2·3 = 14 行 -/

example : let c : Cfg := ⟨4, 2, 2, 3, 2⟩
    ((List.range 15).map (fun i => ((List.range i).foldl (fun s _ => step c s) init).addr)) =
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 0] := by
  decide

end WtFetch
