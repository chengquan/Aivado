/-
ConvWtRd.lean —— INT8 卷积权重读口加宽(conv_shell / conv_top 的参数 WT_RD_DW,256 → 512 位)时,DRAM 一侧的权重搬运
(src/operator/ops/conv/dma/conv_dma_wt2buf.v、conv_dma_wt_cmd.v;conv_top 的 total_transfer_nums 和起跑检查)。

RTL 的做法:权重在 DRAM 里的字节次序不变;一拍收 D = WT_RD_DW / 8 字节,拍数 = wt_size_bits >> log2(WT_RD_DW);
conv_dma_wt2buf 把一拍横向切成 N = WT_BRAM_NUM 行(每行 TIN·WT_DW 位)同拍写进 N 块 SRAM,第 j 拍的第 s 行写到行号 j·N + s;
一拍不够一行时(N 取 1)纵向攒 F = 行宽 / 拍宽 拍成一行。这里证明:
  1. wide_byte_split   宽拍第 j 拍的第 b 个字节(b < 2·d)就是窄拍第 2j + b/d 拍的第 b mod d 个字节 ——
                        一拍 2d 字节 = 两拍 d 字节依次拼起来,所以权重打包不用改。
  2. rows_cover        第 j 拍第 s 行(s < N)→ 行号 j·N + s 是一一对应:不同的 (j, s) 写不同的行,
     rows_onto         行号 < 拍数·N 的每一行都被写到。
  3. beats_exact       起跑检查要求 wt_size_bits 是拍宽的整数倍:这时 拍数·拍宽 = wt_size_bits,一位不少;
     trunc_loses       不是整数倍时 拍数·拍宽 < wt_size_bits(RTL 的右移丢掉尾巴,权重少一截而不报错)——这就是起跑检查那一项的来由。
  4. chunk_in_page     基址按拍对齐(64 字节)时,4 KB 拆分器给出的每一笔(从页内偏移 o 起、最多到页尾)拍数 ≤ 4096 / 64 = 64,
                        满足平台两路读分发(axi_rd_2path)的前提;对齐的起点 o 也让每一拍整个落在页内(no_beat_straddle)。
-/
namespace Aivado.ConvWtRd

/-- ★宽拍 = 两个窄拍依次拼接:宽拍第 j 拍的字节 b(对任意 b 成立;b < 2d 时窄拍号见 wide_beat_half)在 DRAM 里的位置 = 窄拍 2j + b/d 的字节 b mod d 的位置。 -/
theorem wide_byte_split (d j b : Nat) :
    (2 * d) * j + b = d * (2 * j + b / d) + b % d := by
  have h := Nat.div_add_mod b d
  rw [Nat.mul_add, ← Nat.mul_assoc, Nat.mul_comm d 2, Nat.add_assoc, h]

/-- 窄拍号落在这两拍里:b/d 只能是 0 或 1。 -/
theorem wide_beat_half (d b : Nat) (hd : 0 < d) (hb : b < 2 * d) : b / d < 2 := by
  exact (Nat.div_lt_iff_lt_mul hd).2 hb

/-- ★一拍写 N 行:(j, s) ↦ j·N + s(s < N)是单射。 -/
theorem rows_cover (N j1 s1 j2 s2 : Nat) (h1 : s1 < N) (h2 : s2 < N)
    (he : j1 * N + s1 = j2 * N + s2) : j1 = j2 ∧ s1 = s2 := by
  have hN : 0 < N := Nat.lt_of_le_of_lt (Nat.zero_le _) h1
  have hs1 : (j1 * N + s1) % N = s1 := by rw [Nat.add_comm, Nat.add_mul_mod_self_right, Nat.mod_eq_of_lt h1]
  have hs2 : (j2 * N + s2) % N = s2 := by rw [Nat.add_comm, Nat.add_mul_mod_self_right, Nat.mod_eq_of_lt h2]
  have hq1 : (j1 * N + s1) / N = j1 := by
    rw [Nat.add_comm, Nat.add_mul_div_right _ _ hN, Nat.div_eq_of_lt h1, Nat.zero_add]
  have hq2 : (j2 * N + s2) / N = j2 := by
    rw [Nat.add_comm, Nat.add_mul_div_right _ _ hN, Nat.div_eq_of_lt h2, Nat.zero_add]
  constructor
  · rw [← hq1, ← hq2, he]
  · rw [← hs1, ← hs2, he]

/-- ★每一行(行号 < 拍数·N)都被某一拍的某一行写到。 -/
theorem rows_onto (N n r : Nat) (hN : 0 < N) (hr : r < n * N) :
    ∃ j s, j < n ∧ s < N ∧ j * N + s = r := by
  refine ⟨r / N, r % N, ?_, Nat.mod_lt _ hN, ?_⟩
  · exact (Nat.div_lt_iff_lt_mul hN).2 hr
  · rw [Nat.mul_comm]; exact Nat.div_add_mod r N

/-- ★起跑检查通过(位数是拍宽 w 的整数倍)时,拍数 · 拍宽 = 位数:一位不少。 -/
theorem beats_exact (bits w : Nat) (h : bits % w = 0) : bits / w * w = bits := by
  have := Nat.div_add_mod bits w
  rw [h, Nat.add_zero, Nat.mul_comm] at this
  exact this

/-- ★不是整数倍时,右移以后的拍数少搬一截:拍数 · 拍宽 < 位数。 -/
theorem trunc_loses (bits w : Nat) (h : bits % w ≠ 0) : bits / w * w < bits := by
  have hd := Nat.div_add_mod bits w
  have hpos : 0 < bits % w := Nat.pos_of_ne_zero h
  rw [Nat.mul_comm]; omega

/-- 例子:512 位一拍,权重 3·256 位(32×32 档一个奇数行数的层),只搬了 512 位。 -/
theorem trunc_example : 768 / 512 * 512 = 512 := by decide

/-- ★4 KB 拆分后的一笔:从页内偏移 o(64 字节对齐,o < 4096)起到页尾,拍数 ≤ 64。 -/
theorem chunk_in_page (o : Nat) (ho : o < 4096) (ha : o % 64 = 0) : (4096 - o) / 64 ≤ 64 := by
  omega

/-- ★对齐的拍不跨页:起点 64 字节对齐时,一拍 [a, a + 64) 和页边界 4096 的整数倍不相交(只会落在边界上)。 -/
theorem no_beat_straddle (a k : Nat) (ha : a % 64 = 0) : ¬ (a < 4096 * k ∧ 4096 * k < a + 64) := by
  intro ⟨h1, h2⟩
  omega

end Aivado.ConvWtRd
