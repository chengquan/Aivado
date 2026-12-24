/-
ConvFetch.lean —— 卷积的激活取数计数器(src/operator/ops/conv/fsm/conv_fsm_dat.v,INT8 / FP16 两档共用):每次读请求握手前进一步,
  决定这一拍读哪个输入像素(行、列,可以落在 padding 里)和哪个 Tin 组(第四十九轮)。
  ConvSched.lean 证了「按 像素条 → 输出通道组 → Tin 组 → ky → kx → 条内像素 的次序累加,结果就是卷积」,
  但那里的循环是照设计说明写的;这里把它和 RTL 的计数器对上。

「硬件模型」step:照 RTL 逐字写一次握手。
  · 条内像素 p 走 0 … len(st) − 1,len(st) = 第 st 条的像素数(前面的条 T 个,最后一条 (HW − 1) mod T + 1 个;
    RTL 的 stripe_len_now 是 Hout_x_Wout 的低 log2 T 位减 1、靠回绕得到 T − 1,burst 那样:len_rtl);
  · p 到头时中间四层 (kx, ky, Tin 组, 输出通道组) 进一 —— 这四层就是 DmaNest 的固定进位(次数 Kx、Ky、C、Co,步长不用);
  · 中间四层也都到头时换下一条像素条 st;最后一条的最后一步回到全 0(RTL 的 done)。
  · 输出像素坐标 (hout, wout):条内逐像素按行主序前进(到行尾换行),一个 tap 扫完回到条首 (hs, ws),换条时接着往后走。

证明的是:
  1. fetch_inv_step       不变式:计数都在范围内;hout·Wout + wout = st·T + p(当前像素的行主序编号),hs·Wout + ws = st·T(条首)。
                          所以每一拍读的坐标 = 第 st·T + p 个输出像素的 (行, 列) 乘步长减 padding 加 (ky, kx)(fetch_coord)
                          —— 正是 ConvSched.padRead 里的那个点。
  2. fetch_rank_step      状态编号 rank = st·(B·T) + inner·len(st) + p(inner = 中间四层的混合进位编号,B = Co·C·Ky·Kx)每步 +1;
     fetch_last_step      最后一步回到全 0;fetch_done_iff:RTL 的 done 恰好在编号 = 总数 − 1 的那一步。
  3. fetch_total          总数 = (S − 1)·B·T + B·len(S − 1) = B·HW(S = ⌈HW/T⌉):每个 (输出通道组, Tin 组, ky, kx, 输出像素) 恰好读一次。
-/
import AivadoFormal.DmaNest

namespace ConvFetch
open DmaNest

structure Cfg where
  T    : Nat   -- TOUT(条长)
  HW   : Nat   -- Hout·Wout
  Wout : Nat
  Kx   : Nat
  Ky   : Nat
  C    : Nat   -- ⌈CHin / TIN⌉
  Co   : Nat   -- 这一趟的输出通道组数(chout_per_split)

def Cfg.S (c : Cfg) : Nat := (c.HW - 1) / c.T + 1
def Cfg.len (c : Cfg) (st : Nat) : Nat := if st + 1 = c.S then (c.HW - 1) % c.T + 1 else c.T
def Cfg.lv (c : Cfg) : List Lv := [(c.Kx, 0), (c.Ky, 0), (c.C, 0), (c.Co, 0)]
def Cfg.B (c : Cfg) : Nat := tot c.lv
def Cfg.Ok (c : Cfg) : Prop := 0 < c.T ∧ 0 < c.HW ∧ 0 < c.Wout ∧ 0 < c.Kx ∧ 0 < c.Ky ∧ 0 < c.C ∧ 0 < c.Co

theorem Cfg.B_eq (c : Cfg) : c.B = c.Kx * (c.Ky * (c.C * (c.Co * 1))) := rfl

/-- (HW mod T + T − 1) mod T = (HW − 1) mod T(HW > 0)。 -/
theorem mod_pred (HW T : Nat) (hT : 0 < T) (hHW : 0 < HW) : (HW % T + T - 1) % T = (HW - 1) % T := by
  have e := Nat.div_add_mod HW T
  generalize HW / T = q at e
  generalize hr : HW % T = r at e
  have hrT : r < T := by rw [← hr]; exact Nat.mod_lt HW hT
  subst e
  rcases Nat.eq_zero_or_pos r with h0 | hpos
  · subst h0
    rcases Nat.eq_zero_or_pos q with hq | hq
    · subst hq; simp at hHW
    · have e1 : T * q + 0 - 1 = T * (q - 1) + (T - 1) := by
        have : T ≤ T * q := Nat.le_mul_of_pos_right _ hq
        rw [Nat.mul_sub, Nat.mul_one]; omega
      rw [e1, Nat.mul_add_mod, Nat.zero_add, Nat.mod_eq_of_lt (by omega)]
  · have e1 : T * q + r - 1 = T * q + (r - 1) := by omega
    have e2 : r + T - 1 = (r - 1) + T * 1 := by omega
    rw [e1, e2, Nat.add_mul_mod_self_left, Nat.mul_add_mod, Nat.mod_eq_of_lt (by omega)]

/-- RTL 的条长:stripe_len_now + 1,stripe_len_now = 最后一条 ? (HW mod 2^k − 1) mod 2^k : T − 1(T = 2^k)。 -/
theorem len_rtl (c : Cfg) (hT : 0 < c.T) (hHW : 0 < c.HW) (st : Nat) :
    (if st + 1 = c.S then (c.HW % c.T + c.T - 1) % c.T + 1 else c.T) = c.len st := by
  simp only [Cfg.len, mod_pred c.HW c.T hT hHW]

theorem len_pos (c : Cfg) (h : c.Ok) (st : Nat) : 0 < c.len st := by
  obtain ⟨hT, _⟩ := h
  simp only [Cfg.len]; split <;> omega

theorem len_le (c : Cfg) (h : c.Ok) (st : Nat) : c.len st ≤ c.T := by
  have := Nat.mod_lt (c.HW - 1) h.1
  simp only [Cfg.len]; split <;> omega

theorem lv_pos (c : Cfg) (h : c.Ok) : Pos c.lv := by
  obtain ⟨_, _, _, h4, h5, h6, h7⟩ := h
  simp [Cfg.lv, Pos]; omega

/-- 状态:条内像素 p、中间四层(DmaNest 的状态,bias 恒 0)、条号 st、当前像素坐标 (hout, wout)、条首坐标 (hs, ws)。 -/
structure St where
  p    : Nat
  mid  : List DmaNest.St
  st   : Nat
  hout : Nat
  wout : Nat
  hs   : Nat
  ws   : Nat

def init (c : Cfg) : St := ⟨0, zeros c.lv, 0, 0, 0, 0, 0⟩

/-- 行主序的下一个像素(RTL 的 wout_next / hout_next)。 -/
def nextPix (c : Cfg) (h w : Nat) : Nat × Nat := if w + 1 = c.Wout then (h + 1, 0) else (h, w + 1)

/-- 一次握手。 -/
def step (c : Cfg) (s : St) : St :=
  if s.p + 1 = c.len s.st then
    if allLastB c.lv s.mid then
      -- 换条(stripe_cnt_will_update_now)
      if s.st + 1 = c.S then init c
      else
        let n := nextPix c s.hout s.wout
        ⟨0, zeros c.lv, s.st + 1, n.1, n.2, n.1, n.2⟩
    else
      ⟨0, nstep c.lv s.mid, s.st, s.hs, s.ws, s.hs, s.ws⟩   -- 一个 tap 扫完:回到条首
  else
    let n := nextPix c s.hout s.wout
    { s with p := s.p + 1, hout := n.1, wout := n.2 }
where
  /-- allLast 的判定版(中间四层的 last 全为 1)。 -/
  allLastB : List Lv → List DmaNest.St → Bool
    | [], [] => true
    | (r, _) :: ls, (cc, _) :: cs => (cc + 1 == r) && allLastB ls cs
    | _, _ => false

theorem allLastB_iff (ls : List Lv) (cs : List DmaNest.St) : step.allLastB ls cs = true ↔ allLast ls cs := by
  induction ls generalizing cs with
  | nil => cases cs <;> simp [step.allLastB, allLast]
  | cons l ls ih =>
    obtain ⟨r, s⟩ := l
    cases cs with
    | nil => simp [step.allLastB, allLast]
    | cons x cs => obtain ⟨cc, b⟩ := x; simp [step.allLastB, allLast, ih]

/-- 不变式。 -/
def Inv (c : Cfg) (s : St) : Prop :=
  s.p < c.len s.st ∧ DmaNest.Inv c.lv s.mid ∧ s.st < c.S ∧ s.wout < c.Wout ∧ s.ws < c.Wout ∧
  s.hout * c.Wout + s.wout = s.st * c.T + s.p ∧ s.hs * c.Wout + s.ws = s.st * c.T

theorem nextPix_spec (c : Cfg) (hW : 0 < c.Wout) (h w : Nat) (hw : w < c.Wout) :
    (nextPix c h w).2 < c.Wout ∧ (nextPix c h w).1 * c.Wout + (nextPix c h w).2 = h * c.Wout + w + 1 := by
  simp only [nextPix]
  split
  · simp only [Nat.succ_mul]; constructor <;> omega
  · simp only; constructor <;> omega

theorem inv_init (c : Cfg) (h : c.Ok) : Inv c (init c) := by
  refine ⟨len_pos c h 0, nest_inv_zeros c.lv (lv_pos c h), by simp [init, Cfg.S], h.2.2.1, h.2.2.1, by simp [init], by simp [init]⟩

theorem fetch_inv_step (c : Cfg) (h : c.Ok) (s : St) (hi : Inv c s) : Inv c (step c s) := by
  obtain ⟨hp, hm, hst, hw, hws, hpix, hstart⟩ := hi
  have hW := h.2.2.1
  simp only [step]
  split
  · rename_i hpl
    split
    · rename_i hal
      split
      · exact inv_init c h
      · rename_i hsl
        have hn := nextPix_spec c hW s.hout s.wout hw
        -- 换条:新条不是最后一条之前的条,条长 = T,所以下一个像素 = (st + 1)·T
        have hlenT : c.len s.st = c.T := by simp [Cfg.len, hsl]
        refine ⟨len_pos c h _, nest_inv_zeros c.lv (lv_pos c h), ?_, hn.1, hn.1, ?_, ?_⟩
        · show s.st + 1 < c.S; omega
        · show (nextPix c s.hout s.wout).1 * c.Wout + (nextPix c s.hout s.wout).2 = (s.st + 1) * c.T + 0
          rw [hn.2, hpix, Nat.succ_mul]; omega
        · show (nextPix c s.hout s.wout).1 * c.Wout + (nextPix c s.hout s.wout).2 = (s.st + 1) * c.T
          rw [hn.2, hpix, Nat.succ_mul]; omega
    · rename_i hal
      have hal' : ¬ allLast c.lv s.mid := fun ha => hal ((allLastB_iff _ _).2 ha)
      exact ⟨len_pos c h _, nest_inv_step c.lv s.mid hm, hst, hws, hws,
        show s.hs * c.Wout + s.ws = s.st * c.T + 0 by omega, hstart⟩
  · rename_i hpl
    have hn := nextPix_spec c hW s.hout s.wout hw
    refine ⟨?_, hm, hst, hn.1, hws, ?_, hstart⟩
    · show s.p + 1 < c.len s.st; omega
    · show (nextPix c s.hout s.wout).1 * c.Wout + (nextPix c s.hout s.wout).2 = s.st * c.T + (s.p + 1)
      rw [hn.2, hpix]; omega

/-- 每一拍读的坐标:当前像素是第 st·T + p 个输出像素(行主序),读的输入点 = (行·Sy − Py + ky, 列·Sx − Px + kx)。 -/
theorem fetch_coord (c : Cfg) (h : c.Ok) (s : St) (hi : Inv c s) :
    s.hout = (s.st * c.T + s.p) / c.Wout ∧ s.wout = (s.st * c.T + s.p) % c.Wout := by
  obtain ⟨_, _, _, hw, _, hpix, _⟩ := hi
  rw [← hpix]
  constructor
  · rw [Nat.add_comm, Nat.add_mul_div_right _ _ h.2.2.1, Nat.div_eq_of_lt hw, Nat.zero_add]
  · rw [Nat.add_comm, Nat.add_mul_mod_self_right, Nat.mod_eq_of_lt hw]

/-- 状态编号。 -/
def rank (c : Cfg) (s : St) : Nat := s.st * (c.B * c.T) + DmaNest.rank c.lv s.mid * c.len s.st + s.p

def Last (c : Cfg) (s : St) : Prop := s.p + 1 = c.len s.st ∧ allLast c.lv s.mid ∧ s.st + 1 = c.S

theorem fetch_rank_step (c : Cfg) (_h : c.Ok) (s : St) (hi : Inv c s) (hl : ¬ Last c s) :
    rank c (step c s) = rank c s + 1 := by
  obtain ⟨hp, hm, hst, hw, hws, hpix, hstart⟩ := hi
  simp only [step]
  split
  · rename_i hpl
    split
    · rename_i hal
      have hal' := (allLastB_iff _ _).1 hal
      split
      · rename_i hsl; exact absurd ⟨hpl, hal', hsl⟩ hl
      · rename_i hsl
        -- 不是最后一条:条长 = T;中间四层编号 = B − 1
        have hlenT : c.len s.st = c.T := by simp [Cfg.len, hsl]
        have hr := nest_last_rank c.lv s.mid hm hal'
        simp only [rank, nest_rank_zeros, Nat.zero_mul, Nat.add_zero, Nat.succ_mul]
        rw [hlenT] at hpl ⊢
        have hB : c.B = DmaNest.rank c.lv s.mid + 1 := by rw [Cfg.B]; omega
        rw [hB, Nat.add_mul, Nat.one_mul]
        omega
    · rename_i hal
      have hal' : ¬ allLast c.lv s.mid := fun ha => hal ((allLastB_iff _ _).2 ha)
      simp only [rank]
      rw [nest_rank_step c.lv s.mid hm hal', Nat.add_mul, Nat.one_mul]
      omega
  · simp only [rank]
    omega

theorem fetch_last_step (c : Cfg) (s : St) (hl : Last c s) : step c s = init c := by
  obtain ⟨hpl, hal, hsl⟩ := hl
  have hal' : step.allLastB c.lv s.mid = true := (allLastB_iff _ _).2 hal
  simp [step, hpl, hal', hsl]

/-- 编号 = 总数 − 1 的那一步就是最后一步(RTL 的 done)。总数 = (S − 1)·B·T + B·len(S − 1)。 -/
theorem fetch_done_iff (c : Cfg) (h : c.Ok) (s : St) (hi : Inv c s) :
    Last c s ↔ rank c s + 1 = (c.S - 1) * (c.B * c.T) + c.B * c.len (c.S - 1) := by
  obtain ⟨hp, hm, hst, _, _, _, _⟩ := hi
  have hlt := nest_rank_lt c.lv s.mid hm
  have hB : c.B = tot c.lv := rfl
  have hLp := len_pos c h s.st
  have hLle := len_le c h s.st
  constructor
  · rintro ⟨hpl, hal, hsl⟩
    have hr := nest_last_rank c.lv s.mid hm hal
    have hst' : s.st = c.S - 1 := by omega
    have hBr : c.B = DmaNest.rank c.lv s.mid + 1 := by rw [hB]; omega
    simp only [rank]
    rw [← hst', hBr, Nat.add_mul (DmaNest.rank c.lv s.mid) 1 (c.len s.st), Nat.one_mul]
    omega
  · intro he
    -- 编号上界:前 st 条 + 本条;本条里 inner·len + p ≤ B·len − 1
    have hin : DmaNest.rank c.lv s.mid * c.len s.st + s.p + 1 ≤ c.B * c.len s.st := by
      have : (DmaNest.rank c.lv s.mid + 1) * c.len s.st ≤ c.B * c.len s.st := Nat.mul_le_mul_right _ (by omega)
      rw [Nat.add_mul, Nat.one_mul] at this; omega
    -- 若 st < S − 1,编号 + 1 ≤ (S − 1)·B·T < 右边(B·len(S − 1) ≥ 1)
    have hBpos : 0 < c.B := by
      have := nest_rank_lt c.lv (zeros c.lv) (nest_inv_zeros c.lv (lv_pos c h)); omega
    have hst' : s.st = c.S - 1 := by
      rcases Nat.lt_or_ge s.st (c.S - 1) with hlt' | hge
      · exfalso
        have hlenT : c.len s.st = c.T := by simp [Cfg.len]; omega
        rw [hlenT] at hin
        have h1 : (s.st + 1) * (c.B * c.T) ≤ (c.S - 1) * (c.B * c.T) := Nat.mul_le_mul_right _ (by omega)
        have h2 : 0 < c.B * c.len (c.S - 1) := Nat.mul_pos hBpos (len_pos c h _)
        simp only [rank] at he
        rw [hlenT] at he
        rw [Nat.succ_mul] at h1
        omega
      · omega
    have hsl : s.st + 1 = c.S := by omega
    simp only [rank] at he
    rw [hst'] at he hin
    have hq : DmaNest.rank c.lv s.mid * c.len (c.S - 1) + s.p + 1 = c.B * c.len (c.S - 1) := by omega
    -- inner·L + p + 1 = B·L,p < L ⇒ p = L − 1、inner = B − 1
    have hL := len_pos c h (c.S - 1)
    rw [← hst'] at hq hL
    have hpL : s.p + 1 = c.len s.st := by
      have e1 : (DmaNest.rank c.lv s.mid * c.len s.st + s.p) % c.len s.st = s.p := by
        rw [Nat.mul_comm, Nat.mul_add_mod, Nat.mod_eq_of_lt hp]
      have e2 : (c.B * c.len s.st - 1) % c.len s.st = c.len s.st - 1 := by
        have : c.B * c.len s.st - 1 = c.len s.st * (c.B - 1) + (c.len s.st - 1) := by
          rw [Nat.mul_sub, Nat.mul_one, Nat.mul_comm]; have : c.len s.st ≤ c.len s.st * c.B := Nat.le_mul_of_pos_right _ hBpos; omega
        rw [this, Nat.mul_add_mod, Nat.mod_eq_of_lt (by omega)]
      have : DmaNest.rank c.lv s.mid * c.len s.st + s.p = c.B * c.len s.st - 1 := by omega
      rw [this] at e1; omega
    refine ⟨hpL, ?_, hsl⟩
    apply nest_rank_last c.lv s.mid hm
    have : (DmaNest.rank c.lv s.mid + 1) * c.len s.st = c.B * c.len s.st := by rw [Nat.add_mul, Nat.one_mul]; omega
    have := Nat.eq_of_mul_eq_mul_right hL this
    rw [hB] at this; exact this

/-- 各条的像素数之和 = HW:(S − 1)·T + len(S − 1) = HW。所以总握手数 = B·HW(每个 (组, tap, 像素) 恰好一次)。 -/
theorem fetch_total (c : Cfg) (h : c.Ok) :
    (c.S - 1) * (c.B * c.T) + c.B * c.len (c.S - 1) = c.B * c.HW := by
  have hS : c.S - 1 + 1 = c.S := by simp [Cfg.S]
  have hlen : c.len (c.S - 1) = (c.HW - 1) % c.T + 1 := by simp [Cfg.len, hS]
  have hS1 : c.S - 1 = (c.HW - 1) / c.T := by simp [Cfg.S]
  rw [hlen, hS1]
  have e := Nat.div_add_mod (c.HW - 1) c.T
  have hm : (c.HW - 1) / c.T * (c.B * c.T) = c.B * (c.T * ((c.HW - 1) / c.T)) := by
    rw [Nat.mul_comm ((c.HW - 1) / c.T), Nat.mul_assoc]
  rw [hm, ← Nat.mul_add]
  have := h.2.1
  congr 1
  omega

/-! ## 例子:4 × 3 的输出(HW = 12)、T = 8:两条(8 + 4 个像素),1×1 核、各 1 组 -/

example : let c : Cfg := ⟨8, 12, 3, 1, 1, 1, 1⟩
    ((List.range 12).map (fun i => let s := (List.range i).foldl (fun s _ => step c s) (init c); (s.st, s.p, s.hout, s.wout))) =
    [(0,0,0,0),(0,1,0,1),(0,2,0,2),(0,3,1,0),(0,4,1,1),(0,5,1,2),(0,6,2,0),(0,7,2,1),
     (1,0,2,2),(1,1,3,0),(1,2,3,1),(1,3,3,2)] := by
  decide

end ConvFetch
