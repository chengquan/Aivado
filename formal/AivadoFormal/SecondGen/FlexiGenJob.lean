import AivadoFormal.SecondGen.FlexiGenArray

/-
  FlexiGen VersaCore:一个作业(job)层面的模型和定理(改进清单第 73 条,外部审稿 v1222 M4:
  「只有一条定理、两项登记、一个位宽前提;要 2–3 个不同性质的前提」)。

  照抄的是 snax_cluster b999090b 的 hw/chisel_acc/src/main/scala/snax_acc/:
    versacore/VersaCore.scala   CSR:take_in_new_c(tnc)、temporal_accumulation_times(K)、output_times(T)、
                                subtraction_constant_i(sub)、arrayShapeCfg、dataTypeCfg;
                                computeFireCounter = BasicCounter(32, ceil = K),每次 computeFire 加一;
                                accAddExtIn := computeFireCounter.value === 0 && take_in_new_c === 1;
                                D_p2s.in.valid := … && dOutputValidCounter.value === K − 1(ceil 同为 K,数的是累加器的输出,
                                和 computeFire 一一对应);output_d_serial_factor = Mux(arrayOutputDWidth ≤ S, 1,
                                Mux(Mu·Nu·Dw / S = 0, 1, Mu·Nu·Dw / S));require:Mu·Nu·Dw > S 时 S 整除 Mu·Nu·Dw
    versacore/Accumulator.scala accumulatorReg := Adder(in1, Mux(accAddExtIn, in2, accumulatorReg)) —— 累加器只有一个块
                                (Mu × Nu 个)的存储,作业之间不清零
    versacore/Array.scala       `in_subtraction`(= subtraction_constant_i)接到阵列口上,阵列里没有任何地方读它
    utils/Counters.scala        BasicCounter(hasCeil):next = value < ceil − 1 ? value + 1 : 0(32 位;ceil = 0 时 ceil − 1 = 2^32 − 1)
  驱动(snax-versacore-to-lib.c):set_versacore_csr(take_in_new_c, K, output_times, subtraction, shape, type);
    gen_subtraction_config(a, b) = (uint8 b << 8) | uint8 a;golden(util/sim/snax_utils.py block_gemm_golden_model)
    逐块算 D = C + Σ (A − a)(B − b)。

  ★ `job_correct`(作业):K ≥ 1(32 位)、`tnc = 1 ∨ T ≤ 1`、零点 CSR 译出来是 0 时,作业的第 j 个 D(j < T)在输出 (m, n) 上
    = bits Dw(C_j 或作业开始时累加器里的值 + Σ_{t<K} Σ_k (A − a)(B − b)),并且 D 恰好在第 jK + K − 1 步送出。
    两条数据通路假设(一步的加法树、C 的接法)不在这里证,由 `array_step` / `array_cin` 的结论消掉 —— 它们要的是
    `versacore.shape` / `versacore.acc_width` 的生成期前提(定理之间的依赖)。
  ★ `d_serial_exact`(生成期):S > 0、Mu·Nu·Dw ≤ 阵列 D 口、Mu·Nu·Dw > S 时 S 整除它,则串行化拍数 × S = max(S, Mu·Nu·Dw):
    一个块的每一位都送出去,没有多送的整拍。
  反例:`bad_k0_hang`(K = 0:前 2^32 − 1 步一个 D 都不送)、`bad_reuse_two_tiles`(tnc = 0、T = 2:第二块把第一块也加进来)、
  `bad_zero_point`(零点 3:硬件不减)、`bad_d_serial`(Mu·Nu·Dw = 96、S = 64:第三个输出不送)。
-/

namespace Aivado
namespace SecondGen
namespace FlexiGen

open Aivado.SecondGen.Hls4ml (sumR sumR_append)

/-! ## 1. 数据通路的两条定理(∀ 形式,`job_correct` 的两条假设由它们的结论消掉) -/

/-- 数据通路合同(一步):对任意一拍 A、B,加法树在输出 (m, n) 上的值 = Σ_k sval A · sval B(模 2^Dw)。
    写成一个命名的命题,`job_correct` 的假设和 `array_step` 的结论是同一个常量(覆盖检查按 isDefEq 对上)。 -/
def StepOK (mu ku nu P s aw bw cw dw : Nat) : Prop :=
  ∀ (A B : Nat → Int) (m n : Nat), m < mu → n < nu →
    tree dw (mulOut mu ku nu P aw bw cw A B) s (m * nu + n) =
      sumR ku (fun k => sval aw (A (m * ku + k)) * sval bw (B (n * ku + k))) % M dw

/-- 数据通路合同(C):C 的通道 (m, n) 接到 Dw 位的累加器输入后,模 2^Dw 等于 C 的 Cw 位有符号值。 -/
def CinOK (mu nu P cw dw : Nat) : Prop :=
  ∀ (C : Nat → Int) (m n : Nat), m < mu → n < nu →
    cIn mu nu P cw dw C (m * nu + n) % M dw = sval cw (C (m * nu + n)) % M dw

/-- ★ 一个空间步就是 `step_eq`,对全部 A、B、m、n。 -/
theorem array_step (mu ku nu P s aw bw cw dw : Nat)
    (hku : ku = 2 ^ s) (hP : mu * ku * nu ≤ P) (hdc : dw ≤ cw) : StepOK mu ku nu P s aw bw cw dw :=
  fun A B m n hm hn => step_eq mu ku nu P s aw bw cw dw A B hku hP hdc m n hm hn

/-- ★ C 的接法。 -/
theorem array_cin (mu ku nu P s cw dw : Nat)
    (hku : ku = 2 ^ s) (hP : mu * ku * nu ≤ P) (hdc : dw ≤ cw) : CinOK mu nu P cw dw := by
  intro C m n hm hn
  have hj : m * nu + n < mu * nu := by
    have : (m + 1) * nu ≤ mu * nu := Nat.mul_le_mul_right nu hm
    rw [Nat.add_mul, Nat.one_mul] at this; omega
  have hk : 0 < ku := by rw [hku]; exact Nat.two_pow_pos s
  have hjP : m * nu + n < P := by
    have h1 : mu * nu ≤ mu * ku * nu := by
      rw [Nat.mul_assoc, Nat.mul_comm ku nu, ← Nat.mul_assoc]; exact Nat.le_mul_of_pos_right _ hk
    omega
  simp only [cIn, hj, hjP, and_self, ite_true]
  unfold bits sval bits
  rw [Int.emod_emod, emod_down hdc]
  apply cong_down hdc
  rw [sx_emod, Int.emod_emod]

/-! ## 2. 作业模型(照抄 VersaCore.scala 的计数器和累加控制) -/

/-- `ceil - 1.U`,32 位(configWidth = 32):K = 0 时是 2^32 − 1。 -/
def cm1 (K : Nat) : Nat := (K + (2 ^ 32 - 1)) % 2 ^ 32

/-- BasicCounter(hasCeil)的一次 tick。 -/
def cnext (K v : Nat) : Nat := if v < cm1 K then v + 1 else 0

/-- 第 i 次 tick 之前的计数值(作业开始时 reset 成 0)。 -/
def cval (K : Nat) : Nat → Nat
  | 0 => 0
  | i + 1 => cnext K (cval K i)

/-- 第 i 步的 accAddExtIn:computeFireCounter = 0 且 take_in_new_c = 1。 -/
def ext (K tnc i : Nat) : Bool := cval K i == 0 && tnc == 1

/-- 一步:累加器 = Adder(加法树, accAddExtIn ? 下一拍 C : 累加器);状态 = (累加器, 已经取走的 C 拍数)。 -/
def jstep (dw K tnc : Nat) (tv cv : Nat → Int) (i : Nat) (st : Int × Nat) : Int × Nat :=
  if ext K tnc i then (add dw (tv i) (cv st.2), st.2 + 1) else (add dw (tv i) st.1, st.2)

/-- 一个输出通道上 i 步之后的状态;`prev` 是作业开始时累加器里的值(作业之间不清零)。 -/
def jrun (dw K tnc : Nat) (tv cv : Nat → Int) (prev : Int) : Nat → Int × Nat
  | 0 => (prev, 0)
  | i + 1 => jstep dw K tnc tv cv i (jrun dw K tnc tv cv prev i)

/-- 第 i 步之后累加器的输出送进 D 的串行化器(output_times ≠ 0 时):dOutputValidCounter = K − 1。 -/
def emits (K i : Nat) : Bool := cval K i == cm1 K

/-- 零点 CSR 的两个 int8(gen_subtraction_config 的逆)。 -/
def zpa (sub : Nat) : Int := sx 8 ((sub % 256 : Nat) : Int)
def zpb (sub : Nat) : Int := sx 8 ((sub / 256 % 256 : Nat) : Int)

/-- 硬件:作业的第 j 个 D 在通道 lane 上的值 = 第 (j + 1)·K 步之后的累加器(哪一步送出由 `emits` 定)。
    第 i 步的 A、B 是 `A i`、`B i`,第 c 拍 C 是 `C c`。零点 CSR 不进硬件。 -/
def jobD (mu ku nu P s aw bw cw dw K tnc : Nat) (A B C : Nat → Nat → Int) (prev : Int) (lane j : Nat) : Int :=
  (jrun dw K tnc (fun i => tree dw (mulOut mu ku nu P aw bw cw (A i) (B i)) s lane)
    (fun c => cIn mu nu P cw dw (C c) lane) prev ((j + 1) * K)).1

/-- 驱动 / golden 的意思:第 j 块 D = (tnc = 1 时 C_j,否则作业开始时累加器里的值) + Σ_t Σ_k (A − a)(B − b),模 2^Dw。 -/
def jobSpec (ku nu aw bw cw dw K tnc sub : Nat) (A B C : Nat → Nat → Int) (prev : Int) (m n j : Nat) : Int :=
  bits dw ((if tnc = 1 then sval cw (C j (m * nu + n)) else prev) +
    sumR K (fun t => sumR ku (fun k =>
      (sval aw (A (j * K + t) (m * ku + k)) - zpa sub) * (sval bw (B (j * K + t) (n * ku + k)) - zpb sub))))

/-! ## 3. 计数器和累加的引理 -/

theorem cm1_eq {K : Nat} (hK : 0 < K) (hKw : K < 2 ^ 32) : cm1 K = K - 1 := by
  unfold cm1
  have h2 : 0 < 2 ^ 32 := Nat.two_pow_pos 32
  have : K + (2 ^ 32 - 1) = (K - 1) + 2 ^ 32 := by omega
  rw [this, Nat.add_mod_right, Nat.mod_eq_of_lt (by omega)]

theorem cval_mod {K : Nat} (hK : 0 < K) (hKw : K < 2 ^ 32) : ∀ i, cval K i = i % K
  | 0 => by simp [cval]
  | i + 1 => by
    rw [cval, cval_mod hK hKw i, cnext, cm1_eq hK hKw]
    have hr := Nat.mod_lt i hK
    have hd := Nat.mod_add_div i K
    generalize i % K = r at hd hr ⊢
    generalize i / K = q at hd
    subst hd
    split
    · rw [show r + K * q + 1 = (r + 1) + K * q by omega, Nat.add_mul_mod_self_left, Nat.mod_eq_of_lt (by omega)]
    · rw [show r + K * q + 1 = K * (q + 1) by rw [Nat.mul_add]; omega, Nat.mul_mod_right]

theorem jrun_succ (dw K tnc : Nat) (tv cv : Nat → Int) (prev : Int) (i : Nat) :
    jrun dw K tnc tv cv prev (i + 1) = jstep dw K tnc tv cv i (jrun dw K tnc tv cv prev i) := rfl

theorem blk_mod {K : Nat} (j t : Nat) (ht : t < K) : (j * K + t) % K = t := by
  rw [Nat.add_comm, Nat.add_mul_mod_self_right, Nat.mod_eq_of_lt ht]

/-- tnc = 1:第 j 块第 t 步(t < K)之后,累加器 = (C_j + 前 t + 1 步的和) mod 2^Dw,取走了 j + 1 拍 C。 -/
theorem run_tile {dw K : Nat} (hK : 0 < K) (hKw : K < 2 ^ 32) (tv cv : Nat → Int) (prev : Int) (j : Nat)
    (h0 : (jrun dw K 1 tv cv prev (j * K)).2 = j) :
    ∀ t, t < K → jrun dw K 1 tv cv prev (j * K + t + 1) =
      ((cv j + sumR (t + 1) (fun u => tv (j * K + u))) % M dw, j + 1)
  | 0, _ => by
    have hc : cval K (j * K) = 0 := by rw [cval_mod hK hKw, Nat.mul_mod_left]
    have he : ext K 1 (j * K) = true := by simp [ext, hc]
    rw [Nat.add_zero, jrun_succ]
    unfold jstep
    simp only [he, ↓reduceIte]
    rw [h0, add_eq, Prod.mk.injEq]
    refine ⟨congrArg (· % M dw) ?_, rfl⟩
    simp only [sumR, Nat.add_zero]
    omega
  | t + 1, ht => by
    have ih := run_tile hK hKw tv cv prev j h0 t (by omega)
    have hc : cval K (j * K + (t + 1)) = t + 1 := by rw [cval_mod hK hKw, blk_mod j (t + 1) ht]
    have he : ext K 1 (j * K + (t + 1)) = false := by simp [ext, hc]
    rw [show j * K + (t + 1) + 1 = (j * K + t + 1) + 1 by omega, jrun_succ, ih]
    unfold jstep
    rw [show j * K + t + 1 = j * K + (t + 1) by omega]
    simp only [he, Bool.false_eq_true, ↓reduceIte]
    rw [add_eq, Prod.mk.injEq, Int.add_emod_emod]
    refine ⟨congrArg (· % M dw) ?_, rfl⟩
    simp only [sumR]
    omega

/-- tnc = 1:j 块之后正好取走 j 拍 C。 -/
theorem run_ncs {dw K : Nat} (hK : 0 < K) (hKw : K < 2 ^ 32) (tv cv : Nat → Int) (prev : Int) :
    ∀ j, (jrun dw K 1 tv cv prev (j * K)).2 = j
  | 0 => by simp [jrun]
  | j + 1 => by
    have e : (j + 1) * K = j * K + (K - 1) + 1 := by rw [Nat.succ_mul]; omega
    rw [e, run_tile hK hKw tv cv prev j (run_ncs hK hKw tv cv prev j) (K - 1) (by omega)]

/-- tnc ≠ 1:从来不取 C,累加器 = (prev + 前 t + 1 步的和) mod 2^Dw。 -/
theorem run_keep {dw K tnc : Nat} (htnc : tnc ≠ 1) (tv cv : Nat → Int) (prev : Int) :
    ∀ t, jrun dw K tnc tv cv prev (t + 1) = ((prev + sumR (t + 1) tv) % M dw, 0)
  | 0 => by
    have he : ext K tnc 0 = false := by simp [ext, htnc]
    rw [jrun_succ]
    unfold jstep
    simp only [he, Bool.false_eq_true, ↓reduceIte]
    rw [add_eq, Prod.mk.injEq]
    refine ⟨congrArg (· % M dw) ?_, rfl⟩
    simp only [jrun, sumR]
    omega
  | t + 1 => by
    have he : ext K tnc (t + 1) = false := by simp [ext, htnc]
    rw [jrun_succ, run_keep htnc tv cv prev t]
    unfold jstep
    simp only [he, Bool.false_eq_true, ↓reduceIte]
    rw [add_eq, Prod.mk.injEq, Int.add_emod_emod]
    refine ⟨congrArg (· % M dw) ?_, rfl⟩
    simp only [sumR]
    omega

theorem sumR_emod' (m : Int) : ∀ (k : Nat) (f : Nat → Int), sumR k (fun t => f t % m) % m = sumR k f % m
  | 0, _ => rfl
  | k + 1, f => by
    simp only [sumR]
    rw [Int.add_emod, sumR_emod' m k f, Int.emod_emod, ← Int.add_emod]

/-! ## 4. 主定理 -/

/-- ★ 作业:对全部 Mu, Ku, Nu, 乘法器数、位宽、K、T、输入,只要
    (1) 每一步加法树的值是那一拍的点积(`array_step` 的结论)、C 接到累加器后模 2^Dw 不变(`array_cin` 的结论),
    (2) K ≥ 1(32 位 CSR),(3) take_in_new_c = 1 或作业只有一块,(4) 零点 CSR 译出来是 0,
    就有:D 恰好在第 i 步(i mod K = K − 1)送出,第 j 块(j < T)在输出 (m, n) 上 = 驱动 / golden 的意思 `jobSpec`。 -/
theorem job_correct (mu ku nu P s aw bw cw dw K T tnc sub : Nat) (A B C : Nat → Nat → Int) (prev : Int)
    (hstep : StepOK mu ku nu P s aw bw cw dw) (hcin : CinOK mu nu P cw dw)
    (hK : 0 < K) (hKw : K < 2 ^ 32) (hreuse : tnc = 1 ∨ T ≤ 1) (hz : zpa sub = 0 ∧ zpb sub = 0)
    (j : Nat) (hj : j < T) (m n : Nat) (hm : m < mu) (hn : n < nu) :
    (∀ i, emits K i = true ↔ i % K = K - 1) ∧
    jobD mu ku nu P s aw bw cw dw K tnc A B C prev (m * nu + n) j =
      jobSpec ku nu aw bw cw dw K tnc sub A B C prev m n j := by
  refine ⟨fun i => by simp [emits, cval_mod hK hKw, cm1_eq hK hKw], ?_⟩
  -- 去掉零点
  have hzz : ∀ x y : Int, (x - zpa sub) * (y - zpb sub) = x * y := by
    intro x y; rw [hz.1, hz.2, Int.sub_zero, Int.sub_zero]
  simp only [jobSpec, hzz]
  -- 每一步加法树的值
  let tv : Nat → Int := fun i => tree dw (mulOut mu ku nu P aw bw cw (A i) (B i)) s (m * nu + n)
  have htv : ∀ i, tv i = sumR ku (fun k => sval aw (A i (m * ku + k)) * sval bw (B i (n * ku + k))) % M dw :=
    fun i => hstep (A i) (B i) m n hm hn
  have hsum : ∀ (base : Int) (j0 : Nat),
      (base + sumR K (fun u => tv (j0 * K + u))) % M dw =
        (base + sumR K (fun t => sumR ku (fun k =>
          sval aw (A (j0 * K + t) (m * ku + k)) * sval bw (B (j0 * K + t) (n * ku + k))))) % M dw := by
    intro base j0
    simp only [htv]
    rw [Int.add_emod, sumR_emod' (M dw) K (fun t => sumR ku (fun k =>
          sval aw (A (j0 * K + t) (m * ku + k)) * sval bw (B (j0 * K + t) (n * ku + k)))), ← Int.add_emod]
  have eK : (j + 1) * K = j * K + (K - 1) + 1 := by rw [Nat.succ_mul]; omega
  have eK1 : K - 1 + 1 = K := by omega
  unfold jobD bits
  by_cases h1 : tnc = 1
  · subst h1
    rw [eK, run_tile hK hKw _ _ prev j (run_ncs hK hKw _ _ prev j) (K - 1) (by omega)]
    simp only [eK1, ite_true]
    show (cIn mu nu P cw dw (C j) (m * nu + n) + sumR K (fun u => tv (j * K + u))) % M dw = _
    rw [Int.add_emod, hcin (C j) m n hm hn, ← Int.add_emod, hsum]
  · have hT : T ≤ 1 := hreuse.resolve_left h1
    have hj0 : j = 0 := by omega
    subst hj0
    have e0 : (0 + 1) * K = (K - 1) + 1 := by omega
    rw [e0, run_keep h1 _ _ prev (K - 1)]
    simp only [eK1, h1, ite_false]
    show (prev + sumR K (fun u => tv u)) % M dw = _
    have := hsum prev 0
    simp only [Nat.zero_mul, Nat.zero_add] at this ⊢
    exact this

/-! ## 5. D 的串行化(生成期) -/

/-- output_d_serial_factor(VersaCore.scala):阵列 D 口不宽于串行口 S 时 1;否则 Mu·Nu·Dw / S,为 0 时取 1。 -/
def serFactor (mu nu dw S dArr : Nat) : Nat :=
  if dArr ≤ S then 1 else if mu * nu * dw / S = 0 then 1 else mu * nu * dw / S

/-- ★ S > 0、一块 Mu·Nu·Dw 位放得进阵列 D 口、超过一拍时 S 整除它:送出的拍数 × S = max(S, Mu·Nu·Dw)
    (每一位都在某一拍里,没有多余的整拍;`output_times · 因子` 就是作业 D 的拍数)。 -/
theorem d_serial_exact (mu nu dw S dArr : Nat) (hS : 0 < S) (hfit : mu * nu * dw ≤ dArr)
    (hdiv : S < mu * nu * dw → mu * nu * dw % S = 0) :
    serFactor mu nu dw S dArr * S = max S (mu * nu * dw) := by
  unfold serFactor
  rcases Nat.lt_or_ge S (mu * nu * dw) with hlt | hge
  · have hd := hdiv hlt
    have hq : S ≤ mu * nu * dw / S * S := by
      rw [Nat.div_mul_cancel (Nat.dvd_of_mod_eq_zero hd)]; omega
    have hq0 : mu * nu * dw / S ≠ 0 := by
      intro h0; rw [h0, Nat.zero_mul] at hq; omega
    have hA : ¬ dArr ≤ S := by omega
    simp only [hA, hq0, ↓reduceIte]
    rw [Nat.div_mul_cancel (Nat.dvd_of_mod_eq_zero hd), Nat.max_eq_right (Nat.le_of_lt hlt)]
  · rw [Nat.max_eq_left hge]
    rcases Nat.lt_or_ge (mu * nu * dw) S with hl2 | hg2
    · have h0 : mu * nu * dw / S = 0 := Nat.div_eq_of_lt hl2
      rw [h0]
      split <;> simp
    · have he : mu * nu * dw = S := by omega
      rw [he, Nat.div_self hS]
      split <;> simp

/-! ## 6. 反例 -/

theorem cval_zero_small : ∀ i, i < 2 ^ 32 → cval 0 i = i
  | 0, _ => rfl
  | i + 1, h => by
    have ih := cval_zero_small i (by omega)
    have hc : cm1 0 = 2 ^ 32 - 1 := by decide
    rw [cval, ih, cnext, hc]
    have : i < 2 ^ 32 - 1 := by omega
    simp [this]

/-- ★ K = 0(FlexiGen 只有一条仿真用的 Chisel assert;综合出来的电路不查):前 2^32 − 1 步一个 D 都不送,作业等不到结束。 -/
theorem bad_k0_hang : ∀ i, i < 2 ^ 32 - 1 → emits 0 i = false := by
  intro i hi
  have hc : cm1 0 = 2 ^ 32 - 1 := by decide
  simp only [emits, cval_zero_small i (by omega), hc, beq_eq_false_iff_ne, ne_eq]
  omega

/-- ★ tnc = 0、T = 2(FlexiGen 自己的 snax-versacore-to-matmul 第二段,M·N = 2 时):1×1×1 阵列,K = 1,A = B = 1。
    第一个作业(tnc = 1,C = (10, 20))输出 (11, 21),累加器停在 21;第二个作业(tnc = 0)输出 (22, 23),
    golden(block_gemm_golden_model,C = 第一个作业的 D)要的是 (12, 22)。 -/
theorem bad_reuse_two_tiles :
    let A : Nat → Nat → Int := fun _ _ => 1
    let C : Nat → Nat → Int := fun c _ => [10, 20].getD c 0
    jobD 1 1 1 1 0 8 8 32 32 1 1 A A C 0 0 0 = 11 ∧ jobD 1 1 1 1 0 8 8 32 32 1 1 A A C 0 0 1 = 21 ∧
    jobD 1 1 1 1 0 8 8 32 32 1 0 A A C 21 0 0 = 22 ∧ jobD 1 1 1 1 0 8 8 32 32 1 0 A A C 21 0 1 = 23 ∧
    jobSpec 1 1 8 8 32 32 1 1 0 A A (fun c _ => [11, 21].getD c 0) 0 0 0 0 = 12 ∧
    jobSpec 1 1 8 8 32 32 1 1 0 A A (fun c _ => [11, 21].getD c 0) 0 0 0 1 = 22 := by
  decide

/-- ★ 零点 CSR = 3(a = 3、b = 0;FlexiGen 的驱动 gen_subtraction_config 接受,硬件不读):A = B = 1,硬件输出 1,
    golden 要的是 (1 − 3)·1 = −2(32 位模式 4294967294)。 -/
theorem bad_zero_point :
    let A : Nat → Nat → Int := fun _ _ => 1
    jobD 1 1 1 1 0 8 8 32 32 1 1 A A (fun _ _ => 0) 0 0 0 = 1 ∧
    jobSpec 1 1 8 8 32 32 1 1 3 A A (fun _ _ => 0) 0 0 0 0 = 4294967294 := by
  decide

/-- ★ Mu·Nu·Dw = 96 位、S = 64(FlexiGen 的 require 拒绝):只送 1 拍 64 位,第三个 32 位输出不送。 -/
theorem bad_d_serial : serFactor 3 1 32 64 128 * 64 = 64 ∧ max 64 (3 * 1 * 32) = 96 := by
  decide

end FlexiGen
end SecondGen
end Aivado
