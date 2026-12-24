/-
ElemVla.lean —— 逐元素运算 ELEM_VLA 档(src/operator/ops/elem/elem_dat2buf.v 的 mode 4 / 5 / 6 / 7)逐拍的对齐(第五十三轮)。
  第三十八轮(Elementwise.lean 的 ewLaneVla / ewOutX)做了「每个 lane 算什么」的函数模型和带停顿的整算子对拍;
  「哪一拍的 A、哪一拍的 B、哪一拍出结果、vld 在哪一拍」这段逐拍的对齐此前没有模型(第 7 节)。

「硬件模型」:按拍的流(Nat → 值),寄存器 = 下一拍的值。一个 lane、B 阶段(A 已经在 FIFO 里,每次握手出 A、B 各一拍):
  · hs t:第 t 拍 B 握手;a t / b t:这一拍出来的 A、B;s / g:广播的系数(运算期间不变);
  · ad1:a_lane_d1,只在握手拍锁 a;
  · u_cmul / u_1psv / u_cadd / u_m7 / u_add / u_mul:一级寄存器(out(t + 1) = f(输入(t)));
  · out_dat 是组合选通(选哪个寄存器的输出),out_dat_vld = 握手延 1 拍(mode 0 ~ 3、6)或 2 拍(mode 4 / 5 / 7)。
  乘法、加法、1 + x 都是任意函数(数值在 FpLib / Elementwise.lean),这里只管对齐。

证明的是(对任意握手节奏,握手可以连着来、也可以隔几拍):
  mode5_aligned   第 t 拍握手 ⇒ 第 t + 2 拍的输出 = add(mul(b t, g), a t) —— 用的是同一次握手的 A 和 B(不是相邻那次的);
  mode4_aligned   = add(mul(a t, 1 + s), t_bc);mode7_aligned = mul(a t, 1 + b t);
  mode1_aligned   mode 0 ~ 3、6:第 t + 1 拍 = f(a t, b t);
  vld_exact       vld 拍 ⇔ 那个延迟之前那一拍有握手 —— 每次握手恰好出一个结果,结果和 vld 同拍。
  ad1_hold        两次握手之间 ad1 不变(没有握手的拍不会把 A 冲掉):mode 5 的加数在乘法结果到的那一拍仍是这次握手的 A。
-/
namespace ElemVla

variable {V : Type}

/-- a_lane_d1:握手拍锁 a,否则保持。 -/
def ad1 (hs : Nat → Bool) (a : Nat → V) (v0 : V) : Nat → V
  | 0 => v0
  | t + 1 => if hs t then a t else ad1 hs a v0 t

/-- 一级寄存器:reg f x (t + 1) = f (x t)。 -/
def reg1 (x : Nat → V) (v0 : V) : Nat → V
  | 0 => v0
  | t + 1 => x t

theorem ad1_next (hs : Nat → Bool) (a : Nat → V) (v0 : V) (t : Nat) (h : hs t = true) : ad1 hs a v0 (t + 1) = a t := by
  simp [ad1, h]

/-- 两次握手之间 ad1 不变。 -/
theorem ad1_hold (hs : Nat → Bool) (a : Nat → V) (v0 : V) (t k : Nat) (h : ∀ j, t < j → j < t + k → hs j = false) :
    ∀ j, j ≤ k → 0 < j → ad1 hs a v0 (t + j) = ad1 hs a v0 (t + 1) := by
  intro j hj hj0
  induction j with
  | zero => omega
  | succ j ih =>
    rcases Nat.eq_zero_or_pos j with h0 | hpos
    · subst h0; rfl
    · have := h (t + j) (by omega) (by omega)
      show ad1 hs a v0 (t + j + 1) = _
      simp only [ad1, this, Bool.false_eq_true, ↓reduceIte]
      exact ih (by omega) hpos

/-- mode 5:out = u_cadd(u_cmul(b, g), ad1)。u_cmul、u_cadd 各一级寄存器,输出是 u_cadd 的寄存器。 -/
def out5 (mul add : V → V → V) (hs : Nat → Bool) (a b : Nat → V) (g v0 : V) : Nat → V :=
  reg1 (fun t => add (reg1 (fun u => mul (b u) g) v0 t) (ad1 hs a v0 t)) v0

theorem mode5_aligned (mul add : V → V → V) (hs : Nat → Bool) (a b : Nat → V) (g v0 : V) (t : Nat) (h : hs t = true) :
    out5 mul add hs a b g v0 (t + 2) = add (mul (b t) g) (a t) := by
  simp only [out5, reg1]
  rw [ad1_next hs a v0 t h]

/-- mode 4:out = u_cadd(u_cmul(a, 1 + s), t_bc);1 + s 是准静态的(u_1ps 的寄存输出,运算前就稳定)。 -/
def out4 (mul add : V → V → V) (a : Nat → V) (ops tbc v0 : V) : Nat → V :=
  reg1 (fun t => add (reg1 (fun u => mul (a u) ops) v0 t) tbc) v0

theorem mode4_aligned (mul add : V → V → V) (a : Nat → V) (ops tbc v0 : V) (t : Nat) :
    out4 mul add a ops tbc v0 (t + 2) = add (mul (a t) ops) tbc := by
  simp [out4, reg1]

/-- mode 7:out = u_m7(ad1, u_1psv(b))。 -/
def out7 (mul : V → V → V) (onep : V → V) (hs : Nat → Bool) (a b : Nat → V) (v0 : V) : Nat → V :=
  reg1 (fun t => mul (ad1 hs a v0 t) (reg1 (fun u => onep (b u)) v0 t)) v0

theorem mode7_aligned (mul : V → V → V) (onep : V → V) (hs : Nat → Bool) (a b : Nat → V) (v0 : V) (t : Nat)
    (h : hs t = true) : out7 mul onep hs a b v0 (t + 2) = mul (a t) (onep (b t)) := by
  simp only [out7, reg1]
  rw [ad1_next hs a v0 t h]

/-- mode 0 ~ 3、6:一级寄存器 f(a, b)。 -/
theorem mode1_aligned (f : V → V → V) (a b : Nat → V) (v0 : V) (t : Nat) :
    reg1 (fun u => f (a u) (b u)) v0 (t + 1) = f (a t) (b t) := rfl

/-- out_dat_vld:握手延 d 拍(d = 1 或 2)。 -/
def vld (hs : Nat → Bool) (d : Nat) (t : Nat) : Bool := if d ≤ t then hs (t - d) else false

/-- vld 拍 ⇔ d 拍之前有握手:每次握手恰好对应一个 vld 拍,而且那一拍的输出就是那次握手的结果(上面的 *_aligned)。 -/
theorem vld_exact (hs : Nat → Bool) (d t : Nat) : vld hs d (t + d) = hs t := by
  simp [vld]

theorem vld_only (hs : Nat → Bool) (d t : Nat) (h : vld hs d t = true) : d ≤ t ∧ hs (t - d) = true := by
  simp only [vld] at h
  split at h
  · exact ⟨by omega, h⟩
  · simp at h

/-- 反例:如果 mode 5 的加数不用 ad1、直接用当拍的 a(第三十八轮的反向对照 M5A),连着两次握手时第 t + 2 拍加的是第 t + 1 次的 A。 -/
theorem mode5_wrong_without_d1 :
    let _hs : Nat → Bool := fun _ => true
    let a : Nat → Nat := fun t => 100 + t
    let b : Nat → Nat := fun t => t
    let mul : Nat → Nat → Nat := fun x y => x * y
    let add : Nat → Nat → Nat := fun x y => x + y
    reg1 (fun t => add (reg1 (fun u => mul (b u) 1) 0 t) (a t)) 0 (0 + 2) ≠ add (mul (b 0) 1) (a 0) := by
  decide

end ElemVla
