/-
ChPool.lean —— 通道池化(src/operator/ops/chpool):对每个空间位置,把它的全部输入通道加起来乘一个系数。

一拍 = 一个位置的 16 个通道;一个位置有 G 个通道组。硬件按 16 个位置一段切开,每段:每拍 16 路求和(common_fp_fp16_tout_acc)、
按位置跨通道组累加(chpool_mean_acc,和矩阵乘 / LayerNorm 的累加级是同一副骨架)、乘系数、转 FP16;
一段的均值按位置号拼成一拍写回,位置号不小于本段位置数的那几路是 0。

这一轮没有新的东西要证:函数模型就是 LayerNorm 的 mean 那一段(lnMeanRaw)再转 FP16。CSR v1 时 1/CH 不是寄存器,
**写死成了 1/32**(cp_recip_is_32nd)—— 只有输入正好是 32 个通道时结果才是均值,别的通道数时是「和 / 32」;
CSR v2(2026-12-08)起系数是寄存器 inv_n(cpMeanR / cpBeatR,系数取 1/32 时和 v1 相同:cpMeanR_v1)。
与 RTL 的对拍见 formal/cosim/run_chpool.sh。分段、读写地址、待写标志没有定理(监视器看了几条)。
-/
import AivadoFormal.Elementwise

namespace Aivado

/-- RTL 里写死的系数 20'b0_011010_0000000000000(指数域 26、尾数 0)。 -/
def cpRecip : Nat := 26 * 8192

/-- 一个位置的输出:G 个通道组各 16 路求和、跨组累加(从 0 起)、乘写死的系数、转 FP16。x g i = 第 g 组第 i 路。 -/
def cpMean (G : Nat) (x : Nat → Nat → Nat) : Nat := f20to16 (mul20 (lnSum G x) cpRecip).out

/-- 写死的系数就是 1/32:它的数值乘 32 等于 1.0(指数域 31、尾数 0)的数值。 -/
theorem cp_recip_is_32nd : fp20Mag cpRecip * 32 = fp20Mag (31 * 8192) := by decide

/-- 和 LayerNorm 的 mean 是同一个式子(把 LayerNorm 的 RECIP_CH 换成这个常数),再转 FP16。 -/
theorem cp_eq_ln_mean (G : Nat) (x : Nat → Nat → Nat) : cpMean G x = f20to16 (lnMeanRaw cpRecip G x) := rfl

/-- 写回的第 k 拍第 i 路:位置 16k + i 在范围内时是它的输出,否则 0。x p g i = 位置 p、第 g 组、第 i 路。 -/
def cpBeat (G win : Nat) (x : Nat → Nat → Nat → Nat) (k i : Nat) : Nat :=
  if 16 * k + i < win then cpMean G (x (16 * k + i)) else 0

/-! ## 任意 Tout 档(2026-12-01):一拍 T 路(T = Tout),一段 T 个位置。T = 16 时就是上面的 cpMean / cpBeat。 -/

/-- 一个位置的输出,一拍 T 路:每拍 T 路求和(common_fp_fp16_tout_acc,第六轮的 taHw (log2 T) T)、跨组累加、乘写死的系数、转 FP16。 -/
def cpMeanT (T G : Nat) (x : Nat → Nat → Nat) : Nat :=
  f20to16 (mul20 (accum (fun old d => (add20 old d).out) 0 (fun g _ => (taHw (Nat.log2 T) T true (x g)).out) G 0) cpRecip).out

/-- 写回的第 k 拍第 i 路(一段 T 个位置)。 -/
def cpBeatT (T G win : Nat) (x : Nat → Nat → Nat → Nat) (k i : Nat) : Nat :=
  if T * k + i < win then cpMeanT T G (x (T * k + i)) else 0

/-! ## 系数是寄存器(CSR v2,2026-12-08):inv_n = 1/n 由软件给,RTL 不再写死 1/32。上面写死 1/32 的版本是 v1 的行为。 -/

/-- 一个位置的输出,系数 r(FP20)由寄存器给。 -/
def cpMeanR (T G r : Nat) (x : Nat → Nat → Nat) : Nat :=
  f20to16 (mul20 (accum (fun old d => (add20 old d).out) 0 (fun g _ => (taHw (Nat.log2 T) T true (x g)).out) G 0) r).out

/-- 写回的第 k 拍第 i 路,系数 r。 -/
def cpBeatR (T G r win : Nat) (x : Nat → Nat → Nat → Nat) (k i : Nat) : Nat :=
  if T * k + i < win then cpMeanR T G r (x (T * k + i)) else 0

/-- 系数取写死的那个常数时,和 v1 一样。 -/
theorem cpMeanR_v1 (T G : Nat) (x : Nat → Nat → Nat) : cpMeanR T G cpRecip x = cpMeanT T G x := rfl

theorem cpBeatR_v1 (T G win : Nat) (x : Nat → Nat → Nat → Nat) (k i : Nat) :
    cpBeatR T G cpRecip win x k i = cpBeatT T G win x k i := rfl

theorem cpMeanT_16 (G : Nat) (x : Nat → Nat → Nat) : cpMeanT 16 G x = cpMean G x := by
  have h : Nat.log2 16 = 4 := by decide
  simp only [cpMeanT, cpMean, lnSum, h]

theorem cpBeatT_16 (G win : Nat) (x : Nat → Nat → Nat → Nat) (k i : Nat) : cpBeatT 16 G win x k i = cpBeat G win x k i := by
  simp only [cpBeatT, cpBeat, cpMeanT_16]

end Aivado
