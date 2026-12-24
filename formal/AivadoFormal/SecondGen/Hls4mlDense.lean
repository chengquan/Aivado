/-
  第二个生成器:hls4ml(1.3.1,pip 包;Vivado / Vitis 后端共用的 nnet_utils)的 Dense 层(改进清单第 57 条,2026-12-10)。

  目的:把 Aivado 的「前提感知」方法(对所有生成参数成立的算子定理 + 前提登记表 + 假设完备性检查 + 生成的
  `Admissible_T` + DSE 过滤)搬到别人的参数化生成器上,看要花多少、能不能查出东西。这里只建一个算子:Dense。

  建模对象(逐行对照 hls4ml 1.3.1 的源码,文件在 pip 包 `hls4ml/templates/vivado/nnet_utils/`):
  · `nnet_dense_resource.h` `dense_resource_rf_leq_nin`(Strategy = Resource、ReuseFactor ≤ n_in 时用的核):
    计数器 w_index / in_index / out_index / acc_step 的更新逐条照抄(`leqStep`);
  · 同一文件 `dense_resource_rf_gt_nin_rem0`(Resource、RF > n_in 时用的核;`core_templates.py` 只在这两个里选,
    第三个 `rf_gt_nin` 对 Dense 不用):outidx 表、in_index、带 break 的内层循环(`rem0Step` / `outTable` / `rem0Loop`);
  · 累加器 accum_t = ap_(u)fixed<W, I, AP_TRN, AP_WRAP>:偏置转成 accum_t、每个乘积 static_cast 到 accum_t、`+=` 回绕
    (`castFrac` / `wrapA` / `accOut`)。

  主定理(对全部参数):
  · `leq_correct` / `rem0_correct`:两个核算出来的每个输出 = Dense 的定义 `dense`(权重按 resource 布局 W[j·n_in + i]);
  · `acc_exact`:累加器的位宽 / 小数位满足前提时,回绕的累加 = 精确的和(按累加器的 LSB 计)。
  反例:`leq_bad_5_2_3`(C 里的 assert 放行 n_in = 5、n_out = 2、RF = 3,结果错)、
  `acc_default_overflow`(hls4ml 缺省配置 accum = ap_fixed<16,6>,16 个 4.0 × 1.0 累加得 0,C-sim 也是 0)。
  hls4ml 自己的检查 `_validate_reuse_factor` 的 Lean 转写 `hlsValid` 和它推出前提的定理 `hls_valid_rf_fold` 在最后一节。

  只用 Lean 核心库(没有 Mathlib),证明是结构化的;公理只有三条标准的。
-/

namespace Aivado
namespace SecondGen
namespace Hls4ml

/-! ## 0. 求和与重排 -/

/-- Σ_{i<n} f i。 -/
def sumR : Nat → (Nat → Int) → Int
  | 0, _ => 0
  | k + 1, f => sumR k f + f k

theorem sumR_congr : ∀ (n : Nat) {f g : Nat → Int}, (∀ i, i < n → f i = g i) → sumR n f = sumR n g
  | 0, _, _, _ => rfl
  | k + 1, f, g, h => by
    simp only [sumR]
    rw [sumR_congr k (fun i hi => h i (by omega)), h k (by omega)]

theorem sumR_add : ∀ (n : Nat) (f g : Nat → Int), sumR n (fun i => f i + g i) = sumR n f + sumR n g
  | 0, _, _ => by simp [sumR]
  | k + 1, f, g => by
    simp only [sumR]
    rw [sumR_add k f g]
    omega

theorem sumR_zeroF : ∀ (n : Nat), sumR n (fun _ => 0) = 0
  | 0 => rfl
  | k + 1 => by simp only [sumR]; rw [sumR_zeroF k]; rfl

theorem sumR_append : ∀ (b a : Nat) (f : Nat → Int), sumR (a + b) f = sumR a f + sumR b (fun i => f (a + i))
  | 0, a, f => by simp [sumR]
  | b + 1, a, f => by
    rw [← Nat.add_assoc]
    simp only [sumR]
    rw [sumR_append b a f]
    omega

/-- 按长度 a 的块切开:Σ_{i < b·a} f i = Σ_{t<b} Σ_{r<a} f (t·a + r)。 -/
theorem sumR_blocks : ∀ (b a : Nat) (f : Nat → Int), sumR (b * a) f = sumR b (fun t => sumR a (fun r => f (t * a + r)))
  | 0, a, f => by simp [sumR]
  | b + 1, a, f => by
    rw [Nat.succ_mul, sumR_append a (b * a) f, sumR_blocks b a f]
    rfl

theorem sumR_swap : ∀ (a b : Nat) (F : Nat → Nat → Int),
    sumR a (fun r => sumR b (fun t => F r t)) = sumR b (fun t => sumR a (fun r => F r t))
  | 0, b, F => by simp only [sumR]; rw [sumR_zeroF]
  | a + 1, b, F => by
    simp only [sumR]
    rw [sumR_swap a b F, ← sumR_add]

/-- 只有第 j 项非零的和。 -/
theorem sumR_single : ∀ (n j : Nat) (c : Nat → Int), j < n → sumR n (fun t => if t = j then c t else 0) = c j
  | 0, _, _, h => absurd h (Nat.not_lt_zero _)
  | k + 1, j, c, h => by
    simp only [sumR]
    by_cases hk : j < k
    · rw [sumR_single k j c hk]
      have : ¬ k = j := by omega
      simp [this]
    · have hj : j = k := by omega
      subst hj
      have hz : ∀ i, i < j → (if i = j then c i else 0) = 0 := by
        intro i hi
        have : ¬ i = j := by omega
        simp [this]
      rw [sumR_congr j hz, sumR_zeroF]
      simp

/-- 屏蔽掉 ≥ m 的项。 -/
theorem sumR_mask : ∀ (n m : Nat) (F : Nat → Int), m ≤ n → sumR n (fun w => if w < m then F w else 0) = sumR m F
  | 0, m, F, h => by
    have : m = 0 := by omega
    subst this; rfl
  | k + 1, m, F, h => by
    by_cases hm : m = k + 1
    · subst hm
      simp only [sumR]
      rw [sumR_congr k (g := F) (fun i hi => by simp [show i < k + 1 by omega])]
      simp
    · simp only [sumR]
      rw [sumR_mask k m F (by omega)]
      simp [show ¬ k < m by omega]

/-- 格点和:Σ_{ir<rf} Σ_{t<bf} F (ir + rf·t) = Σ_{w < bf·rf} F w(每个 w 唯一写成 ir + rf·t)。 -/
theorem sumR_grid (rf bf : Nat) (F : Nat → Int) :
    sumR rf (fun ir => sumR bf (fun t => F (ir + rf * t))) = sumR (bf * rf) F := by
  rw [sumR_swap, sumR_blocks]
  apply sumR_congr; intro t _; apply sumR_congr; intro r _
  rw [Nat.mul_comm rf t, Nat.add_comm]

theorem div_of_block (t nin r : Nat) (hr : r < nin) : (t * nin + r) / nin = t := by
  have hn : 0 < nin := by omega
  rw [Nat.add_comm, Nat.mul_comm, Nat.add_mul_div_left _ _ hn, Nat.div_eq_of_lt hr, Nat.zero_add]

theorem mod_of_block (t nin r : Nat) (hr : r < nin) : (t * nin + r) % nin = r := by
  rw [Nat.add_comm, Nat.mul_comm, Nat.add_mul_mod_self_left, Nat.mod_eq_of_lt hr]

/-- 按 resource 布局(W[j·n_in + i])把「输出号 = w / n_in」的项挑出来 = 第 j 个输出的点积。 -/
theorem sumR_dense (nin nout j : Nat) (hj : j < nout) (G : Nat → Int) :
    sumR (nout * nin) (fun w => if w / nin = j then G w else 0) = sumR nin (fun i => G (j * nin + i)) := by
  rw [sumR_blocks]
  have h : ∀ t, t < nout → sumR nin (fun r => if (t * nin + r) / nin = j then G (t * nin + r) else 0) =
      (if t = j then sumR nin (fun r => G (t * nin + r)) else 0) := by
    intro t _
    by_cases htj : t = j
    · subst htj
      simp only [ite_true]
      exact sumR_congr nin (fun r hr => by rw [div_of_block t nin r hr]; simp)
    · rw [ite_eq_right htj, sumR_congr nin (g := fun _ => 0) (fun r hr => by rw [div_of_block t nin r hr, ite_eq_right htj]),
        sumR_zeroF]
  rw [sumR_congr nout h, sumR_single nout j _ hj]

/-! ## 1. Dense 的定义和 Resource 策略的两个核 -/

/-- Dense 的第 j 个输出(精确算术):b_j + Σ_i x_i·W[j·n_in + i](hls4ml 把 Keras / PyTorch 的权重转置成这个布局)。 -/
def dense (nin : Nat) (x W b : Nat → Int) (j : Nat) : Int := b j + sumR nin (fun i => x i * W (j * nin + i))

/-- C 的宏 `DIV_ROUNDUP(n, d) ((n + d - 1) / d)`。 -/
def divRoundup (a b : Nat) : Nat := (a + b - 1) / b

def upd (f : Nat → Int) (k : Nat) (v : Int) : Nat → Int := fun i => if i = k then v else f i

def iterN {α : Type} (f : α → α) : Nat → α → α
  | 0, a => a
  | k + 1, a => f (iterN f k a)

/-- `for (ir = 0; ir < n; ir++) acc = body(ir, acc)`。 -/
def forIr (body : Nat → (Nat → Int) → (Nat → Int)) : Nat → (Nat → Int) → (Nat → Int)
  | 0, acc => acc
  | k + 1, acc => body k (forIr body k acc)

/-! ### 1a. `dense_resource_rf_leq_nin` -/

structure LS where
  acc : Nat → Int
  w : Nat
  inn : Nat
  out : Nat
  step : Nat

/-- MultLoop 的一拍:`acc[out_index] += data[in_index]·weights[w_index]`,然后 w_index += RF;in_index += RF,
    ≥ n_in 时回到 ir;acc_step + 1 ≥ multscale 时 out_index++、acc_step = 0,否则 acc_step++。 -/
def leqStep (nin rf ms ir : Nat) (x W : Nat → Int) (s : LS) : LS :=
  { acc := upd s.acc s.out (s.acc s.out + x s.inn * W s.w)
    w := s.w + rf
    inn := if s.inn + rf ≥ nin then ir else s.inn + rf
    out := if s.step + 1 ≥ ms then s.out + 1 else s.out
    step := if s.step + 1 ≥ ms then 0 else s.step + 1 }

/-- 整个核:multfactor = MIN(n_in, RF),multiplier_limit = DIV_ROUNDUP(n_in·n_out, multfactor),
    block_factor = DIV_ROUNDUP(n_in·n_out, RF),multscale = multiplier_limit / n_out;acc 先放偏置(b)。 -/
def leqKernel (nin nout rf : Nat) (x W b : Nat → Int) : Nat → Int :=
  let ml := divRoundup (nin * nout) (min nin rf)
  let bf := divRoundup (nin * nout) rf
  forIr (fun ir acc => (iterN (leqStep nin rf (ml / nout) ir x W) bf ⟨acc, ir, ir, 0, 0⟩).acc) rf b

/-- 这个核开头的两条 C assert(`multiplier_limit % nout == 0 || rufactor >= nin`、`multiplier_limit == block_factor`)。 -/
def cAssertLeq (nin nout rf : Nat) : Bool :=
  let ml := divRoundup (nin * nout) (min nin rf)
  (ml % nout == 0 || rf ≥ nin) && ml == divRoundup (nin * nout) rf

theorem succ_divmod (k q : Nat) (hq : 0 < q) :
    (k % q + 1 < q → (k + 1) % q = k % q + 1 ∧ (k + 1) / q = k / q) ∧
    (k % q + 1 = q → (k + 1) % q = 0 ∧ (k + 1) / q = k / q + 1) := by
  have e := Nat.mod_add_div k q
  constructor
  · intro h
    have e1 : k + 1 = (k % q + 1) + q * (k / q) := by omega
    rw [e1, Nat.add_mul_mod_self_left, Nat.mod_eq_of_lt h, Nat.add_mul_div_left _ _ hq, Nat.div_eq_of_lt h]
    simp
  · intro h
    have e1 : k + 1 = q * (k / q + 1) := by rw [Nat.mul_add, Nat.mul_one]; omega
    rw [e1, Nat.mul_mod_right, Nat.mul_div_cancel_left _ hq]
    simp

/-- 内层循环的不变式:做了 k 拍以后,w = ir + RF·k、in = ir + RF·(k mod q)、out = k / q、acc_step = k mod q,
    acc 多了前 k 拍的乘积(q = n_in / RF,RF 整除 n_in 时 multscale = q)。 -/
theorem leq_inv (nin rf q ir : Nat) (x W acc0 : Nat → Int) (hq : 0 < q) (hn : nin = rf * q) (hir : ir < rf) :
    ∀ k, (iterN (leqStep nin rf q ir x W) k ⟨acc0, ir, ir, 0, 0⟩).w = ir + rf * k ∧
      (iterN (leqStep nin rf q ir x W) k ⟨acc0, ir, ir, 0, 0⟩).inn = ir + rf * (k % q) ∧
      (iterN (leqStep nin rf q ir x W) k ⟨acc0, ir, ir, 0, 0⟩).out = k / q ∧
      (iterN (leqStep nin rf q ir x W) k ⟨acc0, ir, ir, 0, 0⟩).step = k % q ∧
      ∀ j, (iterN (leqStep nin rf q ir x W) k ⟨acc0, ir, ir, 0, 0⟩).acc j =
        acc0 j + sumR k (fun t => if t / q = j then x (ir + rf * (t % q)) * W (ir + rf * t) else 0)
  | 0 => by simp [iterN, sumR, Nat.zero_mod, Nat.zero_div]
  | k + 1 => by
    obtain ⟨hw, hin, hout, hst, hacc⟩ := leq_inv nin rf q ir x W acc0 hq hn hir k
    simp only [iterN]
    generalize iterN (leqStep nin rf q ir x W) k ⟨acc0, ir, ir, 0, 0⟩ = s at hw hin hout hst hacc
    have hr := Nat.mod_lt k hq
    obtain ⟨c1, c2⟩ := succ_divmod k q hq
    refine ⟨?_, ?_, ?_, ?_, ?_⟩
    · simp only [leqStep]; rw [hw, Nat.mul_succ, Nat.add_assoc]
    · simp only [leqStep]
      rw [hin]
      by_cases hl : k % q + 1 < q
      · have hlt : ¬ (ir + rf * (k % q) + rf ≥ nin) := by
          have : rf * (k % q + 2) ≤ rf * q := Nat.mul_le_mul_left rf (by omega)
          rw [Nat.mul_add] at this; omega
        rw [ite_eq_right hlt, (c1 hl).1, Nat.mul_succ, Nat.add_assoc]
      · have he : k % q + 1 = q := by omega
        have hge : ir + rf * (k % q) + rf ≥ nin := by
          have : rf * (k % q + 1) = rf * q := by rw [he]
          rw [Nat.mul_succ] at this; omega
        rw [ite_eq_left hge, (c2 he).1]; simp
    · simp only [leqStep]
      rw [hst, hout]
      by_cases hl : k % q + 1 < q
      · rw [ite_eq_right (by omega), (c1 hl).2]
      · rw [ite_eq_left (by omega), (c2 (by omega)).2]
    · simp only [leqStep]
      rw [hst]
      by_cases hl : k % q + 1 < q
      · rw [ite_eq_right (by omega), (c1 hl).1]
      · rw [ite_eq_left (by omega), (c2 (by omega)).1]
    · intro j
      simp only [leqStep, upd, sumR]
      rw [hout, hin, hw]
      by_cases hj : j = k / q
      · subst hj; simp only [ite_true]; rw [hacc]; omega
      · rw [ite_eq_right hj, hacc, ite_eq_right (fun h => hj h.symm)]; omega

/-- (ir + RF·t) 除以 / 模 n_in = RF·q:商 = t / q,余数 = ir + RF·(t mod q)(ir < RF)。 -/
theorem split_dm (rf q ir t : Nat) (hir : ir < rf) (hq : 0 < q) :
    (ir + rf * t) / (rf * q) = t / q ∧ (ir + rf * t) % (rf * q) = ir + rf * (t % q) := by
  have hc : ir + rf * (t % q) < rf * q := by
    have : rf * (t % q + 1) ≤ rf * q := Nat.mul_le_mul_left rf (Nat.mod_lt t hq)
    rw [Nat.mul_succ] at this; omega
  have hpos : 0 < rf * q := by omega
  have e : ir + rf * t = (ir + rf * (t % q)) + rf * q * (t / q) := by
    have := Nat.mod_add_div t q
    conv => lhs; rw [← this]
    rw [Nat.mul_add, Nat.mul_assoc, Nat.add_assoc]
  rw [e, Nat.add_mul_div_left _ _ hpos, Nat.div_eq_of_lt hc, Nat.add_mul_mod_self_left, Nat.mod_eq_of_lt hc]
  simp

/-- 外层循环:做完前 k 个 ir,acc_j = b_j + Σ_{ir<k} (第 ir 趟的贡献)。 -/
theorem forIr_sum (body : Nat → (Nat → Int) → (Nat → Int)) (c : Nat → Nat → Int)
    (hb : ∀ ir acc j, body ir acc j = acc j + c ir j) :
    ∀ k (b : Nat → Int) j, forIr body k b j = b j + sumR k (fun ir => c ir j)
  | 0, b, j => by simp [forIr, sumR]
  | k + 1, b, j => by
    simp only [forIr, sumR]
    rw [hb, forIr_sum body c hb k b j]
    omega

/-- ★`dense_resource_rf_leq_nin` 对全部 (n_in, n_out, RF) 正确:RF ≥ 1、RF ≤ n_in(核的适用范围)、RF 整除 n_in 时,
    每个输出 = Dense 的定义。 -/
theorem leq_correct (nin nout rf : Nat) (x W b : Nat → Int) (hrf : 0 < rf) (hle : rf ≤ nin) (hdiv : nin % rf = 0)
    (j : Nat) (hj : j < nout) : leqKernel nin nout rf x W b j = dense nin x W b j := by
  have hq0 := Nat.mod_add_div nin rf
  rw [hdiv, Nat.zero_add] at hq0
  generalize hqd : nin / rf = q at hq0
  have hq : 0 < q := by
    rcases Nat.eq_zero_or_pos q with h | h
    · rw [h, Nat.mul_zero] at hq0; omega
    · exact h
  have hn : nin = rf * q := hq0.symm
  have hnout : 0 < nout := by omega
  have hbf : divRoundup (nin * nout) rf = nout * q := by
    unfold divRoundup
    rw [hn, show rf * q * nout + rf - 1 = (rf - 1) + rf * (nout * q) by rw [Nat.mul_comm nout q, ← Nat.mul_assoc]; omega,
      Nat.add_mul_div_left _ _ hrf, Nat.div_eq_of_lt (by omega), Nat.zero_add]
  have hms : divRoundup (nin * nout) (min nin rf) / nout = q := by
    rw [Nat.min_eq_right hle, hbf, Nat.mul_div_cancel_left _ hnout]
  unfold leqKernel
  rw [hms, hbf]
  let c : Nat → Nat → Int := fun ir j =>
    sumR (nout * q) (fun t => if t / q = j then x (ir + rf * (t % q)) * W (ir + rf * t) else 0)
  -- 只对 ir < RF 的趟用不变式;forIr 只跑 ir < RF
  have key : ∀ k, k ≤ rf → ∀ j, forIr (fun ir acc => (iterN (leqStep nin rf q ir x W) (nout * q) ⟨acc, ir, ir, 0, 0⟩).acc) k b j =
      b j + sumR k (fun ir => c ir j) := by
    intro k
    induction k with
    | zero => intro _ j; simp [forIr, sumR]
    | succ k ih =>
      intro hk j
      simp only [forIr, sumR]
      rw [(leq_inv nin rf q k x W _ hq hn (by omega) (nout * q)).2.2.2.2 j, ih (by omega) j]
      simp only [c]
      omega
  rw [key rf (Nat.le_refl _) j]
  unfold dense
  congr 1
  -- Σ_ir Σ_t [t/q = j] … = Σ_{w < n_in·n_out} [w / n_in = j] x(w mod n_in)·W w = Σ_i x_i·W[j·n_in + i]
  let H : Nat → Int := fun w => if w / nin = j then x (w % nin) * W w else 0
  have hc : ∀ ir, ir < rf → c ir j = sumR (nout * q) (fun t => H (ir + rf * t)) := by
    intro ir hir
    apply sumR_congr; intro t _
    obtain ⟨hd, hm⟩ := split_dm rf q ir t hir hq
    simp only [H]; rw [hn, hd, hm]
  rw [sumR_congr rf hc, sumR_grid,
    show nout * q * rf = nout * nin by rw [hn, Nat.mul_comm rf q, Nat.mul_assoc],
    sumR_dense nin nout j hj (fun w => x (w % nin) * W w)]
  apply sumR_congr; intro i hi
  rw [mod_of_block j nin i hi]

/-- ★反例:n_in = 5、n_out = 2、RF = 3 —— 这个核的两条 C assert 都放行(multiplier_limit = 4,4 mod 2 = 0;
    multiplier_limit = block_factor = 4),但 RF 不整除 n_in,结果不对(x = 1、W = 1 时 Dense 的输出 0 是 5,核算出 6;
    第 4 个乘积写到了 out_index = 2 ≥ n_out,并读了 w_index = 9 / 11 这些越界的权重)。
    hls4ml 的 Python 检查 `_validate_reuse_factor` 拒绝它(第三条「n_in·n_out mod RF = 0」,源码注释说它只是为了 QoR)。 -/
theorem leq_bad_5_2_3 :
    cAssertLeq 5 2 3 = true ∧
    leqKernel 5 2 3 (fun _ => 1) (fun k => if k < 10 then 1 else 0) (fun _ => 0) 0 ≠
      dense 5 (fun _ => 1) (fun k => if k < 10 then 1 else 0) (fun _ => 0) 0 := by
  decide

/-! ### 1b. `dense_resource_rf_gt_nin_rem0` -/

structure RS where
  acc : Nat → Int
  w : Nat
  out : Nat
  done : Bool

/-- MultLoop 的一拍(break 以后什么都不做):`acc[out_index] += data[in_index]·weights[w_index]`;
    w_index += rufactor;≥ n_in·n_out 就 break;否则 out_index += outscale。 -/
def rem0Step (nm ru os inn : Nat) (x W : Nat → Int) (s : RS) : RS :=
  if s.done then s else
    if s.w + ru ≥ nm then
      { acc := upd s.acc s.out (s.acc s.out + x inn * W s.w), w := s.w + ru, out := s.out, done := true }
    else
      { acc := upd s.acc s.out (s.acc s.out + x inn * W s.w), w := s.w + ru, out := s.out + os, done := false }

/-- IndexLoop:`outidx[ir] = outstep; if ((ir+1) % nin == 0) outstep++;`(返回 (表, outstep))。 -/
def outTable (nin : Nat) : Nat → (Nat → Nat) × Nat
  | 0 => (fun _ => 0, 0)
  | k + 1 =>
    let p := outTable nin k
    (fun i => if i = k then p.2 else p.1 i, if (k + 1) % nin = 0 then p.2 + 1 else p.2)

/-- ReuseLoop:每趟 w_index = ir、out_index = outidx[ir],内层循环;之后 in_index++,≥ n_in 时回 0。 -/
def rem0Loop (nin nout ru bf : Nat) (x W : Nat → Int) (tb : Nat → Nat) : Nat → (Nat → Int) × Nat
    → (Nat → Int) × Nat
  | 0, s => s
  | k + 1, s =>
    let p := rem0Loop nin nout ru bf x W tb k s
    ((iterN (rem0Step (nin * nout) ru (ru / nin) p.2 x W) bf ⟨p.1, k, tb k, false⟩).acc,
     if p.2 + 1 ≥ nin then 0 else p.2 + 1)

/-- 整个核:rufactor = MIN(RF, n_in·n_out),block_factor = DIV_ROUNDUP(n_in·n_out, RF),outscale = rufactor / n_in;
    in_index 从 0 起。 -/
def rem0Kernel (nin nout rf : Nat) (x W b : Nat → Int) : Nat → Int :=
  let ru := min rf (nin * nout)
  (rem0Loop nin nout ru (divRoundup (nin * nout) rf) x W (outTable nin ru).1 ru (b, 0)).1

theorem outTable_spec (nin : Nat) (hn : 0 < nin) :
    ∀ k, (outTable nin k).2 = k / nin ∧ ∀ i, i < k → (outTable nin k).1 i = i / nin
  | 0 => by simp [outTable]
  | k + 1 => by
    obtain ⟨h2, h1⟩ := outTable_spec nin hn k
    obtain ⟨c1, c2⟩ := succ_divmod k nin hn
    have hr := Nat.mod_lt k hn
    refine ⟨?_, ?_⟩
    · simp only [outTable]
      rw [h2]
      by_cases hl : k % nin + 1 < nin
      · rw [ite_eq_right (by rw [(c1 hl).1]; omega), (c1 hl).2]
      · rw [ite_eq_left (c2 (by omega)).1, (c2 (by omega)).2]
    · intro i hi
      simp only [outTable]
      by_cases hik : i = k
      · rw [ite_eq_left hik, h2, hik]
      · rw [ite_eq_right hik, h1 i (by omega)]

/-- 内层循环的不变式(固定 ir,in_index = ir mod n_in,out_index 从 ir / n_in 起,n_in 整除 rufactor):
    没 break 时 w = ir + ru·k、out = (ir + ru·k) / n_in;break 了当且仅当 ir + ru·k ≥ n_in·n_out;
    acc 多了前 k 拍里 w 没越界的那些乘积。 -/
theorem rem0_inv (nin nm ru ir : Nat) (x W acc0 : Nat → Int) (hdvd : ru % nin = 0) (hir : ir < nm) :
    ∀ k, ((iterN (rem0Step nm ru (ru / nin) (ir % nin) x W) k ⟨acc0, ir, ir / nin, false⟩).done = decide (ir + ru * k ≥ nm) ∧ k ≥ 1 ∨ k = 0) ∧
      ((iterN (rem0Step nm ru (ru / nin) (ir % nin) x W) k ⟨acc0, ir, ir / nin, false⟩).done = false →
        (iterN (rem0Step nm ru (ru / nin) (ir % nin) x W) k ⟨acc0, ir, ir / nin, false⟩).w = ir + ru * k ∧
        (iterN (rem0Step nm ru (ru / nin) (ir % nin) x W) k ⟨acc0, ir, ir / nin, false⟩).out = (ir + ru * k) / nin) ∧
      (k = 0 → (iterN (rem0Step nm ru (ru / nin) (ir % nin) x W) k ⟨acc0, ir, ir / nin, false⟩).done = false) ∧
      ∀ j, (iterN (rem0Step nm ru (ru / nin) (ir % nin) x W) k ⟨acc0, ir, ir / nin, false⟩).acc j =
        acc0 j + sumR k (fun t => if ir + ru * t < nm then
          (if (ir + ru * t) / nin = j then x (ir % nin) * W (ir + ru * t) else 0) else 0)
  | 0 => by simp [iterN, sumR]
  | k + 1 => by
    obtain ⟨hd, hwo, hz, hacc⟩ := rem0_inv nin nm ru ir x W acc0 hdvd hir k
    simp only [iterN]
    generalize iterN (rem0Step nm ru (ru / nin) (ir % nin) x W) k ⟨acc0, ir, ir / nin, false⟩ = s at hd hwo hz hacc
    -- 没 break 的时候 ir + ru·k < nm
    have hlive : s.done = false → ir + ru * k < nm := by
      intro h
      rcases hd with ⟨hd, _⟩ | hk0
      · rw [h] at hd; exact Nat.lt_of_not_le (by simpa using hd.symm)
      · subst hk0; simpa using hir
    cases hs : s.done with
    | true =>
      have hge : ir + ru * k ≥ nm := by
        rcases hd with ⟨hd, _⟩ | hk0
        · rw [hs] at hd; exact of_decide_eq_true hd.symm
        · exact absurd (hz hk0) (by rw [hs]; decide)
      have hge' : ir + ru * (k + 1) ≥ nm := by rw [Nat.mul_succ]; omega
      have hstep : rem0Step nm ru (ru / nin) (ir % nin) x W s = s := by simp [rem0Step, hs]
      rw [hstep, hs]
      refine ⟨Or.inl ⟨(decide_eq_true hge').symm, by omega⟩, (fun h => by simp at h), by omega, ?_⟩
      intro j
      simp only [sumR]
      rw [hacc j, ite_eq_right (by omega)]
      omega
    | false =>
      obtain ⟨hw, ho⟩ := hwo hs
      have hl := hlive hs
      have hacc' : ∀ j, upd s.acc s.out (s.acc s.out + x (ir % nin) * W s.w) j =
          acc0 j + sumR (k + 1) (fun t => if ir + ru * t < nm then
            (if (ir + ru * t) / nin = j then x (ir % nin) * W (ir + ru * t) else 0) else 0) := by
        intro j
        simp only [upd, sumR]
        rw [ho, hw]
        simp only [hl, ite_true]
        by_cases hj : j = (ir + ru * k) / nin
        · subst hj; simp only [ite_true]; rw [hacc]; omega
        · have hj' : ¬ (ir + ru * k) / nin = j := fun h => hj h.symm
          simp only [hj, hj', ite_false]; rw [hacc]; omega
      by_cases hb : s.w + ru ≥ nm
      · have hstep : rem0Step nm ru (ru / nin) (ir % nin) x W s =
            { acc := upd s.acc s.out (s.acc s.out + x (ir % nin) * W s.w), w := s.w + ru, out := s.out, done := true } := by
          simp [rem0Step, hs, hb]
        rw [hstep]
        refine ⟨Or.inl ⟨(decide_eq_true (by rw [Nat.mul_succ]; omega)).symm, by omega⟩, (fun h => by simp at h),
          by omega, hacc'⟩
      · have hstep : rem0Step nm ru (ru / nin) (ir % nin) x W s =
            { acc := upd s.acc s.out (s.acc s.out + x (ir % nin) * W s.w), w := s.w + ru, out := s.out + ru / nin,
              done := false } := by
          simp [rem0Step, hs, hb]
        rw [hstep]
        refine ⟨Or.inl ⟨(decide_eq_false (by rw [Nat.mul_succ]; omega)).symm, by omega⟩, fun _ => ⟨?_, ?_⟩, by omega,
          hacc'⟩
        · show s.w + ru = ir + ru * (k + 1)
          rw [hw, Nat.mul_succ, Nat.add_assoc]
        · show s.out + ru / nin = (ir + ru * (k + 1)) / nin
          -- (a + ru) / nin = a / nin + ru / nin(n_in 整除 ru)
          have hq := Nat.mod_add_div ru nin
          rw [hdvd, Nat.zero_add] at hq
          rw [ho]
          rcases Nat.eq_zero_or_pos nin with hn0 | hn0
          · subst hn0; simp
          · rw [Nat.mul_succ, ← Nat.add_assoc, ← hq, Nat.add_mul_div_left _ _ hn0, Nat.mul_div_cancel_left _ hn0]

/-- ★`dense_resource_rf_gt_nin_rem0` 对全部 (n_in, n_out, RF) 正确:n_in < RF(核的适用范围)、n_in 整除 RF、
    RF ≤ n_in·n_out 时,每个输出 = Dense 的定义。不要求 RF 整除 n_in·n_out(内层循环的 break 管越界)。 -/
theorem rem0_correct (nin nout rf : Nat) (x W b : Nat → Int) (hn : 0 < nin) (hgt : nin < rf) (hmod : rf % nin = 0)
    (hle : rf ≤ nin * nout) (j : Nat) (hj : j < nout) : rem0Kernel nin nout rf x W b j = dense nin x W b j := by
  have hru : min rf (nin * nout) = rf := Nat.min_eq_left hle
  have hrf : 0 < rf := by omega
  unfold rem0Kernel
  rw [hru]
  generalize hbf : divRoundup (nin * nout) rf = bf
  have hcover : nin * nout ≤ bf * rf := by
    rw [← hbf]; unfold divRoundup
    have := Nat.div_add_mod (nin * nout + rf - 1) rf
    have := Nat.mod_lt (nin * nout + rf - 1) hrf
    have hm : rf * ((nin * nout + rf - 1) / rf) = ((nin * nout + rf - 1) / rf) * rf := Nat.mul_comm _ _
    omega
  have ⟨_, htb⟩ := outTable_spec nin hn rf
  let c : Nat → Nat → Int := fun ir j =>
    sumR bf (fun t => if ir + rf * t < nin * nout then
      (if (ir + rf * t) / nin = j then x (ir % nin) * W (ir + rf * t) else 0) else 0)
  have key : ∀ k, k ≤ rf → (rem0Loop nin nout rf bf x W (outTable nin rf).1 k (b, 0)).2 = k % nin ∧
      ∀ j, (rem0Loop nin nout rf bf x W (outTable nin rf).1 k (b, 0)).1 j = b j + sumR k (fun ir => c ir j) := by
    intro k
    induction k with
    | zero => intro _; simp [rem0Loop, sumR]
    | succ k ih =>
      intro hk
      obtain ⟨hin, hacc⟩ := ih (by omega)
      obtain ⟨c1, c2⟩ := succ_divmod k nin hn
      have hr := Nat.mod_lt k hn
      simp only [rem0Loop]
      rw [hin, htb k (by omega)]
      refine ⟨?_, ?_⟩
      · by_cases hl : k % nin + 1 < nin
        · rw [ite_eq_right (by omega), (c1 hl).1]
        · rw [ite_eq_left (by omega), (c2 (by omega)).1]
      · intro j
        rw [(rem0_inv nin (nin * nout) rf k x W _ hmod (by omega) bf).2.2.2 j, hacc j]
        simp only [sumR, c]
        omega
  rw [(key rf (Nat.le_refl _)).2 j]
  unfold dense
  congr 1
  let H : Nat → Int := fun w => if w / nin = j then x (w % nin) * W w else 0
  have hc : ∀ ir, ir < rf → c ir j = sumR bf (fun t => if ir + rf * t < nin * nout then H (ir + rf * t) else 0) := by
    intro ir _
    apply sumR_congr; intro t _
    simp only [H]
    have hq := Nat.mod_add_div rf nin
    rw [hmod, Nat.zero_add] at hq
    have : (ir + rf * t) % nin = ir % nin := by
      rw [← hq, Nat.mul_assoc, Nat.add_mul_mod_self_left]
    rw [this]
  rw [sumR_congr rf hc, sumR_grid rf bf (fun w => if w < nin * nout then H w else 0), sumR_mask _ _ _ hcover,
    Nat.mul_comm nin nout,
    sumR_dense nin nout j hj (fun w => x (w % nin) * W w)]
  apply sumR_congr; intro i hi
  rw [mod_of_block j nin i hi]

/-- 对照:n_in = 2、n_out = 3、RF = 4 —— hls4ml 的 Python 检查拒绝(6 mod 4 ≠ 0,源码注释:为了 QoR),
    这个核照样算对(`rem0_correct` 的前提都成立;C-sim 也一样,见文档)。 -/
theorem rem0_2_3_4_exact :
    ∀ j, j < 3 → rem0Kernel 2 3 4 (fun i => i + 1) (fun k => k) (fun _ => 0) j =
      dense 2 (fun i => i + 1) (fun k => k) (fun _ => 0) j := by
  intro j hj
  exact rem0_correct 2 3 4 _ _ _ (by decide) (by decide) (by decide) (by decide) j hj

/-! ## 2. 累加器(accum_t = ap_(u)fixed<W, I, AP_TRN, AP_WRAP>) -/

/-- 把一个小数位为 f 的定点码转成小数位为 af 的码:af ≥ f 时左移(准确),否则右移、向 −∞ 截断(AP_TRN)。 -/
def castFrac (f af : Nat) (v : Int) : Int := if f ≤ af then v * (2 ^ (af - f) : Nat) else v / (2 ^ (f - af) : Nat)

/-- 宽 aw、有符号 as(1 / 0)的回绕(AP_WRAP):落到 [lo, lo + 2^aw),lo = −as·2^(aw−1)。 -/
def lo (aw as : Nat) : Int := -((as * 2 ^ (aw - 1) : Nat) : Int)

def wrapA (aw as : Nat) (z : Int) : Int := lo aw as + (z - lo aw as) % ((2 ^ aw : Nat) : Int)

/-- 偏置先 cast 到 accum_t,然后逐个 `acc += static_cast<accum_t>(乘积)`。 -/
def accSum (aw as : Nat) (b : Int) (p : Nat → Int) : Nat → Int
  | 0 => wrapA aw as b
  | k + 1 => wrapA aw as (accSum aw as b p k + wrapA aw as (p k))

/-- 一个输出的累加:x 的码(小数位 xf)、w 的码(小数位 wf)、偏置的码(小数位 bf),乘积的小数位是 xf + wf。 -/
def accOut (n xf wf bf aw af as : Nat) (x w : Nat → Int) (b : Int) : Int :=
  accSum aw as (castFrac bf af b) (fun k => castFrac (xf + wf) af (x k * w k)) n

theorem wrap_add_left (aw as : Nat) (a b : Int) : wrapA aw as (wrapA aw as a + b) = wrapA aw as (a + b) := by
  unfold wrapA
  congr 1
  have : lo aw as + (a - lo aw as) % ((2 ^ aw : Nat) : Int) + b - lo aw as =
      (a - lo aw as) % ((2 ^ aw : Nat) : Int) + b := by omega
  rw [this, show a + b - lo aw as = (a - lo aw as) + b by omega, Int.add_emod ((a - lo aw as) % _) b, Int.emod_emod,
    ← Int.add_emod]

theorem wrap_add_right (aw as : Nat) (a b : Int) : wrapA aw as (a + wrapA aw as b) = wrapA aw as (a + b) := by
  rw [Int.add_comm a, wrap_add_left, Int.add_comm]

/-- 回绕和整数加法交换:一路回绕的累加 = 精确和回绕一次。 -/
theorem accSum_eq (aw as : Nat) (b : Int) (p : Nat → Int) :
    ∀ n, accSum aw as b p n = wrapA aw as (b + sumR n p)
  | 0 => by simp [accSum, sumR]
  | k + 1 => by
    simp only [accSum, sumR]
    rw [accSum_eq aw as b p k, wrap_add_right, wrap_add_left, Int.add_assoc]

theorem wrap_id (aw as : Nat) (z : Int) (h1 : lo aw as ≤ z) (h2 : z < lo aw as + ((2 ^ aw : Nat) : Int)) :
    wrapA aw as z = z := by
  unfold wrapA
  rw [Int.emod_eq_of_lt (by omega) (by omega)]
  omega

/-- 有符号 s 的 W 位码的范围(Int):[−s·2^(W−s), 2^(W−s) − 1](s = 1:[−2^(W−1), 2^(W−1) − 1];s = 0:[0, 2^W − 1])。 -/
def InRange (W s : Nat) (v : Int) : Prop := -((s * 2 ^ (W - s) : Nat) : Int) ≤ v ∧ v < ((2 ^ (W - s) : Nat) : Int)

theorem pow_pos' (k : Nat) : 0 < 2 ^ k := Nat.two_pow_pos k

/-- 两个码相乘的上下界(按符号分四种情形):x·w ≤ max((A−1)(B−1), s·t·A·B),−x·w ≤ max(s·A·(B−1), t·B·(A−1))。 -/
theorem prod_bounds (A B s t : Nat) (x w : Int) (hs : s ≤ 1) (ht : t ≤ 1)
    (hx1 : -((s * A : Nat) : Int) ≤ x) (hx2 : x < (A : Int)) (hw1 : -((t * B : Nat) : Int) ≤ w) (hw2 : w < (B : Int)) :
    x * w ≤ ((max ((A - 1) * (B - 1)) (s * t * (A * B)) : Nat) : Int) ∧
    -(x * w) ≤ ((max (s * (A * (B - 1))) (t * (B * (A - 1))) : Nat) : Int) := by
  have hA : 1 ≤ A := by
    rcases Nat.eq_zero_or_pos A with h | h
    · subst h; simp at hx1 hx2; omega
    · exact h
  have hB : 1 ≤ B := by
    rcases Nat.eq_zero_or_pos B with h | h
    · subst h; simp at hw1 hw2; omega
    · exact h
  have mx1 : ((A - 1) * (B - 1) : Nat) ≤ max ((A - 1) * (B - 1)) (s * t * (A * B)) := Nat.le_max_left _ _
  have mx2 : (s * t * (A * B) : Nat) ≤ max ((A - 1) * (B - 1)) (s * t * (A * B)) := Nat.le_max_right _ _
  have mn1 : (s * (A * (B - 1)) : Nat) ≤ max (s * (A * (B - 1))) (t * (B * (A - 1))) := Nat.le_max_left _ _
  have mn2 : (t * (B * (A - 1)) : Nat) ≤ max (s * (A * (B - 1))) (t * (B * (A - 1))) := Nat.le_max_right _ _
  have cA : ((A - 1 : Nat) : Int) = (A : Int) - 1 := by omega
  have cB : ((B - 1 : Nat) : Int) = (B : Int) - 1 := by omega
  by_cases px : 0 ≤ x <;> by_cases pw : 0 ≤ w
  · -- x ≥ 0, w ≥ 0
    have h1 : x * w ≤ ((A : Int) - 1) * ((B : Int) - 1) :=
      Int.mul_le_mul (by omega) (by omega) pw (by omega)
    have h2 : 0 ≤ x * w := Int.mul_nonneg px pw
    constructor
    · have : ((A : Int) - 1) * ((B : Int) - 1) ≤ ((max ((A - 1) * (B - 1)) (s * t * (A * B)) : Nat) : Int) := by
        rw [← cA, ← cB, ← Int.natCast_mul]; exact Int.ofNat_le.mpr mx1
      omega
    · have : (0 : Int) ≤ ((max (s * (A * (B - 1))) (t * (B * (A - 1))) : Nat) : Int) := Int.natCast_nonneg _
      omega
  · -- x ≥ 0, w < 0:t = 1
    have ht1 : t = 1 := by
      rcases Nat.eq_zero_or_pos t with h | h
      · subst h; simp at hw1; omega
      · omega
    subst ht1
    have h1 : x * (-w) ≤ ((A : Int) - 1) * (B : Int) :=
      Int.mul_le_mul (by omega) (by simp at hw1; omega) (by omega) (by omega)
    have h2 : 0 ≤ x * (-w) := Int.mul_nonneg px (by omega)
    constructor
    · have : (0 : Int) ≤ ((max ((A - 1) * (B - 1)) (1 * s * (A * B)) : Nat) : Int) := Int.natCast_nonneg _
      rw [Int.mul_neg] at h2; omega
    · have : ((A : Int) - 1) * (B : Int) ≤ ((max (s * (A * (B - 1))) (1 * (B * (A - 1))) : Nat) : Int) := by
        rw [← cA, Int.mul_comm, ← Int.natCast_mul]
        exact Int.ofNat_le.mpr (by simpa using mn2)
      rw [Int.mul_neg] at h1; omega
  · -- x < 0, w ≥ 0:s = 1
    have hs1 : s = 1 := by
      rcases Nat.eq_zero_or_pos s with h | h
      · subst h; simp at hx1; omega
      · omega
    subst hs1
    have h1 : (-x) * w ≤ (A : Int) * ((B : Int) - 1) :=
      Int.mul_le_mul (by simp at hx1; omega) (by omega) pw (by omega)
    have h2 : 0 ≤ (-x) * w := Int.mul_nonneg (by omega) pw
    constructor
    · have : (0 : Int) ≤ ((max ((A - 1) * (B - 1)) (1 * t * (A * B)) : Nat) : Int) := Int.natCast_nonneg _
      rw [Int.neg_mul] at h2; omega
    · have : (A : Int) * ((B : Int) - 1) ≤ ((max (1 * (A * (B - 1))) (t * (B * (A - 1))) : Nat) : Int) := by
        rw [← cB, ← Int.natCast_mul]
        exact Int.ofNat_le.mpr (by simpa using mn1)
      rw [Int.neg_mul] at h1; omega
  · -- x < 0, w < 0:s = t = 1
    have hs1 : s = 1 := by
      rcases Nat.eq_zero_or_pos s with h | h
      · subst h; simp at hx1; omega
      · omega
    have ht1 : t = 1 := by
      rcases Nat.eq_zero_or_pos t with h | h
      · subst h; simp at hw1; omega
      · omega
    subst hs1; subst ht1
    have h1 : (-x) * (-w) ≤ (A : Int) * (B : Int) :=
      Int.mul_le_mul (by simp at hx1; omega) (by simp at hw1; omega) (by omega) (by omega)
    have h2 : 0 ≤ (-x) * (-w) := Int.mul_nonneg (by omega) (by omega)
    rw [Int.neg_mul_neg] at h1 h2
    constructor
    · have : (A : Int) * (B : Int) ≤ ((max ((A - 1) * (B - 1)) (1 * 1 * (A * B)) : Nat) : Int) := by
        rw [← Int.natCast_mul]; exact Int.ofNat_le.mpr (by simpa using mx2)
      omega
    · have : (0 : Int) ≤ ((max (1 * (A * (B - 1))) (1 * (B * (A - 1))) : Nat) : Int) := Int.natCast_nonneg _
      omega

/-- 和的上下界:每项 ≤ P、≥ −N ⇒ Σ_{k<n} ≤ n·P、≥ −n·N。 -/
theorem sumR_bounds (P N : Int) (f : Nat → Int) : ∀ n, (∀ k, k < n → f k ≤ P ∧ -(f k) ≤ N) →
    sumR n f ≤ n * P ∧ -(sumR n f) ≤ n * N
  | 0, _ => by simp [sumR]
  | k + 1, h => by
    obtain ⟨i1, i2⟩ := sumR_bounds P N f k (fun i hi => h i (by omega))
    obtain ⟨h1, h2⟩ := h k (by omega)
    simp only [sumR]
    rw [Int.natCast_add, Int.add_mul, Int.add_mul]
    simp only [Int.natCast_one, Int.one_mul]
    omega

/-- ★累加器准确(对全部位宽):小数位对齐(xf + wf ≤ af、bf ≤ af)、码都在各自类型的范围里、
    最坏情况的正向和 < 2^(aw − as)、负向和的绝对值 ≤ as·2^(aw − 1) 时,hls4ml 的回绕累加 = 精确的
    b + Σ x_k·w_k(按累加器的 LSB 计)。四条不等式就是「两个候选的最大值」拆开写:
    正向:max((A−1)(B−1), xs·ws·A·B);负向:max(xs·A·(B−1), ws·B·(A−1));A = 2^(xw−xs) 等。 -/
theorem acc_exact (n xw xf xs ww wf ws bw bf bs aw af as : Nat) (x w : Nat → Int) (b : Int)
    (hxs : xs ≤ 1) (hws : ws ≤ 1) (has : as ≤ 1) (haw : as ≤ aw)
    (hx : ∀ k, k < n → InRange xw xs (x k)) (hw : ∀ k, k < n → InRange ww ws (w k)) (hb : InRange bw bs b)
    (hf1 : xf + wf ≤ af) (hf2 : bf ≤ af)
    (hp1 : n * ((2 ^ (xw - xs) - 1) * (2 ^ (ww - ws) - 1)) * 2 ^ (af - (xf + wf)) + (2 ^ (bw - bs) - 1) * 2 ^ (af - bf)
      < 2 ^ (aw - as))
    (hp2 : n * (xs * ws * (2 ^ (xw - xs) * 2 ^ (ww - ws))) * 2 ^ (af - (xf + wf)) + (2 ^ (bw - bs) - 1) * 2 ^ (af - bf)
      < 2 ^ (aw - as))
    (hn1 : n * (xs * (2 ^ (xw - xs) * (2 ^ (ww - ws) - 1))) * 2 ^ (af - (xf + wf)) + bs * 2 ^ (bw - bs) * 2 ^ (af - bf)
      ≤ as * 2 ^ (aw - 1))
    (hn2 : n * (ws * (2 ^ (ww - ws) * (2 ^ (xw - xs) - 1))) * 2 ^ (af - (xf + wf)) + bs * 2 ^ (bw - bs) * 2 ^ (af - bf)
      ≤ as * 2 ^ (aw - 1)) :
    accOut n xf wf bf aw af as x w b =
      b * ((2 ^ (af - bf) : Nat) : Int) + sumR n (fun k => x k * w k * ((2 ^ (af - (xf + wf)) : Nat) : Int)) := by
  unfold accOut
  rw [accSum_eq]
  have ecb : castFrac bf af b = b * ((2 ^ (af - bf) : Nat) : Int) := by unfold castFrac; rw [ite_eq_left hf2]
  have ecp : ∀ k, castFrac (xf + wf) af (x k * w k) = x k * w k * ((2 ^ (af - (xf + wf)) : Nat) : Int) := by
    intro k; unfold castFrac; rw [ite_eq_left hf1]
  rw [ecb, sumR_congr n (fun k _ => ecp k)]
  generalize hA : 2 ^ (xw - xs) = A at hp1 hp2 hn1 hn2
  generalize hB : 2 ^ (ww - ws) = B at hp1 hp2 hn1 hn2
  generalize hC : 2 ^ (bw - bs) = C at hp1 hp2 hn1 hn2
  generalize hs1 : 2 ^ (af - (xf + wf)) = s1 at hp1 hp2 hn1 hn2
  generalize hs2 : 2 ^ (af - bf) = s2 at hp1 hp2 hn1 hn2
  have hs1p : 0 < s1 := by rw [← hs1]; exact pow_pos' _
  have hs2p : 0 < s2 := by rw [← hs2]; exact pow_pos' _
  have hCp : 0 < C := by rw [← hC]; exact pow_pos' _
  let Pm := max ((A - 1) * (B - 1)) (xs * ws * (A * B))
  let Nm := max (xs * (A * (B - 1))) (ws * (B * (A - 1)))
  -- 每一项乘积的上下界
  have hterm : ∀ k, k < n → x k * w k * (s1 : Int) ≤ ((Pm * s1 : Nat) : Int) ∧
      -(x k * w k * (s1 : Int)) ≤ ((Nm * s1 : Nat) : Int) := by
    intro k hk
    obtain ⟨x1, x2⟩ := hx k hk
    obtain ⟨w1, w2⟩ := hw k hk
    rw [hA] at x1 x2; rw [hB] at w1 w2
    obtain ⟨p1, p2⟩ := prod_bounds A B xs ws (x k) (w k) hxs hws x1 x2 w1 w2
    have s1i : (0 : Int) ≤ s1 := Int.natCast_nonneg _
    rw [Int.natCast_mul, Int.natCast_mul, ← Int.neg_mul]
    exact ⟨Int.mul_le_mul_of_nonneg_right p1 s1i, Int.mul_le_mul_of_nonneg_right p2 s1i⟩
  obtain ⟨su, sl⟩ := sumR_bounds _ _ _ n hterm
  -- 偏置的上下界
  obtain ⟨b1, b2⟩ := hb
  rw [hC] at b1 b2
  have bu : b * (s2 : Int) ≤ (((C - 1) * s2 : Nat) : Int) := by
    rw [Int.natCast_mul]
    exact Int.mul_le_mul_of_nonneg_right (by omega) (Int.natCast_nonneg _)
  have bl : -(b * (s2 : Int)) ≤ ((bs * C * s2 : Nat) : Int) := by
    rw [Int.natCast_mul, ← Int.neg_mul]
    exact Int.mul_le_mul_of_nonneg_right (by omega) (Int.natCast_nonneg _)
  -- 两个候选合成最大值
  have hP : n * Pm * s1 + (C - 1) * s2 < 2 ^ (aw - as) := by
    rcases Nat.le_total ((A - 1) * (B - 1)) (xs * ws * (A * B)) with h | h
    · rw [show Pm = xs * ws * (A * B) from Nat.max_eq_right h]; exact hp2
    · rw [show Pm = (A - 1) * (B - 1) from Nat.max_eq_left h]; exact hp1
  have hN : n * Nm * s1 + bs * C * s2 ≤ as * 2 ^ (aw - 1) := by
    rcases Nat.le_total (xs * (A * (B - 1))) (ws * (B * (A - 1))) with h | h
    · rw [show Nm = ws * (B * (A - 1)) from Nat.max_eq_right h]; exact hn2
    · rw [show Nm = xs * (A * (B - 1)) from Nat.max_eq_left h]; exact hn1
  -- 回绕的区间 [lo, lo + 2^aw) = [−as·2^(aw−1), 2^(aw−as))
  have hw2 : lo aw as + ((2 ^ aw : Nat) : Int) = ((2 ^ (aw - as) : Nat) : Int) := by
    unfold lo
    rcases Nat.eq_zero_or_pos as with h0 | h0
    · subst h0; simp
    · have : as = 1 := by omega
      subst this
      have e : 2 ^ aw = 2 ^ (aw - 1) * 2 := by rw [← Nat.pow_succ]; congr 1; omega
      rw [e, Nat.one_mul, Int.natCast_mul]; omega
  have eN : ((n : Int) * ((Nm * s1 : Nat) : Int)) = ((n * Nm * s1 : Nat) : Int) := by
    rw [Nat.mul_assoc, Int.natCast_mul n]
  have eP : ((n : Int) * ((Pm * s1 : Nat) : Int)) = ((n * Pm * s1 : Nat) : Int) := by
    rw [Nat.mul_assoc, Int.natCast_mul n]
  rw [eN] at sl
  rw [eP] at su
  have hN' : ((n * Nm * s1 : Nat) : Int) + ((bs * C * s2 : Nat) : Int) ≤ ((as * 2 ^ (aw - 1) : Nat) : Int) := by
    rw [← Int.natCast_add]; exact Int.ofNat_le.mpr hN
  have hP' : ((n * Pm * s1 : Nat) : Int) + (((C - 1) * s2 : Nat) : Int) < ((2 ^ (aw - as) : Nat) : Int) := by
    rw [← Int.natCast_add]; exact Int.ofNat_lt.mpr hP
  apply wrap_id
  · unfold lo
    omega
  · rw [hw2]
    omega

/-- ★反例(和 C-sim 一样):hls4ml 1.3.1 `config_from_pytorch_model` 的缺省(granularity = 'model')把 accum_t 也设成
    ap_fixed<16,6>。16 个输入 4.0(码 4096)× 权重 1.0(码 1024)、偏置 0:精确和 64.0(按累加器 LSB 是 65536),
    累加器回绕成 0 —— C-sim 的输出就是 0。(这里小数位也不对齐:20 > 10,乘积先被截掉低 10 位。) -/
theorem acc_default_overflow :
    accOut 16 10 10 10 16 10 1 (fun _ => 4096) (fun _ => 1024) 0 = 0 ∧
    castFrac 20 10 (sumR 16 (fun _ => 4096 * 1024)) = 65536 := by
  decide

/-! ## 3. hls4ml 自己的检查(`FPGABackend._validate_reuse_factor`)和登记表谓词的关系 -/

/-- `_validate_reuse_factor(n_in, n_out, rf)` 的转写(hls4ml 1.3.1 `backends/fpga/fpga_backend.py`):
      multfactor = min(n_in, rf);multiplier_limit = ceil(n_in·n_out / multfactor)(Python 用浮点除再 ceil,
      n_in·n_out < 2^53 时和整数的上取整相同);
      ((multiplier_limit % n_out == 0) or (rf >= n_in)) and ((rf % n_in == 0) or (rf < n_in))   # 注释:FUNCTIONAL CORRECTNESS
      and ((n_in·n_out) % rf == 0)                                                               # 注释:QoR AND EXECUTION TIME
    不合法时 `set_closest_reuse_factor` 换成最近的合法值(打一行 WARNING)。 -/
def hlsValid (nin nout rf : Nat) : Bool :=
  let ml := divRoundup (nin * nout) (min nin rf)
  (ml % nout == 0 || rf ≥ nin) && (rf % nin == 0 || rf < nin) && ((nin * nout) % rf == 0)

/-- ★hls4ml 选出来的 RF(`set_closest_reuse_factor` 只从 `hlsValid` 为真的里面挑)满足登记表 `dense.rf_fold` 的前提:
    RF ≥ 1;RF ≤ n_in 时 RF 整除 n_in;RF > n_in 时 n_in 整除 RF、RF ≤ n_in·n_out。
    (RF < n_in 时要用到第三条 —— 源码注释说它只关 QoR,其实前两条推不出 RF 整除 n_in,见 `leq_bad_5_2_3`。) -/
theorem hls_valid_rf_fold (nin nout rf : Nat) (hn : 0 < nin) (hm : 0 < nout) (hv : hlsValid nin nout rf = true) :
    0 < rf ∧ (rf ≤ nin → nin % rf = 0) ∧ (nin < rf → rf % nin = 0 ∧ rf ≤ nin * nout) := by
  simp only [hlsValid, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq, decide_eq_true_eq] at hv
  obtain ⟨⟨h1, h2⟩, h3⟩ := hv
  have hnm : 0 < nin * nout := Nat.mul_pos hn hm
  have hrf : 0 < rf := by
    rcases Nat.eq_zero_or_pos rf with h | h
    · subst h; rw [Nat.mod_zero] at h3; omega
    · exact h
  refine ⟨hrf, ?_, ?_⟩
  · intro hle
    rcases Nat.lt_or_eq_of_le hle with hlt | heq
    · -- rf < n_in:multiplier_limit = n_in·n_out / rf(整除),它是 n_out 的倍数 ⇒ rf 整除 n_in
      rcases h1 with h1 | h1
      · rw [Nat.min_eq_right hle] at h1
        have hq := Nat.mod_add_div (nin * nout) rf
        rw [h3, Nat.zero_add] at hq
        have hdr : divRoundup (nin * nout) rf = nin * nout / rf := by
          unfold divRoundup
          conv => lhs; rw [← hq]
          rw [show rf * (nin * nout / rf) + rf - 1 = (rf - 1) + rf * (nin * nout / rf) by omega,
            Nat.add_mul_div_left _ _ hrf, Nat.div_eq_of_lt (by omega), Nat.zero_add]
        rw [hdr] at h1
        have hq2 := Nat.mod_add_div (nin * nout / rf) nout
        rw [h1, Nat.zero_add] at hq2
        -- n_in·n_out = rf·(n_out·c) ⇒ n_in = rf·c
        have e : nout * nin = nout * (rf * (nin * nout / rf / nout)) := by
          conv => lhs; rw [Nat.mul_comm, ← hq, ← hq2]
          rw [Nat.mul_left_comm]
        have e2 := Nat.eq_of_mul_eq_mul_left hm e
        rw [e2, Nat.mul_mod_right]
      · omega
    · rw [heq, Nat.mod_self]
  · intro hgt
    rcases h2 with h2 | h2
    · refine ⟨h2, ?_⟩
      exact Nat.le_of_dvd hnm (Nat.dvd_of_mod_eq_zero h3)
    · omega

/-- 对照:hls4ml 的检查比前提严(n_in = 2、n_out = 3、RF = 4 被拒,核照样算对,`rem0_2_3_4_exact`),
    C 里的 assert 比前提松(n_in = 5、n_out = 2、RF = 3 被放行,结果错,`leq_bad_5_2_3`)。 -/
theorem hls_valid_examples : hlsValid 2 3 4 = false ∧ hlsValid 5 2 3 = false ∧ cAssertLeq 5 2 3 = true := by decide

end Hls4ml
end SecondGen
end Aivado
