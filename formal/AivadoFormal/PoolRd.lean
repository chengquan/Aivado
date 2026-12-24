/-
PoolRd.lean —— 池化读命令发生器(src/operator/ops/pool/pool_rdma.v)的计数器链和地址(第五十二轮)。
  Pool.lean 做了 tile 的切法和数值;这里补「按什么次序发哪些读命令」——第 7 节「八个模块里各抄一份的位置计数器链、读命令的地址没有模型」的读这一份。

「硬件模型」:五层(内 → 外)w_burst(一行里第几个 16 拍的突发)、h_ky(tile 里第几行)、split_w、split_h、ch。
  tile 的宽 / 高按序号取 first / middle / last(width i / height j);ch、h_ky 的偏移是累加出来的(ch·surface、h_ky·line),
  tile 的起始列 / 行是 RTL 用乘法现算的:wbias(i) = i = 0 ? 0 : (i − 1)·(mid − ov) + first − ov。

证明的是:
  1. tile_start_sum     RTL 的乘法式 = 「前面各 tile 的宽减重叠」逐个累加:tileStart (i + 1) = tileStart i + width i − ov(i ≥ 0)。
                        所以相邻 tile 正好重叠 ov 列,最后一个 tile 的末列 = 整幅图的末列 ⇔ 各 tile 宽之和 − (n − 1)·ov = W(tiles_cover)。
  2. bias_inv           累加出来的偏移 = 计数 × 步长(mod 2^32)(和 DmaNest.nest_inv_step 同一个论证,这里两层)。
  3. row_bursts_cover   一行 width 列按 16 拍切:前面每条 16 拍、最后一条 (width − 1) mod 16 + 1 拍,各条的列不重不漏地铺满 [起始列, 起始列 + width)
                        (DmaNest.burst_cover / burst_beat 套在这里;RTL 的 in_width_now[3:0] − 1 靠回绕得到 15 的写法 = burst_rtl_tail)。
  4. cmd_addr           每条命令的地址 = 基址 + ch·surface + (tile 起始行 + h_ky)·line + (tile 起始列 + 16·w_burst)·像素字节 —— 读的就是
                        第 ch 组通道、这一 tile 的第 h_ky 行、从第 16·w_burst 列起的那一段。
-/
import AivadoFormal.DmaNest

namespace PoolRd
open DmaNest

/-- tile 的宽(或高):first / middle / last。 -/
def width (n first mid last i : Nat) : Nat := if i = 0 then first else if i + 1 = n then last else mid

/-- RTL 的起始列(乘法式)。 -/
def tileStart (first mid ov i : Nat) : Nat := if i = 0 then 0 else (i - 1) * (mid - ov) + first - ov

/-- 逐个累加的起始列。 -/
def startSum (n first mid last ov : Nat) : Nat → Nat
  | 0 => 0
  | i + 1 => startSum n first mid last ov i + width n first mid last i - ov

theorem tile_start_sum (n first mid last ov i : Nat) (hf : ov ≤ first) (hm : ov ≤ mid) (hi : i + 1 < n) :
    tileStart first mid ov i = startSum n first mid last ov i := by
  induction i with
  | zero => simp [tileStart, startSum]
  | succ i ih =>
    have ih := ih (by omega)
    simp only [startSum, ← ih, width, tileStart]
    have h1 : ¬ (i + 1 = 0) := by omega
    have h2 : ¬ (i + 1 = n) := by omega
    by_cases hi0 : i = 0
    · subst hi0; simp
    · simp only [hi0, h1, h2, ↓reduceIte]
      have : i + 1 - 1 = (i - 1) + 1 := by omega
      rw [this, Nat.succ_mul]
      omega

/-- 末个 tile 的末列:起始 + 宽 = 各 tile 宽之和 − (n − 1)·ov。 -/
theorem tiles_cover (n first mid last ov : Nat) (hn : 2 ≤ n) (hf : ov ≤ first) (hm : ov ≤ mid) :
    tileStart first mid ov (n - 1) + last = first + (n - 2) * mid + last - (n - 1) * ov := by
  simp only [tileStart]
  have h1 : ¬ (n - 1 = 0) := by omega
  simp only [h1, ↓reduceIte]
  have hn2 : n - 1 - 1 = n - 2 := by omega
  rw [hn2, Nat.mul_sub]
  have : n - 1 = (n - 2) + 1 := by omega
  rw [this, Nat.succ_mul]
  have : (n - 2) * ov ≤ (n - 2) * mid := Nat.mul_le_mul_left _ hm
  omega

/-- 累加偏移的一层(ch 或 h_ky):走一步时 计数 + 1、偏移 + 步长;到头回 (0, 0)。 -/
def biasStep (n s : Nat) (cb : Nat × Nat) : Nat × Nat :=
  if cb.1 + 1 = n then (0, 0) else (cb.1 + 1, (cb.2 + s) % M32)

theorem bias_inv (n s : Nat) (cb : Nat × Nat) (h : cb.2 = cb.1 * s % M32) :
    (biasStep n s cb).2 = (biasStep n s cb).1 * s % M32 := by
  obtain ⟨c, b⟩ := cb
  simp only at h
  simp only [biasStep]
  split
  · simp
  · simp only; rw [h, Nat.add_mul, Nat.one_mul, Nat.mod_add_mod]

/-- 一行 width 列按 16 拍切出的突发:第 d 条 (起始列 + 16·d, 拍数)。 -/
def rowBursts (start w : Nat) : List (Nat × Nat) :=
  (List.range (bRad w 16)).map (fun d => (start + 16 * d, bLen w 16 d + 1))

/-- 各条突发的拍数之和 = width;第 k 列(k < width)落在第 k / 16 条里。 -/
theorem row_bursts_cover (start w : Nat) (hw : 0 < w) :
    ((rowBursts start w).map Prod.snd).sum = w ∧
    ∀ k < w, k / 16 < bRad w 16 ∧ k % 16 ≤ bLen w 16 (k / 16) ∧ start + k = start + 16 * (k / 16) + k % 16 := by
  refine ⟨?_, ?_⟩
  · have hsum : ∀ n, ((List.range n).map (fun d => bLen w 16 d + 1)).sum = bBeats w 16 n := by
      intro n
      induction n with
      | zero => rfl
      | succ n ih => rw [List.range_succ, List.map_append, List.sum_append, ih]; simp [bBeats]
    simp only [rowBursts, List.map_map, Function.comp_def]
    rw [hsum, burst_cover w 16 hw (by decide)]
  · intro k hk
    obtain ⟨h1, h2, h3⟩ := burst_beat w 16 k (by decide) hk
    exact ⟨h1, h2, by omega⟩

/-- RTL 的命令地址(cmd_ofs,模 2^32 前的值)。 -/
def cmdOfs (surf line pix : Nat) (ch hb hky wb tb : Nat) : Nat :=
  ch * surf + (hb * line + hky * line) + (tb + 16 * wb) * pix

theorem cmd_addr (surf line pix ch hb hky wb tb : Nat) :
    cmdOfs surf line pix ch hb hky wb tb = ch * surf + (hb + hky) * line + (tb + 16 * wb) * pix := by
  simp only [cmdOfs, Nat.add_mul]

end PoolRd
