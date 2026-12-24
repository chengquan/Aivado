/-
  GEMM 的 MX 档:读口一拍 512 位(mx_shell 的 RD_DW = 512;2026-12-09)。

  做法:一拍 512 位 = 两个 256 位半拍,低半(第 2m 个 256 位拍)进 u_core_mac、高半(第 2m + 1 个)进 g_hi.u_core_mac_hi,
  两份各自按原来的规则逐块对齐、累加,行末把两份的累加值相加。为什么和 256 位时(一份乘加逐拍累加)逐位相同:

    ① 参考模型(models/mx/mx_gemv_ref.py)的行值 ACC = Σ_b (P_b << 16) >>> sh_b 是**逐块**求和 —— 每一块先各自移位、截断,再加起来;
       一个 256 位数据拍里的块的贡献之和记作 g(i)(i = 256 位拍号),于是 ACC = Σ_{i<D} g(i)。
       D(一行的 256 位数据拍数)在 512 位时一定是偶数(mx_fsm 的起跑检查),所以
         Σ_{i<2n} g(i) = Σ_{m<n} g(2m) + Σ_{m<n} g(2m+1)   —— `sum_split`;低半那份算的是第一项,高半那份算的是第二项。
    ② 硬件的累加器是 W 位补码,溢出就回绕;两份各自回绕再相加、再回绕,等于总和回绕(`wrap_split`)。
       所以就算某一份的部分和超出 W 位,行末相加之后的 W 位结果也和一份乘加时相同;累加器够不够宽(总和不回绕)的界
       在 Mx.lean / MxNv.lean / MxKmax.lean / MxF8.lean 里证过,和分成几份无关。
    ③ 两份读缩放的地址相同:同一个 512 位拍的块号是 4m .. 4m+3(4 位格式)或 2m、2m+1(字节格式),
       落在同一个 32 块(OCP MX)/ 16 块(NVFP4)的缩放组里 —— `same_group32`、`same_group16`、`same_group32_b8`。

  只用 Lean 核心(没有 Mathlib)。
-/

namespace MxLane

/-- f 0 + f 1 + … + f (n − 1)。 -/
def sumTo (f : Nat → Int) : Nat → Int
  | 0 => 0
  | n + 1 => sumTo f n + f n

/-- ① 偶数个 256 位拍的逐块和 = 偶数拍的和 + 奇数拍的和(低半、高半两份乘加各算一项)。 -/
theorem sum_split (f : Nat → Int) (n : Nat) :
    sumTo f (2 * n) = sumTo (fun m => f (2 * m)) n + sumTo (fun m => f (2 * m + 1)) n := by
  induction n with
  | zero => simp [sumTo]
  | succ k ih =>
    have h : 2 * (k + 1) = 2 * k + 1 + 1 := by omega
    rw [h]
    simp only [sumTo]
    rw [ih]
    omega

/-- ① 的推论:两份的部分和加起来就是一份乘加逐拍累加的结果(D = 2n 个 256 位拍)。 -/
theorem lanes_eq_one (g : Nat → Int) (n : Nat) :
    sumTo (fun m => g (2 * m)) n + sumTo (fun m => g (2 * m + 1)) n = sumTo g (2 * n) :=
  (sum_split g n).symm

/-- ② W 位回绕:两份各自回绕再相加、再回绕,等于总和回绕(M = 2^W,对任意 M 都成立)。 -/
theorem wrap_split (a b M : Int) : (a % M + b % M) % M = (a + b) % M :=
  (Int.add_emod a b M).symm

/-- ③ 4 位格式:一个 512 位拍的四块 4m .. 4m+3 在同一个 32 块的缩放组里。 -/
theorem same_group32 (m j : Nat) (hj : j < 4) : (4 * m + j) / 32 = (4 * m) / 32 := by
  omega

/-- ③ NVFP4:同一个 16 块的缩放组。 -/
theorem same_group16 (m j : Nat) (hj : j < 4) : (4 * m + j) / 16 = (4 * m) / 16 := by
  omega

/-- ③ 字节格式(MXINT8、FP8、MXFP8):一个 512 位拍的两块 2m、2m+1 在同一个 32 块的缩放组里。 -/
theorem same_group32_b8 (m j : Nat) (hj : j < 2) : (2 * m + j) / 32 = (2 * m) / 32 := by
  omega

/-- 起跑检查保证 D 是偶数:字节格式 D = K/32,K 是 64 的倍数;4 位格式 D = K/64,512 位时 K 是 128 的倍数。 -/
theorem db_even_b8 (K : Nat) (h : K % 64 = 0) : (K / 32) % 2 = 0 := by
  omega

theorem db_even_fp4 (K : Nat) (h : K % 128 = 0) : (K / 64) % 2 = 0 := by
  omega

/-! ## MXFP6(4 块一组 = 3 个 256 位拍)在 512 位时:第 2q 组进低半那份、第 2q+1 组进高半那份。
  每份自己的变速箱照旧数点积拍号 e = 2q + j(j = 组内第几个点积拍),全局点积拍号 = {q, LANE, j} = 4q + 2·LANE + j。 -/

/-- 全局点积拍号还原出 q、LANE、j:这个映射是一一的,两份不会算到同一个点积拍。 -/
theorem f6_index_q (q L j : Nat) (hL : L < 2) (hj : j < 2) : (4 * q + 2 * L + j) / 4 = q := by
  omega

theorem f6_index_lane (q L j : Nat) (hL : L < 2) (hj : j < 2) : (4 * q + 2 * L + j) / 2 % 2 = L := by
  omega

theorem f6_index_j (q L j : Nat) (hj : j < 2) : (4 * q + 2 * L + j) % 2 = j := by
  omega

/-- 全局点积拍号 = 原来一份乘加时第 G = 2q + LANE 组的第 j 个点积拍(2G + j):两份合起来正好覆盖原来的每一个点积拍。 -/
theorem f6_index_global (q L j : Nat) : 4 * q + 2 * L + j = 2 * (2 * q + L) + j := by
  omega

/-- 组数是奇数时补一个全 0 的组:K 是 128 的倍数、不是 256 的倍数、K ≤ KMAX(256 的倍数)时,补的那组的
    两个激活缓存行(K/64、K/64 + 1)仍在缓存里(行数 KMAX/64)。 -/
theorem f6_pad_fits (K KMAX : Nat) (h128 : K % 128 = 0) (h256 : K % 256 ≠ 0) (hk : K ≤ KMAX) (hm : KMAX % 256 = 0) :
    K / 64 + 1 < KMAX / 64 := by
  omega

/-- 512 位拍数:3·⌈K/256⌉ 个 64 字节拍正好是两份各 3·⌈K/256⌉ 个 256 位拍(补齐之后的组数 2·⌈K/256⌉,每组 3 拍)。 -/
theorem f6_beats (K : Nat) : 2 * (3 * ((K + 255) / 256)) = 3 * (2 * ((K + 255) / 256)) := by
  omega

end MxLane
