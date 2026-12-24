/-
DmaNest.lean —— 公共 DMA 的地址循环(src/operator/common/dma/common_dma_nest.v)和它在读 / 写 DMA 里定出的命令长度
  (common_dma_rd.v、common_dma_wr.v)。B5c 起各算子(elem、filter、gemm 激活、softmax、ln、chpool、pool、conv 的 BN / 残差 /
  写回)的读写命令都由这一个模块排,此前没有模型(formal/README.md 第 7 节「没有模型、靠数值对拍守」的计数器链和读写地址)。

「硬件模型」nstep:照 RTL 逐字写的一步(step 那拍)。层按 内 → 外 排成一张表,每层是 (次数 r, 步长 s),状态是每层的 (cnt, bias):
  · 最内层总是走一步(carry[0] = step);一层「到了最后一次」(cnt + 1 = r)就回 (0, 0) 并把进位交给外面一层;
  · 没到最后一次就 cnt + 1、bias + s(32 位加法,回绕),外面各层不动(carry 断了)。
  突发层的「次数」= ⌈W / BL⌉、步长 = BL · PIX_BYTES,在 bRad / bLen 里单独写(RTL 的 last_cnt = (W − 1) >> log2 BL)。

证明的是:
  1. nest_inv_step     不变式:cnt < r、bias = cnt · s (mod 2^32)。所以 ofs = Σ bias (mod 2^32) = Σ cnt · s (mod 2^32)(nest_ofs_eq)。
  2. nest_rank_step    把状态按混合进位编号(rank = c0 + r0·(c1 + r1·(…))),每一步编号正好 +1;
     nest_last_step    所有层都到最后一次(allLast,即 RTL 的 last_all)时这一步回到全 0(和 clr 之后一样)。
     nest_last_iff     不变式下 allLast ⇔ 编号 = 总数 − 1:last_all(读 DMA 的 done、写 DMA 的 nonposted)恰好在最后一条命令上。
  3. nest_run_rank     从 clr 起第 i 条命令(i < 总数)处在编号 i 的状态,第「总数」步之后回到全 0(nest_run_wrap);
     nest_rank_inj     编号是单射 —— 每个 (c0, c1, …) 组合恰好发一次,次序是字典序(内层变得最快)。
  4. burst_*           突发层:一行 W 拍切成 ⌈W/BL⌉ 条,前面每条 BL 拍、最后一条 (W − 1) mod BL + 1 拍;
                       各条的拍数之和正好 W(burst_cover),一行里第 k 拍落在第 k / BL 条的第 k mod BL 拍(burst_beat),不重不漏。
                       RTL 的写法(>> 和 & (BL − 1))在 BL = 2^k 时就是这里的 / 和 mod(burst_rtl_rad、burst_rtl_tail)。
  5. rtl_radix         端口 lvl_n 是 CW 位、RTL 比较的是 cnt == n − 1(CW 位减法):真正的次数是 ((n − 1) mod 2^CW) + 1。
                       n = 0 时这是 2^CW(rtl_radix_zero)—— RTL 注释说的「次数为 0 循环不结束」不对:它走 2^CW 次就结束,
                       地址一路往后加(每层 65536 步)。见 docs/Lean查出并解决的问题.md。
-/
namespace DmaNest

/-- 一层:(次数 r, 步长 s);状态:(cnt, bias)。 -/
abbrev Lv := Nat × Nat
abbrev St := Nat × Nat

def M32 : Nat := 2 ^ 32

/-- 一步(step 那拍)。 -/
def nstep : List Lv → List St → List St
  | (r, s) :: ls, (c, b) :: cs =>
      if c + 1 = r then (0, 0) :: nstep ls cs else (c + 1, (b + s) % M32) :: cs
  | _, _ => []

/-- clr 之后的状态:各层 (0, 0)。 -/
def zeros : List Lv → List St
  | [] => []
  | _ :: ls => (0, 0) :: zeros ls

/-- 不变式:形状对得上、cnt < r、bias = cnt · s (mod 2^32)。 -/
def Inv : List Lv → List St → Prop
  | [], [] => True
  | (r, s) :: ls, (c, b) :: cs => c < r ∧ b = c * s % M32 ∧ Inv ls cs
  | _, _ => False

/-- 所有层都到了最后一次(RTL 的 last_all = &last)。 -/
def allLast : List Lv → List St → Prop
  | [], [] => True
  | (r, _) :: ls, (c, _) :: cs => c + 1 = r ∧ allLast ls cs
  | _, _ => False

/-- 混合进位编号(最内层是最低位)。 -/
def rank : List Lv → List St → Nat
  | (r, _) :: ls, (c, _) :: cs => c + r * rank ls cs
  | _, _ => 0

/-- 一次运算的命令总数 = 各层次数之积。 -/
def tot : List Lv → Nat
  | [] => 1
  | (r, _) :: ls => r * tot ls

/-- 各层次数都 > 0。 -/
def Pos : List Lv → Prop
  | [] => True
  | (r, _) :: ls => 0 < r ∧ Pos ls

/-- 命令偏移 ofs = Σ bias(32 位)。 -/
def bsum : List St → Nat
  | [] => 0
  | (_, b) :: cs => b + bsum cs

/-- 规格里的偏移 Σ cnt · s。 -/
def csum : List Lv → List St → Nat
  | (_, s) :: ls, (c, _) :: cs => c * s + csum ls cs
  | _, _ => 0

def ofs (st : List St) : Nat := bsum st % M32

theorem nest_inv_zeros (ls : List Lv) (h : Pos ls) : Inv ls (zeros ls) := by
  induction ls with
  | nil => trivial
  | cons l ls ih =>
    obtain ⟨r, s⟩ := l
    simp only [Pos] at h
    simp only [zeros, Inv]
    exact ⟨h.1, by simp, ih h.2⟩

theorem nest_inv_pos (ls : List Lv) (st : List St) (h : Inv ls st) : Pos ls := by
  induction ls generalizing st with
  | nil => trivial
  | cons l ls ih =>
    obtain ⟨r, s⟩ := l
    cases st with
    | nil => simp [Inv] at h
    | cons x cs =>
      obtain ⟨c, b⟩ := x
      simp only [Inv] at h
      exact ⟨by omega, ih cs h.2.2⟩

theorem nest_inv_step (ls : List Lv) (st : List St) (h : Inv ls st) : Inv ls (nstep ls st) := by
  induction ls generalizing st with
  | nil =>
    cases st with
    | nil => simp [nstep, Inv]
    | cons x cs => simp [Inv] at h
  | cons l ls ih =>
    obtain ⟨r, s⟩ := l
    cases st with
    | nil => simp [Inv] at h
    | cons x cs =>
      obtain ⟨c, b⟩ := x
      simp only [Inv] at h
      obtain ⟨hc, hb, hr⟩ := h
      simp only [nstep]
      split
      · simp only [Inv]
        exact ⟨by omega, by simp, ih cs hr⟩
      · refine ⟨by omega, ?_, hr⟩
        rw [hb, Nat.add_mul, Nat.one_mul, Nat.mod_add_mod]

theorem nest_rank_step (ls : List Lv) (st : List St) (h : Inv ls st) (hl : ¬ allLast ls st) :
    rank ls (nstep ls st) = rank ls st + 1 := by
  induction ls generalizing st with
  | nil =>
    cases st with
    | nil => simp [allLast] at hl
    | cons x cs => simp [Inv] at h
  | cons l ls ih =>
    obtain ⟨r, s⟩ := l
    cases st with
    | nil => simp [Inv] at h
    | cons x cs =>
      obtain ⟨c, b⟩ := x
      simp only [Inv] at h
      obtain ⟨hc, _, hr⟩ := h
      simp only [nstep]
      split
      · rename_i hlast
        have hl' : ¬ allLast ls cs := fun ha => hl ⟨hlast, ha⟩
        simp only [rank]
        rw [ih cs hr hl', Nat.mul_add, Nat.mul_one]
        omega
      · simp only [rank]
        omega

theorem nest_last_step (ls : List Lv) (st : List St) (hl : allLast ls st) : nstep ls st = zeros ls := by
  induction ls generalizing st with
  | nil =>
    cases st with
    | nil => rfl
    | cons x cs => simp [allLast] at hl
  | cons l ls ih =>
    obtain ⟨r, s⟩ := l
    cases st with
    | nil => simp [allLast] at hl
    | cons x cs =>
      obtain ⟨c, b⟩ := x
      simp only [allLast] at hl
      simp [nstep, zeros, hl.1, ih cs hl.2]

theorem nest_rank_zeros (ls : List Lv) : rank ls (zeros ls) = 0 := by
  induction ls with
  | nil => rfl
  | cons l ls ih =>
    obtain ⟨r, s⟩ := l
    simp [zeros, rank, ih]

theorem nest_rank_lt (ls : List Lv) (st : List St) (h : Inv ls st) : rank ls st < tot ls := by
  induction ls generalizing st with
  | nil =>
    cases st with
    | nil => simp [rank, tot]
    | cons x cs => simp [Inv] at h
  | cons l ls ih =>
    obtain ⟨r, s⟩ := l
    cases st with
    | nil => simp [Inv] at h
    | cons x cs =>
      obtain ⟨c, b⟩ := x
      simp only [Inv] at h
      obtain ⟨hc, _, hr⟩ := h
      have := ih cs hr
      simp only [rank, tot]
      -- c + r·q < r·T  ⇐  c < r,  q + 1 ≤ T
      have h2 : r * (rank ls cs + 1) ≤ r * tot ls := Nat.mul_le_mul_left r this
      rw [Nat.mul_add, Nat.mul_one] at h2
      omega

theorem nest_last_rank (ls : List Lv) (st : List St) (h : Inv ls st) (hl : allLast ls st) :
    rank ls st + 1 = tot ls := by
  induction ls generalizing st with
  | nil =>
    cases st with
    | nil => simp [rank, tot]
    | cons x cs => simp [Inv] at h
  | cons l ls ih =>
    obtain ⟨r, s⟩ := l
    cases st with
    | nil => simp [Inv] at h
    | cons x cs =>
      obtain ⟨c, b⟩ := x
      simp only [Inv] at h
      simp only [allLast] at hl
      have := ih cs h.2.2 hl.2
      simp only [rank, tot]
      rw [← this, Nat.mul_add, Nat.mul_one]
      omega

/-- 编号 = 总数 − 1 的状态就是所有层都到了最后一次。 -/
theorem nest_rank_last (ls : List Lv) (st : List St) (h : Inv ls st) (he : rank ls st + 1 = tot ls) :
    allLast ls st := by
  induction ls generalizing st with
  | nil =>
    cases st with
    | nil => trivial
    | cons x cs => simp [Inv] at h
  | cons l ls ih =>
    obtain ⟨r, s⟩ := l
    cases st with
    | nil => simp [Inv] at h
    | cons x cs =>
      obtain ⟨c, b⟩ := x
      simp only [Inv] at h
      obtain ⟨hc, _, hr⟩ := h
      have hlt := nest_rank_lt ls cs hr
      simp only [rank, tot] at he
      -- c + r·q + 1 = r·T,c < r,q < T  ⇒  q + 1 = T 且 c + 1 = r
      have hq : rank ls cs + 1 = tot ls := by
        rcases Nat.lt_or_ge (rank ls cs + 1) (tot ls) with h1 | h1
        · have h3 : r * (rank ls cs + 2) ≤ r * tot ls := Nat.mul_le_mul_left r h1
          rw [Nat.mul_add] at h3
          omega
        · omega
      refine ⟨?_, ih cs hr hq⟩
      rw [← hq, Nat.mul_add, Nat.mul_one] at he
      omega

theorem nest_last_iff (ls : List Lv) (st : List St) (h : Inv ls st) :
    allLast ls st ↔ rank ls st + 1 = tot ls :=
  ⟨nest_last_rank ls st h, nest_rank_last ls st h⟩

/-- 从 clr 起走 i 步后的状态。 -/
def nrun (ls : List Lv) : Nat → List St
  | 0 => zeros ls
  | i + 1 => nstep ls (nrun ls i)

theorem nest_run_rank (ls : List Lv) (hp : Pos ls) (i : Nat) (hi : i < tot ls) :
    Inv ls (nrun ls i) ∧ rank ls (nrun ls i) = i := by
  induction i with
  | zero => exact ⟨nest_inv_zeros ls hp, nest_rank_zeros ls⟩
  | succ i ih =>
    obtain ⟨hinv, hr⟩ := ih (by omega)
    have hnl : ¬ allLast ls (nrun ls i) := by
      intro ha
      have := nest_last_rank ls _ hinv ha
      omega
    exact ⟨nest_inv_step ls _ hinv, by simp only [nrun]; rw [nest_rank_step ls _ hinv hnl, hr]⟩

/-- 第「总数」步之后回到 clr 之后的状态:一次运算正好 tot 条命令,下一次从头开始。 -/
theorem nest_run_wrap (ls : List Lv) (hp : Pos ls) : nrun ls (tot ls) = zeros ls := by
  have ht : 0 < tot ls := by
    have := nest_rank_lt ls _ (nest_inv_zeros ls hp)
    omega
  obtain ⟨hinv, hr⟩ := nest_run_rank ls hp (tot ls - 1) (by omega)
  have hl : allLast ls (nrun ls (tot ls - 1)) := nest_rank_last ls _ hinv (by omega)
  have : tot ls = (tot ls - 1) + 1 := by omega
  rw [this]
  simp only [nrun]
  exact nest_last_step ls _ hl

/-- 只有最后一条命令带 last_all(读 DMA 的 done、写 DMA 的 nonposted)。 -/
theorem nest_run_last (ls : List Lv) (hp : Pos ls) (i : Nat) (hi : i < tot ls) :
    allLast ls (nrun ls i) ↔ i + 1 = tot ls := by
  obtain ⟨hinv, hr⟩ := nest_run_rank ls hp i hi
  rw [nest_last_iff ls _ hinv, hr]

/-- 编号是单射:不变式下编号相同的两个状态,各层的 cnt 相同(bias 由不变式跟着相同)。 -/
theorem nest_rank_inj (ls : List Lv) (st st' : List St) (h : Inv ls st) (h' : Inv ls st')
    (he : rank ls st = rank ls st') : st = st' := by
  induction ls generalizing st st' with
  | nil =>
    cases st with
    | nil => cases st' with
      | nil => rfl
      | cons _ _ => simp [Inv] at h'
    | cons _ _ => simp [Inv] at h
  | cons l ls ih =>
    obtain ⟨r, s⟩ := l
    cases st with
    | nil => simp [Inv] at h
    | cons x cs =>
      cases st' with
      | nil => simp [Inv] at h'
      | cons x' cs' =>
        obtain ⟨c, b⟩ := x
        obtain ⟨c', b'⟩ := x'
        simp only [Inv] at h h'
        obtain ⟨hc, hb, hr⟩ := h
        obtain ⟨hc', hb', hr'⟩ := h'
        simp only [rank] at he
        -- c + r·q = c' + r·q',c, c' < r  ⇒  c = c'、q = q'
        have hcq : c = c' ∧ rank ls cs = rank ls cs' := by
          have e1 : (c + r * rank ls cs) % r = c := by
            rw [Nat.add_mul_mod_self_left]; exact Nat.mod_eq_of_lt hc
          have e2 : (c' + r * rank ls cs') % r = c' := by
            rw [Nat.add_mul_mod_self_left]; exact Nat.mod_eq_of_lt hc'
          have hcc : c = c' := by rw [← e1, ← e2, he]
          refine ⟨hcc, ?_⟩
          subst hcc
          have : r * rank ls cs = r * rank ls cs' := by omega
          exact Nat.eq_of_mul_eq_mul_left (by omega) this
        obtain ⟨hcc, hq⟩ := hcq
        subst hcc
        rw [ih cs cs' hr hr' hq, hb, hb']

/-- 命令的偏移:Σ bias (mod 2^32) = Σ cnt · s (mod 2^32)。 -/
theorem nest_bsum_mod (ls : List Lv) (st : List St) (h : Inv ls st) :
    bsum st % M32 = csum ls st % M32 := by
  induction ls generalizing st with
  | nil =>
    cases st with
    | nil => rfl
    | cons x cs => simp [Inv] at h
  | cons l ls ih =>
    obtain ⟨r, s⟩ := l
    cases st with
    | nil => simp [Inv] at h
    | cons x cs =>
      obtain ⟨c, b⟩ := x
      simp only [Inv] at h
      obtain ⟨_, hb, hr⟩ := h
      simp only [bsum, csum]
      rw [Nat.add_mod, ih cs hr, hb, Nat.mod_mod, ← Nat.add_mod]

theorem nest_ofs_eq (ls : List Lv) (st : List St) (h : Inv ls st) : ofs st = csum ls st % M32 :=
  nest_bsum_mod ls st h

/-! ## 突发层:一行 W 拍按 BL 拍一条切 -/

/-- 突发层的次数 ⌈W / BL⌉(W > 0)。 -/
def bRad (W BL : Nat) : Nat := (W - 1) / BL + 1

/-- 第 d 条突发的 len 字段(拍数 − 1):最后一条 (W − 1) mod BL,其余 BL − 1。 -/
def bLen (W BL d : Nat) : Nat := if d + 1 = bRad W BL then (W - 1) % BL else BL - 1

/-- 前 n 条突发的拍数之和。 -/
def bBeats (W BL : Nat) : Nat → Nat
  | 0 => 0
  | n + 1 => bBeats W BL n + (bLen W BL n + 1)

theorem burst_prefix (W BL n : Nat) (hB : 0 < BL) (hn : n < bRad W BL) : bBeats W BL n = n * BL := by
  induction n with
  | zero => simp [bBeats]
  | succ n ih =>
    simp only [bBeats]
    rw [ih (by omega)]
    have : ¬ n + 1 = bRad W BL := by omega
    have hl : bLen W BL n = BL - 1 := by simp [bLen, this]
    rw [hl, Nat.succ_mul]
    omega

/-- 一行的各条突发拍数之和正好 W。 -/
theorem burst_cover (W BL : Nat) (hW : 0 < W) (hB : 0 < BL) : bBeats W BL (bRad W BL) = W := by
  have hR : bRad W BL = (W - 1) / BL + 1 := rfl
  rw [hR]
  simp only [bBeats]
  rw [burst_prefix W BL _ hB (by simp [bRad])]
  have hl : bLen W BL ((W - 1) / BL) = (W - 1) % BL := by simp [bLen, bRad]
  rw [hl]
  have := Nat.div_add_mod (W - 1) BL
  rw [Nat.mul_comm] at this
  omega

/-- 一行里第 k 拍(k < W)落在第 k / BL 条突发里、是那一条的第 k mod BL 拍(没超出那一条的拍数)。 -/
theorem burst_beat (W BL k : Nat) (hB : 0 < BL) (hk : k < W) :
    k / BL < bRad W BL ∧ k % BL ≤ bLen W BL (k / BL) ∧ k = k / BL * BL + k % BL := by
  have hdiv : k / BL ≤ (W - 1) / BL := Nat.div_le_div_right (by omega)
  refine ⟨by simp only [bRad]; omega, ?_, ?_⟩
  · have hR : bRad W BL = (W - 1) / BL + 1 := rfl
    unfold bLen
    by_cases hlast : k / BL + 1 = bRad W BL
    · simp only [hlast, ite_true]
      have hq : k / BL = (W - 1) / BL := by omega
      have e1 := Nat.div_add_mod k BL
      have e2 := Nat.div_add_mod (W - 1) BL
      rw [hq] at e1
      omega
    · simp only [hlast, ite_false]
      have := Nat.mod_lt k hB
      omega
  · have := Nat.div_add_mod k BL
    rw [Nat.mul_comm] at this
    omega

/-- RTL 的 last_cnt = (W − 1) >> log2 BL:次数就是 bRad。 -/
theorem burst_rtl_rad (W k : Nat) : (W - 1) >>> k + 1 = bRad W (2 ^ k) := by
  simp only [bRad, Nat.shiftRight_eq_div_pow]

/-- RTL 的 btail = (W − 1) & (BL − 1):就是最后一条的 len。 -/
theorem burst_rtl_tail (W k : Nat) : (W - 1) &&& (2 ^ k - 1) = bLen W (2 ^ k) ((W - 1) / 2 ^ k) := by
  simp [bLen, bRad, Nat.and_two_pow_sub_one_eq_mod]

/-! ## 端口位宽:lvl_n 是 CW 位 -/

/-- RTL 的一层真正走的次数:cnt == n − 1(CW 位减法)。 -/
def rtlRad (CW n : Nat) : Nat := (n + 2 ^ CW - 1) % 2 ^ CW + 1

theorem rtl_radix (CW n : Nat) (h0 : 0 < n) (h1 : n ≤ 2 ^ CW) : rtlRad CW n = n := by
  simp only [rtlRad]
  have : n + 2 ^ CW - 1 = (n - 1) + 2 ^ CW := by omega
  rw [this, Nat.add_mod_right, Nat.mod_eq_of_lt (by omega)]
  omega

/-- 次数写成 0:不是「不结束」,而是走 2^CW 次(CW = 16 时 65536 次),地址一路往后。 -/
theorem rtl_radix_zero (CW : Nat) : rtlRad CW 0 = 2 ^ CW := by
  simp only [rtlRad, Nat.zero_add]
  have hp : 0 < 2 ^ CW := Nat.two_pow_pos CW
  rw [Nat.mod_eq_of_lt (by omega)]
  omega

/-! ## 例子(具体的层表,decide 算出来,和 RTL 的直觉对得上) -/

/-- elem 的写回:3 层(突发、行、通道组)= (2, 64)、(1, 0)、(3, 1024):6 条命令,偏移 0, 64, 1024, 1088, 2048, 2112。 -/
example : (List.range 6).map (fun i => ofs (nrun [(2, 64), (1, 0), (3, 1024)] i)) = [0, 64, 1024, 1088, 2048, 2112] := by
  decide

example : rank [(2, 64), (1, 0), (3, 1024)] (nrun [(2, 64), (1, 0), (3, 1024)] 5) + 1 = tot [(2, 64), (1, 0), (3, 1024)] := by
  decide

end DmaNest
