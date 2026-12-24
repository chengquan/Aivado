import AivadoFormal.Mx
import AivadoFormal.MxNv
import AivadoFormal.FmtLib
import AivadoFormal.MxF6

/-
  GEMM 的 MX 档:激活缓存的容量成为构建期参数 KMAX = 2^kl(mx_shell 的 KMAX,11 ≤ kl ≤ 15;2026-12-09)。
  原来的位宽论证(Mx.lean mxAcc_fits_48、MxNv.lean mxNv_acc_fits_64 / mxNv_sb_le、MxF6.lean mxF6_db_fits)都写的是 K ≤ 8192。
  这里对整个参数范围重证一遍。写法:M = 2^(kl − 10)(1 ≤ M ≤ 32),于是 2^kl = 1024·M、2^(kl−4) = 64·M …… 都是 M 的线性式,
  omega 能直接处理;`mxKmax_pow` 把这些等式和 RTL 里的派生量(KW / BW / AW / SAW / ABW / SRW)对上。

    ① 各计数器的位宽:一行的拍数(数据拍 + 缩放拍,含 NVFP4 的 ⌈K/512⌉ 和 MXFP6 的 3K/128)< 2^BW、一个 token 的激活拍数 K/16 < 2^AW、
       块号 < 2^SAW、激活缓存行号 < 2^ABW、缩放拍号(OCP MX)< 2^SRW、NVFP4 的缩放拍号 < 2^(SRW+1);
    ② 累加器:块数 ≤ K/32 ≤ 1024,OCP MX 的 48 位(|ACC| ≤ 1024·2^35 = 2^45 < 2^47)、NVFP4 的 64 位(1024·2^34·2^16 = 2^60 < 2^63)都够。
-/
namespace Aivado

/-- RTL 的派生量:kl ≥ 10 时 2^kl = 1024·2^(kl−10),2^(kl−4) = 64·2^(kl−10),依此类推(mx_shell 的 BW / AW / SAW / ABW / SRW)。 -/
theorem mxKmax_pow (kl : Nat) (h : 10 ≤ kl) :
    2 ^ kl = 1024 * 2 ^ (kl - 10) ∧ 2 ^ (kl - 3) = 128 * 2 ^ (kl - 10) ∧ 2 ^ (kl - 4) = 64 * 2 ^ (kl - 10) ∧
    2 ^ (kl - 5) = 32 * 2 ^ (kl - 10) ∧ 2 ^ (kl - 6) = 16 * 2 ^ (kl - 10) := by
  obtain ⟨a, rfl⟩ : ∃ a, kl = a + 10 := ⟨kl - 10, by omega⟩
  simp only [Nat.add_sub_cancel]
  refine ⟨by rw [Nat.pow_add]; omega, ?_, ?_, ?_, ?_⟩
  · have : a + 10 - 3 = a + 7 := by omega
    rw [this, Nat.pow_add]; omega
  · have : a + 10 - 4 = a + 6 := by omega
    rw [this, Nat.pow_add]; omega
  · have : a + 10 - 5 = a + 5 := by omega
    rw [this, Nat.pow_add]; omega
  · have : a + 10 - 6 = a + 4 := by omega
    rw [this, Nat.pow_add]; omega

/-- 11 ≤ kl ≤ 15 时 2 ≤ M = 2^(kl−10) ≤ 32。 -/
theorem mxKmax_M_range (kl : Nat) (h1 : 11 ≤ kl) (h2 : kl ≤ 15) : 2 ≤ 2 ^ (kl - 10) ∧ 2 ^ (kl - 10) ≤ 32 := by
  have lo : 2 ^ 1 ≤ 2 ^ (kl - 10) := Nat.pow_le_pow_right (by decide) (by omega)
  have hi : 2 ^ (kl - 10) ≤ 2 ^ 5 := Nat.pow_le_pow_right (by decide) (by omega)
  exact ⟨lo, hi⟩

/-- ★① 计数器的位宽(K ≤ 1024·M,K 是 64 的倍数):
    一行的拍数 RB 三种格式的最大情形(MXINT8 K/32 + ⌈K/1024⌉、NVFP4 K/64 + ⌈K/512⌉、MXFP6 3·(K/128) + ⌈K/1024⌉)都 < 64·M = 2^BW;
    激活拍数 K/16 < 128·M = 2^AW;块号 K/32 − 1 < 32·M = 2^SAW;激活缓存行号 K/64 − 1 < 16·M = 2^ABW;
    缩放拍数 ⌈K/1024⌉ ≤ M(拍号 < M = 2^SRW)、NVFP4 ⌈K/512⌉ ≤ 2·M(拍号 < 2^(SRW+1))。 -/
theorem mxKmax_widths (M K : Nat) (hM : 1 ≤ M) (hK : K ≤ 1024 * M) :
    K / 32 + (K + 1023) / 1024 < 64 * M ∧
    K / 64 + (K + 511) / 512 < 64 * M ∧
    3 * (K / 128) + (K + 1023) / 1024 < 64 * M ∧
    K / 16 < 128 * M ∧
    K / 32 ≤ 32 * M ∧ K / 64 ≤ 16 * M ∧
    (K + 1023) / 1024 ≤ M ∧ (K + 511) / 512 ≤ 2 * M := by
  omega

/-- 块数上界:K ≤ 2^kl、kl ≤ 15 时 K/32 ≤ 1024。 -/
theorem mxKmax_nb (kl K : Nat) (hkl : kl ≤ 15) (hK : K ≤ 2 ^ kl) : K / 32 ≤ 1024 := by
  have : 2 ^ kl ≤ 2 ^ 15 := Nat.pow_le_pow_right (by decide) hkl
  have h15 : (2 : Nat) ^ 15 = 32768 := by decide
  omega

/-- ★② OCP MX(MXINT8 / MXFP4 / MXFP6,|P_b| ≤ 2^19):1024 块之内 48 位有符号不溢出。 -/
theorem mxKmax_acc_fits_48 (tmax : Nat) (ps : List Int) (ts : List Nat) (hp : ∀ p ∈ ps, p.natAbs ≤ 524288)
    (hn : ps.length ≤ 1024) : (mxAcc tmax ps ts).natAbs < 2 ^ 47 := by
  have := mxAcc_abs tmax ps ts hp
  have h2 : ps.length * 34359738368 ≤ 1024 * 34359738368 := Nat.mul_le_mul_right _ hn
  have h3 : (1024 : Nat) * 34359738368 < 2 ^ 47 := by decide
  omega

/-! ### ②b 块和的上界(2026-12-10,前提登记表剩余假设证明)

`mxKmax_acc_fits_48` 的假设「每个块和 |P_b| ≤ 2^19」原来在前提登记表里归为「结构:OCP MX 的元素都 ≤ 128」(人工审过)。
这里把块和写成 MX 档真正算的东西:一块 32 个权重码经元素译码(MXINT8 / MXFP4 = `mxQw`,MXFP6 = E2M3 的 `rtlVal`)、
32 个 MXINT8 激活码(8 位补码)、逐项相乘求和(`mxDot`);于是那条假设对任何码字都是定理。 -/

/-- OCP MX 的三种权重元素(MX 档 mx_core_mac 的译码分支)。 -/
inductive MxOcp
  | int8 | fp4 | fp6

/-- 权重码 → 整数值:MXINT8 / MXFP4 用 `mxQw`,MXFP6(E2M3,6 位码)用共享格式库的 `rtlVal`。 -/
def mxElem : MxOcp → Nat → Int
  | .int8, c => mxQw true c
  | .fp4, c => mxQw false c
  | .fp6, c => rtlVal FmtElem.e2m3 (c % 64)

theorem mxElem_abs (f : MxOcp) (c : Nat) : (mxElem f c).natAbs ≤ 128 := by
  cases f
  · exact mxQw_abs true c
  · exact mxQw_abs false c
  · exact mxF6_elem_le _ (Nat.mod_lt _ (by decide))

/-- 一块的块和:32 个权重码 w、32 个 MXINT8 激活码 a。 -/
def mxBlkSum (f : MxOcp) (w a : Fin 32 → Nat) : Int :=
  mxDot (List.ofFn fun i => mxElem f (w i)) (List.ofFn fun i => mxQw true (a i))

/-- ★一行的块和(每块一对码):一块一个块和,每个都 |P_b| ≤ 32·128·128 = 2^19 —— 第二个合取项就是 `mxKmax_acc_fits_48`
    的 hp,对任何码字成立。 -/
theorem mx_blockSums_abs (f : MxOcp) (bs : List ((Fin 32 → Nat) × (Fin 32 → Nat))) :
    (bs.map (fun b => mxBlkSum f b.1 b.2)).length = bs.length ∧
    ∀ p ∈ bs.map (fun b => mxBlkSum f b.1 b.2), p.natAbs ≤ 524288 := by
  refine ⟨List.length_map .., ?_⟩
  intro p hp
  simp only [List.mem_map] at hp
  obtain ⟨b, _, rfl⟩ := hp
  have h := mxDot_abs (List.ofFn fun i => mxElem f (b.1 i)) (List.ofFn fun i => mxQw true (b.2 i))
    (fun x hx => by
      simp only [List.mem_ofFn] at hx
      obtain ⟨i, rfl⟩ := hx
      exact mxElem_abs f _)
    (fun x hx => by
      simp only [List.mem_ofFn] at hx
      obtain ⟨i, rfl⟩ := hx
      exact mxQw_abs true _)
  simp only [List.length_ofFn] at h
  exact h

/-- ★② NVFP4(|P| < 2^34,G = 16):1024 块之内 64 位有符号不溢出。 -/
theorem mxKmax_nv_acc_fits_64 (tmax B : Nat) (ps : List Int) (ts : List Nat) (hp : ∀ p ∈ ps, p.natAbs ≤ B)
    (hn : ps.length ≤ 1024) (hB : B < 2 ^ 34) : (mxAcc tmax ps ts).natAbs < 2 ^ 63 := by
  rw [mxAcc_eq_fmtAcc]
  have h := fmtAcc_abs 16 tmax B ps ts hp
  have h16 : (2 : Nat) ^ 16 = 65536 := by decide
  have h34 : (2 : Nat) ^ 34 = 17179869184 := by decide
  have h63 : (2 : Nat) ^ 63 = 9223372036854775808 := by decide
  rw [h16] at h
  rw [h34] at hB
  rw [h63]
  have h2 : ps.length * (B * 65536) ≤ 1024 * (B * 65536) := Nat.mul_le_mul_right _ hn
  omega

end Aivado
