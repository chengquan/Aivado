/-
BufReady.lean —— 搬运和取数重叠时,放行的读请求读到的是不是「这次搬进来的、它要的那一个字」。

硬件(ops/conv/dma/conv_dma_dat2buf.v、conv_dma_wt2buf.v,BUF/conv_buf_dat_ack.v、conv_buf_wt_ack.v、conv_buf_dat_ctrl.v、conv_buf.v):
  · 激活:conv_dma_dat2buf 按 行 → 行内的段 → Tin 组 → 片 → 段内第几拍 的次序收读响应,每个 Tin 组的最后一片到来时
    一拍写一个字进激活 SRAM(写使能和写地址比那一拍读响应晚 1 拍)。一行的最后一拍收完之后第 2 拍报
    「这一行搬完了」(wr_dat_hin_num_updt);conv_buf_dat_ack 把行号寄存下来,请求的行号 ≤ 它才给 rdy。
    SRAM 地址 = 组号·Hin·Win + 行号·Win + 列号,写侧用三个累加出来的偏移相加,读侧用乘法,两边各截到地址位宽。
  · 权重:conv_dma_wt2buf 每攒齐一组(WT_BRAM_NUM 行)写一次,写使能那一拍同时报「写到的最高行地址」;
    conv_buf_wt_ack 把它寄存下来,请求的地址 ≤ 它才给 rdy。
  · buf_init 清这两个进度;固件每次 op 用同一个 mode.launch(B4 之前的 reg33)把 buf_init 和两个搬运的启动一起给出。

模型:读响应哪一拍来(beat)、buf_init 哪一拍来(init)是任意输入;读请求是任意的(定理对每一个坐标都成立)。
SRAM 的每个地址记一个标签 = 最后一次写它的那个字的坐标(组, 行, 列);none = 这次搬运里还没写过。

证明的是:
  1. addr_inj / addr_lt     地址映射在 组 < C、行 < H、列 < W 的范围里互不相同,且都小于 C·H·W。
  2. dat_granted_in_sram    激活:某一拍给了 rdy 的(不是 padding 的)请求,它要的那个字从这一拍起就一直在 SRAM 里,
                            标签就是它自己的坐标。前提:C·H·W 不超过可寻址的项数。对任意 beat / init 序列成立。
     dat_all_rows_after_done  搬完之后所有行都在(dma_dat_reuse、以及「先搬完再起 FSM」的用法靠这一条)。
     dat_last_row_reported    最后一行搬完后第 3 拍进度寄存器 = H − 1(这一拍没有 buf_init 的话)。
  3. over_capacity_overwrites  C·H·W 超过可寻址项数时:放行了第 0 行的读,两拍后真正读 SRAM 时那个地址已经被第 2 行覆盖
                            (这就是 conv_top.v 里记的 Bug B;交付的 bit 用宏 I8_DAT_ADDR 把地址位宽加到和深度一致)。
     stale_progress_grants_unwritten  进度没有清就开始新一次搬运:第 0 拍就放行,读到的是还没写的地址。
     late_init_loses_report  buf_init 正好落在最后一行上报的那一拍:这次上报丢了,之后不再放行(看了 40 拍)。
  4. wt_granted_in_sram     权重:给了 rdy 的请求,它要的那一行已经在这次搬运里写过,并且一直在。
     wt_all_rows_after_done 搬完后下一拍所有行都在(CHOUT_SPLIT_MINUS1 拆分 —— B4 之前的 reg14 —— 的每一趟是等 dma_wt_done 之后才起 FSM 的)。
  5. len_last_rtl           RTL 里最后一段的长度写成 Win 的低 7 位减 1(靠位宽回绕),等于模型里的 (W − 1) mod L。
-/
namespace Aivado

/-! ## 地址映射 -/

theorem radix_inj {M a r a' r' : Nat} (hr : r < M) (hr' : r' < M)
    (h : a * M + r = a' * M + r') : a = a' ∧ r = r' := by
  have hM : 0 < M := by omega
  have ha : a = a' := by
    have h1 : (M * a + r) / M = (M * a' + r') / M := by rw [Nat.mul_comm M a, Nat.mul_comm M a', h]
    rw [Nat.mul_add_div hM, Nat.mul_add_div hM, Nat.div_eq_of_lt hr, Nat.div_eq_of_lt hr'] at h1
    omega
  subst ha
  exact ⟨rfl, by omega⟩

theorem radix_lt {M a r A : Nat} (ha : a < A) (hr : r < M) : a * M + r < A * M := by
  have h1 : (a + 1) * M ≤ A * M := Nat.mul_le_mul_right M ha
  rw [Nat.succ_mul] at h1
  omega

/-- 一次激活搬运的几何。 -/
structure Geo where
  C    : Nat         -- Tin 组数(CHin_div_Tin)
  H    : Nat         -- 行数(Hin)
  W    : Nat         -- 列数(Win)
  L    : Nat         -- 一条读命令最多几拍(AXI_BURST_LEN)
  D    : Nat         -- 可寻址的 SRAM 项数(2 的「地址位宽」次方)
  smax : Nat → Nat   -- 第 c 个 Tin 组有几个 Tout 片,减 1

/-- 一行分成几段,减 1(RTL:(Win − 1) >> log2_AXI_BURST_LEN)。 -/
def Geo.wbMax (g : Geo) : Nat := (g.W - 1) / g.L
/-- 最后一段的拍数减 1。 -/
def Geo.lenLast (g : Geo) : Nat := (g.W - 1) % g.L
/-- 第 wb 段的拍数减 1(RTL:len_cur)。 -/
def Geo.lenCur (g : Geo) (wb : Nat) : Nat := if wb = g.wbMax then g.lenLast else g.L - 1
/-- 没有截位的 SRAM 地址。 -/
def Geo.addr (g : Geo) (c h w : Nat) : Nat := c * (g.H * g.W) + h * g.W + w
/-- (段号, 段内第几拍) 落在一行之内。 -/
def Geo.Dom (g : Geo) (b l : Nat) : Prop := (b < g.wbMax ∧ l < g.L) ∨ (b = g.wbMax ∧ l ≤ g.lenLast)

/-- 5. RTL 把最后一段的拍数减 1 写成「Win 的低几位减 1」,靠位宽回绕;它等于 (W − 1) mod L。 -/
theorem len_last_rtl {W L : Nat} (hW : 0 < W) (hL : 0 < L) : (W % L + L - 1) % L = (W - 1) % L := by
  have e := Nat.div_add_mod W L
  have hr := Nat.mod_lt W hL
  by_cases h0 : W % L = 0
  · have hq : 0 < W / L := by
      rcases Nat.eq_zero_or_pos (W / L) with hz | hz
      · rw [hz] at e; omega
      · exact hz
    have e2 : W - 1 = L * (W / L - 1) + (L - 1) := by
      have : L * (W / L) = L * (W / L - 1) + L := by
        have : W / L = (W / L - 1) + 1 := by omega
        rw [this, Nat.mul_succ]; simp
      omega
    rw [h0, e2, Nat.mul_add_mod, Nat.zero_add]
  · have e2 : W - 1 = L * (W / L) + (W % L - 1) := by omega
    have e3 : W % L + L - 1 = L * 1 + (W % L - 1) := by omega
    rw [e2, e3, Nat.mul_add_mod, Nat.mul_add_mod]

theorem Geo.dom_lt (g : Geo) (hW : 0 < g.W) {b l : Nat} (h : g.Dom b l) : b * g.L + l < g.W := by
  have e := Nat.div_add_mod (g.W - 1) g.L
  rw [Nat.mul_comm] at e
  rcases h with ⟨hb, hl⟩ | ⟨hb, hl⟩
  · have := radix_lt (M := g.L) hb hl
    simp only [Geo.wbMax] at this
    omega
  · subst hb
    simp only [Geo.wbMax, Geo.lenLast] at *
    omega

theorem Geo.dom_of_col (g : Geo) (hL : 0 < g.L) {w : Nat} (h : w < g.W) : g.Dom (w / g.L) (w % g.L) := by
  have hle : w / g.L ≤ (g.W - 1) / g.L := Nat.div_le_div_right (by omega)
  by_cases hq : w / g.L < (g.W - 1) / g.L
  · exact Or.inl ⟨hq, Nat.mod_lt w hL⟩
  · have hq' : w / g.L = (g.W - 1) / g.L := by omega
    refine Or.inr ⟨hq', ?_⟩
    have e1 := Nat.div_add_mod w g.L
    have e2 := Nat.div_add_mod (g.W - 1) g.L
    rw [hq'] at e1
    simp only [Geo.lenLast]
    omega

/-- 1a. 地址都落在 C·H·W 之内。 -/
theorem Geo.addr_lt (g : Geo) {c h w : Nat} (hc : c < g.C) (hh : h < g.H) (hw : w < g.W) :
    g.addr c h w < g.C * (g.H * g.W) := by
  have h1 : h * g.W + w < g.H * g.W := radix_lt hh hw
  have h2 := radix_lt (M := g.H * g.W) hc h1
  simp only [Geo.addr]
  omega

/-- 1b. 范围内的两个坐标地址不同。 -/
theorem Geo.addr_inj (g : Geo) {c h w c' h' w' : Nat} (hh : h < g.H) (hw : w < g.W)
    (hh' : h' < g.H) (hw' : w' < g.W) (e : g.addr c h w = g.addr c' h' w') :
    c = c' ∧ h = h' ∧ w = w' := by
  have h1 : h * g.W + w < g.H * g.W := radix_lt hh hw
  have h2 : h' * g.W + w' < g.H * g.W := radix_lt hh' hw'
  simp only [Geo.addr, Nat.add_assoc] at e
  obtain ⟨ec, e2⟩ := radix_inj h1 h2 e
  obtain ⟨eh, ew⟩ := radix_inj hw hw' e2
  exact ⟨ec, eh, ew⟩

/-! ## 激活:conv_dma_dat2buf + 激活 SRAM + conv_buf_dat_ack -/

/-- 一个字的坐标:第几个 Tin 组、第几行、第几列。 -/
structure Coord where
  c : Nat
  h : Nat
  w : Nat
  deriving DecidableEq

structure DSt where
  work : Bool                    -- conv_dma_dat2buf 的 working
  len  : Nat                     -- len_cnt
  sl   : Nat                     -- tout_slice_cnt
  ch   : Nat                     -- chin
  wb   : Nat                     -- w_burst_cnt
  hi   : Nat                     -- hin
  cb   : Nat                     -- chin_bias
  hb   : Nat                     -- hin_bias
  wbb  : Nat                     -- w_burst_cnt_bias
  wr   : Option (Nat × Coord)    -- 已经寄存、这一拍写进 SRAM 的 (地址, 标签)
  rep1 : Option Nat              -- 行上报的两级延迟(common_misc_vld_shift,DEPTH = 2)
  rep2 : Option Nat
  mem  : Nat → Option Coord      -- 激活 SRAM:每个地址最后一次写进去的字的坐标
  ex   : Bool                    -- conv_buf_dat_ack 的 existing_data
  now  : Nat                     -- conv_buf_dat_ack 的 wr_dat_hin_num_now
  fl   : Nat                     -- 辅助量(不影响行为):上一拍的「已经收完几行」

abbrev DSt.uLen (s : DSt) (beat : Bool) : Prop := beat = true ∧ s.work = true
abbrev DSt.uSl (g : Geo) (s : DSt) (beat : Bool) : Prop := s.uLen beat ∧ s.len = g.lenCur s.wb
abbrev DSt.uCh (g : Geo) (s : DSt) (beat : Bool) : Prop := s.uSl g beat ∧ s.sl = g.smax s.ch
abbrev DSt.uWb (g : Geo) (s : DSt) (beat : Bool) : Prop := s.uCh g beat ∧ s.ch + 1 = g.C
abbrev DSt.uHi (g : Geo) (s : DSt) (beat : Bool) : Prop := s.uWb g beat ∧ s.wb = g.wbMax
abbrev DSt.done (g : Geo) (s : DSt) (beat : Bool) : Prop := s.uHi g beat ∧ s.hi + 1 = g.H
/-- mem_rd_en:收下的是这个 Tin 组最后一片的一拍,下一拍写 SRAM。 -/
abbrev DSt.wen (g : Geo) (s : DSt) (beat : Bool) : Prop := s.uLen beat ∧ s.sl = g.smax s.ch

/-- 已经收完几行。 -/
def DSt.rows (g : Geo) (s : DSt) : Nat := if s.work then s.hi else g.H

/-- 这一拍结束时 SRAM 的内容(把已经寄存的那次写算进去)。 -/
def DSt.memE (s : DSt) : Nat → Option Coord := fun a =>
  match s.wr with
  | some (a0, t) => if a = a0 then some t else s.mem a
  | none => s.mem a

def DSt.step (g : Geo) (s : DSt) (beat init : Bool) : DSt :=
  { work := if s.done g beat then false else s.work,
    len  := if s.uLen beat then (if s.len = g.lenCur s.wb then 0 else s.len + 1) else s.len,
    sl   := if s.uSl g beat then (if s.sl = g.smax s.ch then 0 else s.sl + 1) else s.sl,
    ch   := if s.uCh g beat then (if s.ch + 1 = g.C then 0 else s.ch + 1) else s.ch,
    cb   := if s.uCh g beat then (if s.ch + 1 = g.C then 0 else s.cb + g.H * g.W) else s.cb,
    wb   := if s.uWb g beat then (if s.wb = g.wbMax then 0 else s.wb + 1) else s.wb,
    wbb  := if s.uWb g beat then (if s.wb = g.wbMax then 0 else s.wbb + g.L) else s.wbb,
    hi   := if s.uHi g beat then (if s.hi + 1 = g.H then 0 else s.hi + 1) else s.hi,
    hb   := if s.uHi g beat then (if s.hi + 1 = g.H then 0 else s.hb + g.W) else s.hb,
    wr   := if s.wen g beat then
              some ((s.cb + s.hb + s.wbb + s.len) % g.D, ⟨s.ch, s.hi, s.wb * g.L + s.len⟩)
            else none,
    rep1 := if s.uHi g beat then some s.hi else none,
    rep2 := s.rep1,
    mem  := s.memE,
    ex   := if init then false else if s.rep2.isSome then true else s.ex,
    now  := if init then 0 else (match s.rep2 with | some h => h | none => s.now),
    fl   := s.rows g }

/-- conv_buf_dat_ack 的 rd_feature_data_rdy。neg = 行号的符号位(上边的 padding)。 -/
def DSt.rdy (g : Geo) (s : DSt) (vld go neg : Bool) (h : Nat) : Bool :=
  vld && s.ex && go && (decide (h ≤ s.now) || neg || decide (g.H ≤ h))

/-- 启动之后、还没有收任何一拍:进度已经清过(buf_init),计数器都在 0。 -/
def dInit : DSt :=
  { work := true, len := 0, sl := 0, ch := 0, wb := 0, hi := 0, cb := 0, hb := 0, wbb := 0,
    wr := none, rep1 := none, rep2 := none, mem := fun _ => none, ex := false, now := 0, fl := 0 }

def dRunFrom (g : Geo) (s0 : DSt) (inp : Nat → Bool × Bool) : Nat → DSt
  | 0 => s0
  | n + 1 => (dRunFrom g s0 inp n).step g (inp n).1 (inp n).2

def dRun (g : Geo) (inp : Nat → Bool × Bool) : Nat → DSt := dRunFrom g dInit inp

/-- 坐标 (c, h, 段 b 的第 l 拍) 的那个字「按计数器的位置应该已经写了」。 -/
def DSt.Wr (g : Geo) (s : DSt) (c h b l : Nat) : Prop :=
  h < s.rows g ∨ (s.work = true ∧ h = s.hi ∧
    (b < s.wb ∨ (b = s.wb ∧ (c < s.ch ∨ (c = s.ch ∧ s.sl = g.smax s.ch ∧ l < s.len)))))

structure DInv (g : Geo) (s : DSt) : Prop where
  rch   : s.ch < g.C
  rhi   : s.hi < g.H
  rwb   : s.wb ≤ g.wbMax
  rlen  : s.len ≤ g.lenCur s.wb
  ecb   : s.cb = s.ch * (g.H * g.W)
  ehb   : s.hb = s.hi * g.W
  ewbb  : s.wbb = s.wb * g.L
  wrOK  : ∀ a t, s.wr = some (a, t) → a = g.addr t.c t.h t.w % g.D ∧ t.c < g.C ∧ t.h < g.H ∧ t.w < g.W
  memOK : ∀ c h b l, c < g.C → g.Dom b l → s.Wr g c h b l →
            s.memE (g.addr c h (b * g.L + l) % g.D) = some ⟨c, h, b * g.L + l⟩
  flLe  : s.fl ≤ s.rows g
  memFl : ∀ c h b l, c < g.C → g.Dom b l → h < s.fl →
            s.mem (g.addr c h (b * g.L + l) % g.D) = some ⟨c, h, b * g.L + l⟩
  r1    : ∀ h, s.rep1 = some h → h < s.rows g
  r2    : ∀ h, s.rep2 = some h → h < s.fl
  nowOK : s.ex = true → s.now < s.fl

-- 把一步按七个条件(有没有读响应、在不在搬、五层计数器各自到没到头)分开,每个分支化简之后只剩线性算术。
-- 条件一律以「命题 = True / False」的形式交给 simp(eq_true / eq_false),免得等式被当成改写规则把别处的项改掉。
set_option hygiene false in
macro "step_cases" loc:(Lean.Parser.Tactic.location)? : tactic => `(tactic|
  (have hlc : (s.wb = g.wbMax ∧ g.lenCur s.wb = g.lenLast) ∨ (¬ s.wb = g.wbMax ∧ g.lenCur s.wb = g.L - 1) := by
     by_cases hq : s.wb = g.wbMax <;> simp [Geo.lenCur, hq]
   by_cases hbt : beat = true <;> (first | have ebt := eq_false hbt | have ebt := eq_true hbt) <;>
   by_cases hwk : s.work = true <;> (first | have ewk := eq_false hwk | have ewk := eq_true hwk) <;>
   by_cases h1 : s.len = g.lenCur s.wb <;> (first | have e1 := eq_false h1 | have e1 := eq_true h1) <;>
   by_cases h2 : s.sl = g.smax s.ch <;> (first | have e2 := eq_false h2 | have e2 := eq_true h2) <;>
   by_cases h3 : s.ch + 1 = g.C <;> (first | have e3 := eq_false h3 | have e3 := eq_true h3) <;>
   by_cases h4 : s.wb = g.wbMax <;> (first | have e4 := eq_false h4 | have e4 := eq_true h4) <;>
   by_cases h5 : s.hi + 1 = g.H <;> (first | have e5 := eq_false h5 | have e5 := eq_true h5) <;>
   simp only [DSt.Wr, DSt.rows, DSt.step, DSt.done, DSt.uHi, DSt.uWb, DSt.uCh, DSt.uSl, DSt.uLen, DSt.wen,
     Geo.Dom, ebt, ewk, e1, e2, e3, e4, e5, and_self, and_true, true_and, and_false,
     false_and, or_false, false_or, or_true, true_or, Bool.false_eq_true, ↓reduceIte] $[$loc]? <;>
   omega))

theorem DSt.memE_step (g : Geo) (s : DSt) (beat init : Bool) (a : Nat) :
    (s.step g beat init).memE a =
      if s.wen g beat then
        (if a = (s.cb + s.hb + s.wbb + s.len) % g.D then some ⟨s.ch, s.hi, s.wb * g.L + s.len⟩ else s.memE a)
      else s.memE a := by
  simp only [DSt.memE, DSt.step]
  by_cases h : s.wen g beat
  · simp only [eq_true h, ↓reduceIte]
  · simp only [eq_false h, ↓reduceIte]

/-- 计数器走一步,「应该已经写了」的集合至多多出这一拍写的那一个字。 -/
theorem DSt.Wr_step {g : Geo} {s : DSt} (hL : 0 < g.L) (rhi : s.hi < g.H)
    (rwb : s.wb ≤ g.wbMax) (beat init : Bool) {c h b l : Nat}
    (hc : c < g.C) (hd : g.Dom b l) (hw : (s.step g beat init).Wr g c h b l) :
    s.Wr g c h b l ∨ (s.wen g beat ∧ c = s.ch ∧ h = s.hi ∧ b = s.wb ∧ l = s.len) := by
  step_cases at hw hd ⊢

theorem DSt.rows_mono {g : Geo} (s : DSt) (beat init : Bool) :
    s.rows g ≤ (s.step g beat init).rows g := by
  step_cases

theorem DInv.step {g : Geo} {s : DSt} (hL : 0 < g.L) (hC : 0 < g.C) (hH : 0 < g.H) (hW : 0 < g.W)
    (hcap : g.C * (g.H * g.W) ≤ g.D) (h : DInv g s) (beat init : Bool) :
    DInv g (s.step g beat init) := by
  obtain ⟨rch, rhi, rwb, rlen, ecb, ehb, ewbb, wrOK, memOK, flLe, memFl, r1, r2, nowOK⟩ := h
  have hdom : g.Dom s.wb s.len := by
    simp only [Geo.Dom, Geo.lenCur] at *
    grind
  have hxw : s.wb * g.L + s.len < g.W := g.dom_lt hW hdom
  have eaddr : s.cb + s.hb + s.wbb + s.len = g.addr s.ch s.hi (s.wb * g.L + s.len) := by
    simp only [Geo.addr, ecb, ehb, ewbb]
    omega
  have hmono := DSt.rows_mono (g := g) s beat init
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · step_cases
  · step_cases
  · step_cases
  · step_cases
  · by_cases h1 : s.uCh g beat <;> by_cases h2 : s.ch + 1 = g.C <;>
      (first | have e1 := eq_false h1 | have e1 := eq_true h1) <;>
      (first | have e2 := eq_false h2 | have e2 := eq_true h2) <;>
      simp only [DSt.step, e1, e2, ↓reduceIte, ecb, Nat.add_mul, Nat.zero_mul, Nat.one_mul]
  · by_cases h1 : s.uHi g beat <;> by_cases h2 : s.hi + 1 = g.H <;>
      (first | have e1 := eq_false h1 | have e1 := eq_true h1) <;>
      (first | have e2 := eq_false h2 | have e2 := eq_true h2) <;>
      simp only [DSt.step, e1, e2, ↓reduceIte, ehb, Nat.add_mul, Nat.zero_mul, Nat.one_mul]
  · by_cases h1 : s.uWb g beat <;> by_cases h2 : s.wb = g.wbMax <;>
      (first | have e1 := eq_false h1 | have e1 := eq_true h1) <;>
      (first | have e2 := eq_false h2 | have e2 := eq_true h2) <;>
      simp only [DSt.step, e1, e2, ↓reduceIte, ewbb, Nat.add_mul, Nat.zero_mul, Nat.one_mul]
  · intro a t hat
    by_cases h1 : s.wen g beat
    · simp only [DSt.step, eq_true h1, ↓reduceIte, Option.some.injEq, Prod.mk.injEq] at hat
      obtain ⟨ha, ht⟩ := hat
      subst ht
      exact ⟨by rw [← ha, eaddr], rch, rhi, hxw⟩
    · simp [DSt.step, eq_false h1] at hat
  · intro c hh b l hc hd hw
    have hxb : b * g.L + l < g.W := g.dom_lt hW hd
    rw [DSt.memE_step]
    rcases DSt.Wr_step hL rhi rwb beat init hc hd hw with hold | ⟨hwen, e1, e2, e3, e4⟩
    · have ih := memOK c hh b l hc hd hold
      have hhH : hh < g.H := by
        simp only [DSt.Wr, DSt.rows] at hold
        grind
      by_cases h1 : s.wen g beat
      · simp only [eq_true h1, ↓reduceIte]
        by_cases h2 : g.addr c hh (b * g.L + l) % g.D = (s.cb + s.hb + s.wbb + s.len) % g.D
        · have h2' := h2
          rw [eaddr] at h2'
          have l1 := g.addr_lt hc hhH hxb
          have l2 := g.addr_lt rch rhi hxw
          rw [Nat.mod_eq_of_lt (by omega), Nat.mod_eq_of_lt (by omega)] at h2'
          obtain ⟨q1, q2, q3⟩ := g.addr_inj hhH hxb rhi hxw h2'
          simp only [eq_true h2, ↓reduceIte]
          rw [q1, q2, q3]
        · simp only [eq_false h2, ↓reduceIte]
          exact ih
      · simp only [eq_false h1, ↓reduceIte]
        exact ih
    · subst e1; subst e2; subst e3; subst e4
      rw [eaddr]
      simp only [eq_true hwen, eq_self, ↓reduceIte]
  · exact hmono
  · intro c hh b l hc hd hlt
    exact memOK c hh b l hc hd (Or.inl hlt)
  · intro hh hr
    by_cases hu : s.uHi g beat
    · have e : s.hi = hh := by
        simpa only [DSt.step, eq_true hu, ↓reduceIte, Option.some.injEq] using hr
      subst e
      step_cases at hu ⊢
    · simp [DSt.step, eq_false hu] at hr
  · intro hh hr
    exact r1 hh hr
  · intro hex
    simp only [DSt.step] at *
    cases hr : s.rep2 with
    | none => simp [hr] at hex ⊢; grind
    | some v => have := r2 v hr; simp [hr] at hex ⊢; grind

theorem DInv.init (g : Geo) (hC : 0 < g.C) (hH : 0 < g.H) : DInv g dInit := by
  constructor <;> simp [dInit, DSt.Wr, DSt.rows, DSt.memE, hC, hH]

theorem dInv_run (g : Geo) (hL : 0 < g.L) (hC : 0 < g.C) (hH : 0 < g.H) (hW : 0 < g.W)
    (hcap : g.C * (g.H * g.W) ≤ g.D) (inp : Nat → Bool × Bool) (n : Nat) : DInv g (dRun g inp n) := by
  induction n with
  | zero => exact DInv.init g hC hH
  | succ n ih => exact ih.step hL hC hH hW hcap _ _

theorem dRun_fl_mono (g : Geo) (hL : 0 < g.L) (hC : 0 < g.C) (hH : 0 < g.H) (hW : 0 < g.W)
    (hcap : g.C * (g.H * g.W) ≤ g.D) (inp : Nat → Bool × Bool) (n k : Nat) :
    (dRun g inp n).fl ≤ (dRun g inp (n + k)).fl := by
  induction k with
  | zero => exact Nat.le_refl _
  | succ k ih =>
    have hi := dInv_run g hL hC hH hW hcap inp (n + k)
    have : (dRun g inp (n + (k + 1))).fl = (dRun g inp (n + k)).rows g := rfl
    have := hi.flLe
    omega

/-- 2. 激活:第 n 拍给了 rdy、又不是 padding(行号 < H、没有符号位)的请求,不管它要的是哪一个 Tin 组、哪一列,
    那个字从第 n 拍起一直在 SRAM 里,而且是这次搬运里写的、坐标就是它自己。
    真正读 SRAM 是在握手后第 2 拍(k = 2);k = 0 也成立,说明读通路上的那两拍不是靠来兜底的。
    前提:C·H·W 不超过可寻址的项数 D。读响应哪一拍来、buf_init 哪一拍来都任意。 -/
theorem dat_granted_in_sram (g : Geo) (hL : 0 < g.L) (hC : 0 < g.C) (hH : 0 < g.H) (hW : 0 < g.W)
    (hcap : g.C * (g.H * g.W) ≤ g.D) (inp : Nat → Bool × Bool) (n : Nat) (vld go : Bool)
    (c h w : Nat) (hc : c < g.C) (hh : h < g.H) (hw : w < g.W)
    (hrdy : (dRun g inp n).rdy g vld go false h = true) (k : Nat) :
    (dRun g inp (n + k)).mem (g.addr c h w % g.D) = some ⟨c, h, w⟩ := by
  have hi := dInv_run g hL hC hH hW hcap inp n
  have hk := dInv_run g hL hC hH hW hcap inp (n + k)
  have hm := dRun_fl_mono g hL hC hH hW hcap inp n k
  simp only [DSt.rdy, Bool.and_eq_true, Bool.or_eq_true, decide_eq_true_eq, Bool.or_false] at hrdy
  obtain ⟨⟨⟨_, hex⟩, _⟩, hnow⟩ := hrdy
  have hnow' : h ≤ (dRun g inp n).now := by omega
  have h1 := hi.nowOK hex
  have h2 := hk.memFl c h (w / g.L) (w % g.L) hc (g.dom_of_col hL hw) (by omega)
  rw [Nat.div_add_mod'] at h2
  exact h2

/-- 搬完之后(working 落下的下一拍起)所有行都在 SRAM 里,不再变。 -/
theorem dat_all_rows_after_done (g : Geo) (hL : 0 < g.L) (hC : 0 < g.C) (hH : 0 < g.H) (hW : 0 < g.W)
    (hcap : g.C * (g.H * g.W) ≤ g.D) (inp : Nat → Bool × Bool) (n : Nat)
    (hdone : (dRun g inp n).work = false) (c h w : Nat) (hc : c < g.C) (hh : h < g.H) (hw : w < g.W)
    (k : Nat) : (dRun g inp (n + 1 + k)).mem (g.addr c h w % g.D) = some ⟨c, h, w⟩ := by
  have hk := dInv_run g hL hC hH hW hcap inp (n + 1 + k)
  have hm := dRun_fl_mono g hL hC hH hW hcap inp (n + 1) k
  have e : (dRun g inp (n + 1)).fl = g.H := by
    show (dRun g inp n).rows g = g.H
    simp [DSt.rows, hdone]
  have h2 := hk.memFl c h (w / g.L) (w % g.L) hc (g.dom_of_col hL hw) (by omega)
  rw [Nat.div_add_mod'] at h2
  exact h2

/-- 最后一行的最后一拍在第 n 拍收下,第 n + 2 拍没有 buf_init,那么第 n + 3 拍进度寄存器 = H − 1,所有行放行。 -/
theorem dat_last_row_reported (g : Geo) (inp : Nat → Bool × Bool) (n : Nat)
    (hdone : (dRun g inp n).done g (inp n).1) (hni : (inp (n + 2)).2 = false) :
    (dRun g inp (n + 3)).ex = true ∧ (dRun g inp (n + 3)).now + 1 = g.H := by
  have e1 : (dRun g inp (n + 1)).rep1 = some (dRun g inp n).hi := by
    show ((dRun g inp n).step g (inp n).1 (inp n).2).rep1 = _
    simp [DSt.step, hdone.1]
  have e2 : (dRun g inp (n + 2)).rep2 = some (dRun g inp n).hi := by
    show ((dRun g inp (n + 1)).step g (inp (n + 1)).1 (inp (n + 1)).2).rep2 = _
    simp [DSt.step, e1]
  have e3 : dRun g inp (n + 3) = (dRun g inp (n + 2)).step g (inp (n + 2)).1 (inp (n + 2)).2 := rfl
  rw [e3]
  simp [DSt.step, e2, hni, hdone.2]

/-! ## 三个不满足前提的例子 -/

/-- 每拍都有读响应、没有 buf_init。 -/
def eagerD : Nat → Bool × Bool := fun _ => (true, false)

/-- 1 个 Tin 组、3 行、2 列,只有 4 项可寻址(C·H·W = 6 > 4)。 -/
def gOver : Geo := ⟨1, 3, 2, 4, 4, fun _ => 0⟩

/-- 3a. 容量不够(Bug B 的形状):第 4 拍放行了第 0 行第 0 列的读;两拍之后真正读 SRAM 时,
    那个地址里已经是第 2 行第 0 列的字 —— 写侧绕回,把读侧还要用的行盖掉了。 -/
theorem over_capacity_overwrites :
    (dRun gOver eagerD 4).rdy gOver true true false 0 = true ∧
    (dRun gOver eagerD 6).mem (gOver.addr 0 0 0 % gOver.D) = some ⟨0, 2, 0⟩ := by decide

/-- 1 个 Tin 组、3 行、2 列,容量够。 -/
def gFit : Geo := ⟨1, 3, 2, 4, 8, fun _ => 0⟩

/-- 上一次搬运留下的进度没有清(existing_data = 1、行号 = H − 1),就开始新一次搬运。 -/
def dStale (g : Geo) : DSt := { dInit with ex := true, now := g.H - 1 }

/-- 3b. 进度没清:第 0 拍就放行最后一行的读,两拍之后读 SRAM,那个地址这次搬运还没有写到。 -/
theorem stale_progress_grants_unwritten :
    (dRunFrom gFit (dStale gFit) eagerD 0).rdy gFit true true false 2 = true ∧
    (dRunFrom gFit (dStale gFit) eagerD 2).mem (gFit.addr 0 2 0 % gFit.D) = none := by decide

/-- buf_init 只在第 t 拍来一次,读响应每拍都有。 -/
def initAt (t : Nat) : Nat → Bool × Bool := fun n => (true, n == t)

/-- 3c. gFit 的最后一拍在第 5 拍收下,上报在第 7 拍进寄存器。buf_init 正好落在第 7 拍:这次上报被清掉,
    之后再没有上报,进度停在「没有数据」,一直不放行(看了 40 拍)。不落在那一拍就没事。 -/
theorem late_init_loses_report :
    (∀ n, n < 40 → 8 ≤ n → (dRun gFit (initAt 7) n).ex = false) ∧
    (∀ n, n < 40 → 8 ≤ n → (dRun gFit (initAt 6) n).ex = true) := by decide

/-! ## 权重:conv_dma_wt2buf + 权重 SRAM + conv_buf_wt_ack -/

structure WGeo where
  F : Nat   -- 几拍攒齐一组(WRITE_FACTOR)
  N : Nat   -- 一组几行(WT_BRAM_NUM,每块一行)
  G : Nat   -- 这次搬运一共几组

structure WSt where
  work : Bool          -- conv_dma_wt2buf 的 working
  bc   : Nat           -- beat_cnt
  wc   : Nat           -- wr_cnt
  en   : Bool          -- dma2buf_WT_wr_en(= wr_wt_addr_updt)
  wa   : Nat           -- dma2buf_WT_wr_addr
  mem  : Nat → Bool    -- 权重 SRAM 的这一行在这次搬运里写过没有
  ex   : Bool          -- conv_buf_wt_ack 的 existing_data
  now  : Nat           -- conv_buf_wt_ack 的 wt_addr_now

abbrev WSt.grp (g : WGeo) (s : WSt) (beat : Bool) : Prop := (beat = true ∧ s.work = true) ∧ s.bc + 1 = g.F
abbrev WSt.done (g : WGeo) (s : WSt) (beat : Bool) : Prop := s.grp g beat ∧ s.wc + 1 = g.G

def WSt.step (g : WGeo) (s : WSt) (beat init : Bool) : WSt :=
  { work := if s.done g beat then false else s.work,
    bc   := if beat = true ∧ s.work = true then (if s.bc + 1 = g.F then 0 else s.bc + 1) else s.bc,
    wc   := if s.grp g beat then (if s.wc + 1 = g.G then 0 else s.wc + 1) else s.wc,
    en   := decide (s.grp g beat),
    wa   := if s.grp g beat then s.wc * g.N else s.wa,
    mem  := fun a => (s.en && decide (s.wa ≤ a ∧ a < s.wa + g.N)) || s.mem a,
    ex   := if init then false else if s.en then true else s.ex,
    now  := if init then 0 else if s.en then s.wa + g.N - 1 else s.now }

/-- conv_buf_wt_ack 的 rd_wt_addr_rdy。 -/
def WSt.rdy (s : WSt) (vld go : Bool) (a : Nat) : Bool := vld && s.ex && go && decide (a ≤ s.now)

def wInit : WSt := ⟨true, 0, 0, false, 0, fun _ => false, false, 0⟩

def wRun (g : WGeo) (inp : Nat → Bool × Bool) : Nat → WSt
  | 0 => wInit
  | n + 1 => (wRun g inp n).step g (inp n).1 (inp n).2

/-- 已经攒齐的那些组一共占到第几行(不含)。 -/
def WSt.top (g : WGeo) (s : WSt) : Nat := if s.work then s.wc * g.N else g.G * g.N
/-- 已经真正写进 SRAM 的行数:攒齐了、但写使能还在这一拍的那一组不算。 -/
def WSt.lim (g : WGeo) (s : WSt) : Nat := if s.en then s.wa else s.top g

structure WInv (g : WGeo) (s : WSt) : Prop where
  pend  : s.en = true → s.wa + g.N = s.top g
  memOK : ∀ a, a < s.lim g → s.mem a = true
  nowOK : s.ex = true → s.now < s.lim g

theorem WInv.lim_step {g : WGeo} {s : WSt} (_h : WInv g s) (beat init : Bool) :
    (s.step g beat init).lim g = s.top g := by
  have e := Nat.succ_mul s.wc g.N
  simp only [WSt.lim, WSt.top, WSt.step]
  grind

theorem WInv.step {g : WGeo} {s : WSt} (hN : 0 < g.N) (h : WInv g s) (beat init : Bool) :
    WInv g (s.step g beat init) := by
  have hl := h.lim_step beat init
  obtain ⟨pend, memOK, nowOK⟩ := h
  have e := Nat.succ_mul s.wc g.N
  refine ⟨?_, ?_, ?_⟩
  · simp only [WSt.top, WSt.step]
    grind
  · intro a ha
    rw [hl] at ha
    have := memOK a
    simp only [WSt.lim, WSt.step] at *
    grind
  · intro hex
    rw [hl]
    simp only [WSt.lim, WSt.step] at *
    grind

theorem wInv_run (g : WGeo) (hN : 0 < g.N) (inp : Nat → Bool × Bool) (n : Nat) : WInv g (wRun g inp n) := by
  induction n with
  | zero => constructor <;> simp [wRun, wInit, WSt.lim, WSt.top]
  | succ n ih => exact ih.step hN _ _

theorem wRun_mem_mono (g : WGeo) (inp : Nat → Bool × Bool) (n k a : Nat)
    (h : (wRun g inp n).mem a = true) : (wRun g inp (n + k)).mem a = true := by
  induction k with
  | zero => exact h
  | succ k ih =>
    show ((wRun g inp (n + k)).step g _ _).mem a = true
    simp [WSt.step, ih]

/-- 4. 权重:第 n 拍给了 rdy 的请求,它要的那一行在这次搬运里已经写过,并且一直在。
    读响应哪一拍来、buf_init 哪一拍来都任意。 -/
theorem wt_granted_in_sram (g : WGeo) (hN : 0 < g.N) (inp : Nat → Bool × Bool) (n : Nat) (vld go : Bool)
    (a : Nat) (hrdy : (wRun g inp n).rdy vld go a = true) (k : Nat) :
    (wRun g inp (n + k)).mem a = true := by
  have hi := wInv_run g hN inp n
  simp only [WSt.rdy, Bool.and_eq_true, decide_eq_true_eq] at hrdy
  obtain ⟨⟨⟨_, hex⟩, _⟩, hnow⟩ := hrdy
  have h1 := hi.nowOK hex
  exact wRun_mem_mono g inp n k a (hi.memOK a (by omega))

/-- 搬完(working 落下)的下一拍起,这次搬运的 G·N 行都在。
    CHOUT_SPLIT_MINUS1(B4 之前的 reg14)拆分的每一趟权重不清进度,靠的是「等 dma_wt_done 之后再起 FSM」,用的就是这一条。 -/
theorem wt_all_rows_after_done (g : WGeo) (hN : 0 < g.N) (inp : Nat → Bool × Bool) (n : Nat)
    (hdone : (wRun g inp n).work = false) (a : Nat) (ha : a < g.G * g.N) (k : Nat) :
    (wRun g inp (n + 1 + k)).mem a = true := by
  have hi := wInv_run g hN inp n
  have hi1 := wInv_run g hN inp (n + 1)
  have hl : (wRun g inp (n + 1)).lim g = (wRun g inp n).top g := hi.lim_step _ _
  have ht : (wRun g inp n).top g = g.G * g.N := by simp [WSt.top, hdone]
  exact wRun_mem_mono g inp (n + 1) k a (hi1.memOK a (by omega))

end Aivado
