/-
MxRd.lean —— MX 算子读 DMA(src/operator/ops/mx/mx_dma_rd.v)一段之内的读请求:怎么切突发、每笔的地址和拍数。
  段的次序(一组 token 的激活 → 整个权重流 → 下一组 …)在 MxGroup.lean(fsm_eq_dma / seg_run_act / seg_pass_group);
  这里补上一段里面:连续读时按 4 KB 页和 128 拍切,组距不是 32 时一拍一笔、地址按组距走(第四十七轮)。

「硬件模型」bstep:照 RTL 的 rq_hs 分支逐字写(一段内,地址 a、剩余拍数 r):
  to4k = 128 − a[11:5](到 4 KB 边界还有几拍),len = 连续 ? min(r, to4k) : 1,
  下一笔地址 = 连续 ? a + 32·len : a + 组距,剩余 r − len。一段的请求列表 bursts 就是从 (段首, 段长) 起反复 bstep 到 r = 0。

证明的是:
  1. to4k_range / blen_range    每笔 1 ~ 128 拍(len − 1 放得进 7 位字段),不超过剩下的拍数。
  2. bursts_sum                  一段各笔的拍数之和正好是段长。
  3. bursts_beats_contig         连续读:把各笔展开成逐拍地址,正好是 段首 + 32·k(k = 0 … 段长 − 1),不重不漏、按次序。
     bursts_beats_strided        组距不是 32:一拍一笔,第 g 拍在 段首 + g·组距。
  4. bursts_no_cross             段首 32 字节对齐时(连续读),每一笔都不跨 4 KB 页。
     cross_unaligned             不对齐时会跨:段首 4080、读 2 拍,第一笔 1 拍落在 4080 ~ 4111,跨过了 4096。
                                 RTL 的 to4k 只看 a[11:5],默认地址按拍对齐;起跑检查不查对齐(固件给的都对齐)。
  5. tbase_inv                   token 首地址寄存器 rq_tbase = act_base + token 号 · token 距(换 token 时加一次)。
  地址用自然数表示(不考虑 32 位回绕:交付的地址都在 4 GB 以内)。
-/
namespace MxRd

/-- 到 4 KB 边界还有几拍(RTL 的 8'd128 − rq_addr[11:5])。 -/
def to4k (a : Nat) : Nat := 128 - a % 4096 / 32

/-- 这一笔的拍数(RTL 的 rq_len)。 -/
def blen (contig : Bool) (a r : Nat) : Nat :=
  if contig then (if r < to4k a then r else to4k a) else 1

/-- 一段的请求列表(地址, 拍数);fuel 取段长就够(每笔至少 1 拍)。 -/
def bursts (contig : Bool) (g : Nat) : Nat → Nat → Nat → List (Nat × Nat)
  | 0, _, _ => []
  | f + 1, a, r =>
    if r = 0 then []
    else (a, blen contig a r) ::
      bursts contig g f (if contig then a + 32 * blen contig a r else a + g) (r - blen contig a r)

/-- 一笔展开成逐拍地址(连续读一拍 32 字节)。 -/
def expand (p : Nat × Nat) : List Nat := (List.range p.2).map (fun k => p.1 + 32 * k)

theorem to4k_range (a : Nat) : 1 ≤ to4k a ∧ to4k a ≤ 128 := by
  have : a % 4096 < 4096 := Nat.mod_lt a (by decide)
  have : a % 4096 / 32 < 128 := by omega
  simp only [to4k]
  omega

theorem blen_range (contig : Bool) (a r : Nat) (hr : 0 < r) :
    1 ≤ blen contig a r ∧ blen contig a r ≤ r ∧ blen contig a r ≤ 128 := by
  have := to4k_range a
  cases contig
  · simp only [blen, Bool.false_eq_true, ↓reduceIte]; omega
  · simp only [blen, ↓reduceIte]; split <;> omega

theorem bursts_sum (contig : Bool) (g f a r : Nat) (hf : r ≤ f) :
    ((bursts contig g f a r).map Prod.snd).sum = r := by
  induction f generalizing a r with
  | zero => have : r = 0 := by omega
            subst this; rfl
  | succ f ih =>
    simp only [bursts]
    split
    · rename_i h; simp [h]
    · rename_i h
      have hb := blen_range contig a r (by omega)
      simp only [List.map_cons, List.sum_cons]
      rw [ih _ _ (by omega)]
      omega

theorem bursts_beats_contig (f a r : Nat) (hf : r ≤ f) :
    (bursts true 0 f a r).flatMap expand = (List.range r).map (fun k => a + 32 * k) := by
  induction f generalizing a r with
  | zero => have : r = 0 := by omega
            subst this; rfl
  | succ f ih =>
    simp only [bursts]
    split
    · rename_i h; subst h; rfl
    · rename_i h
      have hb := blen_range true a r (by omega)
      simp only [List.flatMap_cons, ↓reduceIte]
      rw [ih _ _ (by omega)]
      have hsplit : r = blen true a r + (r - blen true a r) := by omega
      conv => rhs; rw [hsplit, List.range_add]
      simp only [expand, List.map_append, List.map_map]
      congr 1
      apply List.map_congr_left
      intro k _
      simp only [Function.comp, Nat.mul_add]
      omega

theorem bursts_beats_strided (g f a r : Nat) (hf : r ≤ f) :
    bursts false g f a r = (List.range r).map (fun k => (a + g * k, 1)) := by
  induction f generalizing a r with
  | zero => have : r = 0 := by omega
            subst this; rfl
  | succ f ih =>
    simp only [bursts]
    split
    · rename_i h; subst h; rfl
    · rename_i h
      simp only [blen, Bool.false_eq_true, ↓reduceIte]
      rw [ih _ _ (by omega)]
      have hsplit : r = 1 + (r - 1) := by omega
      conv => rhs; rw [hsplit, List.range_add]
      simp only [List.range_one, List.map_cons, List.singleton_append, List.map_map,
        Nat.mul_zero, Nat.add_zero]
      congr 1
      apply List.map_congr_left
      intro k _
      simp only [Function.comp, Prod.mk.injEq, and_true]
      rw [Nat.mul_add, Nat.mul_one]
      omega

/-- 一笔 (a, l) 不跨 4 KB 页:首拍和末拍在同一页。 -/
def samePage (p : Nat × Nat) : Prop := p.1 / 4096 = (p.1 + 32 * p.2 - 1) / 4096

theorem burst_no_cross (a l : Nat) (ha : a % 32 = 0) (hl1 : 1 ≤ l) (hl : l ≤ to4k a) : samePage (a, l) := by
  simp only [samePage, to4k] at *
  have e1 := Nat.div_add_mod a 4096
  have e2 := Nat.div_add_mod (a % 4096) 32
  have hm : a % 4096 % 32 = 0 := by
    rw [Nat.mod_mod_of_dvd a (by decide : 32 ∣ 4096)]; exact ha
  have hlt : a % 4096 < 4096 := Nat.mod_lt a (by decide)
  -- a = 4096·q + 32·m,m + l ≤ 128
  apply Nat.div_eq_of_lt_le
  · omega
  · omega

theorem bursts_no_cross (f a r : Nat) (ha : a % 32 = 0) :
    ∀ p ∈ bursts true 0 f a r, samePage p := by
  induction f generalizing a r with
  | zero => simp [bursts]
  | succ f ih =>
    simp only [bursts]
    split
    · simp
    · rename_i h
      intro p hp
      simp only [List.mem_cons] at hp
      rcases hp with hp | hp
      · subst hp
        have hb := blen_range true a r (by omega)
        apply burst_no_cross a _ ha hb.1
        simp only [blen, ↓reduceIte]; split <;> omega
      · simp only [↓reduceIte] at hp
        exact ih _ _ (by omega) p hp

/-- 不对齐会跨页:段首 4080(不是 32 的倍数)、连续读 2 拍,第一笔 1 拍覆盖 4080 ~ 4111。 -/
theorem cross_unaligned : bursts true 0 2 4080 2 = [(4080, 1), (4112, 1)] ∧ ¬ samePage (4080, 1) := by
  refine ⟨by decide, ?_⟩
  simp only [samePage]
  decide

/-! ## token 首地址 -/

/-- RTL 的 rq_tbase:go 时 = act_base,每换一个 token 加一次 act_tstride。 -/
def tbase (act_base tstride : Nat) : Nat → Nat
  | 0 => act_base
  | t + 1 => tbase act_base tstride t + tstride

theorem tbase_inv (act_base tstride t : Nat) : tbase act_base tstride t = act_base + t * tstride := by
  induction t with
  | zero => simp [tbase]
  | succ t ih => simp only [tbase, ih, Nat.succ_mul]; omega

end MxRd
