/-
RszPipe.lean —— 位宽转换器降宽分支的多深读流水(src/operator/common/axi/axi_width_resizer.v 的 g_rd2,RD_PIPE = 1)(第五十一轮)。
  Resizer.lean(第三十四、四十一轮)做了写侧、RD_PIPE = 0 的读侧和升宽读路;这一支此前没有模型(第 7 节「AR 的转发、RD_PIPE = 1 时 RID
  取下游的那一拍没有模型」)。现在只有 aivado_acc_flat.v 的 u_rsz_out 在 `RSZ_OUT_RD_PIPE = 1` 时用它,交付的构建脚本都不定义这个宏。

「硬件模型」:三个 3 位指针 arp_wr(已收的 AR)、arp_issue(已发给下游)、arp_rd(已收完数据),4 项的 AR 队列(槽号 = 指针低 2 位);
  full = 最高位不同且低 2 位相同,unissued = issue ≠ wr,inflight = rd ≠ issue。这里用「到现在为止的累计数」表示指针(RTL 的指针 = 累计数 mod 8)。

证明的是:
  1. ptr_inv_step / ptr_*_iff   不变式 rd ≤ issue ≤ wr ≤ rd + 4;在它之下 RTL 用 3 位指针算出的 full / unissued / inflight
                                就是 wr = rd + 4 / issue < wr / rd < issue —— 最多 4 笔在途,不会多发、不会在没有 AR 的时候收数据。
  2. slot_safe                  一次 push 写的槽不是任何一笔已收未发的 AR 的槽:队列里的项在发给下游之前不会被覆盖,
                                所以下游看到的第 i 笔 AR(地址、长度、ID)就是上游的第 i 笔(fifo_order)。
  3. chunks_*                   拼宽拍:RTL 把收下的窄拍按到达次序每 RATIO 个拼一个宽拍(chunk)。下游每一笔读的窄拍连续到达、
                                拍数是 RATIO 的整数倍时,每个宽拍都只含一笔读的窄拍(chunks_aligned);
                                下游按 AXI 允许的方式把两笔不同 ID 的读数据交织返回时,一个宽拍会拼进两笔读的拍(chunks_interleave_mix)。
                                这一支的正确性依赖「下游不交织读数据」—— 交付的通路(xbar 按序 ID、仲裁器、MIG / HP 口)都满足,但 RTL 和注释都没写这条。
-/
namespace RszPipe

/-! ## 1. 三个指针 -/

structure Ptr where
  wr  : Nat
  iss : Nat
  rd  : Nat

def Inv (p : Ptr) : Prop := p.rd ≤ p.iss ∧ p.iss ≤ p.wr ∧ p.wr ≤ p.rd + 4

/-- RTL 的 3 位指针比较。 -/
def fullRTL (p : Ptr) : Bool := (p.wr / 4 % 2 != p.rd / 4 % 2) && (p.wr % 4 == p.rd % 4)
def unissuedRTL (p : Ptr) : Bool := p.iss % 8 != p.wr % 8
def inflightRTL (p : Ptr) : Bool := p.rd % 8 != p.iss % 8

theorem ptr_full_iff (p : Ptr) (h : Inv p) : fullRTL p = true ↔ p.wr = p.rd + 4 := by
  obtain ⟨h1, h2, h3⟩ := h
  simp only [fullRTL, Bool.and_eq_true, bne_iff_ne, ne_eq, beq_iff_eq]
  constructor
  · rintro ⟨ha, hb⟩; omega
  · intro e; omega

theorem ptr_unissued_iff (p : Ptr) (h : Inv p) : unissuedRTL p = true ↔ p.iss < p.wr := by
  obtain ⟨h1, h2, h3⟩ := h
  simp only [unissuedRTL, bne_iff_ne, ne_eq]
  omega

theorem ptr_inflight_iff (p : Ptr) (h : Inv p) : inflightRTL p = true ↔ p.rd < p.iss := by
  obtain ⟨h1, h2, h3⟩ := h
  simp only [inflightRTL, bne_iff_ne, ne_eq]
  omega

/-- 一拍:push = 上游 AR 握手(要 !full);issue = 下游 AR 握手(要 unissued);complete = 一笔读的最后一个宽拍收完(要 inflight)。 -/
def stepP (p : Ptr) (push issue complete : Bool) : Ptr :=
  { wr  := if push && !fullRTL p then p.wr + 1 else p.wr,
    iss := if issue && unissuedRTL p then p.iss + 1 else p.iss,
    rd  := if complete && inflightRTL p then p.rd + 1 else p.rd }

theorem ptr_inv_step (p : Ptr) (h : Inv p) (push issue complete : Bool) : Inv (stepP p push issue complete) := by
  have hf := ptr_full_iff p h
  have hu := ptr_unissued_iff p h
  have hi := ptr_inflight_iff p h
  obtain ⟨h1, h2, h3⟩ := h
  simp only [Inv, stepP]
  cases push <;> cases issue <;> cases complete <;> simp only [Bool.false_and, Bool.true_and, Bool.not_eq_true'] <;>
  (repeat' split) <;> simp_all <;> omega

/-- 槽号 = 指针低 2 位。push 写的槽(wr mod 4)不是任何一笔已收未发的项 k(issue ≤ k < wr)的槽。 -/
theorem slot_safe (p : Ptr) (h : Inv p) (hnf : fullRTL p = false) (k : Nat) (hk1 : p.iss ≤ k) (hk2 : k < p.wr) :
    p.wr % 4 ≠ k % 4 := by
  have hf := ptr_full_iff p h
  obtain ⟨h1, h2, h3⟩ := h
  have hne : p.wr ≠ p.rd + 4 := fun e => by rw [← hf] at e; simp [e] at hnf
  omega

/-- 队列内容:第 k 次 push 的内容在槽 k mod 4;一次 push 只写自己的槽。发给下游的是槽 issue mod 4 里的那一项。 -/
def push (q : Nat → α) (wr : Nat) (x : α) : Nat → α := fun s => if s = wr % 4 then x else q s

/-- 若队列里每一项 k(issue ≤ k < wr)都在自己的槽里,push 之后仍然如此、新的一项也在。所以第 i 次下游 AR 发的就是第 i 次上游 AR(FIFO)。 -/
theorem fifo_order {α : Type} (p : Ptr) (h : Inv p) (hnf : fullRTL p = false) (q : Nat → α) (src : Nat → α)
    (hq : ∀ k, p.iss ≤ k → k < p.wr → q (k % 4) = src k) (x : α) (hx : x = src p.wr) :
    ∀ k, p.iss ≤ k → k < p.wr + 1 → push q p.wr x (k % 4) = src k := by
  intro k hk1 hk2
  simp only [push]
  by_cases hkw : k = p.wr
  · subst hkw; simp [hx]
  · have hne := slot_safe p h hnf k hk1 (by omega)
    have hne' : ¬ (k % 4 = p.wr % 4) := fun e => hne e.symm
    simp only [hne', ↓reduceIte]
    exact hq k hk1 (by omega)

/-! ## 3. 拼宽拍:到达的窄拍每 R 个一组 -/

/-- 把窄拍序列每 R 个切成一个宽拍(RTL 的 r_sub / r_lo / rout_data)。 -/
def chunks (R : Nat) : List α → List (List α)
  | [] => []
  | l@(_ :: _) => if R = 0 then [l] else l.take R :: chunks R (l.drop R)
termination_by l => l.length
decreasing_by simp_all; omega

/-- 一笔读的窄拍:(读的编号, 拍号)。 -/
def burst (id n : Nat) : List (Nat × Nat) := (List.range n).map (fun k => (id, k))

/-- 下游按次序、一笔一笔地还数据,每笔 R 的整数倍拍:每个宽拍只含一笔读的拍。 -/
theorem chunks_aligned (R : Nat) (hR : 0 < R) (ids : List Nat) (m : Nat → Nat) :
    ∀ c ∈ chunks R (ids.flatMap (fun i => burst i (R * m i))), ∃ i, ∀ x ∈ c, x.1 = i := by
  induction ids with
  | nil => simp [chunks]
  | cons i ids ih =>
    -- 一笔 R·m 拍切出 m 个只含 i 的宽拍,后面接着切剩下的
    have key : ∀ (n : Nat) (rest : List (Nat × Nat)) (base : Nat),
        ∀ c ∈ chunks R ((List.range' base (R * n)).map (fun k => (i, k)) ++ rest),
        (∃ j, ∀ x ∈ c, x.1 = j) ∨ c ∈ chunks R rest := by
      intro n
      induction n with
      | zero => intro rest base c hc; right; simpa using hc
      | succ n ihn =>
        intro rest base c hc
        have hsplit : R * (n + 1) = R + R * n := by rw [Nat.mul_succ, Nat.add_comm]
        have e : List.range' base R ++ List.range' (base + R) (R * n) = List.range' base (R + R * n) := by
          simp
        rw [hsplit, ← e, List.map_append, List.append_assoc] at hc
        have hlen : ((List.range' base R).map (fun k => (i, k))).length = R := by simp
        have hne : (List.range' base R).map (fun k => (i, k)) ++
            ((List.range' (base + R) (R * n)).map (fun k => (i, k)) ++ rest) ≠ [] := by
          simp; omega
        rw [chunks.eq_def] at hc
        split at hc
        · contradiction
        · rename_i l hl
          have hR0 : ¬ R = 0 := by omega
          simp only [hR0, ↓reduceIte] at hc
          rw [← hl] at hc
          simp only [List.mem_cons] at hc
          rcases hc with hc | hc
          · left; refine ⟨i, ?_⟩
            rw [hc, List.take_append_of_le_length (by omega), List.take_of_length_le (by omega)]
            simp only [List.mem_map, List.mem_range'_1]
            rintro x ⟨k, _, rfl⟩
            rfl
          · rw [List.drop_append_of_le_length (by omega), List.drop_of_length_le (by omega), List.nil_append] at hc
            exact ihn rest (base + R) c hc
    intro c hc
    simp only [List.flatMap_cons] at hc
    have hb : burst i (R * m i) = (List.range' 0 (R * m i)).map (fun k => (i, k)) := by
      simp [burst, List.range_eq_range']
    rw [hb] at hc
    rcases key (m i) _ 0 c hc with h1 | h1
    · exact h1
    · exact ih c h1

/-- 下游把两笔读(编号 1、2)的数据交织着还(AXI4 允许不同 ID 的读数据交织):R = 2 时第一个宽拍拼进了两笔读的拍。 -/
theorem chunks_interleave_mix :
    chunks 2 [(1, 0), (2, 0), (1, 1), (2, 1)] = [[(1, 0), (2, 0)], [(1, 1), (2, 1)]] := by
  simp [chunks]

end RszPipe
