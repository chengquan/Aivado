/-
GemmSched.lean —— 矩阵乘算子(src/operator/ops/gemm)的读循环:两个读循环发生器 gemm_fsm_dat / gemm_fsm_wt
  按什么次序、什么地址读,读完是不是正好把矩阵乘要的每一块都读了一次(B5a,2026-12)。

矩阵乘 C[M,N] = A[M,K]·B[K,N]。K、N 按 TOUT 分组(k 组 K 个、n 组 N 个;这里的 K / N 指组数),M 按 TOUT 分块
(m 块 Mt = ⌈M/T⌉ 个,最后一块 len = (M−1) mod T + 1 行)。两个读循环的次序(内 → 外)都是
  块内行 row → k 组 → m 块 → n 组;
激活读循环每次握手读 A 的第 m 行的第 k 组(DAT BUF 行地址 k·M + m),权重读循环每次握手读 WT BUF 的一行,
一块 T 行 = B 的第 k 组 × 第 n 组。

「硬件模型」datStep / wtStep:照 RTL 逐字写的一次读握手(gemm_fsm_dat.v 第 1、2 段,gemm_fsm_wt.v 第 1、2 段)。
  行号 m 是寄存器:块内 +1,一遍读完回到块首 mb,一块读完 mb 跟到下一块,一个 n 组读完回 0;
  权重地址同理:逐行 +1,换 m 块回到本 n 组的起点 nb,换 n 组接着往下。

证明的是:
  1. dat_inv_step / wt_inv_step    不变式:计数都在范围内,m = 块号·T + 行、mb = 块号·T;权重地址 = (n·K + k)·T + 行、nb = n·K·T。
                                   所以每次读的 A 行是 m 块里的第 row 行(< M),DAT BUF 地址 k·M + m < K·M(dat_addr_lt);
                                   每次读的权重行正是 B 的第 (k, n) 块的第 row 行(wt_addr_eq)。
  2. dat_rank_step                 把状态按 (n, m 块, k, row) 的字典序编号(混合进位,最后一块的 row 进位是 len),
                                   每次握手编号正好 +1;最后一次握手(编号 = 总数 − 1)之后回到初始状态(dat_last_step)。
                                   于是从 start 起第 i 次握手处在编号 i 的状态(dat_run_rank):总数 N·K·M 次握手把每个 (n, m 块, k, row)
                                   按字典序走一遍,第「总数」次正好是最后一次(dat_run_last;RTL 的 done = n_wrap 就是 datLast 的条件)。
  3. dat_rank_inj                  编号是单射:不同的 (n, m 块, k, row) 编号不同 —— 「恰好一遍」里的「不重」。
  4. blk_triple_*                  两个读循环在「一遍 / 一块」的边界上,(n, m 块, k) 按同一个字典序后继前进(triSucc),
                                   所以激活的第 j 遍和权重的第 j 块是同一个 (n, m 块, k)。阵列里「第 j 遍乘的是第 j 块」见 WtSwitch.lean 的
                                   pairing_correct,按 k 组次序依次累加见 Mvm.lean 的 acc_stripe:三者合起来,一个 m 块在 n 组上累加出来的就是
                                   Σ_k A[m 块, k 组]·B[k 组, n 组]。

前提(都写在定理里):T、M、K、N 都 > 0。RTL 的 row_max = (M mod 2^log2T) − 1 在 T 是 2 的幂、M > 0 时就是 (M−1) mod T(len 的定义)。
读地址的上界:wt_addr_lt / wt_addr_lt_depth —— 起跑检查 N·K·T ≤ WT BUF 深度成立时地址不绕回(改进清单 §23)。
没有证的:DMA 把 B 的 (k, n) 块写在 WT BUF 的 (n·K + k)·T 行起(F2W 按 n 组在外写,见 gemm_dma_wt_f2w.v 的文件头);
  这一层由 cosim(formal/cosim/run_mvm.sh,结果逐个比 Lean 的 mvmOut)覆盖。
-/
namespace Aivado
namespace GemmSched

/-- 形状:T = 一组 / 一块的宽度,M = A 的行数,K / N = k 组 / n 组的个数。 -/
structure Cfg where
  T : Nat
  M : Nat
  K : Nat
  N : Nat

/-- m 块数 ⌈M/T⌉(M > 0 时)。 -/
def Cfg.Mt (c : Cfg) : Nat := (c.M - 1) / c.T + 1

/-- 第 mt 块的行数:最后一块 (M−1) mod T + 1,其余 T。 -/
def Cfg.len (c : Cfg) (mt : Nat) : Nat := if mt + 1 = c.Mt then (c.M - 1) % c.T + 1 else c.T

/-- 形状的前提。 -/
structure Cfg.Ok (c : Cfg) : Prop where
  hT : 0 < c.T
  hM : 0 < c.M
  hK : 0 < c.K
  hN : 0 < c.N

/-- M = (Mt − 1)·T + 最后一块的行数。 -/
theorem Cfg.M_split (c : Cfg) (h : c.Ok) : c.M = (c.Mt - 1) * c.T + ((c.M - 1) % c.T + 1) := by
  have := Nat.div_add_mod (c.M - 1) c.T
  have hM := h.hM
  simp only [Cfg.Mt, Nat.add_sub_cancel]
  rw [Nat.mul_comm]
  omega

theorem Cfg.len_pos (c : Cfg) (h : c.Ok) (mt : Nat) : 0 < c.len mt := by
  unfold Cfg.len; split <;> have := h.hT <;> omega

theorem Cfg.len_le (c : Cfg) (h : c.Ok) (mt : Nat) : c.len mt ≤ c.T := by
  unfold Cfg.len; split
  · have := Nat.mod_lt (c.M - 1) h.hT; omega
  · omega

/-! ## 1. 激活读循环 -/

/-- gemm_fsm_dat 的寄存器:row / k_grp / m_tile / n_grp 四个计数,行号 m,本块首行 mb。 -/
structure DS where
  row : Nat
  k : Nat
  mt : Nat
  n : Nat
  m : Nat
  mb : Nat
deriving DecidableEq

/-- start 之后的状态。 -/
def dInit : DS := ⟨0, 0, 0, 0, 0, 0⟩

/-- 一次读握手(gemm_fsm_dat.v 第 1、2 段):pass_wrap / k_wrap / tile_wrap / n_wrap 四级进位。 -/
def datStep (c : Cfg) (s : DS) : DS :=
  if s.row + 1 = c.len s.mt then
    if s.k + 1 = c.K then
      if s.mt + 1 = c.Mt then
        ⟨0, 0, 0, if s.n + 1 = c.N then 0 else s.n + 1, 0, 0⟩   -- tile_wrap:下一个 n 组从第 0 行读起
      else
        ⟨0, 0, s.mt + 1, s.n, s.m + 1, s.m + 1⟩                  -- k_wrap:下一块紧接着
    else
      ⟨0, s.k + 1, s.mt, s.n, s.mb, s.mb⟩                         -- pass_wrap:同一块再读一遍(下一个 k 组)
  else
    ⟨s.row + 1, s.k, s.mt, s.n, s.m + 1, s.mb⟩

/-- 这一拍读的 DAT BUF 行地址(gemm_dat_buf_ctrl:k·M + m)。 -/
def datAddr (c : Cfg) (s : DS) : Nat := s.k * c.M + s.m

/-- 不变式。 -/
structure DInv (c : Cfg) (s : DS) : Prop where
  row : s.row < c.len s.mt
  k : s.k < c.K
  mt : s.mt < c.Mt
  n : s.n < c.N
  mb : s.mb = s.mt * c.T
  m : s.m = s.mb + s.row

theorem dInv_init (c : Cfg) (h : c.Ok) : DInv c dInit := by
  refine ⟨Cfg.len_pos c h 0, h.hK, ?_, h.hN, by simp [dInit], by simp [dInit]⟩
  simp [Cfg.Mt, dInit]

/-- 字典序编号:n·(K·M) + mt·(K·T) + k·len(mt) + row。 -/
def datRank (c : Cfg) (s : DS) : Nat := s.n * (c.K * c.M) + s.mt * (c.K * c.T) + s.k * c.len s.mt + s.row

/-- 握手总数 N·K·M。 -/
def datTotal (c : Cfg) : Nat := c.N * (c.K * c.M)

/-- 最后一次握手的条件(RTL 的 done = n_wrap)。 -/
def datLast (c : Cfg) (s : DS) : Prop :=
  s.row + 1 = c.len s.mt ∧ s.k + 1 = c.K ∧ s.mt + 1 = c.Mt ∧ s.n + 1 = c.N

/-- ★不变式保持。 -/
theorem dat_inv_step (c : Cfg) (h : c.Ok) (s : DS) (hi : DInv c s) : DInv c (datStep c s) := by
  have hT := h.hT
  have hK := h.hK
  have hN := h.hN
  obtain ⟨hr, hk, hmt, hn, hmb, hm⟩ := hi
  have hlen : ¬ s.mt + 1 = c.Mt → c.len s.mt = c.T := fun h3 => by simp [Cfg.len, h3]
  unfold datStep
  by_cases h1 : s.row + 1 = c.len s.mt <;> by_cases h2 : s.k + 1 = c.K <;> by_cases h3 : s.mt + 1 = c.Mt <;>
    simp only [h1, h2, h3, ↓reduceIte] <;>
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩ <;> dsimp only <;>
    first
      | exact Cfg.len_pos c h _
      | omega
      | simp [Cfg.Mt]
      | (split <;> omega)
      | (have := hlen h3; rw [Nat.succ_mul]; omega)

/-- 每次读的是 A 的第 mt·T + row 行,在 A 里(< M)。 -/
theorem dat_row_lt (c : Cfg) (h : c.Ok) (s : DS) (hi : DInv c s) : s.m = s.mt * c.T + s.row ∧ s.m < c.M := by
  obtain ⟨hr, hk, hmt, hn, hmb, hm⟩ := hi
  refine ⟨by omega, ?_⟩
  have hs := Cfg.M_split c h
  unfold Cfg.len at hr
  by_cases hl : s.mt + 1 = c.Mt
  · simp only [hl, ↓reduceIte] at hr
    have : s.mt = c.Mt - 1 := by omega
    rw [hm, hmb, this]; omega
  · simp only [hl, ↓reduceIte] at hr
    have h2 : s.mt + 2 ≤ c.Mt := by omega
    have : (s.mt + 1) * c.T ≤ (c.Mt - 1) * c.T := Nat.mul_le_mul_right _ (by omega)
    rw [Nat.succ_mul] at this
    rw [hm, hmb]; omega

/-- ★DAT BUF 地址 k·M + m 落在 K·M 行之内(k 组在外、行在内的布局)。 -/
theorem dat_addr_lt (c : Cfg) (h : c.Ok) (s : DS) (hi : DInv c s) : datAddr c s < c.K * c.M := by
  have ⟨_, hmM⟩ := dat_row_lt c h s hi
  have hk := hi.k
  unfold datAddr
  have : (s.k + 1) * c.M ≤ c.K * c.M := Nat.mul_le_mul_right _ hk
  rw [Nat.succ_mul] at this
  omega

/-- 一个 n 组的最后一次握手(row、k、m 块都在末位):组内编号 + 1 = K·M。 -/
theorem dat_inner_last (c : Cfg) (h : c.Ok) (row k mt : Nat)
    (h1 : row + 1 = c.len mt) (h2 : k + 1 = c.K) (h3 : mt + 1 = c.Mt) :
    mt * (c.K * c.T) + k * c.len mt + row + 1 = c.K * c.M := by
  have hlen : c.len mt = (c.M - 1) % c.T + 1 := by simp [Cfg.len, h3]
  have hs := Cfg.M_split c h
  have hmt' : mt = c.Mt - 1 := by omega
  have e1 : c.K * c.M = c.K * (mt * c.T) + c.K * c.len mt := by
    rw [← Nat.mul_add]; congr 1; rw [hlen, hmt']; omega
  have e2 : c.K * c.len mt = k * c.len mt + c.len mt := by
    rw [← h2, Nat.succ_mul]
  have e3 : c.K * (mt * c.T) = mt * (c.K * c.T) := by rw [Nat.mul_left_comm]
  omega

/-- ★不是最后一次握手时,编号 +1。 -/
theorem dat_rank_step (c : Cfg) (h : c.Ok) (s : DS) (hi : DInv c s) (hl : ¬ datLast c s) :
    datRank c (datStep c s) = datRank c s + 1 := by
  obtain ⟨hr, hk, hmt, hn, hmb, hm⟩ := hi
  unfold datLast at hl
  unfold datStep datRank
  by_cases h1 : s.row + 1 = c.len s.mt
  · by_cases h2 : s.k + 1 = c.K
    · by_cases h3 : s.mt + 1 = c.Mt
      · -- n 组进位:这一 n 组的编号末尾 = (n+1)·K·M − 1
        have h4 : ¬ s.n + 1 = c.N := fun h4 => hl ⟨h1, h2, h3, h4⟩
        simp only [h1, h2, h3, h4, ↓reduceIte]
        have e := dat_inner_last c h s.row s.k s.mt h1 h2 h3
        simp only [Nat.zero_mul, Nat.add_zero, Nat.succ_mul]
        omega
      · -- m 块进位(不是最后一块,len = T)
        simp only [h1, h2, h3, ↓reduceIte]
        have hlen : c.len s.mt = c.T := by simp [Cfg.len, h3]
        rw [hlen] at h1 ⊢
        have hK : s.k = c.K - 1 := by omega
        rw [hK]
        have eK : c.K * c.T = (c.K - 1) * c.T + c.T := by
          have : c.K = (c.K - 1) + 1 := by have := h.hK; omega
          conv => lhs; rw [this]
          rw [Nat.add_mul, Nat.one_mul]
        simp only [Nat.zero_mul, Nat.add_zero, Nat.succ_mul]
        omega
    · -- k 组进位(同一块,len 不变)
      simp only [h1, h2, ↓reduceIte, Nat.succ_mul]
      omega
  · simp only [h1, ↓reduceIte]
    omega

/-- ★最后一次握手之后回到初始状态。 -/
theorem dat_last_step (c : Cfg) (s : DS) (hl : datLast c s) : datStep c s = dInit := by
  obtain ⟨h1, h2, h3, h4⟩ := hl
  simp [datStep, h1, h2, h3, h4, dInit]

/-- 第 mt 块之前加上这一块不超过 M。 -/
theorem dat_tile_le (c : Cfg) (h : c.Ok) (mt : Nat) (hmt : mt < c.Mt) : mt * c.T + c.len mt ≤ c.M := by
  have hs := Cfg.M_split c h
  unfold Cfg.len
  split
  · have : mt = c.Mt - 1 := by omega
    rw [this]; omega
  · have : (mt + 1) * c.T ≤ (c.Mt - 1) * c.T := Nat.mul_le_mul_right _ (by omega)
    rw [Nat.succ_mul] at this; omega

/-- 低位:k·L + row < K·L。 -/
theorem low_lt (k K L row : Nat) (hk : k < K) (hr : row < L) : k * L + row < K * L := by
  have : (k + 1) * L ≤ K * L := Nat.mul_le_mul_right _ hk
  rw [Nat.succ_mul] at this; omega

/-- 一个 n 组之内的编号 < K·M。 -/
theorem dat_inner_lt (c : Cfg) (h : c.Ok) (s : DS) (hi : DInv c s) :
    s.mt * (c.K * c.T) + s.k * c.len s.mt + s.row < c.K * c.M := by
  have a1 := low_lt s.k c.K (c.len s.mt) s.row hi.k hi.row
  have a2 := Nat.mul_le_mul_left c.K (dat_tile_le c h s.mt hi.mt)
  rw [Nat.mul_add] at a2
  have e : c.K * (s.mt * c.T) = s.mt * (c.K * c.T) := by
    rw [Nat.mul_left_comm]
  omega

theorem dat_rank_lt (c : Cfg) (h : c.Ok) (s : DS) (hi : DInv c s) : datRank c s < datTotal c := by
  have a := dat_inner_lt c h s hi
  have b : (s.n + 1) * (c.K * c.M) ≤ c.N * (c.K * c.M) := Nat.mul_le_mul_right _ hi.n
  rw [Nat.succ_mul] at b
  unfold datRank datTotal; omega

/-- 两位数相等:q·B + a = q'·B + a',a、a' < B ⇒ q = q'、a = a'。 -/
theorem digit_eq (q q' a a' B : Nat) (ha : a < B) (ha' : a' < B) (he : q * B + a = q' * B + a') :
    q = q' ∧ a = a' := by
  have hq : q = q' := by
    rcases Nat.lt_trichotomy q q' with hlt | heq | hgt
    · have : (q + 1) * B ≤ q' * B := Nat.mul_le_mul_right _ hlt
      rw [Nat.succ_mul] at this; omega
    · exact heq
    · have : (q' + 1) * B ≤ q * B := Nat.mul_le_mul_right _ hgt
      rw [Nat.succ_mul] at this; omega
  subst hq; exact ⟨rfl, by omega⟩

/-- ★编号单射:不变式之下,编号相同的两个状态四个计数相同 —— 「每个 (n, m 块, k, row) 只走一遍」里的「不重」。 -/
theorem dat_rank_inj (c : Cfg) (h : c.Ok) (s t : DS) (hs : DInv c s) (ht : DInv c t)
    (he : datRank c s = datRank c t) : s.n = t.n ∧ s.mt = t.mt ∧ s.k = t.k ∧ s.row = t.row := by
  unfold datRank at he
  have hs1 := dat_inner_lt c h s hs
  have ht1 := dat_inner_lt c h t ht
  have ⟨hn, h2⟩ := digit_eq s.n t.n _ _ (c.K * c.M) hs1 ht1 (by simpa only [Nat.add_assoc] using he)
  have hsl := low_lt s.k c.K (c.len s.mt) s.row hs.k hs.row
  have htl := low_lt t.k c.K (c.len t.mt) t.row ht.k ht.row
  have hsle := Nat.mul_le_mul_left c.K (Cfg.len_le c h s.mt)
  have htle := Nat.mul_le_mul_left c.K (Cfg.len_le c h t.mt)
  have ⟨hmt, h3⟩ := digit_eq s.mt t.mt (s.k * c.len s.mt + s.row) (t.k * c.len t.mt + t.row) (c.K * c.T)
    (by omega) (by omega) (by simpa only [Nat.add_assoc] using h2)
  have hsr := hs.row
  rw [hmt] at h3 hsr
  have ⟨hk, hr⟩ := digit_eq s.k t.k s.row t.row (c.len t.mt) hsr ht.row h3
  exact ⟨hn, hmt, hk, hr⟩

/-- 最后一次握手时编号是总数 − 1。 -/
theorem dat_last_rank (c : Cfg) (h : c.Ok) (s : DS) (hl : datLast c s) :
    datRank c s + 1 = datTotal c := by
  unfold datLast at hl
  obtain ⟨h1, h2, h3, h4⟩ := hl
  have e := dat_inner_last c h s.row s.k s.mt h1 h2 h3
  unfold datRank datTotal
  rw [← h4, Nat.succ_mul]; omega

/-- 从 start 起握手 i 次之后的状态。 -/
def datRun (c : Cfg) : Nat → DS
  | 0 => dInit
  | i + 1 => datStep c (datRun c i)

/-- ★从 start 起握手 i 次(i < 总数)之后处在编号 i 的状态,不变式成立。
    与 dat_rank_inj 合起来:前「总数」次握手把每个 (n, m 块, k, row) 按字典序恰好走一遍。 -/
theorem dat_run_rank (c : Cfg) (h : c.Ok) (i : Nat) (hi : i < datTotal c) :
    DInv c (datRun c i) ∧ datRank c (datRun c i) = i := by
  induction i with
  | zero => exact ⟨dInv_init c h, by simp [datRun, datRank, dInit]⟩
  | succ i ih =>
    obtain ⟨hinv, hr⟩ := ih (by omega)
    refine ⟨dat_inv_step c h _ hinv, ?_⟩
    have hnl : ¬ datLast c (datRun c i) := by
      intro hl
      have := dat_last_rank c h _ hl
      omega
    show datRank c (datStep c (datRun c i)) = i + 1
    rw [dat_rank_step c h _ hinv hnl, hr]

/-- ★第「总数」次握手正好是最后一次(RTL 在这一拍给 done),之后回到 start 时的状态。 -/
theorem dat_run_last (c : Cfg) (h : c.Ok) :
    datLast c (datRun c (datTotal c - 1)) ∧ datRun c (datTotal c) = dInit := by
  have hpos : 0 < datTotal c := by
    have := h.hN; have := h.hK; have := h.hM
    unfold datTotal; exact Nat.mul_pos h.hN (Nat.mul_pos h.hK h.hM)
  have ⟨hinv, hr⟩ := dat_run_rank c h (datTotal c - 1) (by omega)
  have hl : datLast c (datRun c (datTotal c - 1)) := by
    apply Classical.byContradiction
    intro hnl
    have hb := dat_rank_lt c h _ (dat_inv_step c h _ hinv)
    rw [dat_rank_step c h _ hinv hnl, hr] at hb
    omega
  refine ⟨hl, ?_⟩
  have : datTotal c = (datTotal c - 1) + 1 := by omega
  rw [this, datRun, dat_last_step c _ hl]

/-! ## 2. 权重读循环 -/

/-- gemm_fsm_wt 的寄存器:row / k_grp / m_tile / n_grp,读地址 addr,本 n 组起点 nb。 -/
structure WS where
  row : Nat
  k : Nat
  mt : Nat
  n : Nat
  addr : Nat
  nb : Nat
deriving DecidableEq

def wInit : WS := ⟨0, 0, 0, 0, 0, 0⟩

/-- 一次读握手(gemm_fsm_wt.v 第 1、2 段):一块恒 T 行。 -/
def wtStep (c : Cfg) (s : WS) : WS :=
  if s.row + 1 = c.T then
    if s.k + 1 = c.K then
      if s.mt + 1 = c.Mt then
        ⟨0, 0, 0, if s.n + 1 = c.N then 0 else s.n + 1, s.addr + 1, s.addr + 1⟩  -- tile_wrap:下一个 n 组接着放
      else
        ⟨0, 0, s.mt + 1, s.n, s.nb, s.nb⟩                                         -- k_wrap:本 n 组的块从头再读
    else
      ⟨0, s.k + 1, s.mt, s.n, s.addr + 1, s.nb⟩
  else
    ⟨s.row + 1, s.k, s.mt, s.n, s.addr + 1, s.nb⟩

/-- 不变式(最后一次握手之前):读地址 = (n·K + k)·T + row,即 B 的第 (k, n) 块的第 row 行。 -/
structure WInv (c : Cfg) (s : WS) : Prop where
  row : s.row < c.T
  k : s.k < c.K
  mt : s.mt < c.Mt
  n : s.n < c.N
  nb : s.nb = s.n * (c.K * c.T)
  addr : s.addr = s.nb + s.k * c.T + s.row

def wtLast (c : Cfg) (s : WS) : Prop := s.row + 1 = c.T ∧ s.k + 1 = c.K ∧ s.mt + 1 = c.Mt ∧ s.n + 1 = c.N

theorem wInv_init (c : Cfg) (h : c.Ok) : WInv c wInit :=
  ⟨h.hT, h.hK, by simp [Cfg.Mt, wInit], h.hN, by simp [wInit], by simp [wInit]⟩

/-- ★读地址就是 B 的第 (k, n) 块第 row 行在 WT BUF 里的位置。 -/
theorem wt_addr_eq (c : Cfg) (s : WS) (hi : WInv c s) : s.addr = (s.n * c.K + s.k) * c.T + s.row := by
  rw [hi.addr, hi.nb, Nat.add_mul, Nat.mul_assoc]

/-- ★读地址不超过一批 B 占的行数 N·K·T(N 个 n 组 × k_pad = K·T 行)。RTL 的 WT BUF 行地址只有 log2(深度) 位、不是环:
    起跑检查保证 N·K·T ≤ 深度(gemm_shell.v 的 wt_rows_need,改进清单 §23),于是地址不会被截掉高位、
    wt_addr_eq 说的位置就是 BRAM 里真实的那一行(见 wt_addr_lt_depth)。2026-12-08 以前没有这个检查,
    aw 第 33 个输出组起绕回去读到被盖掉的行。 -/
theorem wt_addr_lt (c : Cfg) (s : WS) (hi : WInv c s) : s.addr < c.N * (c.K * c.T) := by
  have h1 : s.k * c.T + s.row < (s.k + 1) * c.T := by rw [Nat.succ_mul]; have := hi.row; omega
  have h2 : (s.k + 1) * c.T ≤ c.K * c.T := Nat.mul_le_mul_right _ hi.k
  have h3 : (s.n + 1) * (c.K * c.T) ≤ c.N * (c.K * c.T) := Nat.mul_le_mul_right _ hi.n
  rw [Nat.succ_mul] at h3
  rw [hi.addr, hi.nb]
  omega

theorem wt_addr_lt_depth (c : Cfg) (s : WS) (hi : WInv c s) (D : Nat) (hD : c.N * (c.K * c.T) ≤ D) :
    s.addr % D = s.addr :=
  Nat.mod_eq_of_lt (Nat.lt_of_lt_of_le (wt_addr_lt c s hi) hD)

/-- ★不变式保持(最后一次握手除外:那之后 RTL 回到 start 状态才再用)。 -/
theorem wt_inv_step (c : Cfg) (h : c.Ok) (s : WS) (hi : WInv c s) (hl : ¬ wtLast c s) : WInv c (wtStep c s) := by
  have hT := h.hT
  have hK := h.hK
  obtain ⟨hr, hk, hmt, hn, hnb, ha⟩ := hi
  unfold wtLast at hl
  unfold wtStep
  by_cases h1 : s.row + 1 = c.T <;> by_cases h2 : s.k + 1 = c.K <;> by_cases h3 : s.mt + 1 = c.Mt
  all_goals simp only [h1, h2, h3, ↓reduceIte]
  · -- n 组进位:addr + 1 = (n+1)·K·T
    have h4 : ¬ s.n + 1 = c.N := fun h4 => hl ⟨h1, h2, h3, h4⟩
    simp only [h4, ↓reduceIte]
    have eK : c.K * c.T = s.k * c.T + c.T := by rw [← h2, Nat.succ_mul]
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩ <;> dsimp only
    · omega
    · omega
    · simp [Cfg.Mt]
    · omega
    · rw [Nat.succ_mul, ha, hnb]; omega
    · omega
  all_goals refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩ <;> dsimp only <;>
    first | omega | (rw [Nat.succ_mul]; omega)

/-! ### 2b. 权重读循环的一次运行(2026-12-10,前提登记表剩余假设证明):`WInv` 对从起跑起的每一次握手成立

`wt_addr_lt_depth` 的假设 `WInv c s` 原来在前提登记表里归为「结构:wInv_init + wt_inv_step 归纳」(人工审过,没有证明)。
`wt_inv_step` 要求这一拍不是最后一次握手(最后一次之后 RTL 回到 start 状态,模型的 wtStep 不回 wInit),所以归纳要数到
最后一次为止:和激活读循环(`dat_run_rank`)同一个办法,把状态按 (n, m 块, k, row) 的字典序编号,每次握手编号 +1,
最后一次握手的编号是总数 − 1;于是前「总数」次握手都不是最后一次之后的,不变式一路成立。 -/

/-- 一批权重读的总握手数:N 个 n 组 × Mt 个 m 块 × K 个 k 组 × 一块 T 行。 -/
def wtTotal (c : Cfg) : Nat := c.N * (c.Mt * (c.K * c.T))

/-- 状态的编号(字典序 n, m 块, k, row)。 -/
def wtRank (c : Cfg) (s : WS) : Nat := s.n * (c.Mt * (c.K * c.T)) + s.mt * (c.K * c.T) + s.k * c.T + s.row

/-- 不是最后一次握手时编号 +1。 -/
theorem wt_rank_step (c : Cfg) (s : WS) (hi : WInv c s) (hl : ¬ wtLast c s) :
    wtRank c (wtStep c s) = wtRank c s + 1 := by
  have hn := hi.n
  unfold wtLast at hl
  unfold wtStep wtRank
  by_cases h1 : s.row + 1 = c.T <;> by_cases h2 : s.k + 1 = c.K <;> by_cases h3 : s.mt + 1 = c.Mt
  all_goals simp only [h1, h2, h3, ↓reduceIte]
  · have h4 : ¬ s.n + 1 = c.N := fun h4 => hl ⟨h1, h2, h3, h4⟩
    simp only [h4, ↓reduceIte]
    have eK : c.K * c.T = s.k * c.T + c.T := by rw [← h2, Nat.succ_mul]
    have eM : c.Mt * (c.K * c.T) = s.mt * (c.K * c.T) + c.K * c.T := by rw [← h3, Nat.succ_mul]
    rw [Nat.succ_mul]
    omega
  · have eK : c.K * c.T = s.k * c.T + c.T := by rw [← h2, Nat.succ_mul]
    rw [Nat.succ_mul]
    omega
  · rw [Nat.succ_mul]; omega
  · rw [Nat.succ_mul]; omega
  all_goals omega

/-- 最后一次握手的编号是总数 − 1。 -/
theorem wt_last_rank (c : Cfg) (s : WS) (hl : wtLast c s) : wtRank c s + 1 = wtTotal c := by
  obtain ⟨h1, h2, h3, h4⟩ := hl
  have eK : c.K * c.T = s.k * c.T + c.T := by rw [← h2, Nat.succ_mul]
  have eM : c.Mt * (c.K * c.T) = s.mt * (c.K * c.T) + c.K * c.T := by rw [← h3, Nat.succ_mul]
  have eN : c.N * (c.Mt * (c.K * c.T)) = s.n * (c.Mt * (c.K * c.T)) + c.Mt * (c.K * c.T) := by
    rw [← h4, Nat.succ_mul]
  unfold wtRank wtTotal
  omega

/-- 从 start 起握手 i 次之后的状态。 -/
def wtRun (c : Cfg) : Nat → WS
  | 0 => wInit
  | i + 1 => wtStep c (wtRun c i)

/-- ★从 start 起握手 i 次(i < 总数)之后处在编号 i 的状态,不变式 `WInv` 成立 —— 「WInv 是可达状态的不变式」的证明
    (前提登记表里 `wt_addr_lt_depth` 的 `WInv` 假设由它消掉,剩下的是量词守卫 i < wtTotal)。 -/
theorem wt_run_rank (c : Cfg) (h : c.Ok) (i : Nat) (hi : i < wtTotal c) :
    WInv c (wtRun c i) ∧ wtRank c (wtRun c i) = i := by
  induction i with
  | zero => exact ⟨wInv_init c h, by simp [wtRun, wtRank, wInit]⟩
  | succ i ih =>
    obtain ⟨hinv, hr⟩ := ih (by omega)
    have hnl : ¬ wtLast c (wtRun c i) := by
      intro hl
      have := wt_last_rank c _ hl
      omega
    refine ⟨wt_inv_step c h _ hinv hnl, ?_⟩
    show wtRank c (wtStep c (wtRun c i)) = i + 1
    rw [wt_rank_step c _ hinv hnl, hr]

/-! ## 3. 两个读循环在「一遍 / 一块」的边界上同步 -/

/-- (n, m 块, k) 的字典序后继(k 最低位)。 -/
def triSucc (c : Cfg) (n mt k : Nat) : Nat × Nat × Nat :=
  if k + 1 = c.K then
    if mt + 1 = c.Mt then (if n + 1 = c.N then 0 else n + 1, 0, 0) else (n, mt + 1, 0)
  else (n, mt, k + 1)

/-- ★激活读完一遍(row 到这一块的末行)那次握手之后,(n, m 块, k) 走到字典序后继。 -/
theorem blk_triple_dat (c : Cfg) (s : DS) (h1 : s.row + 1 = c.len s.mt) :
    let s' := datStep c s
    (s'.n, s'.mt, s'.k) = triSucc c s.n s.mt s.k ∧ s'.row = 0 := by
  unfold datStep triSucc
  by_cases h2 : s.k + 1 = c.K <;> by_cases h3 : s.mt + 1 = c.Mt <;> simp [h1, h2, h3]

/-- ★权重读完一块(row = T−1)那次握手之后,(n, m 块, k) 走到同一个字典序后继。 -/
theorem blk_triple_wt (c : Cfg) (s : WS) (h1 : s.row + 1 = c.T) :
    let s' := wtStep c s
    (s'.n, s'.mt, s'.k) = triSucc c s.n s.mt s.k ∧ s'.row = 0 := by
  unfold wtStep triSucc
  by_cases h2 : s.k + 1 = c.K <;> by_cases h3 : s.mt + 1 = c.Mt <;> simp [h1, h2, h3]

/-- 块内不进位的握手不改 (n, m 块, k)。 -/
theorem blk_triple_dat_inner (c : Cfg) (s : DS) (h1 : ¬ s.row + 1 = c.len s.mt) :
    let s' := datStep c s
    (s'.n, s'.mt, s'.k) = (s.n, s.mt, s.k) ∧ s'.row = s.row + 1 := by
  simp [datStep, h1]

theorem blk_triple_wt_inner (c : Cfg) (s : WS) (h1 : ¬ s.row + 1 = c.T) :
    let s' := wtStep c s
    (s'.n, s'.mt, s'.k) = (s.n, s.mt, s.k) ∧ s'.row = s.row + 1 := by
  simp [wtStep, h1]

/-! ## 4. 宽装载:一次握手读一对行(GEMM_WT_RD_DW = 两行,2026-12-09)

gemm_fsm_wt.v 在 wt_wide 时 row / addr 每次 +2(row_inc = 2),块尾是 row = T − 2 那一次;别的进位照旧。
RTL 照这个写成 wtStep2。下面证明:T 是偶数、行号是偶数时,一次成对握手 = 硬件模型 wtStep 连走两步(wtSched2_flat),
中间那一步不会是最后一次(wt2_mid_not_last),成对握手的 done 就是第二步的 wtLast(RTL 的 done 在成对握手上给)。
于是成对读的地址序列摊平以后就是上面的 wtSched:第 1–3 节的定理(地址 = 第 (k, n) 块第 row 行、恰好一遍、和激活同步)原样适用;
成对握手读的两行是 addr 和 addr + 1(WT BUF 偶 / 奇两个 bank 同拍各读一行,见 gemm_buf.v 的 g_wt_wide_out)。
前提:T 是偶数(TOUT 是 2 的幂且 ≥ 2,交付是 16)、row 是偶数(从 0 起每次 +2,块尾回 0:wt2_row_even)。 -/

/-- 宽装载的一次读握手(gemm_fsm_wt.v,row_inc = 2)。 -/
def wtStep2 (c : Cfg) (s : WS) : WS :=
  if s.row + 2 = c.T then
    if s.k + 1 = c.K then
      if s.mt + 1 = c.Mt then
        ⟨0, 0, 0, if s.n + 1 = c.N then 0 else s.n + 1, s.addr + 2, s.addr + 2⟩
      else
        ⟨0, 0, s.mt + 1, s.n, s.nb, s.nb⟩
    else
      ⟨0, s.k + 1, s.mt, s.n, s.addr + 2, s.nb⟩
  else
    ⟨s.row + 2, s.k, s.mt, s.n, s.addr + 2, s.nb⟩

/-- ★一次成对握手 = 硬件模型连走两步。 -/
theorem wtSched2_flat (c : Cfg) (s : WS) (hT : c.T % 2 = 0) (hr : s.row % 2 = 0) :
    wtStep2 c s = wtStep c (wtStep c s) := by
  have h1 : ¬ s.row + 1 = c.T := by omega
  unfold wtStep2 wtStep
  simp only [h1, ↓reduceIte]
  all_goals
    by_cases h2 : s.row + 2 = c.T
    · have h2' : s.row + 1 + 1 = c.T := by omega
      by_cases hk : s.k + 1 = c.K <;> by_cases hm : s.mt + 1 = c.Mt <;>
        simp only [h2, h2', hk, hm, ↓reduceIte, WS.mk.injEq] <;> omega
    · have h2' : ¬ s.row + 1 + 1 = c.T := by omega
      simp only [h2, h2', ↓reduceIte, WS.mk.injEq] <;> omega

/-- ★成对握手的第一步不会是最后一次握手(最后一次要 row = T − 1,是奇数)。 -/
theorem wt2_mid_not_last (c : Cfg) (s : WS) (hT : c.T % 2 = 0) (hr : s.row % 2 = 0) : ¬ wtLast c s := by
  intro h; have := h.1; omega

/-- ★成对握手之后行号还是偶数(于是下一次握手又满足 wtSched2_flat 的前提)。 -/
theorem wt2_row_even (c : Cfg) (s : WS) (hr : s.row % 2 = 0) : (wtStep2 c s).row % 2 = 0 := by
  unfold wtStep2
  by_cases h2 : s.row + 2 = c.T <;> by_cases hk : s.k + 1 = c.K <;> by_cases hm : s.mt + 1 = c.Mt <;>
    simp only [h2, hk, hm, ↓reduceIte] <;> omega

/-- ★成对握手保持不变式(第二步不是最后一次时)。 -/
theorem wt2_inv_step (c : Cfg) (h : c.Ok) (s : WS) (hi : WInv c s) (hT : c.T % 2 = 0) (hr : s.row % 2 = 0)
    (hl : ¬ wtLast c (wtStep c s)) : WInv c (wtStep2 c s) := by
  rw [wtSched2_flat c s hT hr]
  exact wt_inv_step c h _ (wt_inv_step c h s hi (wt2_mid_not_last c s hT hr)) hl

/-- ★成对握手的地址:读的两行是 B 的第 (k, n) 块的第 row、row + 1 行(偶 / 奇两个 bank)。 -/
theorem wt2_addr_pair (c : Cfg) (s : WS) (hi : WInv c s) (hT : c.T % 2 = 0) (hr : s.row % 2 = 0) :
    s.addr = (s.n * c.K + s.k) * c.T + s.row ∧ (wtStep c s).addr = s.addr + 1 := by
  refine ⟨wt_addr_eq c s hi, ?_⟩
  have h1 : ¬ s.row + 1 = c.T := by omega
  simp [wtStep, h1]

/-- ★WT BUF 的偶 / 奇 bank:块首 (n·K + k)·T 是偶数(T 偶),所以成对握手的 addr 是偶数 —— 偶行在 bank 0、奇行在 bank 1,同拍能各读一行。 -/
theorem wt2_addr_even (c : Cfg) (s : WS) (hi : WInv c s) (hT : c.T % 2 = 0) (hr : s.row % 2 = 0) :
    s.addr % 2 = 0 := by
  rw [wt_addr_eq c s hi]
  have : (s.n * c.K + s.k) * c.T % 2 = 0 := by
    rw [Nat.mul_mod, hT, Nat.mul_zero, Nat.zero_mod]
  omega

end GemmSched
end Aivado
