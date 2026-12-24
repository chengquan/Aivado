import AivadoFormal.Mx
import AivadoFormal.FmtLib

/-
  GEMM 的 MX 档编进 E4M3 元素(B6-4,FP8 E4M3 按通道 2026-12-07 起草、2026-12-09 按多行阵列完成;MXFP8 E4M3 同一条元素通路):
  src/operator/ops/mx/ 里只在 WT_FMT_SET 含 FP8 / MXFP8 E4M3 时生成的那几支。
  元素译码、预移位、输出缩放已经在共享格式库里证过(FmtLib.lean:fmt_e4m3_exact、fmt_e4m3_range、fmt_product_fits、rto_*),
  这里补 MX 档自己的几件事:

    ① 点积的位宽:E4M3 预移位后 |qw| ≤ 448·2^9 = 229376 < 2^18(19 位的 lane),激活带上元素的符号是 9 位(|qa| ≤ 128),
       乘积 < 2^25,32 个之和 |P| < 2^30(32 位的 P0 放得下);
    ② 累加器:|P| < 2^30 左移 16 位后 256 块之和 < 2^55,64 位不溢出;48 位会溢出 —— 三块就够(元素码都是 0x7E、激活都是 −128、
       缩放相同),所以累加器宽度跟着掩码变;
    ③ 块的 T = SA + 127、行的 T_max = 这个 token 的 SA 最大值 + 127:移位量 T_max − T = maxSA − SA ∈ [0, 255],永远不会是负的
       (mx_core_mac 的 shift_neg 在 FP8 行上不会响);
    ④ 每行 1 个缩放拍 + K/32 个数据拍,一行至少 3 拍(K ≥ 64),所以行缩放的保持寄存器在压进 FIFO(缩放拍之后 3 拍)之前不会被下一行覆盖。
-/
namespace Aivado

/-! ## 1. 点积的位宽 -/

/-- E4M3 一个元素的预移位整数 |qw| ≤ 229376(FmtLib.lean fmt_e4m3_range),< 2^18:lane 19 位有符号够。 -/
theorem mxF8_elem_le (c : Nat) (hc : c < 256) : (rtlVal FmtElem.e4m3 c).natAbs ≤ 229376 := by
  have := (fmt_e4m3_range c hc).2.2
  simpa [fmtMaxAbs] using this

theorem mxF8_elem_fits : (229376 : Nat) < 2 ^ 18 := by decide

/-- ★块内 32 个乘积之和:|qw| ≤ 229376、|qa| ≤ 128 → |P| ≤ 32 · 229376 · 128 < 2^30。 -/
theorem mxF8_P_abs : ∀ (qw qa : List Int), qw.length ≤ 32 → (∀ a ∈ qw, a.natAbs ≤ 229376) → (∀ b ∈ qa, b.natAbs ≤ 128) →
    (mxDot qw qa).natAbs < 2 ^ 30 := by
  have key : ∀ (qw qa : List Int), (∀ a ∈ qw, a.natAbs ≤ 229376) → (∀ b ∈ qa, b.natAbs ≤ 128) →
      (mxDot qw qa).natAbs ≤ qw.length * 29360128 := by
    intro qw
    induction qw with
    | nil => intro qa _ _; simp [mxDot]
    | cons a as ih =>
      intro qa hw ha
      cases qa with
      | nil => simp [mxDot]
      | cons b bs =>
        have h1 : a.natAbs ≤ 229376 := hw a (by simp)
        have h2 : b.natAbs ≤ 128 := ha b (by simp)
        have h3 := ih bs (fun x hx => hw x (by simp [hx])) (fun x hx => ha x (by simp [hx]))
        have h4 : (a * b).natAbs ≤ 29360128 := by
          rw [Int.natAbs_mul]
          exact Nat.le_trans (Nat.mul_le_mul h1 h2) (by decide)
        have h5 := Int.natAbs_add_le (a * b) (mxDot as bs)
        simp only [mxDot, List.length_cons]
        omega
  intro qw qa hl hw ha
  have := key qw qa hw ha
  have h2 : qw.length * 29360128 ≤ 32 * 29360128 := Nat.mul_le_mul_right _ hl
  have h3 : (32 : Nat) * 29360128 < 2 ^ 30 := by decide
  omega

/-- 一个乘积放得进 28 位有符号(RTL 的乘积寄存器 PRW = 19 + 9):229376 · 128 < 2^27。 -/
theorem mxF8_product_fits : (229376 : Nat) * 128 < 2 ^ 27 := by decide

/-! ## 2. 累加器 -/

/-- ★FP8 在 64 位里不溢出(256 块以内):|P| < 2^30,左移 16 位、256 块之和 < 2^54 < 2^63。 -/
theorem mxF8_acc_fits_64 (P n : Nat) (hp : P < 2 ^ 30) (hn : n ≤ 256) : n * (P * 2 ^ 16) < 2 ^ 63 := by
  have h2 : n * (P * 2 ^ 16) ≤ 256 * (P * 2 ^ 16) := Nat.mul_le_mul_right _ hn
  have e30 : (2 : Nat) ^ 30 = 1073741824 := by decide
  have e16 : (2 : Nat) ^ 16 = 65536 := by decide
  have e63 : (2 : Nat) ^ 63 = 9223372036854775808 := by decide
  rw [e30] at hp
  rw [e16] at h2 ⊢
  rw [e63]
  omega

/-- ★48 位放不下:元素码 0x7E(448,预移位 229376)、激活 −128 的一块 |P| = 32 · 229376 · 128,三块(T 相同、不移位)左移 16 后就 ≥ 2^47。 -/
theorem mxF8_acc_needs_wide : 3 * (32 * 229376 * 128 * 2 ^ 16) ≥ 2 ^ 47 := by decide

theorem mxF8_code7e : (rtlVal FmtElem.e4m3 0x7E).natAbs = 229376 := by decide

/-! ## 3. T 和移位量 -/

/-- ★FP8 的块 T = SA + 127,行 T_max = maxSA + 127:移位量 = maxSA − SA,在 [0, 255],不会是负的(9 位的 T 也不溢出)。 -/
theorem mxF8_shift (sa sm : Nat) (hsa : sa ≤ sm) (hsm : sm < 256) :
    (sm + 127) - (sa + 127) = sm - sa ∧ sm - sa ≤ 255 ∧ sm + 127 < 2 ^ 9 := by
  omega

/-! ## 4. 行的拍数 -/

/-- 一行 1 个缩放拍 + K/32 个数据拍;K ≥ 64 时至少 3 拍:行缩放保持寄存器在 3 拍后压 FIFO 之前不会被下一行的缩放拍覆盖。 -/
theorem mxF8_row_beats (K : Nat) (hk : 64 ≤ K) (h64 : K % 64 = 0) : 3 ≤ 1 + K / 32 := by
  omega

/-! ## 5. 激活缓存容量参数化之后(KMAX ≤ 2^15,1024 块)与 MXFP8 E4M3 -/

/-- ★KMAX = 32768 时一行 1024 块:|P| < 2^30 左移 16 位之和 < 2^56 < 2^63,64 位累加器仍够。 -/
theorem mxF8_acc_fits_64_kmax (P n : Nat) (hp : P < 2 ^ 30) (hn : n ≤ 1024) : n * (P * 2 ^ 16) < 2 ^ 63 := by
  have h2 : n * (P * 2 ^ 16) ≤ 1024 * (P * 2 ^ 16) := Nat.mul_le_mul_right _ hn
  have e30 : (2 : Nat) ^ 30 = 1073741824 := by decide
  have e16 : (2 : Nat) ^ 16 = 65536 := by decide
  have e63 : (2 : Nat) ^ 63 = 9223372036854775808 := by decide
  rw [e30] at hp
  rw [e16] at h2 ⊢
  rw [e63]
  omega

/-- ★MXFP8 E4M3:元素和 FP8 按通道相同(|qw| ≤ 229376),块缩放走 OCP MX 的 E8M0(T = SA + SW,和 MXINT8 同一条),
    移位量 T_max − T 由 Mx.lean 的取大保证非负;所以块和、累加器的界就是上面几条,e2 的偏移和 FP8 按通道相同:
    254 + 6 + 9 + 16 = 285(mx_post 的 e2off)。 -/
theorem mxM8_e2off : 254 + 6 + 9 + 16 = 285 := by decide

/-! ## 6. MXFP8 E5M2(2026-12-09) -/

/-- E5M2 一个元素的整数值 |rtlVal| ≤ 57344 · 2^16(FmtLib fmt_e5m2_range):RTL 拆成 wv(< 2^18,19 位 lane)和 wh(再乘 2^16)。 -/
theorem mxM5_elem_le (c : Nat) (hc : c < 256) : (rtlVal FmtElem.e5m2 c).natAbs ≤ 3758096384 := by
  have := (fmt_e5m2_range c hc).2.2
  simpa [fmtMaxAbs] using this

/-- ★块和:32 个 |qw| ≤ 57344·2^16、|qa| ≤ 128 → |P| ≤ 32 · 3758096384 · 128 < 2^44(PW = 48 位够)。 -/
theorem mxM5_P_fits : (32 : Nat) * 3758096384 * 128 < 2 ^ 44 := by decide

/-- ★累加器:G = 11,|P| < 2^44,256 块(K ≤ 8192)之和 < 2^63;1024 块就不够(所以编进 E5M2 时 KMAX ≤ 8192,mx_shell 展开时检查)。 -/
theorem mxM5_acc_fits_64 (P n : Nat) (hp : P < 2 ^ 44) (hn : n ≤ 256) : n * (P * 2 ^ 11) < 2 ^ 63 := by
  have h2 : n * (P * 2 ^ 11) ≤ 256 * (P * 2 ^ 11) := Nat.mul_le_mul_right _ hn
  have e44 : (2 : Nat) ^ 44 = 17592186044416 := by decide
  have e11 : (2 : Nat) ^ 11 = 2048 := by decide
  have e63 : (2 : Nat) ^ 63 = 9223372036854775808 := by decide
  rw [e44] at hp
  rw [e11] at h2 ⊢
  rw [e63]
  omega

theorem mxM5_acc_1024_overflows : 1024 * ((32 * 3758096384 * 128) * 2 ^ 11) ≥ 2 ^ 63 := by decide

/-- E5M2 的 e2 偏移:254 + 6 + 16 + 11 = 287(mx_post 的 e2off)。 -/
theorem mxM5_e2off : 254 + 6 + 16 + 11 = 287 := by decide

end Aivado
