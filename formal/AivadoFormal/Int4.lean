/-
Int4.lean —— 矩阵乘 F2W 的 INT4 权重(W4A16;gemm 的 FMT 权重格式 = INT4,B4 之前是 reg15 第 26 位;src/operator/ops/gemm/dma/gemm_int4_dequant.v)。
  谁在用:sdk/baremetal/examples/acc_qwen.c / acc_gen_qwen05_fw.c 加 -DINT4W 时的 q / k / v 投影(mvm_f2w_int4)。

DRAM 里的排法(每个输出通道组):每 128 个输入通道一段,一段 33 拍 —— 第 0 拍是 16 个 FP16 的 scale(每路一个),
后 32 拍每拍 64 个 4 位补码 = 4 个输入通道 × 16 路。硬件把每个 4 位数查表变成 FP16,乘上这一路的 scale
(和阵列里同一个截断乘法 mul16),得到的 FP16 权重再走原来的 F2W 搬运和阵列,后面什么都不变。

这里只有数值那一半:查找表是精确的(i4_lut_exact),一个权重 = i4Weight,一拍怎么展开 = i4Expand。
拍的分类(33 拍一段,gemm_dma_wt_top 的 i4_beat / i4_mod33)、解压器里的双缓冲和「一次吐一对」的握手没有模型,
靠整算子的对拍看(formal/cosim/run_mvm.sh 的 MVMSET=34:期望值就是把 i4Weight 当权重喂给第七轮的 mvmOut)。
-/
import AivadoFormal.Gelu

namespace Aivado

/-- i4_to_fp16:4 位补码 → FP16 位型的查找表(RTL 里的 case)。 -/
def i4Fp16 (q : Nat) : Nat :=
  [0x0000, 0x3C00, 0x4000, 0x4200, 0x4400, 0x4500, 0x4600, 0x4700,
   0xC800, 0xC700, 0xC600, 0xC500, 0xC400, 0xC200, 0xC000, 0xBC00].getD (q % 16) 0

/-- 4 位补码读成整数(−8..7)。 -/
def i4Val (q : Nat) : Int := if q % 16 < 8 then ((q % 16 : Nat) : Int) else ((q % 16 : Nat) : Int) - 16

/-- ★查找表是精确的:每一项的 FP16 数值正好是那个整数(fp16Val 的单位是 2^-24)。 -/
theorem i4_lut_exact : ∀ q : Fin 16, fp16Val (i4Fp16 q.val) = i4Val q.val * 2 ^ 24 := by decide

/-- 解压出来的一个 FP16 权重:查表,再乘这一路的 scale。 -/
def i4Weight (q scale : Nat) : Nat := (mul16 (i4Fp16 q) scale).out

/-- 一个 INT4 拍(nib n = 第 n 个 4 位数,n < 64)展开成 4 个输入通道 × 16 路:第 k 个输入通道(0..3)的第 l 路用第 16k + l 个。 -/
def i4Expand (nib scale : Nat → Nat) (k l : Nat) : Nat := i4Weight (nib (16 * k + l)) (scale l)

/-- 4 位数是 0 的项,解压出来是全 0,和 scale 无关。 -/
theorem i4_zero (s : Nat) : i4Weight 0 s = 0 := mul16_zero_left _ _ (by decide)

/-- scale 的指数域是 0(当 0 用)时,这一路的权重全是 0。 -/
theorem i4_scale_zero (q s : Nat) (hs : s / 1024 % 32 = 0) : i4Weight q s = 0 := mul16_zero_right _ _ hs

end Aivado
