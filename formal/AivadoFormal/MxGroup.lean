/-
MxGroup.lean —— MX 算子的多行阵列(MX_ROWS = R 行 × 64 路,2026-12-08):一组最多 R 个 token 共用一遍权重流。
  src/operator/ops/mx 里三个各自独立的计数器要对「怎么分组」意见一致:
    mx_fsm      (cn_tok, cn_r)   收哪个 token 的激活、写激活缓存的第几行;一组收齐了收一遍权重流
    mx_dma_rd   (rq_tok, rq_r)   发哪个 token 的激活读请求;一组发完了发一遍权重流
    mx_post     (w_t0, w_g, w_r) 写回:第几组、第几拍输出、组内第几个 token
  MxFlow.lean 的三条(输出 FIFO 不溢出、T_max FIFO、激活缓存先写后读)按权重拍和输出拍计时,和分组无关:
  一个输出拍(16 行)仍只推 FIFO 一次,一项里放 R 行的结果。这一页证的是分组本身。

  1. 激活侧(fsmSeg:一段 = 一个 token 的激活,或一遍权重流)
     fsm_eq_dma        mx_fsm 和 mx_dma_rd 的两种写法是同一个转移函数(DMA 多一个走不到的分支)
     seg_inv_step      不变式:tok < nt、组内行号 r = tok mod R、权重流段的 token 是组里最后一个
     seg_pass_group    一遍权重流用的那一组:起点 tok − r = ⌊tok/R⌋·R,大小 r + 1 = gnOf(起点)= min(R, nt − 起点)
     seg_run_rank      从 start 起第 i 段处在编号 i 的状态(编号 = tok + ⌊tok/R⌋ + [权重流段])
     seg_run_act       token t(< nt)的激活段就是第 t + ⌊t/R⌋ 段,写激活缓存的第 t mod R 行 —— 每个 token 恰好一段,按次序
     seg_run_last      第「总数」段是最后一段,总数 = nt + ⌈nt/R⌉:权重流一共读 ⌈nt/R⌉ 遍(R = 1 时 nt 遍)
  2. 写回侧(wStep:一次写数据握手)
     w_addr_eq         写地址 = 输出首地址 + g·组距 + (t0 + r)·token 距 —— 就是 R = 1 时 token t0 + r 第 g 拍的地址
     w_slot_eq         读输出 FIFO 一项的第 r 行;这一行放的是 token t0 + r 的结果:(t0 + r) mod R = r,和激活侧的行号一致
     w_rank_step       按 (组, 拍, 行) 的字典序编号(最后一组的行进位是 gnOf),不是最后一笔时每次 +1
     w_run_rank / w_run_last  第 i 次写处在编号 i;第 nt·OB 次正好是最后一笔(RTL 的 w_last,nonposted)
     w_rank_inj / w_token_inj  编号单射、(token, 拍) 单射 —— 「每个 (token, 拍) 恰好写一次」里的「不重」

  两侧对上:激活侧第 q 遍权重流的那一组是「起点 q·R、大小 gnOf」(seg_pass_group),按输出拍 g = 0, 1, … 推 FIFO;
  写回侧的组也是「起点 q·R(w_t0 每组 + R)、大小 gnOf」,按 (组, 拍) 的同一个字典序在组内最后一行(w_rlast)弹 FIFO。
  前提:R、nt、OB(每组的输出拍数)都 > 0;RTL 的 16 位计数不回绕(nt < 2^16)。
  没有证的:每一行数值本身(Mx.lean 的函数模型 + cosim 逐个比);R 行的数据通路宽度(cosim:run_mx.sh 在 ROWS = 1 / 8 下各 31 组逐个一致)。
-/
import AivadoFormal.GemmSched

namespace Aivado
namespace MxGroup

open GemmSched (digit_eq low_lt)

/-! ## 0. 一组的大小 -/

/-- 从 token t0 起这一组有几个 token:min(R, nt − t0)(mx_post 的 w_gn)。 -/
def gnOf (R nt t0 : Nat) : Nat := if nt - t0 < R then nt - t0 else R

theorem gnOf_le_R (R nt t0 : Nat) : gnOf R nt t0 ≤ R := by
  unfold gnOf; split <;> omega

theorem gnOf_le_left (R nt t0 : Nat) : gnOf R nt t0 ≤ nt - t0 := by
  unfold gnOf; split <;> omega

theorem gnOf_pos (R nt t0 : Nat) (hR : 0 < R) (ht : t0 < nt) : 0 < gnOf R nt t0 := by
  unfold gnOf; split <;> omega

/-- 不是最后一组(还剩的不等于这一组的大小)⇒ 这一组满 R 个,后面还有。 -/
theorem gnOf_not_last (R nt t0 : Nat) (h : ¬ nt - t0 = gnOf R nt t0) : gnOf R nt t0 = R ∧ t0 + R < nt := by
  unfold gnOf at *; split at h <;> simp_all <;> omega

/-! ## 1. 激活侧 -/

inductive Ph where
  | act   -- 收 / 发一个 token 的激活
  | wt    -- 收 / 发一遍权重流
  | idle
deriving DecidableEq

/-- (阶段, tok, r)。 -/
structure AS where
  st : Ph
  tok : Nat
  r : Nat
deriving DecidableEq

def aInit : AS := ⟨.act, 0, 0⟩

/-- 这个 token 是组里最后一个(grp_full / rq_grp_full):r = R − 1,或后面没有 token 了。 -/
def full (R nt : Nat) (s : AS) : Prop := s.r + 1 = R ∨ ¬ s.tok + 1 < nt

instance (R nt : Nat) (s : AS) : Decidable (full R nt s) := by unfold full; exact inferInstance

/-- mx_fsm 第 2 段,一段结束时(激活:act_done;权重流:最后一拍 tok_end):
    激活段:组满 → 收权重流;否则组内下一个 token。权重流段:后面还有 token → 下一组第一个;否则结束。 -/
def fsmSeg (R nt : Nat) (s : AS) : AS :=
  match s.st with
  | .act => if full R nt s then ⟨.wt, s.tok, s.r⟩ else ⟨.act, s.tok + 1, s.r + 1⟩
  | .wt => if s.tok + 1 < nt then ⟨.act, s.tok + 1, 0⟩ else ⟨.idle, s.tok, s.r⟩
  | .idle => s

/-- mx_dma_rd 第 2 段,一段的最后一笔请求发出时(照 RTL 的分支次序):
    (激活 且 组满) → 权重流;否则 后面还有 token → 激活,rq_r = (激活 ? r + 1 : 0);否则结束。 -/
def dmaSeg (R nt : Nat) (s : AS) : AS :=
  if s.st = .idle then s
  else if s.st = .act ∧ full R nt s then ⟨.wt, s.tok, s.r⟩
  else if s.tok + 1 < nt then ⟨.act, s.tok + 1, if s.st = .act then s.r + 1 else 0⟩
  else ⟨.idle, s.tok, s.r⟩

/-- ★两个计数器是同一个转移函数(DMA 那个「激活段、组不满、后面没有 token」的结束分支走不到:组不满就说明后面还有)。 -/
theorem fsm_eq_dma (R nt : Nat) (s : AS) : fsmSeg R nt s = dmaSeg R nt s := by
  obtain ⟨st, tok, r⟩ := s
  cases st <;> simp only [fsmSeg, dmaSeg, full] <;> by_cases h1 : r + 1 = R <;> by_cases h2 : tok + 1 < nt <;>
    simp [h1, h2]

/-- 不变式(没结束时):tok < nt,r = tok mod R,权重流段的 token 是组里最后一个。 -/
structure AInv (R nt : Nat) (s : AS) : Prop where
  live : s.st ≠ .idle
  tok : s.tok < nt
  r : s.r = s.tok % R
  wfull : s.st = .wt → full R nt s

/-- 最后一段:权重流段,后面没有 token。 -/
def aLast (nt : Nat) (s : AS) : Prop := s.st = .wt ∧ ¬ s.tok + 1 < nt

theorem aInv_init (R nt : Nat) (hn : 0 < nt) : AInv R nt aInit :=
  ⟨by simp [aInit], hn, by simp [aInit], by simp [aInit]⟩

/-- t mod R + 1 < R ⇒ (t + 1) mod R = t mod R + 1,⌊(t + 1)/R⌋ = ⌊t/R⌋。 -/
theorem mod_succ_lt (R t : Nat) (h : t % R + 1 < R) : (t + 1) % R = t % R + 1 ∧ (t + 1) / R = t / R := by
  have hR : 0 < R := by omega
  have e : t + 1 = R * (t / R) + (t % R + 1) := by have := Nat.div_add_mod t R; omega
  have hm : (t + 1) % R = t % R + 1 := by
    rw [e, Nat.mul_add_mod]; exact Nat.mod_eq_of_lt h
  refine ⟨hm, ?_⟩
  have h2 := Nat.div_add_mod (t + 1) R
  rw [hm] at h2
  have h3 := Nat.div_add_mod t R
  exact Nat.eq_of_mul_eq_mul_left hR (by omega)

/-- t mod R + 1 = R ⇒ (t + 1) mod R = 0,⌊(t + 1)/R⌋ = ⌊t/R⌋ + 1。 -/
theorem mod_succ_eq (R t : Nat) (h : t % R + 1 = R) : (t + 1) % R = 0 ∧ (t + 1) / R = t / R + 1 := by
  have hR : 0 < R := by omega
  have e : t + 1 = R * (t / R + 1) := by
    have := Nat.div_add_mod t R; rw [Nat.mul_succ]; omega
  refine ⟨by rw [e]; exact Nat.mul_mod_right _ _, ?_⟩
  rw [e, Nat.mul_div_cancel_left _ hR]

/-- ★不变式保持(不是最后一段时)。 -/
theorem seg_inv_step (R nt : Nat) (hR : 0 < R) (s : AS) (hi : AInv R nt s) (hl : ¬ aLast nt s) :
    AInv R nt (fsmSeg R nt s) := by
  obtain ⟨hlive, htok, hr, hwf⟩ := hi
  obtain ⟨st, tok, r⟩ := s
  simp only at hlive htok hr hwf
  cases st with
  | idle => exact absurd rfl hlive
  | act =>
    simp only [fsmSeg]
    by_cases hf : full R nt ⟨.act, tok, r⟩
    · simp only [hf, ↓reduceIte]; exact ⟨by simp, htok, hr, fun _ => hf⟩
    · simp only [hf, ↓reduceIte]
      simp only [full, not_or] at hf
      have hlt : tok % R + 1 < R := by have := Nat.mod_lt tok hR; omega
      exact ⟨by simp, by show tok + 1 < nt; omega, by simp only; rw [(mod_succ_lt R tok hlt).1, hr], by simp⟩
  | wt =>
    simp only [fsmSeg]
    have hm : tok + 1 < nt := by
      apply Classical.byContradiction; intro h; exact hl ⟨rfl, h⟩
    simp only [hm, ↓reduceIte]
    have hf := hwf rfl
    simp only [full, hm, not_true_eq_false, or_false] at hf
    exact ⟨by simp, hm, by simp only; rw [(mod_succ_eq R tok (by omega)).1], by simp⟩

/-- ★一遍权重流用的那一组:起点 tok − r 是 ⌊tok/R⌋·R,大小 r + 1 = gnOf(起点)。 -/
theorem seg_pass_group (R nt : Nat) (hR : 0 < R) (s : AS) (hi : AInv R nt s) (hw : s.st = .wt) :
    s.tok - s.r = s.tok / R * R ∧ s.r + 1 = gnOf R nt (s.tok - s.r) := by
  obtain ⟨_, htok, hr, hwf⟩ := hi
  have hf := hwf hw
  have hd := Nat.div_add_mod s.tok R
  have hlt := Nat.mod_lt s.tok hR
  have e1 : s.tok - s.r = s.tok / R * R := by rw [hr, Nat.mul_comm]; omega
  refine ⟨e1, ?_⟩
  unfold gnOf full at *
  rcases hf with h | h <;> split <;> omega

/-- 编号:tok + ⌊tok/R⌋,权重流段再 +1。 -/
def aRank (R : Nat) (s : AS) : Nat := s.tok + s.tok / R + (if s.st = .wt then 1 else 0)

/-- 总段数:nt 段激活 + ⌈nt/R⌉ 遍权重流。 -/
def aTotal (R nt : Nat) : Nat := nt + ((nt - 1) / R + 1)

/-- ★不是最后一段时,编号 +1。 -/
theorem seg_rank_step (R nt : Nat) (hR : 0 < R) (s : AS) (hi : AInv R nt s) (hl : ¬ aLast nt s) :
    aRank R (fsmSeg R nt s) = aRank R s + 1 := by
  obtain ⟨hlive, htok, hr, hwf⟩ := hi
  obtain ⟨st, tok, r⟩ := s
  simp only at hlive htok hr hwf
  cases st with
  | idle => exact absurd rfl hlive
  | act =>
    simp only [fsmSeg]
    by_cases hf : full R nt ⟨.act, tok, r⟩
    · simp only [hf, ↓reduceIte, aRank]; simp
    · simp only [hf, ↓reduceIte, aRank]
      simp only [full, not_or] at hf
      have hlt : tok % R + 1 < R := by have := Nat.mod_lt tok hR; omega
      have := (mod_succ_lt R tok hlt).2
      simp; omega
  | wt =>
    simp only [fsmSeg]
    have hm : tok + 1 < nt := by
      apply Classical.byContradiction; intro h; exact hl ⟨rfl, h⟩
    simp only [hm, ↓reduceIte, aRank]
    have hf := hwf rfl
    simp only [full, hm, not_true_eq_false, or_false] at hf
    have := (mod_succ_eq R tok (by omega)).2
    simp; omega

/-- 最后一段的编号是总数 − 1。 -/
theorem seg_last_rank (R nt : Nat) (s : AS) (hi : AInv R nt s) (hl : aLast nt s) : aRank R s + 1 = aTotal R nt := by
  obtain ⟨hw, hm⟩ := hl
  have htok := hi.tok
  have e : s.tok = nt - 1 := by omega
  simp only [aRank, aTotal, hw, ↓reduceIte, e]; omega

theorem seg_rank_lt (R nt : Nat) (s : AS) (hi : AInv R nt s) : aRank R s < aTotal R nt := by
  have htok := hi.tok
  have hd : s.tok / R ≤ (nt - 1) / R := Nat.div_le_div_right (by omega)
  unfold aRank aTotal; split <;> omega

/-- 从 start 起 i 段之后的状态。 -/
def segRun (R nt : Nat) : Nat → AS
  | 0 => aInit
  | i + 1 => fsmSeg R nt (segRun R nt i)

/-- ★从 start 起第 i 段(i < 总数)处在编号 i 的状态,不变式成立。 -/
theorem seg_run_rank (R nt : Nat) (hR : 0 < R) (hn : 0 < nt) (i : Nat) (hi : i < aTotal R nt) :
    AInv R nt (segRun R nt i) ∧ aRank R (segRun R nt i) = i := by
  induction i with
  | zero => exact ⟨aInv_init R nt hn, by simp [segRun, aRank, aInit]⟩
  | succ i ih =>
    obtain ⟨hinv, hr⟩ := ih (by omega)
    have hnl : ¬ aLast nt (segRun R nt i) := by
      intro hl; have := seg_last_rank R nt _ hinv hl; omega
    refine ⟨seg_inv_step R nt hR _ hinv hnl, ?_⟩
    show aRank R (fsmSeg R nt (segRun R nt i)) = i + 1
    rw [seg_rank_step R nt hR _ hinv hnl, hr]

/-- ★token t 的激活段是第 t + ⌊t/R⌋ 段,写激活缓存的第 t mod R 行。 -/
theorem seg_run_act (R nt : Nat) (hR : 0 < R) (t : Nat) (ht : t < nt) :
    segRun R nt (t + t / R) = ⟨.act, t, t % R⟩ := by
  induction t with
  | zero => simp [segRun, aInit]
  | succ t ih =>
    have h0 := ih (by omega)
    have hlt := Nat.mod_lt t hR
    by_cases hf : t % R + 1 < R
    · -- 组内下一个:一段之后
      have ⟨hm, hd⟩ := mod_succ_lt R t hf
      rw [hd, show t + 1 + t / R = (t + t / R) + 1 by omega, segRun, h0, hm]
      have : ¬ full R nt ⟨.act, t, t % R⟩ := by simp only [full, not_or]; omega
      simp [fsmSeg, this]
    · -- 组满:权重流一段,再下一组第一个
      have ⟨hm, hd⟩ := mod_succ_eq R t (by omega)
      rw [hd, show t + 1 + (t / R + 1) = (t + t / R) + 1 + 1 by omega, segRun, segRun, h0, hm]
      have hfu : full R nt ⟨.act, t, t % R⟩ := Or.inl (by show t % R + 1 = R; omega)
      simp [fsmSeg, hfu, ht]

/-- ★第「总数」段正好是最后一段(权重流段、后面没有 token),之后结束。 -/
theorem seg_run_last (R nt : Nat) (hR : 0 < R) (hn : 0 < nt) :
    aLast nt (segRun R nt (aTotal R nt - 1)) ∧ (segRun R nt (aTotal R nt)).st = .idle := by
  have hpos : 0 < aTotal R nt := Nat.lt_of_lt_of_le hn (Nat.le_add_right _ _)
  have ⟨hinv, hr⟩ := seg_run_rank R nt hR hn (aTotal R nt - 1) (by omega)
  have hl : aLast nt (segRun R nt (aTotal R nt - 1)) := by
    apply Classical.byContradiction
    intro hnl
    have hb := seg_rank_lt R nt _ (seg_inv_step R nt hR _ hinv hnl)
    rw [seg_rank_step R nt hR _ hinv hnl, hr] at hb
    omega
  refine ⟨hl, ?_⟩
  have e : aTotal R nt = (aTotal R nt - 1) + 1 := by omega
  rw [e, segRun]
  obtain ⟨hw, hm⟩ := hl
  generalize segRun R nt (aTotal R nt - 1) = s at hw hm
  obtain ⟨st, tok, r⟩ := s
  simp only at hw hm; subst hw
  simp [fsmSeg, hm]

/-! ## 2. 写回侧 -/

/-- 形状:R 行,nt 个 token,OB = 每个 token 的输出拍数,输出首地址、组距(out_gstride)、token 距(out_tstride)。 -/
structure WC where
  R : Nat
  nt : Nat
  OB : Nat
  base : Nat
  gs : Nat
  ts : Nat

structure WC.Ok (c : WC) : Prop where
  hR : 0 < c.R
  hn : 0 < c.nt
  hOB : 0 < c.OB

/-- 从 t0 起这一组的 token 数(w_gn)。 -/
def WC.gn (c : WC) (t0 : Nat) : Nat := gnOf c.R c.nt t0

/-- mx_post 写回的寄存器:w_t0、w_g、w_r,w_addr、w_gaddr、w_tbase。 -/
structure WS where
  t0 : Nat
  g : Nat
  r : Nat
  addr : Nat
  gaddr : Nat
  tbase : Nat

def wInit (c : WC) : WS := ⟨0, 0, 0, c.base, c.base, c.base⟩

/-- 一次写数据握手(mx_post 第 3 段 W_DAT 那一支):组内下一个 token / 这一组的下一拍 / 下一组。 -/
def wStep (c : WC) (s : WS) : WS :=
  if s.r + 1 = c.gn s.t0 then
    if s.g + 1 = c.OB then
      ⟨s.t0 + c.R, 0, 0, s.tbase + c.ts * c.R, s.tbase + c.ts * c.R, s.tbase + c.ts * c.R⟩
    else ⟨s.t0, s.g + 1, 0, s.gaddr + c.gs, s.gaddr + c.gs, s.tbase⟩
  else ⟨s.t0, s.g, s.r + 1, s.addr + c.ts, s.gaddr, s.tbase⟩

/-- 整个调用的最后一笔(w_last):最后一组、最后一拍、组内最后一个。 -/
def wLast (c : WC) (s : WS) : Prop := c.nt - s.t0 = c.gn s.t0 ∧ s.g + 1 = c.OB ∧ s.r + 1 = c.gn s.t0

structure WInv (c : WC) (s : WS) : Prop where
  t0mod : s.t0 % c.R = 0
  t0 : s.t0 < c.nt
  g : s.g < c.OB
  r : s.r < c.gn s.t0
  tb : s.tbase = c.base + s.t0 * c.ts
  ga : s.gaddr = s.tbase + s.g * c.gs
  ad : s.addr = s.gaddr + s.r * c.ts

theorem wInv_init (c : WC) (h : c.Ok) : WInv c (wInit c) :=
  ⟨by simp [wInit], h.hn, h.hOB, gnOf_pos _ _ _ h.hR h.hn, by simp [wInit], by simp [wInit], by simp [wInit]⟩

/-- ★写地址 = 首地址 + g·组距 + (t0 + r)·token 距:R = 1 时 token t0 + r 第 g 拍的地址。 -/
theorem w_addr_eq (c : WC) (s : WS) (hi : WInv c s) : s.addr = c.base + s.g * c.gs + (s.t0 + s.r) * c.ts := by
  rw [hi.ad, hi.ga, hi.tb, Nat.add_mul]; omega

/-- ★读的是 FIFO 一项的第 r 行,放的是 token t0 + r:(t0 + r) mod R = r(激活侧 token t 写第 t mod R 行)。 -/
theorem w_slot_eq (c : WC) (s : WS) (hi : WInv c s) : (s.t0 + s.r) % c.R = s.r := by
  have hr : s.r < c.R := Nat.lt_of_lt_of_le hi.r (gnOf_le_R _ _ _)
  rw [Nat.add_mod, hi.t0mod, Nat.zero_add, Nat.mod_mod, Nat.mod_eq_of_lt hr]

/-- ★不变式保持(不是最后一笔时)。 -/
theorem w_inv_step (c : WC) (h : c.Ok) (s : WS) (hi : WInv c s) (hl : ¬ wLast c s) : WInv c (wStep c s) := by
  obtain ⟨hm, ht0, hg, hr, htb, hga, had⟩ := hi
  unfold wStep
  by_cases h1 : s.r + 1 = c.gn s.t0
  · by_cases h2 : s.g + 1 = c.OB
    · have h3 : ¬ c.nt - s.t0 = c.gn s.t0 := fun h3 => hl ⟨h3, h2, h1⟩
      have ⟨_, hlt⟩ := gnOf_not_last c.R c.nt s.t0 h3
      simp only [h1, h2, ↓reduceIte]
      refine ⟨?_, hlt, h.hOB, gnOf_pos _ _ _ h.hR hlt, ?_, by simp, by simp⟩
      · rw [Nat.add_mod_right]; exact hm
      · show s.tbase + c.ts * c.R = c.base + (s.t0 + c.R) * c.ts
        rw [htb, Nat.add_mul, Nat.mul_comm c.ts]; omega
    · simp only [h1, h2, ↓reduceIte]
      refine ⟨hm, ht0, by show s.g + 1 < c.OB; omega, gnOf_pos _ _ _ h.hR ht0, htb, ?_, by simp⟩
      show s.gaddr + c.gs = s.tbase + (s.g + 1) * c.gs
      rw [hga, Nat.succ_mul]; omega
  · simp only [h1, ↓reduceIte]
    refine ⟨hm, ht0, hg, by show s.r + 1 < c.gn s.t0; omega, htb, hga, ?_⟩
    show s.addr + c.ts = s.gaddr + (s.r + 1) * c.ts
    rw [had, Nat.succ_mul]; omega

/-- 字典序编号:t0·OB + g·gn(t0) + r(t0 是 R 的倍数,前面每组 R 个 token × OB 拍)。 -/
def wRank (c : WC) (s : WS) : Nat := s.t0 * c.OB + s.g * c.gn s.t0 + s.r

/-- 写数据握手总数:nt·OB。 -/
def wTotal (c : WC) : Nat := c.nt * c.OB

/-- ★不是最后一笔时,编号 +1。 -/
theorem w_rank_step (c : WC) (h : c.Ok) (s : WS) (hl : ¬ wLast c s) :
    wRank c (wStep c s) = wRank c s + 1 := by
  unfold wStep wRank
  by_cases h1 : s.r + 1 = c.gn s.t0
  · by_cases h2 : s.g + 1 = c.OB
    · have h3 : ¬ c.nt - s.t0 = c.gn s.t0 := fun h3 => hl ⟨h3, h2, h1⟩
      have ⟨hgn, _⟩ := gnOf_not_last c.R c.nt s.t0 h3
      simp only [h1, h2, ↓reduceIte]
      have hgR : c.gn s.t0 = c.R := hgn
      rw [hgR] at h1 ⊢
      have eg : s.g = c.OB - 1 := by omega
      have eOB : c.OB * c.R = (c.OB - 1) * c.R + c.R := by
        have : c.OB = (c.OB - 1) + 1 := by have := h.hOB; omega
        conv => lhs; rw [this]
        rw [Nat.succ_mul]
      rw [eg, Nat.add_mul, Nat.mul_comm c.R c.OB]
      simp only [Nat.zero_mul, Nat.add_zero]
      omega
    · simp only [h1, h2, ↓reduceIte, Nat.succ_mul]
      omega
  · simp only [h1, ↓reduceIte]
    omega

/-- 最后一笔的编号是总数 − 1。 -/
theorem w_last_rank (c : WC) (h : c.Ok) (s : WS) (hi : WInv c s) (hl : wLast c s) : wRank c s + 1 = wTotal c := by
  obtain ⟨h3, h2, h1⟩ := hl
  have ht0 := hi.t0
  have en : c.nt = s.t0 + c.gn s.t0 := by omega
  have eg : s.g = c.OB - 1 := by omega
  have eOB : c.OB * c.gn s.t0 = (c.OB - 1) * c.gn s.t0 + c.gn s.t0 := by
    have : c.OB = (c.OB - 1) + 1 := by have := h.hOB; omega
    conv => lhs; rw [this]
    rw [Nat.succ_mul]
  unfold wRank wTotal
  rw [en, Nat.add_mul, Nat.mul_comm (c.gn s.t0) c.OB, eg]
  omega

/-- 组内编号 g·gn + r < OB·gn ≤ OB·R。 -/
theorem w_inner_lt (c : WC) (s : WS) (hi : WInv c s) : s.g * c.gn s.t0 + s.r < c.OB * c.gn s.t0 := by
  exact low_lt s.g c.OB (c.gn s.t0) s.r hi.g hi.r

theorem w_rank_lt (c : WC) (s : WS) (hi : WInv c s) : wRank c s < wTotal c := by
  have a := w_inner_lt c s hi
  have b : c.OB * c.gn s.t0 ≤ c.OB * (c.nt - s.t0) := Nat.mul_le_mul_left _ (gnOf_le_left _ _ _)
  have ht0 := hi.t0
  have e : c.nt * c.OB = s.t0 * c.OB + c.OB * (c.nt - s.t0) := by
    rw [Nat.mul_comm c.OB, ← Nat.add_mul]; congr 1; omega
  unfold wRank wTotal; omega

/-- ★编号单射:不变式之下编号相同 ⇒ (t0, g, r) 相同。 -/
theorem w_rank_inj (c : WC) (s t : WS) (hs : WInv c s) (ht : WInv c t)
    (he : wRank c s = wRank c t) : s.t0 = t.t0 ∧ s.g = t.g ∧ s.r = t.r := by
  have qs : s.t0 = s.t0 / c.R * c.R := by have := Nat.div_add_mod s.t0 c.R; rw [hs.t0mod] at this; rw [Nat.mul_comm]; omega
  have qt : t.t0 = t.t0 / c.R * c.R := by have := Nat.div_add_mod t.t0 c.R; rw [ht.t0mod] at this; rw [Nat.mul_comm]; omega
  have as := w_inner_lt c s hs
  have at' := w_inner_lt c t ht
  have bs : c.OB * c.gn s.t0 ≤ c.R * c.OB := by rw [Nat.mul_comm c.R]; exact Nat.mul_le_mul_left _ (gnOf_le_R _ _ _)
  have bt : c.OB * c.gn t.t0 ≤ c.R * c.OB := by rw [Nat.mul_comm c.R]; exact Nat.mul_le_mul_left _ (gnOf_le_R _ _ _)
  have es : s.t0 * c.OB = s.t0 / c.R * (c.R * c.OB) := by rw [← Nat.mul_assoc, ← qs]
  have et : t.t0 * c.OB = t.t0 / c.R * (c.R * c.OB) := by rw [← Nat.mul_assoc, ← qt]
  unfold wRank at he
  rw [es, et, Nat.add_assoc, Nat.add_assoc] at he
  have ⟨hq, hin⟩ := digit_eq _ _ _ _ (c.R * c.OB) (by omega) (by omega) he
  have h0 : s.t0 = t.t0 := by rw [qs, qt, hq]
  rw [h0] at hin
  have ⟨hg, hr⟩ := digit_eq s.g t.g s.r t.r (c.gn t.t0) (h0 ▸ hs.r) ht.r hin
  exact ⟨h0, hg, hr⟩

/-- ★(token, 拍) 单射:两个状态写的 token(t0 + r)和拍 g 都相同 ⇒ 是同一个状态(同一组、同一行)。 -/
theorem w_token_inj (c : WC) (s t : WS) (hs : WInv c s) (ht : WInv c t)
    (htok : s.t0 + s.r = t.t0 + t.r) (hg : s.g = t.g) : s.t0 = t.t0 ∧ s.g = t.g ∧ s.r = t.r := by
  have hr : s.r = t.r := by rw [← w_slot_eq c s hs, ← w_slot_eq c t ht, htok]
  exact ⟨by omega, hg, hr⟩

/-- 从 start 起写 i 次之后的状态。 -/
def wRun (c : WC) : Nat → WS
  | 0 => wInit c
  | i + 1 => wStep c (wRun c i)

/-- ★第 i 次写(i < nt·OB)处在编号 i 的状态,不变式成立。 -/
theorem w_run_rank (c : WC) (h : c.Ok) (i : Nat) (hi : i < wTotal c) :
    WInv c (wRun c i) ∧ wRank c (wRun c i) = i := by
  induction i with
  | zero => exact ⟨wInv_init c h, by simp [wRun, wRank, wInit]⟩
  | succ i ih =>
    obtain ⟨hinv, hr⟩ := ih (by omega)
    have hnl : ¬ wLast c (wRun c i) := by
      intro hl; have := w_last_rank c h _ hinv hl; omega
    refine ⟨w_inv_step c h _ hinv hnl, ?_⟩
    show wRank c (wStep c (wRun c i)) = i + 1
    rw [w_rank_step c h _ hnl, hr]

/-- ★第 nt·OB 次写正好是最后一笔(w_last = 1,nonposted),之前的都不是。 -/
theorem w_run_last (c : WC) (h : c.Ok) :
    wLast c (wRun c (wTotal c - 1)) ∧ ∀ i, i + 1 < wTotal c → ¬ wLast c (wRun c i) := by
  have hpos : 0 < wTotal c := Nat.mul_pos h.hn h.hOB
  have ⟨hinv, hr⟩ := w_run_rank c h (wTotal c - 1) (by omega)
  refine ⟨?_, ?_⟩
  · apply Classical.byContradiction
    intro hnl
    have hb := w_rank_lt c _ (w_inv_step c h _ hinv hnl)
    rw [w_rank_step c h _ hnl, hr] at hb
    omega
  · intro i hi hl
    have ⟨hinv', hr'⟩ := w_run_rank c h i (by omega)
    have := w_last_rank c h _ hinv' hl
    omega

/-! ## token 数寄存器(2026-12-10,前提登记表剩余假设证明)

`seg_run_rank` / `w_run_rank`(经 `WC.Ok`)要 token 数 > 0。原来在前提登记表里归为「结构:mx_fsm 起跑时把 NT = 0 钳成 1」
(人工审过)。这里把那一行 RTL 写成模型:两条循环用的 token 数是 `cfg_nt`,即 `ntReg NT`,它恒 > 0。 -/

/-- mx_fsm.v 起跑时锁存的 token 数:`cfg_nt <= (NT == 16'd0) ? 16'd1 : NT`(mx_post 的 nt 口接的也是 cfg_nt)。 -/
def ntReg (NT : Nat) : Nat := if NT = 0 then 1 else NT

/-- ★锁存的 token 数恒 > 0(对任何寄存器值 NT)。 -/
theorem ntReg_pos (NT : Nat) : 0 < ntReg NT := by
  unfold ntReg; split <;> omega

/-- NT > 0 时锁存的就是 NT(钳位只改 NT = 0 这一个值):用 `ntReg NT` 实例化不丢掉任何正的 token 数。 -/
theorem ntReg_of_pos (NT : Nat) (h : 0 < NT) : ntReg NT = NT := by
  unfold ntReg; split <;> omega

end MxGroup
end Aivado
