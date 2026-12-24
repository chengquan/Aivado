import AivadoFormal.Mx
import AivadoFormal.FmtLib

/-
  GEMM 的 MX 档编进 MXFP6 E2M3(B6-3,2026-12-07):src/operator/ops/mx/ 里只在 WT_FMT_SET 含 MXFP6 时生成的那几支。
  元素译码已经在共享格式库里证过(FmtLib.lean:fmt_e2m3_exact、fmt_e2m3_range),这里补 MX 档自己的几件事:

    ① 变速箱(mx_core_mac 第 1 节):6 位元素不整除 256 位的 DRAM 拍,4 块(128 个元素 = 768 位)放 3 拍。
       收第 1 拍时出 {第 1 拍低 128 位, 第 0 拍},收第 2 拍时出 {第 2 拍, 第 1 拍高 128 位},各 384 位。
       证明:点积拍 e 的第 b 位正好是三拍拼起来的第 384e + b 位(gbSrc_concat);
       于是第 j 个元素(6 位)整个来自三拍里的第 6j .. 6j+5 位,即第 ⌊6j/256⌋ 拍的第 6j mod 256 位起(可以跨两拍,
       例如 j = 42 的 6 位是第 0 拍的 252..255 和第 1 拍的 0..1);元素到 (点积拍, lane) 的对应是双射且保序。
    ② 拍数:一行 3K/128 个数据拍出 K/64 个点积拍(一拍两块),所以块号 2e、2e+1 正好盖住一行的 K/32 块;要求 K 是 128 的倍数。
    ③ 数值:E2M3 的 |qw| ≤ 60 ≤ 128,所以块结果仍 |P| ≤ 2^19、48 位累加器仍不溢出(直接用 Mx.lean 的 mxDot_abs、mxAcc_fits_48)。
-/
namespace Aivado

/-! ## 1. 变速箱的拼法 -/

/-- 变速箱出的第 e 个点积拍(一组里 e = 0 / 1)的第 b 位(b < 384)取自哪个 DRAM 拍(0..2)的第几位:mx_core_mac 的 in_w。 -/
def gbSrc (e b : Nat) : Nat × Nat :=
  if e = 0 then (if b < 256 then (0, b) else (1, b - 256))
  else (if b < 128 then (1, 128 + b) else (2, b - 128))

/-- ★点积拍 e 的第 b 位 = 三拍拼起来(第 k 拍占 256k .. 256k+255 位)的第 384e + b 位。 -/
theorem gbSrc_concat (e b : Nat) (he : e < 2) (hb : b < 384) :
    gbSrc e b = ((384 * e + b) / 256, (384 * e + b) % 256) := by
  unfold gbSrc
  split <;> split <;> (simp only [Prod.mk.injEq]; omega)

/-- 元素 j(一组 128 个里的第 j 个)放在点积拍 j / 64 的 lane j % 64,lane 的 6 位从第 6·(j % 64) 位起:合起来就是三拍里的第 6j 位起。 -/
theorem mxF6_elem_offset (j : Nat) : 384 * (j / 64) + 6 * (j % 64) = 6 * j := by
  omega

/-- ★元素 j 的第 k 位(k < 6)取自第 ⌊(6j+k)/256⌋ 拍的第 (6j+k) mod 256 位 —— 设计里「第 j 个元素来自第 ⌊6j/256⌋ 拍的
    第 6j mod 256 位起」的逐位版(跨拍的元素也对)。 -/
theorem mxF6_elem_bits (j k : Nat) (hj : j < 128) (hk : k < 6) :
    gbSrc (j / 64) (6 * (j % 64) + k) = ((6 * j + k) / 256, (6 * j + k) % 256) := by
  rw [gbSrc_concat (j / 64) (6 * (j % 64) + k) (by omega) (by omega)]
  have : 384 * (j / 64) + (6 * (j % 64) + k) = 6 * j + k := by have := mxF6_elem_offset j; omega
  rw [this]

/-- 元素 → (点积拍, lane) 是双射:反过来 64e + i。 -/
theorem mxF6_lane_bij (j : Nat) (hj : j < 128) : 64 * (j / 64) + j % 64 = j ∧ j / 64 < 2 ∧ j % 64 < 64 := by
  omega

theorem mxF6_lane_inj (j j' : Nat) (h1 : j / 64 = j' / 64) (h2 : j % 64 = j' % 64) : j = j' := by
  omega

/-- 保序:元素号小的,要么在前一个点积拍,要么在同一拍的低 lane。 -/
theorem mxF6_lane_mono (j j' : Nat) (h : j < j') : j / 64 < j' / 64 ∨ (j / 64 = j' / 64 ∧ j % 64 < j' % 64) := by
  omega

/-! ## 2. 拍数 -/

/-- ★一行 3K/128 个数据拍(mx_fsm 的 DB),一组三拍出两个点积拍,共 K/64 个,一拍两块正好盖住 K/32 块(K 是 128 的倍数)。 -/
theorem mxF6_beats (K : Nat) (hk : K % 128 = 0) : 2 * ((3 * (K / 128)) / 3) = K / 64 ∧ 2 * (K / 64) = K / 32 := by
  omega

/-- mx_fsm 里 DB = {K[13:7], 0} + K[13:7]:就是 3 · (K / 128),K ≤ 8192 时 ≤ 192,9 位放得下。 -/
theorem mxF6_db_fits (K : Nat) (hk : K ≤ 8192) : 2 * (K / 128) + K / 128 = 3 * (K / 128) ∧ 3 * (K / 128) < 2 ^ 9 := by
  omega

/-- 起跑检查只看 K 的第 6 位就够:K 已经是 64 的倍数时,K 是 128 的倍数 ⇔ 第 6 位是 0。 -/
theorem mxF6_kcheck (K : Nat) (h64 : K % 64 = 0) : K % 128 = 0 ↔ (K / 64) % 2 = 0 := by
  omega

/-! ## 3. 数值:块结果和累加器的位宽不变 -/

/-- ★E2M3 的整数值 |qw| ≤ 60(FmtLib.lean fmt_e2m3_range),所以不超过 mxDot_abs 要的 128。 -/
theorem mxF6_elem_le (c : Nat) (hc : c < 64) : (rtlVal FmtElem.e2m3 c).natAbs ≤ 128 := by
  have := (fmt_e2m3_range c hc).2
  simp only [fmtMaxAbs] at this
  omega

/-- ★MXFP6 的块结果仍 |P| ≤ 2^19(21 位的 P0 / P1),行累加仍放得进 48 位(Mx.lean mxAcc_fits_48 的前提不变)。 -/
theorem mxF6_P_fits (qw qa : List Int) (hl : qw.length ≤ 32) (hw : ∀ a ∈ qw, a.natAbs ≤ 60)
    (ha : ∀ b ∈ qa, b.natAbs ≤ 128) : (mxDot qw qa).natAbs ≤ 524288 := by
  have := mxDot_abs qw qa (fun a h => Nat.le_trans (hw a h) (by decide)) ha
  have h2 : qw.length * 16384 ≤ 32 * 16384 := Nat.mul_le_mul_right _ hl
  omega

end Aivado
