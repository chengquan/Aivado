import AivadoFormal.Mx
import AivadoFormal.MxFlow
import AivadoFormal.FmtLib

/-
  GEMM 的 MX 档编进 NVFP4(B6-2,2026-12-06):src/operator/ops/mx/ 里只在 WT_FMT_SET 含 NVFP4 时生成的那几支。
  数值的主干已经在共享格式库里证过(FmtLib.lean:nv_scale_decode、nv_combine_exact / _fits、fmtAcc_fits_64),
  这里补的是 MX 档自己的几件事:

    ① mx_core_dot 的分级:16 个 lane 的和 |H| ≤ 24576,乘带号尾数后 |H·sm| < 2^19(20 位寄存器 hs 放得下),
       两半对齐相加的块结果 |P| < 2^34(35 位的 P0 / P1 放得下);
    ② mx_core_mac 的累加器:NVFP4 在 64 位里不溢出(256 块以内),48 位会溢出 —— 给一个能真正出现的反例
       (一块的元素和缩放码都是合法值),所以累加器宽度必须跟着掩码变;只编 MXINT8 / MXFP4 时仍是 48 位(Mx.lean mxAcc_fits_48);
    ③ tbuf 和缩放表的寻址:NVFP4 一个缩放拍 16 块,块 b 在 tbuf 的 {b / 16, b % 16} 格、在激活缩放表的第 b / 32 行第 b % 32 路;
    ④ 时序:点积多一拍(DL = 6),T_max FIFO 仍然「用的时候已经写进去」、最多 3 项(深 8);输出拍从收下到进 FIFO 20 拍 < 32,
       输出 FIFO 的信用规则(MxFlow.lean mxo_cnt_le_3,前提 D < G)照样成立。
-/
namespace Aivado

/-! ## 1. mx_core_dot:16 lane 和、乘 sm、两半对齐相加 -/

/-- ★16 个 lane 的和:E2M1 元素 |qw| ≤ 12,MXINT8 激活 |qa| ≤ 128,所以 |H| ≤ 16 · 12 · 128 = 24576。 -/
theorem mxNv_half_abs : ∀ (qw qa : List Int), qw.length ≤ 16 → (∀ a ∈ qw, a.natAbs ≤ 12) → (∀ b ∈ qa, b.natAbs ≤ 128) →
    (mxDot qw qa).natAbs ≤ 24576 := by
  have key : ∀ (qw qa : List Int), (∀ a ∈ qw, a.natAbs ≤ 12) → (∀ b ∈ qa, b.natAbs ≤ 128) →
      (mxDot qw qa).natAbs ≤ qw.length * 1536 := by
    intro qw
    induction qw with
    | nil => intro qa _ _; simp [mxDot]
    | cons a as ih =>
      intro qa hw ha
      cases qa with
      | nil => simp [mxDot]
      | cons b bs =>
        have h1 : a.natAbs ≤ 12 := hw a (by simp)
        have h2 : b.natAbs ≤ 128 := ha b (by simp)
        have h3 := ih bs (fun x hx => hw x (by simp [hx])) (fun x hx => ha x (by simp [hx]))
        have h4 : (a * b).natAbs ≤ 1536 := by
          rw [Int.natAbs_mul]
          exact Nat.mul_le_mul h1 h2
        have h5 := Int.natAbs_add_le (a * b) (mxDot as bs)
        simp only [mxDot, List.length_cons]
        omega
  intro qw qa hl hw ha
  have := key qw qa hw ha
  omega

/-- E2M1 元素的整数值不超过 12(mxQw 的 4 位支)。 -/
theorem mxNv_elem_abs (c : Nat) : (mxQw false c).natAbs ≤ 12 := by
  have := mxFp4Mag_le c
  simp only [mxQw, Bool.false_eq_true, ↓reduceIte]
  split <;> simp <;> omega

/-- ★乘带号尾数(|sm| ≤ 15,FmtLib.lean nv_scale_range)之后 |H·sm| < 2^19:RTL 的 hs 是 20 位有符号。 -/
theorem mxNv_hs_fits (h sm : Int) (hh : h.natAbs ≤ 24576) (hs : sm.natAbs ≤ 15) : (h * sm).natAbs < 2 ^ 19 := by
  rw [Int.natAbs_mul]
  have := Nat.mul_le_mul hh hs
  omega

/-- ★块结果放得进 35 位有符号(|P| < 2^34,即 FmtLib.lean 的 nv_combine_fits):RTL 的 P0 / P1 是 MX_PW = 35 位。 -/
theorem mxNv_P_fits (p0 p1 : Int) (c0 c1 : Nat) (hc0 : c0 < 256) (hc1 : c1 < 256) (hn0 : c0 % 128 ≠ 127) (hn1 : c1 % 128 ≠ 127)
    (hp0 : p0.natAbs ≤ 24576) (hp1 : p1.natAbs ≤ 24576) :
    (nvCombine p0 p1 (nvSm c0) (nvSm c1) (nvSe c0) (nvSe c1)).natAbs < 2 ^ 34 := by
  obtain ⟨s0, e0⟩ := nv_scale_range c0 hc0 hn0
  obtain ⟨s1, e1⟩ := nv_scale_range c1 hc1 hn1
  exact nv_combine_fits p0 p1 _ _ _ _ hp0 hp1 s0 s1 e0 e1

/-! ## 2. mx_core_mac:累加器宽度跟着掩码走 -/

/-- MX 档的行累加(Mx.lean mxAcc)和共享格式库的 fmtAcc(G = 16)是同一个式子。 -/
theorem mxAcc_eq_fmtAcc (tmax : Nat) : ∀ (ps : List Int) (ts : List Nat), mxAcc tmax ps ts = fmtAcc 16 tmax ps ts := by
  intro ps
  induction ps with
  | nil => intro ts; cases ts <;> rfl
  | cons p ps ih =>
    intro ts
    cases ts with
    | nil => rfl
    | cons t ts => simp only [mxAcc, fmtAcc, mxTerm, fmtTerm, ih ts]; rfl

/-- ★编进 NVFP4 时 64 位够:每块 |P| < 2^34,左移 16 位后 256 块(K ≤ 8192)之和 < 2^63。 -/
theorem mxNv_acc_fits_64 (tmax B : Nat) (ps : List Int) (ts : List Nat) (hp : ∀ p ∈ ps, p.natAbs ≤ B)
    (hn : ps.length ≤ 256) (hB : B < 2 ^ 34) : (mxAcc tmax ps ts).natAbs < 2 ^ 63 := by
  rw [mxAcc_eq_fmtAcc]
  exact fmtAcc_fits_64 16 tmax B ps ts hp hn (Or.inr ⟨rfl, hB⟩)

/-- ★48 位放不下 NVFP4:一块就够。前 16 个元素都是 −6(码 0xF,qw = −12)、激活都是 −128(qa 的下限),H = 24576;
    这一半的缩放码 0x7E(E = 15、M = 6:sm = 14、se = 14,不是 NaN),另一半的缩放码 0x00(sm = 0、se = 0),
    所以 m = 0、这一半左移 14 位:P = 24576 · 14 · 2^14。它左移 G = 16 位进累加器就超过 2^47 —— 48 位有符号装不下。 -/
theorem mxNv_acc_needs_wide :
    mxQw false 15 * (-128) = 1536 ∧
    nvSm 0x7E = 14 ∧ nvSe 0x7E = 14 ∧ nvSm 0 = 0 ∧ nvSe 0 = 0 ∧
    nvCombine 24576 0 (nvSm 0x7E) (nvSm 0) (nvSe 0x7E) (nvSe 0) * 2 ^ 16 ≥ 2 ^ 47 := by
  decide

/-! ## 3. 寻址:tbuf 的格和激活缩放表的路 -/

/-- ★NVFP4 的块 b(b < 256)在 tbuf 的 {b / 16, b % 16} 格:缩放拍 s 写的第 j 格就是块 16s + j,数据拍读的正是它。 -/
theorem mxNv_tbuf_slot (s j : Nat) (hj : j < 16) : (16 * s + j) / 16 = s ∧ (16 * s + j) % 16 = j := by
  omega

/-- ★块 16s + j 的激活缩放在缩放表第 s / 2 行、第 16 · (s % 2) + j 路:mx_shell 读第 s / 2 行(sa_row),
    mx_core_scale 按缩放拍号的最低位取半行。 -/
theorem mxNv_sa_lane (s j : Nat) (hj : j < 16) : (16 * s + j) / 32 = s / 2 ∧ (16 * s + j) % 32 = 16 * (s % 2) + j := by
  omega

/-- 一行最多 16 个缩放拍(K ≤ 8192 → ⌈K/512⌉ ≤ 16),缩放拍号 4 位、tbuf 每个奇偶 16 项;块数 ≤ 256 落在 tbuf 里。 -/
theorem mxNv_sb_le (K : Nat) (hK : K ≤ 8192) : (K + 511) / 512 ≤ 16 := by omega

/-! ## 4. 时序:点积多一拍、输出多四拍 -/

/-- ★T_max 用的时候已经写进去了(DL = 6):数据拍在收下后第 6 拍取 T_max(DL = 5 时是第 5 拍),
    行的 T_max 在最后一个缩放拍收下后第 4 拍起读得到。证明和 MxFlow.lean mxt_entry_ready 一样,只是余量多一拍。 -/
theorem mxNv_entry_ready (t : Nat → Nat) (ht : ∀ i, t i < t (i + 1)) (rb sb r j : Nat) (hs : 1 ≤ sb) (hj : sb ≤ j) :
    t (r * rb + (sb - 1)) + 4 ≤ t (r * rb + j) + 6 := by
  have := mxt_entry_ready t ht rb sb r j hs hj
  omega

/-- ★T_max FIFO 最多 3 项(深 8):DL = 6 时行末的数据拍第 7 拍弹出、第 8 拍起生效,所以「压进去的最新的行」r1 和
    「还没弹掉的最老的行」r0 最多差 2(DL = 5 时差 1,MxFlow.lean mxt_occupancy)。 -/
theorem mxNv_occupancy (t : Nat → Nat) (ht : ∀ i, t i < t (i + 1)) (sb db r0 r1 c : Nat) (hs : 1 ≤ sb) (hd : 1 ≤ db)
    (hpush : t (r1 * (sb + db) + (sb - 1)) + 4 ≤ c) (hnopop : c < t (r0 * (sb + db) + (sb + db - 1)) + 8) :
    r1 ≤ r0 + 2 := by
  apply Classical.byContradiction
  intro hcon
  have h3 : r0 + 3 ≤ r1 := by omega
  have hm : (r0 + 3) * (sb + db) ≤ r1 * (sb + db) := Nat.mul_le_mul_right _ h3
  have he : (r0 + 3) * (sb + db) = r0 * (sb + db) + 3 * (sb + db) := by rw [Nat.add_mul]
  -- 行 r0 的最后一个数据拍在行 r1 的最后一个缩放拍之前至少 2(sb + db) + sb ≥ 5 个拍
  have hidx : r0 * (sb + db) + (sb + db - 1) + (2 * (sb + db) + sb) ≤ r1 * (sb + db) + (sb - 1) := by omega
  have h := mxt_mono t ht (r0 * (sb + db) + (sb + db - 1)) (r1 * (sb + db) + (sb - 1) - (r0 * (sb + db) + (sb + db - 1)))
  have e : r0 * (sb + db) + (sb + db - 1) + (r1 * (sb + db) + (sb - 1) - (r0 * (sb + db) + (sb + db - 1))) =
      r1 * (sb + db) + (sb - 1) := by omega
  rw [e] at h
  omega

/-- ★「取下一项」那一支仍走不到(DL = 6:取在第 6 拍、弹在第 7 拍、第 8 拍起生效):
    同 MxFlow.lean mxt_next_unreachable,两行的数据拍之间隔着下一行的 sb ≥ 1 个缩放拍。 -/
theorem mxNv_next_unreachable (ta tb sb : Nat) (hs : 1 ≤ sb) (h : ta + sb < tb) : ta + 8 ≤ tb + 6 := by omega

/-- ★输出 FIFO 的前提 D < G 在编进 NVFP4 时仍成立:D = 20(MxFlow.lean mx_group_gap 的 15,
    加点积 1 拍、乘张量缩放 3 拍、按特殊值改写 1 拍),G ≥ 32(一个输出拍 16 行,一行至少 1 个缩放拍 + 1 个数据拍)。 -/
theorem mxNv_group_gap (sb db : Nat) (hs : 1 ≤ sb) (hd : 1 ≤ db) : 20 < 16 * (sb + db) := by omega

end Aivado
