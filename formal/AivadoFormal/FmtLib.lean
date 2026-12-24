/-
  共享格式库 src/operator/common/fmt/ 的算术:权重元素译码(fmt_elem_dec)、块点积与块缩放(fmt_block_mac)、
  行累加(fmt_row_acc)、输出缩放前的 round to odd(fmt_out_scale)、格式掩码判断(acc_fmt.vh 的 fmt_in)。
  逐位的规定在 models/mx/mx_mac_ref.py 的文件头;这里把 RTL 的写法照抄成 Lean 函数,再证:
    · 译码 = OCP MX v1.0 §5.3 的字段公式(每个非特殊码),特殊值的判定 = 规范的定义;
    · 每种元素、每块、每行的数值上界,由此得出 RTL 里各个位宽(10 位 wq、5 位 we、45 / 36 / 22 位 P、64 位 ACC)够用;
    · NVFP4 两个半块按 min(se) 对齐相加是精确的;
    · fmt_in 在编进来的格式上答对,掩码里只有一种格式时与运行时的格式码无关(综合成常数)。
  数一律是自然数 / 整数,不引入实数。
-/
namespace Aivado

/-! ## 1. 元素种类与字段 -/

/-- 权重元素的种类(一种元素可以被几种格式共用,如 E2M1 = MXFP4 与 NVFP4)。 -/
inductive FmtElem
  | e2m1 | e2m3 | e3m2 | e4m3 | e5m2 | int8
  deriving DecidableEq, Repr

namespace FmtElem

/-- 指数域位数。 -/
def eb : FmtElem → Nat
  | e2m1 => 2 | e2m3 => 2 | e3m2 => 3 | e4m3 => 4 | e5m2 => 5 | int8 => 0
/-- 尾数域位数。 -/
def mb : FmtElem → Nat
  | e2m1 => 1 | e2m3 => 3 | e3m2 => 2 | e4m3 => 3 | e5m2 => 2 | int8 => 7
/-- 指数偏置(OCP MX v1.0 表 1)。 -/
def bias : FmtElem → Nat
  | e2m1 => 1 | e2m3 => 1 | e3m2 => 3 | e4m3 => 7 | e5m2 => 15 | int8 => 0
/-- 元素码的位数。 -/
def bits : FmtElem → Nat
  | e2m1 => 4 | e2m3 => 6 | e3m2 => 6 | int8 => 8 | e4m3 => 8 | e5m2 => 8
/-- 真值 = 整数值 × 2^-F。 -/
def F : FmtElem → Nat
  | e2m1 => 1 | e2m3 => 3 | e3m2 => 4 | e4m3 => 9 | e5m2 => 16 | int8 => 6

end FmtElem

open FmtElem

/-- 浮点元素的 F 就是 bias + m − 1:最小的次正规数 2^(1−bias−m) 变成整数 1。 -/
theorem fmtF_float : ∀ e : FmtElem, e ≠ int8 → e.F = e.bias + e.mb - 1 := by
  intro e; cases e <;> decide

/-! ## 2. 规范:OCP MX v1.0 §5.3 的字段公式(真值 × 2^F) -/

def specE (e : FmtElem) (c : Nat) : Nat := (c / 2 ^ e.mb) % 2 ^ e.eb
def specM (e : FmtElem) (c : Nat) : Nat := c % 2 ^ e.mb
def specS (e : FmtElem) (c : Nat) : Bool := (c / 2 ^ (e.eb + e.mb)) % 2 = 1

/-- |真值| × 2^F:次正规(E = 0)M;正规 (2^m + M) · 2^(E−1)。
    (真值 = 2^(E−bias) · (1 + M/2^m),乘 2^F = 2^(bias+m−1) 后就是这个整数。) -/
def specMag (e : FmtElem) (c : Nat) : Nat :=
  if specE e c = 0 then specM e c else (2 ^ e.mb + specM e c) * 2 ^ (specE e c - 1)

/-- 规范的 NaN:E4M3 只有 S.1111.111;E5M2 是 S.11111.{01,10,11};其余元素没有。 -/
def specNan (e : FmtElem) (c : Nat) : Bool :=
  match e with
  | e4m3 => specE e c = 15 ∧ specM e c = 7
  | e5m2 => specE e c = 31 ∧ specM e c ≠ 0
  | _ => false

/-- 规范的 Inf:只有 E5M2 的 S.11111.00。 -/
def specInf (e : FmtElem) (c : Nat) : Bool :=
  match e with
  | e5m2 => specE e c = 31 ∧ specM e c = 0
  | _ => false

/-- 规范的整数值(真值 × 2^F);INT8 是补码(真值 = int8 × 2^-6)。 -/
def specVal (e : FmtElem) (c : Nat) : Int :=
  match e with
  | int8 => if c < 128 then (c : Int) else (c : Int) - 256
  | _ => if specS e c then -(specMag e c : Int) else (specMag e c : Int)

/-! ## 3. RTL:fmt_elem_dec 的写法 -/

/-- E2M1 的查表(RTL 的 case 语句)。 -/
def rtlE2m1 (c : Nat) : Nat :=
  match c % 8 with
  | 0 => 0 | 1 => 1 | 2 => 2 | 3 => 3 | 4 => 4 | 5 => 6 | 6 => 8 | _ => 12

/-- (尾数绝对值 mag, 左移量 we, nan, inf),与 fmt_elem_dec 的 always 块逐分支对应。 -/
def rtlDec (e : FmtElem) (c : Nat) : Nat × Nat × Bool × Bool :=
  match e with
  | e2m1 => (rtlE2m1 c, 0, false, false)
  | e3m2 => (if (c / 4) % 8 = 0 then c % 4 else (4 + c % 4) * 2 ^ ((c / 4) % 8 - 1), 0, false, false)
  | e2m3 => (if (c / 8) % 4 = 0 then c % 8 else (8 + c % 8) * 2 ^ ((c / 8) % 4 - 1), 0, false, false)
  | e4m3 =>
    if c % 128 = 127 then (0, 0, true, false)
    else if (c / 8) % 16 = 0 then (c % 8, 0, false, false)
    else (8 + c % 8, (c / 8) % 16 - 1, false, false)
  | e5m2 =>
    if (c / 4) % 32 = 31 then (0, 0, c % 4 ≠ 0, c % 4 = 0)
    else if (c / 4) % 32 = 0 then (c % 4, 0, false, false)
    else (4 + c % 4, (c / 4) % 32 - 1, false, false)
  | int8 => (0, 0, false, false)

/-- RTL 的符号位:码的最高位。 -/
def rtlSgn (e : FmtElem) (c : Nat) : Bool := (c / 2 ^ (e.bits - 1)) % 2 = 1

/-- RTL 的 wq(10 位有符号)。 -/
def rtlWq (e : FmtElem) (c : Nat) : Int :=
  match e with
  | int8 => if c < 128 then (c : Int) else (c : Int) - 256
  | _ => if rtlSgn e c then -((rtlDec e c).1 : Int) else ((rtlDec e c).1 : Int)

def rtlWe (e : FmtElem) (c : Nat) : Nat := (rtlDec e c).2.1
def rtlNan (e : FmtElem) (c : Nat) : Bool := (rtlDec e c).2.2.1
def rtlInf (e : FmtElem) (c : Nat) : Bool := (rtlDec e c).2.2.2

/-- 元素的整数值 wq · 2^we(真值 × 2^F)。 -/
def rtlVal (e : FmtElem) (c : Nat) : Int := rtlWq e c * 2 ^ rtlWe e c

/-! ## 4. 译码 = 规范 -/

/-- 穷举的工具:p 对 0 … n−1 都成立(在 Bool 上一次算完,内核只展开一层列表)。 -/
def allBelow (n : Nat) (p : Nat → Bool) : Bool := (List.range n).all p

/-- 穷举得到的结论:allBelow 算出 true,命题就对 0 … n−1 的每个 c 成立。 -/
theorem forall_below {n : Nat} (P : Nat → Prop) [DecidablePred P]
    (h : allBelow n (fun c => decide (P c)) = true) : ∀ c, c < n → P c := by
  intro c hc
  unfold allBelow at h
  rw [List.all_eq_true] at h
  exact of_decide_eq_true (h c (List.mem_range.mpr hc))

/-- ★E2M1 的查表就是字段公式(MXFP4 / NVFP4 的元素)。 -/
theorem fmt_e2m1_exact : ∀ c, c < 16 → rtlVal e2m1 c = specVal e2m1 c :=
  forall_below _ (by decide +kernel)
/-- ★E2M3(MXFP6)每个码的译码值 = 字段公式。 -/
theorem fmt_e2m3_exact : ∀ c, c < 64 → rtlVal e2m3 c = specVal e2m3 c :=
  forall_below _ (by decide +kernel)
/-- ★E3M2(MXFP6)每个码的译码值 = 字段公式。 -/
theorem fmt_e3m2_exact : ∀ c, c < 64 → rtlVal e3m2 c = specVal e3m2 c :=
  forall_below _ (by decide +kernel)
/-- ★INT8(MXINT8)每个码的译码值 = 补码。 -/
theorem fmt_int8_exact : ∀ c, c < 256 → rtlVal int8 c = specVal int8 c :=
  forall_below _ (by decide +kernel)
/-- ★E4M3(MXFP8 / FP8)每个非 NaN 码的译码值 = 字段公式;NaN 判定 = 规范,且 E4M3 没有 Inf。 -/
theorem fmt_e4m3_exact : ∀ c, c < 256 →
    rtlNan e4m3 c = specNan e4m3 c ∧ rtlInf e4m3 c = false ∧
    (specNan e4m3 c = false → rtlVal e4m3 c = specVal e4m3 c) :=
  forall_below _ (by decide +kernel)
/-- ★E5M2(MXFP8 / FP8)每个非特殊码的译码值 = 字段公式;NaN / Inf 判定 = 规范。 -/
theorem fmt_e5m2_exact : ∀ c, c < 256 →
    rtlNan e5m2 c = specNan e5m2 c ∧ rtlInf e5m2 c = specInf e5m2 c ∧
    (specNan e5m2 c = false → specInf e5m2 c = false → rtlVal e5m2 c = specVal e5m2 c) :=
  forall_below _ (by decide +kernel)
/-- 特殊码在 RTL 里 wq = 0(值由旗标带出,不进点积)。 -/
theorem fmt_special_wq_zero : ∀ c, c < 256 →
    (rtlNan e4m3 c → rtlWq e4m3 c = 0) ∧ (rtlNan e5m2 c ∨ rtlInf e5m2 c → rtlWq e5m2 c = 0) :=
  forall_below _ (by decide +kernel)

/-! ## 5. 元素的范围:RTL 的 wq 10 位有符号、we 5 位够用 -/

/-- 每种元素 |wq · 2^we| 的最大值(非特殊码)。E4M3 = 448 · 2^9,E5M2 = 57344 · 2^16。 -/
def fmtMaxAbs : FmtElem → Nat
  | e2m1 => 12 | e2m3 => 60 | e3m2 => 448 | e4m3 => 229376 | e5m2 => 3758096384 | int8 => 128

/-- ★译码器内部的 wq 放得进 10 位有符号(|wq| ≤ 448 < 2^9),we ≤ 29 放得进 5 位;|值| 不超过 fmtMaxAbs。 -/
theorem fmt_e5m2_range : ∀ c, c < 256 →
    (rtlWq e5m2 c).natAbs ≤ 7 ∧ rtlWe e5m2 c ≤ 29 ∧ (rtlVal e5m2 c).natAbs ≤ fmtMaxAbs e5m2 :=
  forall_below _ (by decide +kernel)
theorem fmt_e4m3_range : ∀ c, c < 256 →
    (rtlWq e4m3 c).natAbs ≤ 15 ∧ rtlWe e4m3 c ≤ 14 ∧ (rtlVal e4m3 c).natAbs ≤ fmtMaxAbs e4m3 :=
  forall_below _ (by decide +kernel)
theorem fmt_int8_range : ∀ c, c < 256 → rtlWe int8 c = 0 ∧ (rtlVal int8 c).natAbs ≤ fmtMaxAbs int8 :=
  forall_below _ (by decide +kernel)
theorem fmt_e3m2_range : ∀ c, c < 64 → rtlWe e3m2 c = 0 ∧ (rtlVal e3m2 c).natAbs ≤ fmtMaxAbs e3m2 :=
  forall_below _ (by decide +kernel)
theorem fmt_e2m3_range : ∀ c, c < 64 → rtlWe e2m3 c = 0 ∧ (rtlVal e2m3 c).natAbs ≤ fmtMaxAbs e2m3 :=
  forall_below _ (by decide +kernel)
theorem fmt_e2m1_range : ∀ c, c < 16 → rtlWe e2m1 c = 0 ∧ (rtlVal e2m1 c).natAbs ≤ fmtMaxAbs e2m1 :=
  forall_below _ (by decide +kernel)
/-- 不是 FP8 的元素最大 |wq| = 448 < 2^9:10 位有符号的 wq 够用。 -/
theorem fmt_wq_fits : fmtMaxAbs e3m2 < 2 ^ 9 ∧ fmtMaxAbs e2m3 < 2 ^ 9 ∧ fmtMaxAbs e2m1 < 2 ^ 9 ∧
    fmtMaxAbs int8 < 2 ^ 9 := by decide

/-! ## 5b. 预移位:fmt_elem_dec 的输出 wv = wq << (we mod 16)、wh = we ≥ 16 -/

/-- 译码器输出的预移位整数值。 -/
def rtlWv (e : FmtElem) (c : Nat) : Int := rtlWq e c * 2 ^ (rtlWe e c % 16)
/-- 译码器输出的「乘积后再左移 16 位」标志(0 或 1)。 -/
def rtlWh (e : FmtElem) (c : Nat) : Nat := rtlWe e c / 16

/-- ★E5M2:wv · 2^(16·wh) 就是元素的整数值;|wv| < 2^18(DSP 的乘法口放得下);wh ≤ 1。 -/
theorem fmt_e5m2_preshift : ∀ c, c < 256 →
    rtlWv e5m2 c * 2 ^ (16 * rtlWh e5m2 c) = rtlVal e5m2 c ∧ (rtlWv e5m2 c).natAbs < 2 ^ 18 ∧ rtlWh e5m2 c ≤ 1 :=
  forall_below _ (by decide +kernel)
/-- ★E4M3:wh 恒为 0(we ≤ 14),wv 就是元素的整数值,|wv| < 2^18。 -/
theorem fmt_e4m3_preshift : ∀ c, c < 256 →
    rtlWh e4m3 c = 0 ∧ rtlWv e4m3 c = rtlVal e4m3 c ∧ (rtlWv e4m3 c).natAbs < 2 ^ 18 :=
  forall_below _ (by decide +kernel)
/-- 一个乘积 wv · qa(|qa| ≤ 128)< 2^25:有 FP8 元素时乘积寄存器取 26 位有符号够用。 -/
theorem fmt_product_fits (wv qa : Int) (hw : wv.natAbs < 2 ^ 18) (hq : qa.natAbs ≤ 128) :
    (wv * qa).natAbs < 2 ^ 25 := by
  rw [Int.natAbs_mul]
  have h : wv.natAbs * qa.natAbs ≤ wv.natAbs * 128 := Nat.mul_le_mul_left _ hq
  omega

/-- ★符号挪到激活上:RTL 的 wv 只放 |wv|,把元素符号 s 乘到激活 a 上,乘积不变。 -/
theorem fmt_sign_to_act (m a : Int) (s : Bool) :
    (if s then -m else m) * a = m * (if s then -a else a) := by
  cases s <;> simp [Int.neg_mul, Int.mul_neg]
/-- ★8 位激活 a ∈ [-128, 127] 取负后 |±a| ≤ 128 且落在 9 位有符号里,fmt_product_fits 的前提照样成立。 -/
theorem fmt_act_neg_fits (a : Int) (s : Bool) (lo : -128 ≤ a) (hi : a ≤ 127) :
    (if s then -a else a).natAbs ≤ 128 ∧ -256 ≤ (if s then -a else a) ∧ (if s then -a else a) < 256 := by
  cases s <;> simp <;> omega

/-! ## 6. 块点积的上界 → P 的位宽 -/

/-- 两个整数列表的点积。 -/
def fmtDot : List Int → List Int → Int
  | a :: as, b :: bs => a * b + fmtDot as bs
  | _, _ => 0

/-- 点积的绝对值 ≤ 长度 × A × B(|a| ≤ A,|b| ≤ B)。 -/
theorem fmtDot_abs (A B : Nat) : ∀ (ws xs : List Int), (∀ a ∈ ws, a.natAbs ≤ A) → (∀ b ∈ xs, b.natAbs ≤ B) →
    (fmtDot ws xs).natAbs ≤ ws.length * (A * B) := by
  intro ws
  induction ws with
  | nil => intro xs _ _; simp [fmtDot]
  | cons a as ih =>
    intro xs hw hx
    cases xs with
    | nil => simp [fmtDot]
    | cons b bs =>
      have h1 : a.natAbs ≤ A := hw a (by simp)
      have h2 : b.natAbs ≤ B := hx b (by simp)
      have h3 := ih bs (fun x hx' => hw x (by simp [hx'])) (fun x hx' => hx x (by simp [hx']))
      have h4 : (a * b).natAbs ≤ A * B := by
        rw [Int.natAbs_mul]
        exact Nat.mul_le_mul h1 h2
      have h5 := Int.natAbs_add_le (a * b) (fmtDot as bs)
      simp only [fmtDot, List.length_cons, Nat.succ_mul]
      omega

/-- ★一块 32 个元素 × MXINT8 激活(|qa| ≤ 128)的 |P| 上界,对应 fmt_block_mac 的几档内部位宽 PW:
    E5M2 < 2^44(PW = 45);E4M3 < 2^30(PW = 31);E2M1 / E2M3 / E3M2 / INT8 < 2^21(PW = 22)。 -/
theorem fmt_block_P_fits (e : FmtElem) (ws xs : List Int) (hl : ws.length = 32)
    (hw : ∀ a ∈ ws, a.natAbs ≤ fmtMaxAbs e) (hx : ∀ b ∈ xs, b.natAbs ≤ 128) :
    (fmtDot ws xs).natAbs < 2 ^ 44 ∧ (e ≠ e5m2 → (fmtDot ws xs).natAbs < 2 ^ 30) ∧
    (e ≠ e4m3 → e ≠ e5m2 → (fmtDot ws xs).natAbs < 2 ^ 21) := by
  have h := fmtDot_abs (fmtMaxAbs e) 128 ws xs hw hx
  rw [hl] at h
  cases e <;> simp [fmtMaxAbs] at h ⊢ <;> omega

/-! ### 6b. 一块的口(2026-12-10,前提登记表剩余假设证明)

`fmt_block_P_fits` 的三条假设(一块 32 个元素;每个元素在格式的最大值以内;激活 |qa| ≤ 128)原来在前提登记表里归为
「结构」「结构」「信任」(人工审过)。fmt_block_mac 的口是 32 个元素码(每个 `bits e` 位)和 32 个 MXINT8 激活(8 位补码);
把一块写成这两组码经 RTL 译码器(`rtlVal`)出来的整数,三条都是定理。 -/

/-- 每种元素:码在 `bits e` 位以内时,译出来的整数不超过 fmtMaxAbs(第 5 节逐码证的六条合起来)。 -/
theorem fmt_range_bits (e : FmtElem) (c : Nat) (hc : c < 2 ^ e.bits) : (rtlVal e c).natAbs ≤ fmtMaxAbs e := by
  cases e
  · exact (fmt_e2m1_range c hc).2
  · exact (fmt_e2m3_range c hc).2
  · exact (fmt_e3m2_range c hc).2
  · exact (fmt_e4m3_range c hc).2.2
  · exact (fmt_e5m2_range c hc).2.2
  · exact (fmt_int8_range c hc).2

/-- 一块的权重:32 个 `bits e` 位的元素码经 fmt_elem_dec 译出的整数。 -/
def fmtBlockW (e : FmtElem) (cs : Fin 32 → Fin (2 ^ e.bits)) : List Int := List.ofFn fun i => rtlVal e (cs i).val

/-- 一块的激活:32 个 MXINT8 码(8 位补码)的整数值。 -/
def fmtBlockA (as : Fin 32 → Fin 256) : List Int := List.ofFn fun i => rtlVal int8 (as i).val

/-- ★fmt_block_mac 口上的一块:32 个元素、每个元素不超过格式的最大值、每个激活 |qa| ≤ 128 —— 即 `fmt_block_P_fits`
    的三条假设,对任何码字都成立。 -/
theorem fmt_block_decoded (e : FmtElem) (cs : Fin 32 → Fin (2 ^ e.bits)) (as : Fin 32 → Fin 256) :
    (fmtBlockW e cs).length = 32 ∧ (∀ a ∈ fmtBlockW e cs, a.natAbs ≤ fmtMaxAbs e) ∧
    (∀ b ∈ fmtBlockA as, b.natAbs ≤ 128) := by
  refine ⟨by simp [fmtBlockW], ?_, ?_⟩
  · intro a ha
    simp only [fmtBlockW, List.mem_ofFn] at ha
    obtain ⟨i, rfl⟩ := ha
    exact fmt_range_bits e _ (cs i).isLt
  · intro b hb
    simp only [fmtBlockA, List.mem_ofFn] at hb
    obtain ⟨i, rfl⟩ := hb
    exact (fmt_int8_range _ (as i).isLt).2

/-! ## 7. NVFP4 的块缩放:两个 16 元素半块对齐相加是精确的 -/

/-- E4M3 缩放码 → (带号尾数 sm, 指数 se),值 = sm · 2^(se − 9);与 fmt_block_mac 的 e4m3s 函数相同。 -/
def nvSm (c : Nat) : Int :=
  let m := if (c / 8) % 16 = 0 then c % 8 else 8 + c % 8
  if (c / 128) % 2 = 1 then -(m : Int) else (m : Int)
def nvSe (c : Nat) : Nat := if (c / 8) % 16 = 0 then 0 else (c / 8) % 16 - 1

/-- ★块缩放的拆法与 E4M3 元素的译码一致:sm · 2^se = E4M3 的整数值(真值 × 2^9),NaN 码除外。 -/
theorem nv_scale_decode : ∀ c, c < 256 → c % 128 ≠ 127 → nvSm c * 2 ^ nvSe c = rtlVal e4m3 c :=
  forall_below _ (by decide +kernel)

/-- RTL 的合并:m = min(se0, se1),P' = P0·sm0 << (se0 − m) + P1·sm1 << (se1 − m)。 -/
def nvCombine (p0 p1 sm0 sm1 : Int) (se0 se1 : Nat) : Int :=
  p0 * sm0 * 2 ^ (se0 - min se0 se1) + p1 * sm1 * 2 ^ (se1 - min se0 se1)

/-- ★对齐相加不丢位:P' · 2^m = P0·sm0·2^se0 + P1·sm1·2^se1(块的精确值,T = sa + m)。 -/
theorem nv_combine_exact (p0 p1 sm0 sm1 : Int) (se0 se1 : Nat) :
    nvCombine p0 p1 sm0 sm1 se0 se1 * 2 ^ (min se0 se1) = p0 * sm0 * 2 ^ se0 + p1 * sm1 * 2 ^ se1 := by
  unfold nvCombine
  have h0 : se0 - min se0 se1 + min se0 se1 = se0 := Nat.sub_add_cancel (Nat.min_le_left _ _)
  have h1 : se1 - min se0 se1 + min se0 se1 = se1 := Nat.sub_add_cancel (Nat.min_le_right _ _)
  have e0 : (2 : Int) ^ se0 = 2 ^ (se0 - min se0 se1) * 2 ^ (min se0 se1) := by rw [← Int.pow_add, h0]
  have e1 : (2 : Int) ^ se1 = 2 ^ (se1 - min se0 se1) * 2 ^ (min se0 se1) := by rw [← Int.pow_add, h1]
  rw [e0, e1, Int.add_mul]
  simp only [Int.mul_assoc]

/-- ★NVFP4 的 |P'| < 2^34(PW = 36 够用):半块 |P| ≤ 16·12·128,|sm| ≤ 15,对齐左移 ≤ 14。 -/
theorem nv_combine_fits (p0 p1 sm0 sm1 : Int) (se0 se1 : Nat)
    (hp0 : p0.natAbs ≤ 24576) (hp1 : p1.natAbs ≤ 24576) (hs0 : sm0.natAbs ≤ 15) (hs1 : sm1.natAbs ≤ 15)
    (he0 : se0 ≤ 14) (he1 : se1 ≤ 14) : (nvCombine p0 p1 sm0 sm1 se0 se1).natAbs < 2 ^ 34 := by
  unfold nvCombine
  have k0 : se0 - min se0 se1 ≤ 14 := by omega
  have k1 : se1 - min se0 se1 ≤ 14 := by omega
  have q0 : ((2 : Int) ^ (se0 - min se0 se1)).natAbs ≤ 16384 := by
    rw [Int.natAbs_pow]; simpa using Nat.pow_le_pow_right (by decide) k0
  have q1 : ((2 : Int) ^ (se1 - min se0 se1)).natAbs ≤ 16384 := by
    rw [Int.natAbs_pow]; simpa using Nat.pow_le_pow_right (by decide) k1
  have a0 : (p0 * sm0 * 2 ^ (se0 - min se0 se1)).natAbs ≤ 24576 * 15 * 16384 := by
    rw [Int.natAbs_mul, Int.natAbs_mul]
    exact Nat.mul_le_mul (Nat.mul_le_mul hp0 hs0) q0
  have a1 : (p1 * sm1 * 2 ^ (se1 - min se0 se1)).natAbs ≤ 24576 * 15 * 16384 := by
    rw [Int.natAbs_mul, Int.natAbs_mul]
    exact Nat.mul_le_mul (Nat.mul_le_mul hp1 hs1) q1
  have := Int.natAbs_add_le (p0 * sm0 * 2 ^ (se0 - min se0 se1)) (p1 * sm1 * 2 ^ (se1 - min se0 se1))
  omega

/-- E4M3 缩放码的 |sm| ≤ 15、se ≤ 14(NaN 码之外),nv_combine_fits 的前提成立。 -/
theorem nv_scale_range : ∀ c, c < 256 → c % 128 ≠ 127 → (nvSm c).natAbs ≤ 15 ∧ nvSe c ≤ 14 :=
  forall_below _ (by decide +kernel)

/-! ## 8. 行累加:64 位累加器不溢出;E5M2 的预移位 G = 11 而不是 16 的原因 -/

/-- 一块对累加器的贡献:(P << G) 算术右移 min(d, 63) 位(向下取整)。 -/
def fmtTerm (G : Nat) (p : Int) (d : Nat) : Int := (p * 2 ^ G) >>> (min d 63)

/-- 一行 nb 块的累加值,ts = 各块的 T。 -/
def fmtAcc (G tmax : Nat) : List Int → List Nat → Int
  | p :: ps, t :: ts => fmtTerm G p (tmax - t) + fmtAcc G tmax ps ts
  | _, _ => 0

/-- 右移是向下取整:term · 2^d ≤ P · 2^G < (term + 1) · 2^d。 -/
theorem fmtTerm_floor (G : Nat) (p : Int) (d : Nat) :
    fmtTerm G p d * 2 ^ (min d 63) ≤ p * 2 ^ G ∧ p * 2 ^ G < (fmtTerm G p d + 1) * 2 ^ (min d 63) := by
  unfold fmtTerm
  rw [Int.shiftRight_eq_div_pow]
  have hpos : (0 : Int) < 2 ^ (min d 63) := Int.pow_pos (by decide)
  exact ⟨Int.ediv_mul_le _ (Int.ne_of_gt hpos), Int.lt_ediv_add_one_mul_self _ hpos⟩

/-- 右移不会让绝对值变大:|term| ≤ |P| · 2^G。 -/
theorem fmtTerm_abs (G : Nat) (p : Int) (d : Nat) : (fmtTerm G p d).natAbs ≤ p.natAbs * 2 ^ G := by
  obtain ⟨h1, h2⟩ := fmtTerm_floor G p d
  have hpos : (1 : Int) ≤ 2 ^ (min d 63) := Int.pow_pos (by decide)
  have hp : ((p.natAbs * 2 ^ G : Nat) : Int) = (p * 2 ^ G).natAbs := by simp [Int.natAbs_mul, Int.natAbs_pow]
  generalize (2 : Int) ^ (min d 63) = P at *
  generalize fmtTerm G p d = t at *
  generalize p * 2 ^ G = a at *
  by_cases ht : 0 ≤ t
  · have : t ≤ t * P := by
      have := Int.mul_le_mul_of_nonneg_left hpos ht
      simpa using this
    omega
  · have htn : t + 1 ≤ 0 := by omega
    have : (t + 1) * P ≤ t + 1 := by
      have := Int.mul_le_mul_of_nonpos_left htn hpos
      simpa using this
    omega

/-- 累加值 ≤ 块数 × B × 2^G(每块 |P| ≤ B)。 -/
theorem fmtAcc_abs (G tmax B : Nat) : ∀ (ps : List Int) (ts : List Nat), (∀ p ∈ ps, p.natAbs ≤ B) →
    (fmtAcc G tmax ps ts).natAbs ≤ ps.length * (B * 2 ^ G) := by
  intro ps
  induction ps with
  | nil => intro ts _; simp [fmtAcc]
  | cons p ps ih =>
    intro ts hp
    cases ts with
    | nil => simp [fmtAcc]
    | cons t ts =>
      have h1 : p.natAbs ≤ B := hp p (by simp)
      have h2 := ih ts (fun x hx => hp x (by simp [hx]))
      have h3 := fmtTerm_abs G p (tmax - t)
      have h4 := Int.natAbs_add_le (fmtTerm G p (tmax - t)) (fmtAcc G tmax ps ts)
      have h5 : p.natAbs * 2 ^ G ≤ B * 2 ^ G := Nat.mul_le_mul_right _ h1
      simp only [fmtAcc, List.length_cons, Nat.succ_mul]
      omega

/-- ★K ≤ 8192(≤ 256 块)时 64 位累加器放得下:E5M2 用 G = 11(|P| < 2^44),其余 G = 16(|P| < 2^34)。 -/
theorem fmtAcc_fits_64 (G tmax B : Nat) (ps : List Int) (ts : List Nat) (hp : ∀ p ∈ ps, p.natAbs ≤ B)
    (hn : ps.length ≤ 256) (hb : (G = 11 ∧ B < 2 ^ 44) ∨ (G = 16 ∧ B < 2 ^ 34)) :
    (fmtAcc G tmax ps ts).natAbs < 2 ^ 63 := by
  have h := fmtAcc_abs G tmax B ps ts hp
  have h2 : ps.length * (B * 2 ^ G) ≤ 256 * (B * 2 ^ G) := Nat.mul_le_mul_right _ hn
  rcases hb with ⟨rfl, hB⟩ | ⟨rfl, hB⟩
  · have : 256 * (B * 2 ^ 11) < 2 ^ 63 := by
      have : B * 2 ^ 11 < 2 ^ 44 * 2 ^ 11 := Nat.mul_lt_mul_of_pos_right hB (by decide)
      omega
    omega
  · have : 256 * (B * 2 ^ 16) < 2 ^ 63 := by
      have : B * 2 ^ 16 < 2 ^ 34 * 2 ^ 16 := Nat.mul_lt_mul_of_pos_right hB (by decide)
      omega
    omega

/-- E5M2 若也用 G = 16 会溢出:256 块最坏的 |P| = 32·7·2^29·128 时,256 · |P| · 2^16 ≥ 2^63。 -/
theorem fmt_e5m2_needs_G11 : 256 * (32 * fmtMaxAbs e5m2 * 128) * 2 ^ 16 ≥ 2 ^ 63 := by decide

/-- 各种块的最坏 |P| 落在 fmtAcc_fits_64 的两档里。 -/
theorem fmt_block_bounds :
    32 * fmtMaxAbs e5m2 * 128 < 2 ^ 44 ∧ 32 * fmtMaxAbs e4m3 * 128 < 2 ^ 34 ∧
    2 * 24576 * 15 * 16384 < 2 ^ 34 ∧ 32 * fmtMaxAbs e3m2 * 128 < 2 ^ 34 := by decide

/-! ## 9. 行值的指数:RTL 的 e2base 常数 = 260 + F + G(OCP MX、FP8),143 + G(NVFP4) -/

/-- fmt_row_acc 里按元素种类(NVFP4 单列)选的常数。 -/
def rtlE2base (nv : Bool) (e : FmtElem) : Nat :=
  if nv then 159 else
  match e with
  | e5m2 => 287 | e4m3 => 285 | int8 => 282 | e3m2 => 280 | e2m3 => 279 | e2m1 => 277

/-- G:E5M2 为 11,其余 16。 -/
def fmtG (e : FmtElem) : Nat := if e = e5m2 then 11 else 16

/-- ★RTL 的常数与公式一致:块值 = P' · 2^(T − e2base0),e2base0 = 254 + 6 + F(块缩放 2^(SA−127) · 2^(SW−127)、
    激活 2^-6、元素 2^-F);NVFP4 是 127 + 6 + 9 + 1(激活、E4M3 缩放的 2^-9、E2M1 的 2^-1);再加预移位 G。 -/
theorem fmt_e2base_formula : ∀ e : FmtElem,
    rtlE2base false e = 254 + 6 + e.F + fmtG e ∧ rtlE2base true e2m1 = 127 + 6 + 9 + 1 + fmtG e2m1 := by
  intro e; cases e <;> decide

/-! ## 10. 输出缩放前的 round to odd(fmt_out_scale ②) -/

/-- |ACC| 右移 sh 位,移掉的位非 0 时最低位置 1。 -/
def rto (m sh : Nat) : Nat := if m % 2 ^ sh = 0 then m / 2 ^ sh else (m / 2 ^ sh) ||| 1

/-- ★没丢位时是精确的:rto · 2^sh = m。 -/
theorem rto_exact (m sh : Nat) (h : m % 2 ^ sh = 0) : rto m sh * 2 ^ sh = m := by
  unfold rto
  simp only [h, ↓reduceIte]
  have := Nat.div_add_mod m (2 ^ sh)
  rw [h, Nat.add_zero, Nat.mul_comm] at this
  exact this

/-- ★丢了位时结果是奇数(信息「不是精确值」留在最低位,之后一次舍入到 FP16 不会被它骗成平局)。 -/
theorem rto_odd (m sh : Nat) (h : m % 2 ^ sh ≠ 0) : rto m sh % 2 = 1 := by
  unfold rto
  simp only [h, ↓reduceIte]
  rw [Nat.or_mod_two_eq_one]
  right; rfl

/-- ★误差不到 1 个保留单位:(rto − 1) · 2^sh < m < (rto + 1) · 2^sh(m > 0 时)。 -/
theorem rto_close (m sh : Nat) : m < (rto m sh + 1) * 2 ^ sh ∧ rto m sh * 2 ^ sh ≤ m + 2 ^ sh := by
  have hp : 0 < 2 ^ sh := Nat.two_pow_pos sh
  have hd := Nat.div_add_mod m (2 ^ sh)
  have hm := Nat.mod_lt m hp
  unfold rto
  split
  · constructor
    · rw [Nat.add_mul, Nat.one_mul, Nat.mul_comm]; omega
    · rw [Nat.mul_comm]; omega
  · have ho : (m / 2 ^ sh) ||| 1 ≤ m / 2 ^ sh + 1 := by
      exact Nat.or_le_add
    have hg : m / 2 ^ sh ≤ (m / 2 ^ sh) ||| 1 := Nat.left_le_or
    constructor
    · have : (m / 2 ^ sh + 1) * 2 ^ sh ≤ ((m / 2 ^ sh) ||| 1) * 2 ^ sh + 2 ^ sh := by
        rw [Nat.add_mul, Nat.one_mul]; exact Nat.add_le_add_right (Nat.mul_le_mul_right _ hg) _
      rw [Nat.add_mul, Nat.one_mul] at this ⊢
      rw [Nat.mul_comm (m / 2 ^ sh)] at this
      omega
    · have : ((m / 2 ^ sh) ||| 1) * 2 ^ sh ≤ (m / 2 ^ sh + 1) * 2 ^ sh := Nat.mul_le_mul_right _ ho
      rw [Nat.add_mul, Nat.one_mul, Nat.mul_comm (m / 2 ^ sh)] at this
      omega

/-! ## 11. 格式掩码:acc_fmt.vh 的 fmt_in -/

/-- 第 f 位。 -/
def bit16 (x f : BitVec 16) : Bool := ((x >>> f) &&& 1#16) == 1#16

/-- fmt_in(set, grp, f):set 与 grp 不相交 → 0;set 全在 grp 里 → 1;否则看 f 在不在 set ∩ grp。 -/
def fmtIn (set grp f : BitVec 16) : Bool :=
  if (set &&& grp) == 0#16 then false
  else if (set &&& ~~~grp) == 0#16 then true
  else bit16 set f && bit16 grp f

/-! 下面两条 ★ 定理原来用 `bv_decide` 证(SAT 证书的检查要信编译器,公理里多一条 `_native.bv_decide`);
    2026-12-17 改成逐位的结构化证明,只用 Lean 核心的 BitVec / Nat 引理,公理只有 propext、Classical.choice、Quot.sound。 -/

/-- y &&& 1 == 1 就是 y 的第 0 位。 -/
theorem bit16_and_one (y : BitVec 16) : (y &&& 1#16 == 1#16) = y.getLsbD 0 := by
  cases hb : y.getLsbD 0
  · simp only [beq_eq_false_iff_ne, ne_eq]
    intro h
    have := congrArg (fun z => z.getLsbD 0) h
    simp only [BitVec.getLsbD_and, BitVec.getLsbD_one, hb] at this
    simp at this
  · simp only [beq_iff_eq]
    apply BitVec.eq_of_getLsbD_eq
    intro i _
    simp only [BitVec.getLsbD_and, BitVec.getLsbD_one]
    by_cases h0 : i = 0
    · subst h0; simp only [hb]; decide
    · simp [h0]

/-- bit16 x f 就是 x 的第 f.toNat 位(f ≥ 16 时两边都是 false)。 -/
theorem bit16_eq_getLsbD (x f : BitVec 16) : bit16 x f = x.getLsbD f.toNat := by
  unfold bit16
  rw [BitVec.ushiftRight_eq', bit16_and_one, BitVec.getLsbD_ushiftRight, Nat.add_zero]

/-- ★对编进来的格式(set 的第 f 位为 1),fmt_in 的回答就是「f 在 grp 里」。 -/
theorem fmtIn_sound (set grp f : BitVec 16) (hf : f < 16#16) (hs : bit16 set f = true) :
    fmtIn set grp f = bit16 grp f := by
  have hlt : f.toNat < 16 := BitVec.lt_def.mp hf
  rw [bit16_eq_getLsbD] at hs
  unfold fmtIn
  rw [bit16_eq_getLsbD, bit16_eq_getLsbD, hs, Bool.true_and]
  split
  · -- set ∩ grp = 0:第 f 位在 set 里,就不在 grp 里
    rename_i h
    have h' : set &&& grp = 0#16 := by simpa using h
    have := congrArg (fun z => z.getLsbD f.toNat) h'
    simp only [BitVec.getLsbD_and, BitVec.getLsbD_zero, hs, Bool.true_and] at this
    exact this.symm
  · split
    · -- set ⊆ grp:第 f 位在 set 里,就在 grp 里
      rename_i _ h
      have h' : set &&& ~~~grp = 0#16 := by simpa using h
      have := congrArg (fun z => z.getLsbD f.toNat) h'
      simp only [BitVec.getLsbD_and, BitVec.getLsbD_not, BitVec.getLsbD_zero, hs, Bool.true_and,
        hlt, decide_true] at this
      cases hg : grp.getLsbD f.toNat <;> simp_all
    · rfl

/-- 非 0 且 set &&& (set − 1) = 0 的 16 位数只有一位是 1:有 k,第 i 位为 1 当且仅当 i = k
    (经 toNat 用核心的 `Nat.and_sub_one_eq_zero_iff_isPowerOfTwo`:set.toNat = 2^k)。 -/
theorem fmt_onehot16 (set : BitVec 16) (h1 : set ≠ 0#16) (h2 : (set &&& (set - 1#16)) = 0#16) :
    ∃ k, ∀ i, set.getLsbD i = decide (k = i) := by
  have hn : set.toNat ≠ 0 := by
    intro h; apply h1; apply BitVec.eq_of_toNat_eq; simpa using h
  have hsub : (set - 1#16).toNat = set.toNat - 1 := by
    rw [BitVec.toNat_sub]
    have := set.isLt
    simp only [BitVec.toNat_ofNat] at *
    omega
  have hand : set.toNat &&& (set.toNat - 1) = 0 := by
    have := congrArg BitVec.toNat h2
    rw [BitVec.toNat_and, hsub] at this
    simpa using this
  obtain ⟨k, hk⟩ := (Nat.and_sub_one_eq_zero_iff_isPowerOfTwo hn).mp hand
  refine ⟨k, fun i => ?_⟩
  rw [← BitVec.testBit_toNat, hk, Nat.testBit_two_pow]

/-- 只有一位的 set:对任何 grp,set 和 grp 不相交,或者 set 全在 grp 里。 -/
theorem fmt_onehot16_split (set grp : BitVec 16) (h1 : set ≠ 0#16) (h2 : (set &&& (set - 1#16)) = 0#16) :
    (set &&& grp) = 0#16 ∨ (set &&& ~~~grp) = 0#16 := by
  obtain ⟨k, hk⟩ := fmt_onehot16 set h1 h2
  cases hg : grp.getLsbD k
  · left
    apply BitVec.eq_of_getLsbD_eq
    intro i _
    simp only [BitVec.getLsbD_and, BitVec.getLsbD_zero, hk]
    by_cases hi : k = i
    · subst hi; simp [hg]
    · simp [hi]
  · right
    apply BitVec.eq_of_getLsbD_eq
    intro i _
    simp only [BitVec.getLsbD_and, BitVec.getLsbD_not, BitVec.getLsbD_zero, hk]
    by_cases hi : k = i
    · subst hi; simp [hg]
    · simp [hi]

/-- ★掩码里只有一种格式时,fmt_in 与运行时的格式码无关(综合成常数,没有按格式的选择逻辑)。 -/
theorem fmtIn_single_const (set grp f g : BitVec 16) (h1 : set ≠ 0#16) (h2 : (set &&& (set - 1#16)) = 0#16) :
    fmtIn set grp f = fmtIn set grp g := by
  unfold fmtIn
  rcases fmt_onehot16_split set grp h1 h2 with h | h
  · simp [h]
  · by_cases h' : (set &&& grp) = 0#16
    · simp [h']
    · simp [h', h]

end Aivado
