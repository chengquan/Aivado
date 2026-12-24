/-
  MX 算子(B5f 起在 ops/mx/)的握手一半(第三十六轮):流水里没有反压,靠入口的「信用」和几处固定的拍数保证不丢。
  原 mx_engine.v(B5f 拆成 mx_fsm / mx_dma_rd / mx_core_* / mx_post)的注释里有三条这样的说法,这里各写成模型和定理:

    ① 输出 FIFO(4 深):「只在 FIFO 至少空 2 格时收权重拍;流水里同时最多 1 拍输出在路上」—— 所以不溢出;
    ② T_max 的 FIFO:「移位量提前一拍算;要用下一行的 T_max 时,它一定已经写进去了」;
    ③ 激活缓存 abuf:「最后一块的第二次写比 Q1 晚一拍,但第一个要读它的数据拍至少再晚一拍」。

  模型只留时间:哪一拍握手、哪一拍写、哪一拍读。数值在 Mx.lean。
-/
namespace Aivado

/-! ## 1. 输出 FIFO -/

/-- cnt = FIFO 里的拍数;pend = 路上的那一拍输出还要几拍落进 FIFO(none = 路上没有);
    gap = 距上一次「收下一拍会凑满一个输出拍的权重」过了几拍。 -/
structure MxoSt where
  cnt : Nat
  pend : Option Nat
  gap : Nat
  deriving DecidableEq, Repr

/-- 一拍。D = 从收下那一拍权重到输出拍落进 FIFO 的拍数;G = 两次「凑满一个输出拍」之间至少隔几拍。
    acc = 这一拍来了一拍会凑满输出拍的权重(只有 cnt ≤ 2 而且离上一次够远才收);pop = 写回一侧取走一拍。 -/
def mxoStep (D G : Nat) (s : MxoSt) (acc pop : Bool) : MxoSt :=
  let accOk := acc && decide (s.cnt ≤ 2) && decide (G ≤ s.gap + 1)
  let cnt1 := if pop && decide (0 < s.cnt) then s.cnt - 1 else s.cnt
  let cnt2 := if s.pend = some 0 then cnt1 + 1 else cnt1
  let pend1 := match s.pend with
    | some (k + 1) => some k
    | _ => none
  { cnt := cnt2
    pend := if accOk then some (D - 1) else pend1
    gap := if accOk then 0 else s.gap + 1 }

/-- 不变式:FIFO 里不超过 3 拍;路上有一拍时 FIFO 里不超过 2 拍,而且它是不到 D 拍之前收下的。 -/
def MxoInv (D : Nat) (s : MxoSt) : Prop :=
  s.cnt ≤ 3 ∧ (∀ k, s.pend = some k → s.cnt ≤ 2 ∧ s.gap + k + 1 = D)

theorem mxo_inv_step (D G : Nat) (hD : 0 < D) (hDG : D < G) (s : MxoSt) (acc pop : Bool) (h : MxoInv D s) :
    MxoInv D (mxoStep D G s acc pop) := by
  obtain ⟨h1, h2⟩ := h
  unfold MxoInv mxoStep
  cases hp : s.pend with
  | none =>
    by_cases ha : (acc && decide (s.cnt ≤ 2) && decide (G ≤ s.gap + 1)) = true
    · simp only [ha, ↓reduceIte]
      have hc : s.cnt ≤ 2 := by
        simp only [Bool.and_eq_true, decide_eq_true_eq] at ha
        exact ha.1.2
      refine ⟨by simp; split <;> omega, ?_⟩
      intro k hk
      simp at hk
      subst hk
      refine ⟨by simp; split <;> omega, by omega⟩
    · have ha' : (acc && decide (s.cnt ≤ 2) && decide (G ≤ s.gap + 1)) = false := by simpa using ha
      simp only [ha', Bool.false_eq_true, ↓reduceIte]
      refine ⟨by simp; split <;> omega, ?_⟩
      intro k hk
      simp at hk
  | some j =>
    obtain ⟨h3, h4⟩ := h2 j hp
    have hna : (acc && decide (s.cnt ≤ 2) && decide (G ≤ s.gap + 1)) = false := by
      have : ¬ G ≤ s.gap + 1 := by omega
      simp [this]
    simp only [hna, Bool.false_eq_true, ↓reduceIte]
    cases j with
    | zero =>
      refine ⟨by simp; split <;> omega, ?_⟩
      intro k hk
      simp at hk
    | succ j' =>
      refine ⟨by simp; split <;> omega, ?_⟩
      intro k hk
      simp at hk
      subst hk
      refine ⟨by simp; split <;> omega, by omega⟩

def mxoRun (D G : Nat) (s : MxoSt) : List (Bool × Bool) → MxoSt
  | [] => s
  | (a, p) :: rest => mxoRun D G (mxoStep D G s a p) rest

/-- ★输出 FIFO 不溢出:任何输入序列下 FIFO 里最多 3 拍(深 4)。前提只有一条:D < G。 -/
theorem mxo_cnt_le_3 (D G : Nat) (hD : 0 < D) (hDG : D < G) (inp : List (Bool × Bool)) :
    (mxoRun D G ⟨0, none, G⟩ inp).cnt ≤ 3 := by
  have key : ∀ (l : List (Bool × Bool)) (s : MxoSt), MxoInv D s → MxoInv D (mxoRun D G s l) := by
    intro l
    induction l with
    | nil => intro s h; exact h
    | cons x rest ih =>
      intro s h
      obtain ⟨a, p⟩ := x
      exact ih _ (mxo_inv_step D G hD hDG s a p h)
  exact (key inp ⟨0, none, G⟩ ⟨Nat.zero_le _, by intro k hk; simp at hk⟩).1

/-- 收下一拍「会凑满输出拍」的权重时,路上没有别的输出拍(没有哪一拍会被顶掉)。 -/
theorem mxo_accept_pipe_empty (D G : Nat) (hDG : D < G) (s : MxoSt) (h : MxoInv D s)
    (hg : G ≤ s.gap + 1) : s.pend = none := by
  cases hp : s.pend with
  | none => rfl
  | some k =>
    have := (h.2 k hp).2
    omega

/-- 前提 D < G 在这个算子里成立:D = 15(引擎的流水:寄存 1 + 点积 5 + 移位 1 + 累加 1 + 转 FP16 5 + 拼拍 1 + 进 FIFO 1),
    G ≥ 32(一个输出拍 = 16 行,一行至少 1 个缩放拍 + 1 个数据拍,每拍最多收一拍)。 -/
theorem mx_group_gap (sb db : Nat) (hs : 1 ≤ sb) (hd : 1 ≤ db) : 15 < 16 * (sb + db) := by omega

/-! ## 2. T_max 的 FIFO

权重流按行排:每行先 sb 个缩放拍,再 db 个数据拍,一行 rb = sb + db 拍。t i = 第 i 拍被收下的时刻(严格递增:每拍最多收一拍)。
行 r 的 T_max 在它最后一个缩放拍收下之后 3 拍压进 FIFO(第 4 拍起读得到);
数据拍在收下之后第 5 拍取 T_max 算移位量,行的最后一个数据拍在第 6 拍把队头弹掉(第 7 拍起生效)。 -/

/-- 严格递增的时刻:相隔 j − i 个拍,时刻至少差 j − i。 -/
theorem mxt_mono (t : Nat → Nat) (ht : ∀ i, t i < t (i + 1)) : ∀ (i d : Nat), t i + d ≤ t (i + d) := by
  intro i d
  induction d with
  | zero => simp
  | succ d ih =>
    have := ht (i + d)
    show t i + (d + 1) ≤ t (i + d + 1)
    omega

/-- ★要用的时候已经写进去了:行 r 的任何一个数据拍(行内拍号 j ≥ sb)取 T_max 的那一刻(收下后第 5 拍),
    行 r 的 T_max 已经读得到(最后一个缩放拍收下后第 4 拍起)。 -/
theorem mxt_entry_ready (t : Nat → Nat) (ht : ∀ i, t i < t (i + 1)) (rb sb r j : Nat) (hs : 1 ≤ sb) (hj : sb ≤ j) :
    t (r * rb + (sb - 1)) + 4 ≤ t (r * rb + j) + 5 := by
  have h := mxt_mono t ht (r * rb + (sb - 1)) (j - (sb - 1))
  have e : r * rb + (sb - 1) + (j - (sb - 1)) = r * rb + j := by omega
  rw [e] at h
  omega

/-- ★FIFO 里最多 2 项(深 8):在任何时刻 c,「已经压进去的最新的行」r1 和「还没弹掉的最老的行」r0 最多差 1。
    压进去:行 r1 最后一个缩放拍的时刻 + 4 ≤ c;没弹掉:行 r0 最后一个数据拍的时刻 + 7 > c。 -/
theorem mxt_occupancy (t : Nat → Nat) (ht : ∀ i, t i < t (i + 1)) (sb db r0 r1 c : Nat) (hs : 1 ≤ sb) (hd : 1 ≤ db)
    (hpush : t (r1 * (sb + db) + (sb - 1)) + 4 ≤ c) (hnopop : c < t (r0 * (sb + db) + (sb + db - 1)) + 7) :
    r1 ≤ r0 + 1 := by
  apply Classical.byContradiction
  intro hcon
  have h2 : r0 + 2 ≤ r1 := by omega
  have hm : (r0 + 2) * (sb + db) ≤ r1 * (sb + db) := Nat.mul_le_mul_right _ h2
  have he : (r0 + 2) * (sb + db) = r0 * (sb + db) + 2 * (sb + db) := by rw [Nat.add_mul]
  -- 行 r0 的最后一个数据拍在行 r1 的最后一个缩放拍之前至少 sb + db + sb 个拍
  have hidx : r0 * (sb + db) + (sb + db - 1) + (sb + db + sb) ≤ r1 * (sb + db) + (sb - 1) := by omega
  have h := mxt_mono t ht (r0 * (sb + db) + (sb + db - 1)) (r1 * (sb + db) + (sb - 1) - (r0 * (sb + db) + (sb + db - 1)))
  have e : r0 * (sb + db) + (sb + db - 1) + (r1 * (sb + db) + (sb - 1) - (r0 * (sb + db) + (sb + db - 1))) =
      r1 * (sb + db) + (sb - 1) := by omega
  rw [e] at h
  omega

/-- 队头还是下一项:数据拍 B(行 r,收下的时刻 tb)在第 5 拍取 T_max。紧挨在它前面的那一拍 A(时刻 ta < tb)如果是上一行的最后一拍,
    A 在自己的第 6 拍弹队头。两者是同一拍(ta + 6 = tb + 5)当且仅当 A、B 是连着两拍收下的 —— 这时 RTL 取「下一项」;
    否则 A 的弹出早就生效了(ta + 7 ≤ tb + 5),取队头。两种情况取到的都是行 r 的那一项。 -/
theorem mxt_head_or_next (ta tb : Nat) (h : ta < tb) : ta + 6 = tb + 5 ∨ ta + 7 ≤ tb + 5 := by omega

/-- ★「取下一项」那一支在现在的权重流格式下走不到:行 r 的最后一个数据拍(时刻 ta)和行 r + 1 的第一个数据拍(时刻 tb)之间
    隔着行 r + 1 的 sb ≥ 1 个缩放拍,所以 tb ≥ ta + sb + 1 ≥ ta + 2 —— 弹出早一拍就生效了,取的永远是队头。
    (RTL 里 `tm_nx` 的提前量是多余的;把它去掉的变异 TMNEXT 是等价的,31 组对拍没有一组不同,监视器数到这一支走了 0 次。) -/
theorem mxt_next_unreachable (ta tb sb : Nat) (hs : 1 ≤ sb) (h : ta + sb < tb) : ta + 7 ≤ tb + 5 := by omega

/-! ## 3. 激活缓存 abuf 和缩放表:先写后读 -/

/-- 最后一块激活的量化在第 c 拍(Q1)结束,引擎第 c + 1 拍起才可能收权重拍(第一拍一定是缩放拍,至少 sb ≥ 1 个),
    所以第一个数据拍最早在第 c + 2 拍收下,它读 abuf 的结果在第 c + 2 拍末锁存;abuf 的最后一次写在第 c + 1 拍末。写在读之前。
    w = 第一个权重拍收下的时刻(≥ c + 1),t0 = 第一个数据拍收下的时刻(≥ w + sb)。 -/
theorem mxa_write_before_read (c w t0 sb : Nat) (hs : 1 ≤ sb) (hw : c + 1 ≤ w) (ht : w + sb ≤ t0) : c + 1 < t0 := by omega

/-- 缩放表(sa_mem)的最后一次写在第 c 拍末,第一个缩放拍最早在第 c + 1 拍读:写在读之前。 -/
theorem mxa_scale_write_before_read (c w : Nat) (hw : c + 1 ≤ w) : c < w := by omega

end Aivado
