import AivadoFormal.SecondGen.Hls4mlDense

/-
  FlexiGen(X. Yi et al., IEEE TCAS-I 73(6), 2026;代码 github.com/KULeuven-MICAS/snax_cluster,Apache-2.0)
  的 VersaCore 空间阵列,整数通路(改进清单第 57 条,2026-12-10)。

  照抄的是 hw/chisel_acc/src/main/scala/snax_acc/versacore/ 下(snax_cluster 提交 b999090b):
    Array.scala        dataForwardN:乘法器 i 的下标按 dims = (Mu, Nu, Ku) 拆成 (m, n, k)(k 最快),
                       A 取 m·Ku + k、B 取 n·Ku + k、C 取 m·Nu + n;i ≥ Mu·Nu·Ku 的乘法器送 0
    Multiplier.scala   out_c := (in_a.asTypeOf(SInt(Cw)) * in_b.asTypeOf(SInt(Cw))).asUInt   —— 结果留低 Cw 位
    AdderTree.scala    layers(0) := in.asTypeOf(adderTreeInputType).asTypeOf(UInt(Dw));
                       `inputType == SInt` 拿 fp_unit.DataType 和 chisel3.SInt 比,永远是假,所以是 UInt(Dw):
                       Cw 位的乘积**零扩展**(Cw < Dw)或截断(Cw > Dw)到 Dw 位;
                       第 d 层:layers(d+1)(i/2) := Adder(layers(d)(i), layers(d)(i+1)),跑 log2(Ku) 层
    Adder.scala        out := (in_a.asTypeOf(SInt(Dw)) + in_b.asTypeOf(SInt(Dw))).asUInt
    Accumulator.scala  Accumulator(outputTypeD, outputTypeD, …):in2 是 Cw 位的 C 接到 Dw 位(同样零扩展 / 截断),
                       第一步 acc := Adder(树, C),以后 acc := Adder(树, acc)
  位模式用 Int 表示(取值在 [0, 2^w) 里),`bits w x = x mod 2^w`,`sx w v` 是 w 位模式的有符号读法。

  ★ `array_correct`:Ku = 2^s、Mu·Ku·Nu ≤ 乘法器数、**Dw ≤ Cw** 时,对任意 Mu, Nu, s, 位宽、K 步时间累加,
    输出 (m, n) = bits Dw( sval_Cw(C) + Σ_t Σ_k sval_Aw(A) · sval_Bw(B) )(有符号 GEMM 模 2^Dw;FlexiGen 自己的
    测试 golden 也是这样算的:VersaCoreTest.scala 把 C 按 Cw 位有符号读、和按 Dw 位掩码)。
  ★ `bad_c16_d32`:Cw = 16、Dw = 32(FlexiGen 的 require 全过)时,一个 −3 × 4 的乘积变成 +65524。
  ★ `bad_ku3`:Ku = 3(FlexiGen 的 require(isPow2(Ku)) 会拒绝)时,加法树把别的输出的乘积加进来。
-/

namespace Aivado
namespace SecondGen
namespace FlexiGen

open Aivado.SecondGen.Hls4ml (sumR sumR_append)

/-! ## 1. 位模式 -/

def M (w : Nat) : Int := ((2 ^ w : Nat) : Int)

/-- w 位模式 v 的有符号读法(asTypeOf(SInt(w)) / asSInt)。 -/
def sx (w : Nat) (v : Int) : Int := if v < M (w - 1) then v else v - M w

/-- 取低 w 位(UInt(w) 的值)。 -/
def bits (w : Nat) (x : Int) : Int := x % M w

/-- 总线上 w 位切片的有符号值。 -/
def sval (w : Nat) (a : Int) : Int := sx w (bits w a)

theorem M_pos (w : Nat) : 0 < M w := by
  unfold M; exact Int.ofNat_lt.mpr (Nat.two_pow_pos w)

theorem M_dvd {d c : Nat} (h : d ≤ c) : M d ∣ M c := by
  unfold M; exact Int.natCast_dvd_natCast.mpr (Nat.pow_dvd_pow 2 h)

theorem sx_emod (w : Nat) (v : Int) : sx w v % M w = v % M w := by
  unfold sx
  split
  · rfl
  · have : v - M w = v + (-1) * M w := by omega
    rw [this, Int.add_mul_emod_self_right]

theorem emod_down {d c : Nat} (h : d ≤ c) (x : Int) : x % M c % M d = x % M d :=
  Int.emod_emod_of_dvd x (M_dvd h)

theorem cong_down {d c : Nat} (h : d ≤ c) {x y : Int} (hxy : x % M c = y % M c) : x % M d = y % M d := by
  rw [← emod_down h x, hxy, emod_down h]

theorem mod_add_mod (a b n : Int) : (a % n + b % n) % n = (a + b) % n := (Int.add_emod a b n).symm

/-! ## 2. 模型(照抄 Chisel) -/

/-- 乘法器的操作数:总线切片(Aw 位)`asTypeOf(SInt(Cw))` —— Aw ≤ Cw 时符号扩展,Aw > Cw 时截成 Cw 位再按有符号读。 -/
def opnd (aw cw : Nat) (a : Int) : Int := if aw ≤ cw then sx aw (bits aw a) else sx cw (bits cw (bits aw a))

/-- 乘法器 i 的输出(Cw 位模式)。`A`、`B` 是这一拍总线上的元素(下标 = 元素序号)。 -/
def mulOut (mu ku nu P aw bw cw : Nat) (A B : Nat → Int) (i : Nat) : Int :=
  if i < P ∧ i < mu * nu * ku then
    bits cw (opnd aw cw (A (i / ku / nu % mu * ku + i % ku)) * opnd bw cw (B (i / ku % nu * ku + i % ku)))
  else 0

/-- 加法器:两个 Dw 位模式按有符号相加,留低 Dw 位。 -/
def add (dw : Nat) (x y : Int) : Int := bits dw (sx dw x + sx dw y)

/-- 加法树:第 0 层是 Cw 位乘积放进 Dw 位(零扩展 / 截断,= 取低 Dw 位),第 d + 1 层两两相加。 -/
def tree (dw : Nat) (L : Nat → Int) : Nat → Nat → Int
  | 0, j => bits dw (L j)
  | d + 1, j => add dw (tree dw L d (2 * j)) (tree dw L d (2 * j + 1))

/-- C 的通道 j:总线上 Cw 位切片,接到 Dw 位的累加器输入。 -/
def cIn (mu nu P cw dw : Nat) (C : Nat → Int) (j : Nat) : Int :=
  if j < P ∧ j < mu * nu then bits dw (bits cw (C j)) else 0

/-- K 步时间累加后累加器 j 的值(第 t 步的 A、B 是 `A t`、`B t`;加法树跑 s 层)。 -/
def acc (mu ku nu P s aw bw cw dw : Nat) (A B : Nat → Nat → Int) (C : Nat → Int) (j : Nat) : Nat → Int
  | 0 => cIn mu nu P cw dw C j
  | t + 1 => add dw (tree dw (mulOut mu ku nu P aw bw cw (A t) (B t)) s j) (acc mu ku nu P s aw bw cw dw A B C j t)

/-! ## 3. 引理 -/

theorem add_eq (dw : Nat) (x y : Int) : add dw x y = (x + y) % M dw := by
  unfold add bits
  rw [Int.add_emod, sx_emod, sx_emod, ← Int.add_emod]

theorem tree_eq (dw : Nat) (L : Nat → Int) :
    ∀ d j, tree dw L d j = sumR (2 ^ d) (fun t => L (j * 2 ^ d + t)) % M dw
  | 0, j => by
    simp only [tree, bits, Nat.pow_zero, Nat.mul_one]
    show L j % M dw = (0 + L (j + 0)) % M dw
    rw [Int.zero_add, Nat.add_zero]
  | d + 1, j => by
    simp only [tree]
    rw [add_eq, tree_eq dw L d (2 * j), tree_eq dw L d (2 * j + 1), mod_add_mod]
    have h2 : 2 ^ (d + 1) = 2 ^ d + 2 ^ d := by rw [Nat.pow_succ]; omega
    rw [h2, sumR_append]
    have e1 : ∀ t, 2 * j * 2 ^ d + t = j * (2 ^ d + 2 ^ d) + t := by
      intro t
      have : 2 * j * 2 ^ d = j * (2 ^ d + 2 ^ d) := by
        rw [← Nat.two_mul, Nat.mul_assoc]; exact (Nat.mul_left_comm j 2 _).symm
      rw [this]
    have e2 : ∀ t, (2 * j + 1) * 2 ^ d + t = j * (2 ^ d + 2 ^ d) + (2 ^ d + t) := by
      intro t
      have h0 : 2 * j * 2 ^ d = j * (2 ^ d + 2 ^ d) := by simpa using e1 0
      rw [Nat.add_mul, Nat.one_mul, h0, Nat.add_assoc]
    simp only [e1, e2]

theorem sumR_emod (n : Nat) (f : Nat → Int) (m : Int) : ∀ k, sumR k (fun t => f t % m) % m = sumR k f % m
  | 0 => rfl
  | k + 1 => by
    simp only [sumR]
    rw [Int.add_emod, sumR_emod n f m k, Int.emod_emod, ← Int.add_emod]

theorem opnd_cong (aw cw : Nat) (a : Int) : opnd aw cw a % M cw = sval aw a % M cw := by
  unfold opnd sval
  split
  · rfl
  · rename_i h
    have h' : cw ≤ aw := by omega
    rw [sx_emod, ← emod_down h' (sx aw (bits aw a)), sx_emod]
    unfold bits
    rw [Int.emod_emod, Int.emod_emod]

theorem prod_cong {dw cw : Nat} (h : dw ≤ cw) (aw bw : Nat) (a b : Int) :
    bits cw (opnd aw cw a * opnd bw cw b) % M dw = (sval aw a * sval bw b) % M dw := by
  unfold bits
  rw [emod_down h]
  apply cong_down h
  rw [Int.mul_emod, opnd_cong, opnd_cong, ← Int.mul_emod]

theorem lane_ix {ku nu : Nat} (hk : 0 < ku) (m n t : Nat) (hn : n < nu) (ht : t < ku) :
    ((m * nu + n) * ku + t) / ku = m * nu + n ∧ ((m * nu + n) * ku + t) % ku = t ∧
    (m * nu + n) / nu = m ∧ (m * nu + n) % nu = n := by
  have hn0 : 0 < nu := by omega
  refine ⟨?_, ?_, ?_, ?_⟩
  · rw [Nat.add_comm, Nat.add_mul_div_right _ _ hk, Nat.div_eq_of_lt ht, Nat.zero_add]
  · rw [Nat.add_comm, Nat.add_mul_mod_self_right, Nat.mod_eq_of_lt ht]
  · rw [Nat.add_comm, Nat.add_mul_div_right _ _ hn0, Nat.div_eq_of_lt hn, Nat.zero_add]
  · rw [Nat.add_comm, Nat.add_mul_mod_self_right, Nat.mod_eq_of_lt hn]

/-- 一个空间步:加法树在输出 (m, n) 上的值 = Σ_k sval A · sval B(模 2^Dw)。 -/
theorem step_eq (mu ku nu P s aw bw cw dw : Nat) (A B : Nat → Int)
    (hku : ku = 2 ^ s) (hP : mu * ku * nu ≤ P) (hdc : dw ≤ cw)
    (m n : Nat) (hm : m < mu) (hn : n < nu) :
    tree dw (mulOut mu ku nu P aw bw cw A B) s (m * nu + n) =
      sumR ku (fun k => sval aw (A (m * ku + k)) * sval bw (B (n * ku + k))) % M dw := by
  rw [tree_eq, ← hku]
  have hk : 0 < ku := by rw [hku]; exact Nat.two_pow_pos s
  rw [← sumR_emod 0 _ _ ku, ← sumR_emod 0 (fun k => sval aw (A (m * ku + k)) * sval bw (B (n * ku + k))) _ ku]
  congr 1
  apply Hls4ml.sumR_congr
  intro t ht
  obtain ⟨h1, h2, h3, h4⟩ := lane_ix hk m n t hn ht
  have hlt : (m * nu + n) * ku + t < mu * nu * ku := by
    have : (m * nu + n) * ku + t < (m * nu + n + 1) * ku := by
      rw [Nat.succ_mul]; exact Nat.add_lt_add_left ht _
    have h5 : m * nu + n + 1 ≤ mu * nu := by
      have : (m + 1) * nu ≤ mu * nu := Nat.mul_le_mul_right nu hm
      rw [Nat.add_mul, Nat.one_mul] at this; omega
    exact Nat.lt_of_lt_of_le this (Nat.mul_le_mul_right ku h5)
  have hP' : (m * nu + n) * ku + t < P := by
    have : mu * nu * ku = mu * ku * nu := by rw [Nat.mul_assoc, Nat.mul_comm nu ku, ← Nat.mul_assoc]
    omega
  simp only [mulOut, hP', hlt, and_self, ite_true, h1, h2, h3, h4, Nat.mod_eq_of_lt hm]
  exact prod_cong hdc aw bw _ _

/-! ## 4. 主定理 -/

/-- ★ 对全部 Mu, Nu, s(Ku = 2^s)、乘法器数 P ≥ Mu·Ku·Nu、位宽 Aw, Bw, Cw ≥ Dw、步数 K:累加器 (m, n) 的值
    = 有符号 GEMM 模 2^Dw。 -/
theorem array_correct (mu ku nu P s aw bw cw dw : Nat) (A B : Nat → Nat → Int) (C : Nat → Int)
    (hku : ku = 2 ^ s) (hP : mu * ku * nu ≤ P) (hdc : dw ≤ cw)
    (m n : Nat) (hm : m < mu) (hn : n < nu) (K : Nat) :
    acc mu ku nu P s aw bw cw dw A B C (m * nu + n) K =
      bits dw (sval cw (C (m * nu + n)) +
        sumR K (fun t => sumR ku (fun k => sval aw (A t (m * ku + k)) * sval bw (B t (n * ku + k))))) := by
  induction K with
  | zero =>
    have hj : m * nu + n < mu * nu := by
      have : (m + 1) * nu ≤ mu * nu := Nat.mul_le_mul_right nu hm
      rw [Nat.add_mul, Nat.one_mul] at this; omega
    have hk : 0 < ku := by rw [hku]; exact Nat.two_pow_pos s
    have hjP : m * nu + n < P := by
      have h1 : mu * nu ≤ mu * ku * nu := by
        rw [Nat.mul_assoc, Nat.mul_comm ku nu, ← Nat.mul_assoc]; exact Nat.le_mul_of_pos_right _ hk
      omega
    simp only [acc, cIn, hj, hjP, and_self, ite_true, sumR, Int.add_zero]
    unfold bits sval bits
    rw [emod_down hdc]
    apply cong_down hdc
    rw [sx_emod, Int.emod_emod]
  | succ K ih =>
    simp only [acc]
    rw [add_eq, ih, step_eq mu ku nu P s aw bw cw dw (A K) (B K) hku hP hdc m n hm hn]
    unfold bits
    rw [mod_add_mod]
    simp only [sumR]
    congr 1
    omega

/-! ## 5. 反例 -/

/-- ★ Cw = 16、Dw = 32(FlexiGen 的全部 require 都过):A = −3(8 位 0xFD)、B = 4、C = 0,一步:
    累加器是 65524(= 0xFFF4,零扩展的 16 位 −12),正确值是 −12 的 32 位模式 4294967284。 -/
theorem bad_c16_d32 :
    acc 1 1 1 1 0 8 8 16 32 (fun _ _ => 253) (fun _ _ => 4) (fun _ => 0) 0 1 = 65524 ∧
    bits 32 (sval 16 0 + sumR 1 (fun _ => sumR 1 (fun _ => sval 8 253 * sval 8 4))) = 4294967284 := by
  decide

/-- ★ Ku = 3(不是 2 的幂;FlexiGen 的 require(isPow2(Ku)) 拒绝):加法树跑 log2Ceil 3 = 2 层,输出 (0, 0)
    把下一行的第一个乘积也加进来,全 1 输入得 4,正确值 3。 -/
theorem bad_ku3 :
    acc 2 3 1 8 2 8 8 32 32 (fun _ _ => 1) (fun _ _ => 1) (fun _ => 0) 0 1 = 4 ∧
    bits 32 (sval 32 0 + sumR 1 (fun _ => sumR 3 (fun _ => sval 8 1 * sval 8 1))) = 3 := by
  decide

/-- 模型 ≡ FlexiGen 的 SpatialArray(chiseltest,formal/secondgen/flexigen/SgArrayTest.scala 的 `cw16_dw32` 一例):
    Mu = Ku = Nu = 2,A = (−3, 5, 7, −2)、B = (4, −6, 1, 3)、C = (10, −20, 0, −1)(Cw = 16 位模式),
    chiseltest 读出 (131040, 131064, 40, 131072),这里逐个相同;正确值是 (−32, −8, 40, 0)。 -/
theorem model_eq_chiseltest_c16_d32 :
    let A : Nat → Nat → Int := fun _ i => [253, 5, 7, 254].getD i 0
    let B : Nat → Nat → Int := fun _ i => [4, 250, 1, 3].getD i 0
    let C : Nat → Int := fun j => [10, 65516, 0, 65535].getD j 0
    (List.range 4).map (fun j => acc 2 2 2 8 1 8 8 16 32 A B C j 1) = [131040, 131064, 40, 131072] := by
  decide

end FlexiGen
end SecondGen
end Aivado

