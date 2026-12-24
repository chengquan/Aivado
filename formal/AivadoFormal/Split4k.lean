/-
Split4k.lean —— 加速器读口的 4 KB 边界拆分器(src/soc/axi_rd_4kb_split.v)切块的那几行算式。

AXI 禁止一笔突发跨 4 KB 页。算子的读突发按字节连续排布,天然会跨页;SoC 在加速器的读出口把一笔 INCR 突发按页边界切成若干笔
(单笔在途 / 多笔在途两个分支用的是同一组算式:bound_beats、do_split、chunk_w,每发出一块 left_q 减、addr_q 加)。这里证明:

  · sp_bound_pos        起始地址按拍对齐时,到页边界至少还有一拍(所以每一块都不是空的);
  · sp_chunk_ok         一块:非空、不超过剩下的拍数、不跨页,下一块的起始地址仍然按拍对齐;
  · sp_split_beats      各块的拍数加起来正好是原来那一笔(不多不少);
  · sp_split_ok         每一块都不跨页、非空,后一块紧接着前一块的末尾(地址首尾相接);
  · sp_split_len        一笔 ≤ 256 拍的突发拆出来的每一块也 ≤ 256 拍(m_arlen_o 只有 8 位);
  · sp_unaligned_stuck  起始地址没有按拍对齐、又正好落在一页最后不足一拍的位置时,算出来的这一块是 0 拍 ——
                        RTL 里 m_arlen_o = chunk_w[7:0] − 1 = 255(发一笔 256 拍的读),left_q 不减,永远发不完。
                        所以「地址已按本级的拍对齐」这个前提(文件头里写着)是必须的,不是保险起见。

写口的拆分器 src/soc/axi_wr_4kb_split.v(2026-12-02 起接进 SoC)切块用的是同一组算式。2026-12-08 起它先按上游的 AW 判一次
s_cross = (INCR 且 addr mod 4096 + 拍数 × 每拍字节数 > 4096):不跨的直接连线、不进状态机。这里另证:

  · sp_pass_single      不跨页的那一笔,按切块算式也正好只切出它自己一块 —— 直通和「走状态机」下游看到的是同一笔;
  · sp_cross_splits     跨页的那一笔,第一块比整笔短(一定会拆)。
直通笔「和一根线逐拍相同」是时序上的性质,由 formal/cosim/run_wsplit.sh 的判据 ⑥ 查。
-/
namespace Aivado

/-- 到页边界还有几拍(bound_beats;B = 每拍字节数 = 2^LB)。 -/
def spBound (B addr : Nat) : Nat := (4096 - addr % 4096) / B

/-- 这一块的拍数(chunk_w):剩下的拍数超过到页边界的拍数就切到边界,否则就是剩下的全部。 -/
def spChunk (B addr left : Nat) : Nat := if left > spBound B addr then spBound B addr else left

/-- 把从 addr 起、left 拍的一笔突发拆成若干块(起始地址, 拍数)。fuel 只是为了让定义终止,对齐时用不完(每块至少一拍)。 -/
def spSplit (B : Nat) : Nat → Nat → Nat → List (Nat × Nat)
  | 0, _, _ => []
  | fuel + 1, addr, left =>
    if left = 0 then []
    else if spChunk B addr left = left then [(addr, left)]
    else (addr, spChunk B addr left) :: spSplit B fuel (addr + spChunk B addr left * B) (left - spChunk B addr left)

/-- 各块拍数之和。 -/
def spBeats : List (Nat × Nat) → Nat
  | [] => 0
  | (_, c) :: r => c + spBeats r

/-- 每一块:非空、不跨页;后一块的起始地址 = 前一块的起始地址 + 拍数 × 每拍字节数。 -/
def spOk (B : Nat) : List (Nat × Nat) → Prop
  | [] => True
  | (a, c) :: r => 0 < c ∧ a % 4096 + c * B ≤ 4096 ∧ (match r with | [] => True | (a', _) :: _ => a' = a + c * B) ∧ spOk B r

/-- 每拍字节数整除 4096、地址按拍对齐时,到页边界至少还有一拍,而且「到边界的拍数 × 每拍字节数」正好是到边界的字节数。 -/
theorem sp_bound_pos (B q addr : Nat) (hB : 0 < B) (hq : 4096 = B * q) (ha : addr % B = 0) :
    0 < spBound B addr ∧ spBound B addr * B = 4096 - addr % 4096 := by
  have hx : addr % 4096 % B = 0 := by
    rw [Nat.mod_mod_of_dvd addr ⟨q, hq⟩]; exact ha
  have hlt : addr % 4096 < 4096 := Nat.mod_lt _ (by omega)
  -- addr % 4096 = B * j,j < q
  have hj : addr % 4096 = B * (addr % 4096 / B) := by
    have := Nat.div_add_mod (addr % 4096) B
    omega
  have hjq : addr % 4096 / B < q := by
    apply Nat.lt_of_mul_lt_mul_left (a := B)
    rw [← hj, ← hq]; exact hlt
  have hsub : 4096 - addr % 4096 = B * (q - addr % 4096 / B) := by
    rw [Nat.mul_sub, ← hq, ← hj]
  unfold spBound
  rw [hsub, Nat.mul_div_cancel_left _ hB]
  exact ⟨by omega, Nat.mul_comm _ _⟩

/-- ★一块是对的:非空、不超过剩下的拍数、不跨页;下一块的起始地址仍然按拍对齐。 -/
theorem sp_chunk_ok (B q addr left : Nat) (hB : 0 < B) (hq : 4096 = B * q) (ha : addr % B = 0) (hl : 0 < left) :
    0 < spChunk B addr left ∧ spChunk B addr left ≤ left ∧
    addr % 4096 + spChunk B addr left * B ≤ 4096 ∧ (addr + spChunk B addr left * B) % B = 0 := by
  obtain ⟨hp, he⟩ := sp_bound_pos B q addr hB hq ha
  have hlt : addr % 4096 < 4096 := Nat.mod_lt _ (by omega)
  have hal : (addr + spChunk B addr left * B) % B = 0 := by
    rw [Nat.add_mul_mod_self_right]; exact ha
  by_cases h : left > spBound B addr
  · have e : spChunk B addr left = spBound B addr := by simp [spChunk, h]
    rw [e] at hal ⊢
    exact ⟨hp, by omega, by omega, hal⟩
  · have e : spChunk B addr left = left := by simp [spChunk, h]
    rw [e] at hal ⊢
    have hle : left * B ≤ spBound B addr * B := Nat.mul_le_mul_right B (by omega)
    exact ⟨hl, Nat.le_refl _, by omega, hal⟩

/-- ★不多不少:各块的拍数加起来正好是原来那一笔(fuel ≥ 拍数就够)。 -/
theorem sp_split_beats (B q : Nat) (hB : 0 < B) (hq : 4096 = B * q) (fuel addr left : Nat)
    (ha : addr % B = 0) (hf : left ≤ fuel) : spBeats (spSplit B fuel addr left) = left := by
  induction fuel generalizing addr left with
  | zero => have : left = 0 := by omega
            subst this; simp [spSplit, spBeats]
  | succ fuel ih =>
    by_cases hl : left = 0
    · subst hl; simp [spSplit, spBeats]
    · obtain ⟨h1, h2, _, h4⟩ := sp_chunk_ok B q addr left hB hq ha (by omega)
      by_cases hc : spChunk B addr left = left
      · simp [spSplit, hl, hc, spBeats]
      · have := ih (addr + spChunk B addr left * B) (left - spChunk B addr left) h4 (by omega)
        simp only [spSplit, hl, hc, ↓reduceIte, spBeats, this]
        omega

/-- ★每一块都不跨页、非空,后一块紧接着前一块。 -/
theorem sp_split_ok (B q : Nat) (hB : 0 < B) (hq : 4096 = B * q) (fuel addr left : Nat)
    (ha : addr % B = 0) : spOk B (spSplit B fuel addr left) := by
  induction fuel generalizing addr left with
  | zero => simp [spSplit, spOk]
  | succ fuel ih =>
    by_cases hl : left = 0
    · subst hl; simp [spSplit, spOk]
    · obtain ⟨h1, h2, h3, h4⟩ := sp_chunk_ok B q addr left hB hq ha (by omega)
      by_cases hc : spChunk B addr left = left
      · simp only [spSplit, hl, hc, ↓reduceIte, spOk]
        rw [hc] at h3
        exact ⟨by omega, h3, trivial, trivial⟩
      · have hr := ih (addr + spChunk B addr left * B) (left - spChunk B addr left) h4
        simp only [spSplit, hl, hc, ↓reduceIte, spOk]
        refine ⟨h1, h3, ?_, hr⟩
        -- 下一块(如果有)的起始地址
        cases fuel with
        | zero => simp [spSplit]
        | succ f =>
          by_cases hl2 : left - spChunk B addr left = 0
          · simp [spSplit, hl2]
          · by_cases hc2 : spChunk B (addr + spChunk B addr left * B) (left - spChunk B addr left) = left - spChunk B addr left
            · simp [spSplit, hl2, hc2]
            · simp [spSplit, hl2, hc2]

/-- 拆出来的每一块都不比原来那一笔长:原来 ≤ 256 拍,每块也 ≤ 256 拍,m_arlen_o 的 8 位放得下。 -/
theorem sp_split_len (B fuel addr left : Nat) : ∀ p ∈ spSplit B fuel addr left, p.2 ≤ left := by
  induction fuel generalizing addr left with
  | zero => intro p hp; simp [spSplit] at hp
  | succ fuel ih =>
    intro p hp
    by_cases hl : left = 0
    · simp [spSplit, hl] at hp
    · have hcl : spChunk B addr left ≤ left := by unfold spChunk; split <;> omega
      by_cases hc : spChunk B addr left = left
      · simp only [spSplit, hl, hc, ↓reduceIte, List.mem_singleton] at hp
        rw [hp]; exact Nat.le_refl _
      · simp only [spSplit, hl, hc, ↓reduceIte, List.mem_cons] at hp
        rcases hp with hp | hp
        · rw [hp]; exact hcl
        · have := ih _ _ p hp; omega

/-- 前提不能省:256 位的总线(每拍 32 字节),起始地址 4080(没有按 32 对齐,离页尾只剩 16 字节),还剩 5 拍 ——
    到边界的拍数算出来是 0,这一块是 0 拍;RTL 发出去的 arlen 是 0 − 1 = 255,而 left_q、addr_q 都不变:
    同样的状态再来一遍,永远发不完(下面第二条:给多少 fuel 就出多少个 0 拍的块)。 -/
theorem sp_unaligned_stuck :
    spChunk 32 4080 5 = 0 ∧ spSplit 32 4 4080 5 = [(4080, 0), (4080, 0), (4080, 0), (4080, 0)] := by
  decide

/-- 写拆分器的直通判定:不跨页(addr mod 4096 + left·B ≤ 4096)的一笔,切块算式只给出它自己一块。 -/
theorem sp_pass_single (B fuel addr left : Nat) (hB : 0 < B) (hl : 0 < left)
    (hfit : addr % 4096 + left * B ≤ 4096) : spSplit B (fuel + 1) addr left = [(addr, left)] := by
  have hle : left ≤ spBound B addr := by
    unfold spBound; rw [Nat.le_div_iff_mul_le hB]; omega
  have hc : spChunk B addr left = left := by
    unfold spChunk; simp [Nat.not_lt.mpr hle]
  simp [spSplit, hc, Nat.pos_iff_ne_zero.mp hl]

/-- 跨页(addr mod 4096 + left·B > 4096)的一笔,第一块比整笔短。 -/
theorem sp_cross_splits (B addr left : Nat) (hB : 0 < B)
    (hx : 4096 < addr % 4096 + left * B) : spChunk B addr left < left := by
  have hlt : spBound B addr < left := by
    unfold spBound; rw [Nat.div_lt_iff_lt_mul hB]; omega
  unfold spChunk; simp [hlt]

end Aivado
