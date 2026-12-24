import Lean
import AivadoFormal.PremiseSound
import AivadoFormal.SecondGen.FinnThm

/-
  P7 FINN 移植(五):前提登记表。和 Aivado / hls4ml / FlexiGen 的登记表同一种格式(`Premise.Entry`、同一个表达式语言
  `E` / `P`)、同一个检查器(`coverCheckWith`)、同一个生成器(`genAllWith`);这里只给数据。
  `#check_finn_cover` / `#gen_finn_admissible` 在 `lake build` 时跑,不过就编不过。

  配置变量(环境 `Env` 的名字,自然数;formal/secondgen/finn/finn_premvars.py 从一个 case 和 FINN 推出的属性取值):
    mw, mh, simd, pe          MVAU 的 MW、MH、SIMD、PE(VVAU:kk = k_h·k_w、ch = Channels、simd、pe)
    acc_hi, acc_lo            每路输出的和的上界、下界的绝对值(qonnx calculate_matvec_accumulator_range,
                              用这个节点的权重和输入类型的端点;BIPOLAR × BIPOLAR 是 [0, MW])
    k_w, k_s                  C++ 的累加类型 TAcc(有阈值时 = 阈值类型 tensor_dt_in2,没有时 = outputDataType)
    a_w, a_s                  accDataType(RoundAndClipThresholds 裁阈值的范围)
    o_w, o_s                  输出类型(位宽、有符号)
    act_pos, act_neg          ActVal = act_pos − act_neg
    n_steps                   阈值列数
    l_hi, l_lo, r_hi, r_lo    ElementwiseBinary 两个操作数类型的上界、下界的绝对值
    s_hi, s_lo                Pool(QuantAvg)/ GlobalAccPool 一个窗口 / 通道的和的界(k²·类型端点 / h·w·类型端点)
    acc_w, i_s, shift         QuantAvgPool 的 AccumBits、输入有符号、Size(右移位数)
  作用域:op:mvau、op:vvau、op:thr、op:rq、op:add、op:sub、op:mul、op:maxpool、op:qavg、op:gap。
-/

namespace Aivado
namespace SecondGen
namespace Finn

open Aivado.Premise

/-! ## 1. 谓词 -/

/-- 类型 ⟨w, s⟩ 放得下 [−lo, hi]:s ≤ 1、1 ≤ w、hi < 2^(w − s)、lo ≤ s·2^(w − 1)。 -/
def pFit (w s : String) (hi lo : E) : P :=
  ands [.le (v s) (n 1), .le (n 1) (v w), .lt hi (.pow2 (.sub (v w) (v s))),
        .le lo (.mul (v s) (.pow2 (.sub (v w) (n 1))))]

def pFoldM : P := ands [.lt (n 0) (v "simd"), .eq (.mod (v "mw") (v "simd")) (n 0),
                        .lt (n 0) (v "pe"), .eq (.mod (v "mh") (v "pe")) (n 0)]
def pFoldV : P := ands [.lt (n 0) (v "simd"), .eq (.mod (v "kk") (v "simd")) (n 0),
                        .lt (n 0) (v "pe"), .eq (.mod (v "ch") (v "pe")) (n 0)]
def pAccM : P := pFit "k_w" "k_s" (v "acc_hi") (v "acc_lo")
def pAccV : P := pFit "k_w" "k_s" (v "acc_hi") (v "acc_lo")
def pClipM : P := pFit "a_w" "a_s" (v "acc_hi") (v "acc_lo")
def pClipV : P := pFit "a_w" "a_s" (v "acc_hi") (v "acc_lo")
/-- ActVal … ActVal + n_steps 放得下输出类型。 -/
def pOut : P := ands [.le (v "o_s") (n 1), .le (n 1) (v "o_w"),
  .le (v "act_neg") (.add (.mul (v "o_s") (.pow2 (.sub (v "o_w") (n 1)))) (v "act_pos")),
  .lt (.add (v "act_pos") (v "n_steps")) (.add (.pow2 (.sub (v "o_w") (v "o_s"))) (v "act_neg"))]
def pOutM : P := pOut
def pOutV : P := pOut
def pOutT : P := pOut
/-- BIPOLAR 输出(按 BINARY 导出):一个阈值、ActVal 是偶数。 -/
def pBip : P := ands [.eq (v "n_steps") (n 1), .eq (.mod (.add (v "act_pos") (v "act_neg")) (n 2)) (n 0)]
def pBipM : P := pBip
def pBipV : P := pBip
def pAdd : P := pFit "o_w" "o_s" (.add (v "l_hi") (v "r_hi")) (.add (v "l_lo") (v "r_lo"))
def pSub : P := pFit "o_w" "o_s" (.add (v "l_hi") (v "r_lo")) (.add (v "l_lo") (v "r_hi"))
def pMul : P := ands [.le (v "o_s") (n 1), .le (n 1) (v "o_w"),
  .lt (.mul (v "l_hi") (v "r_hi")) (.pow2 (.sub (v "o_w") (v "o_s"))),
  .lt (.mul (v "l_lo") (v "r_lo")) (.pow2 (.sub (v "o_w") (v "o_s"))),
  .le (.mul (v "l_hi") (v "r_lo")) (.mul (v "o_s") (.pow2 (.sub (v "o_w") (n 1)))),
  .le (.mul (v "l_lo") (v "r_hi")) (.mul (v "o_s") (.pow2 (.sub (v "o_w") (n 1))))]
def pQAcc : P := pFit "acc_w" "i_s" (v "s_hi") (v "s_lo")
def pQOut : P := ands [.le (v "o_s") (n 1), .le (n 1) (v "o_w"),
  .lt (v "s_hi") (.mul (.pow2 (.sub (v "o_w") (v "o_s"))) (.pow2 (v "shift"))),
  .le (v "s_lo") (.mul (.mul (v "o_s") (.pow2 (.sub (v "o_w") (n 1)))) (.pow2 (v "shift")))]
def pGap : P := pFit "o_w" "o_s" (v "s_hi") (v "s_lo")

/-! ## 2. 登记项 -/

def gNone (s : String) : Guard := g .static ("FINN: no check (" ++ s ++ ")")

def finnEntries : List Entry := [
  -- MVAU
  { id := "mvau.fold", scope := "op:mvau",
    zh := "MVAU 折叠:SIMD ≥ 1 整除 MW,PE ≥ 1 整除 MH(mvau.hpp 的 NF = MH/PE、SF = MW/SIMD 才覆盖全部下标)",
    en := "MVAU folding: SIMD ≥ 1 divides MW and PE ≥ 1 divides MH (only then do NF = MH/PE, SF = MW/SIMD cover every index)",
    pred := some pFoldM, theorems := [``mvau_noact_correct, ``mvau_act_correct, ``mvau_bip_correct],
    guards := [g .static "finn custom_op/fpgadataflow/matrixvectoractivation.py get_folded_input_shape / get_folded_output_shape asserts"] },
  { id := "mvau.acc_range", scope := "op:mvau",
    zh := "每路输出的和在 C++ 累加类型 TAcc 里(有阈值时 TAcc = 阈值类型,没有时 = 输出类型):`acc += w*a` 不回绕",
    en := "every output's sum lies in the C++ accumulator type TAcc (threshold type with thresholds, output type without): `acc += w*a` never wraps",
    pred := some pAccM, theorems := [``mvau_noact_correct, ``mvau_act_correct, ``mvau_bip_correct],
    guards := [g .dse "MinimizeAccumulatorWidth (MVAU.minimize_accumulator_width) + MVAU_hls.minimize_weight_bit_width (tdt at least as wide as accDataType)"],
    gap := "阈值类型只保证位宽 ≥ accDataType,没有保证它放得下累加的和(符号、按阈值值缩窄)" },
  { id := "mvau.thr_clip", scope := "op:mvau",
    zh := "每路输出的和在 accDataType 里:RoundAndClipThresholds 把阈值裁到 [acc.min, acc.max + 1] 不改变计数",
    en := "every output's sum lies in accDataType: clipping thresholds to [acc.min, acc.max + 1] (RoundAndClipThresholds) keeps every count",
    pred := some pClipM, theorems := [``mvau_act_correct, ``mvau_bip_correct],
    guards := [g .dse "MinimizeAccumulatorWidth (calculate_matvec_accumulator_range over the weights / the weight type)"] },
  { id := "mvau.thr_type", scope := "op:mvau",
    zh := "裁过的阈值放得下阈值类型(thresh.h 里 `TT(t)` 不回绕)",
    en := "the clipped thresholds fit the threshold type (`TT(t)` in thresh.h does not wrap)",
    pred := none, theorems := [``mvau_act_correct, ``mvau_bip_correct],
    guards := [g .static "MVAU.generate_params / MVAU_hls.minimize_weight_bit_width assert 'Thresholds can't be expressed with type'"] },
  { id := "mvau.out_range", scope := "op:mvau",
    zh := "ActVal … ActVal + numSteps 放得下 outputDataType(`TR(result)` 不回绕)",
    en := "ActVal … ActVal + numSteps fit outputDataType (`TR(result)` does not wrap)",
    pred := some pOutM, theorems := [``mvau_act_correct],
    guards := [gNone "MVAU / MVAU_hls; Thresholding_hls._check_types has the counterpart get_min_output_bits"] },
  { id := "mvau.bip_out", scope := "op:mvau",
    zh := "输出 BIPOLAR 时:只有一个阈值、ActVal 是偶数(按 BINARY 导出 1 位,读回 2·y − 1;规格是 2·count − 1)",
    en := "BIPOLAR output: a single threshold and an even ActVal (exported as 1-bit BINARY, read back as 2·y − 1; the spec is 2·count − 1)",
    pred := some pBipM, theorems := [``mvau_bip_correct],
    guards := [gNone "MVAU with outputDataType BIPOLAR"] },
  -- VVAU
  { id := "vvau.fold", scope := "op:vvau",
    zh := "VVAU 折叠:SIMD ≥ 1 整除 k_h·k_w,PE ≥ 1 整除 Channels",
    en := "VVAU folding: SIMD ≥ 1 divides k_h·k_w and PE ≥ 1 divides Channels",
    pred := some pFoldV, theorems := [``vvau_noact_correct, ``vvau_act_correct, ``vvau_bip_correct],
    guards := [g .static "finn custom_op/fpgadataflow/vectorvectoractivation.py get_folded_input_shape asserts"] },
  { id := "vvau.acc_range", scope := "op:vvau",
    zh := "每个通道的和在 C++ 累加类型 TAcc 里",
    en := "every channel's sum lies in the C++ accumulator type TAcc",
    pred := some pAccV, theorems := [``vvau_noact_correct, ``vvau_act_correct, ``vvau_bip_correct],
    guards := [g .dse "MinimizeAccumulatorWidth (VVAU.minimize_accumulator_width) + VVAU_hls threshold type"] },
  { id := "vvau.thr_clip", scope := "op:vvau",
    zh := "每个通道的和在 accDataType 里(阈值裁剪不改变计数)",
    en := "every channel's sum lies in accDataType (threshold clipping keeps every count)",
    pred := some pClipV, theorems := [``vvau_act_correct, ``vvau_bip_correct],
    guards := [g .dse "MinimizeAccumulatorWidth (VVAU)"] },
  { id := "vvau.thr_type", scope := "op:vvau",
    zh := "裁过的阈值放得下阈值类型", en := "the clipped thresholds fit the threshold type",
    pred := none, theorems := [``vvau_act_correct, ``vvau_bip_correct],
    guards := [g .static "VVAU.generate_params assert 'Thresholds can't be expressed with type'"] },
  { id := "vvau.out_range", scope := "op:vvau",
    zh := "ActVal … ActVal + numSteps 放得下 outputDataType", en := "ActVal … ActVal + numSteps fit outputDataType",
    pred := some pOutV, theorems := [``vvau_act_correct], guards := [gNone "VVAU / VVAU_hls"] },
  { id := "vvau.bip_out", scope := "op:vvau",
    zh := "输出 BIPOLAR 时:一个阈值、ActVal 是偶数", en := "BIPOLAR output: a single threshold and an even ActVal",
    pred := some pBipV, theorems := [``vvau_bip_correct], guards := [gNone "VVAU with outputDataType BIPOLAR"] },
  -- Thresholding
  { id := "thr.sorted", scope := "op:thr",
    zh := "交给核的每一行阈值排好序(二分查找的前提)",
    en := "every threshold row handed to the kernel is sorted (the binary search's premise)",
    pred := none, theorems := [``thr_correct],
    guards := [g .static "Thresholding_hls.generate_params assert 'Thresholds must be sorted per channel' (only if thresholds.shape[0] != 1)",
               g .dse "RoundAndClipThresholds sorts each row (not for runtime_writeable_weights)"],
    gap := "单行阈值(所有通道共用)不查;运行时可写时 RoundAndClipThresholds 不排序" },
  { id := "thr.tt_type", scope := "op:thr",
    zh := "处理过的阈值放得下阈值类型 weightDataType", en := "the processed thresholds fit the threshold type weightDataType",
    pred := none, theorems := [``thr_correct],
    guards := [g .static "Thresholding_hls.generate_params assert 'Thresholds can't be expressed with type'"] },
  { id := "thr.out_range", scope := "op:thr",
    zh := "ActVal … ActVal + numSteps 放得下 outputDataType", en := "ActVal … ActVal + numSteps fit outputDataType",
    pred := some pOutT, theorems := [``thr_correct],
    guards := [g .static "Thresholding_hls._check_types: outputDataType bitwidth >= get_min_output_bits (not for BIPOLAR)"] },
  -- Requant
  { id := "rq.exact", scope := "op:rq",
    zh := "float(x)、x·s、x·s + b 三次 float32 运算都精确(requant.hpp 在 float 里算)",
    en := "the three float32 operations float(x), x·s and x·s + b are exact (requant.hpp computes in float)",
    pred := none, theorems := [``rq_correct],
    guards := [gNone "Requant / Requant_hls: scale and bias are any float32"],
    gap := "规格用 s、b 的精确值;float32 的舍入只在 x·s + b 不能精确表示时出现" },
  { id := "rq.no_tie", scope := "op:rq",
    zh := "x·s + b 不正好在 .5 上(hls::lrintf 一半取偶,规格 floor(v + 1/2) 一半向上)",
    en := "x·s + b is not exactly at .5 (hls::lrintf rounds half to even, the spec floor(v + 1/2) rounds half up)",
    pred := none, theorems := [``rq_correct], guards := [gNone "Requant / Requant_hls"] },
  -- ElementwiseBinary
  { id := "elt.add_range", scope := "op:add",
    zh := "两个操作数类型的和的最坏情况放得下 out_dtype", en := "the worst-case sum of the operand types fits out_dtype",
    pred := some pAdd, theorems := [``elt_add_correct],
    guards := [g .dse "ElementwiseAdd._derive_out_dtype (step_minimize_bit_width_datatype_only)"] },
  { id := "elt.sub_range", scope := "op:sub",
    zh := "两个操作数类型的差的最坏情况放得下 out_dtype", en := "the worst-case difference of the operand types fits out_dtype",
    pred := some pSub, theorems := [``elt_sub_correct],
    guards := [g .dse "ElementwiseSub._derive_out_dtype"] },
  { id := "elt.mul_range", scope := "op:mul",
    zh := "两个操作数类型的积的最坏情况放得下 out_dtype", en := "the worst-case product of the operand types fits out_dtype",
    pred := some pMul, theorems := [``elt_mul_correct],
    guards := [g .dse "ElementwiseMul._derive_out_dtype"] },
  -- Pool
  { id := "pool.window_real", scope := "op:maxpool",
    zh := "MaxPool 的每个输出窗口至少有一个真实像素(补齐 < 核;ceil_mode 多出来的窗口不从补齐区开始)",
    en := "every MaxPool output window holds at least one real pixel (padding < kernel; extra ceil_mode windows do not start in the padding)",
    pred := none, theorems := [``maxpool_correct],
    guards := [gNone "InferPool absorbs ceil_mode into trailing padding"],
    gap := "ONNX:ceil_mode 时从右侧补齐区开始的窗口被丢掉(onnxruntime 照此算形状);onnx 的形状推断和 InferPool 不丢" },
  { id := "pool.avg_acc", scope := "op:qavg",
    zh := "窗口和放得下累加器 ap_[u]int<AccumBits>(符号随输入)", en := "the window sum fits the accumulator ap_[u]int<AccumBits> (signedness of the input)",
    pred := some pQAcc, theorems := [``qavg_correct],
    guards := [g .dse "qonnx QuantAvgPool2d.get_accum_size (via InferPool AccumBits)"] },
  { id := "pool.avg_out", scope := "op:qavg",
    zh := "右移 Size 位以后放得下输出类型", en := "after the right shift by Size the result fits the output type",
    pred := some pQOut, theorems := [``qavg_correct],
    guards := [g .dse "qonnx QuantAvgPool2d.get_shifts (via InferPool Size)"] },
  -- GlobalAccPool
  { id := "gap.acc_range", scope := "op:gap",
    zh := "每个通道的和放得下输出类型(SumPool 在输出类型里累加)", en := "every channel's sum fits the output type (SumPool accumulates in it)",
    pred := some pGap, theorems := [``gap_correct],
    guards := [g .dse "GlobalAccPool.get_output_datatype (smallest type of npixels·min / npixels·max)"] }
]

def finnVars : List (String × String × String × String) := [
  ("mw", "op:mvau", "MVAU 的 MW", "MVAU MW"), ("mh", "op:mvau", "MVAU 的 MH", "MVAU MH"),
  ("kk", "op:vvau", "VVAU 的 k_h·k_w", "VVAU k_h·k_w"), ("ch", "op:vvau", "VVAU 的 Channels", "VVAU Channels"),
  ("simd", "op:mvau op:vvau", "SIMD", "SIMD"), ("pe", "op:mvau op:vvau", "PE", "PE"),
  ("acc_hi", "op:mvau op:vvau", "每路和的上界(calculate_matvec_accumulator_range)", "upper bound of every output's sum"),
  ("acc_lo", "op:mvau op:vvau", "每路和的下界的绝对值", "magnitude of the lower bound of every output's sum"),
  ("k_w", "op:mvau op:vvau", "TAcc 位宽", "TAcc width"), ("k_s", "op:mvau op:vvau", "TAcc 有符号", "TAcc signed"),
  ("a_w", "op:mvau op:vvau", "accDataType 位宽", "accDataType width"), ("a_s", "op:mvau op:vvau", "accDataType 有符号", "accDataType signed"),
  ("o_w", "op:mvau op:vvau op:thr op:add op:sub op:mul op:qavg op:gap", "输出类型位宽", "output type width"),
  ("o_s", "op:mvau op:vvau op:thr op:add op:sub op:mul op:qavg op:gap", "输出类型有符号", "output type signed"),
  ("act_pos", "op:mvau op:vvau op:thr", "max(ActVal, 0)", "max(ActVal, 0)"),
  ("act_neg", "op:mvau op:vvau op:thr", "max(−ActVal, 0)", "max(−ActVal, 0)"),
  ("n_steps", "op:mvau op:vvau op:thr", "阈值列数", "threshold columns"),
  ("l_hi", "op:add op:sub op:mul", "lhs 类型的最大值", "lhs type max"), ("l_lo", "op:add op:sub op:mul", "lhs 类型最小值的绝对值", "|lhs type min|"),
  ("r_hi", "op:add op:sub op:mul", "rhs 类型的最大值", "rhs type max"), ("r_lo", "op:add op:sub op:mul", "rhs 类型最小值的绝对值", "|rhs type min|"),
  ("s_hi", "op:qavg op:gap", "窗口 / 通道和的上界(k²·max、h·w·max)", "upper bound of a window / channel sum"),
  ("s_lo", "op:qavg op:gap", "窗口 / 通道和的下界的绝对值", "magnitude of its lower bound"),
  ("acc_w", "op:qavg", "AccumBits", "AccumBits"), ("i_s", "op:qavg", "输入有符号", "input signed"),
  ("shift", "op:qavg", "Size(右移位数)", "Size (right shift)")]

/-! ## 3. 连接引理 -/

set_option linter.unusedSimpArgs false

theorem pFit_sound (w s : String) (hi lo : E) (env : Env) (h : (pFit w s hi lo).eval env = true) :
    env s ≤ 1 ∧ 1 ≤ env w ∧ hi.eval env < 2 ^ (env w - env s) ∧ lo.eval env ≤ env s * 2 ^ (env w - 1) := by
  simp only [pFit, ands, P.eval, E.eval, v, n, Nat.ble_eq, Bool.and_eq_true] at h
  obtain ⟨a, b, c, d⟩ := h
  exact ⟨a, b, c, d⟩

theorem foldM_sound (env : Env) (h : pFoldM.eval env = true) :
    0 < env "simd" ∧ env "mw" % env "simd" = 0 ∧ 0 < env "pe" ∧ env "mh" % env "pe" = 0 := by
  simp only [pFoldM, ands, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq, Bool.and_eq_true] at h
  exact h
theorem foldV_sound (env : Env) (h : pFoldV.eval env = true) :
    0 < env "simd" ∧ env "kk" % env "simd" = 0 ∧ 0 < env "pe" ∧ env "ch" % env "pe" = 0 := by
  simp only [pFoldV, ands, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq, Bool.and_eq_true] at h
  exact h
theorem accM_sound (env : Env) (h : pAccM.eval env = true) :
    env "k_s" ≤ 1 ∧ 1 ≤ env "k_w" ∧ env "acc_hi" < 2 ^ (env "k_w" - env "k_s") ∧
      env "acc_lo" ≤ env "k_s" * 2 ^ (env "k_w" - 1) := pFit_sound _ _ _ _ env h
theorem accV_sound (env : Env) (h : pAccV.eval env = true) :
    env "k_s" ≤ 1 ∧ 1 ≤ env "k_w" ∧ env "acc_hi" < 2 ^ (env "k_w" - env "k_s") ∧
      env "acc_lo" ≤ env "k_s" * 2 ^ (env "k_w" - 1) := pFit_sound _ _ _ _ env h
theorem clipM_sound (env : Env) (h : pClipM.eval env = true) :
    env "a_s" ≤ 1 ∧ 1 ≤ env "a_w" ∧ env "acc_hi" < 2 ^ (env "a_w" - env "a_s") ∧
      env "acc_lo" ≤ env "a_s" * 2 ^ (env "a_w" - 1) := pFit_sound _ _ _ _ env h
theorem clipV_sound (env : Env) (h : pClipV.eval env = true) :
    env "a_s" ≤ 1 ∧ 1 ≤ env "a_w" ∧ env "acc_hi" < 2 ^ (env "a_w" - env "a_s") ∧
      env "acc_lo" ≤ env "a_s" * 2 ^ (env "a_w" - 1) := pFit_sound _ _ _ _ env h
theorem out_sound (env : Env) (h : pOut.eval env = true) :
    env "o_s" ≤ 1 ∧ 1 ≤ env "o_w" ∧ env "act_neg" ≤ env "o_s" * 2 ^ (env "o_w" - 1) + env "act_pos" ∧
      env "act_pos" + env "n_steps" < 2 ^ (env "o_w" - env "o_s") + env "act_neg" := by
  simp only [pOut, ands, P.eval, E.eval, v, n, Nat.ble_eq, Bool.and_eq_true] at h
  obtain ⟨a, b, c, d⟩ := h
  exact ⟨a, b, c, d⟩
theorem outM_sound (env : Env) (h : pOutM.eval env = true) :
    env "o_s" ≤ 1 ∧ 1 ≤ env "o_w" ∧ env "act_neg" ≤ env "o_s" * 2 ^ (env "o_w" - 1) + env "act_pos" ∧
      env "act_pos" + env "n_steps" < 2 ^ (env "o_w" - env "o_s") + env "act_neg" := out_sound env h
theorem outV_sound (env : Env) (h : pOutV.eval env = true) :
    env "o_s" ≤ 1 ∧ 1 ≤ env "o_w" ∧ env "act_neg" ≤ env "o_s" * 2 ^ (env "o_w" - 1) + env "act_pos" ∧
      env "act_pos" + env "n_steps" < 2 ^ (env "o_w" - env "o_s") + env "act_neg" := out_sound env h
theorem outT_sound (env : Env) (h : pOutT.eval env = true) :
    env "o_s" ≤ 1 ∧ 1 ≤ env "o_w" ∧ env "act_neg" ≤ env "o_s" * 2 ^ (env "o_w" - 1) + env "act_pos" ∧
      env "act_pos" + env "n_steps" < 2 ^ (env "o_w" - env "o_s") + env "act_neg" := out_sound env h
theorem bip_sound (env : Env) (h : pBip.eval env = true) :
    env "n_steps" = 1 ∧ (env "act_pos" + env "act_neg") % 2 = 0 := by
  simp only [pBip, ands, P.eval, E.eval, v, n, Nat.beq_eq, Bool.and_eq_true] at h
  exact h
theorem bipM_sound (env : Env) (h : pBipM.eval env = true) :
    env "n_steps" = 1 ∧ (env "act_pos" + env "act_neg") % 2 = 0 := bip_sound env h
theorem bipV_sound (env : Env) (h : pBipV.eval env = true) :
    env "n_steps" = 1 ∧ (env "act_pos" + env "act_neg") % 2 = 0 := bip_sound env h
theorem add_sound (env : Env) (h : pAdd.eval env = true) :
    env "o_s" ≤ 1 ∧ 1 ≤ env "o_w" ∧ env "l_hi" + env "r_hi" < 2 ^ (env "o_w" - env "o_s") ∧
      env "l_lo" + env "r_lo" ≤ env "o_s" * 2 ^ (env "o_w" - 1) := pFit_sound _ _ _ _ env h
theorem sub_sound (env : Env) (h : pSub.eval env = true) :
    env "o_s" ≤ 1 ∧ 1 ≤ env "o_w" ∧ env "l_hi" + env "r_lo" < 2 ^ (env "o_w" - env "o_s") ∧
      env "l_lo" + env "r_hi" ≤ env "o_s" * 2 ^ (env "o_w" - 1) := pFit_sound _ _ _ _ env h
theorem mul_sound (env : Env) (h : pMul.eval env = true) :
    env "o_s" ≤ 1 ∧ 1 ≤ env "o_w" ∧ env "l_hi" * env "r_hi" < 2 ^ (env "o_w" - env "o_s") ∧
      env "l_lo" * env "r_lo" < 2 ^ (env "o_w" - env "o_s") ∧
      env "l_hi" * env "r_lo" ≤ env "o_s" * 2 ^ (env "o_w" - 1) ∧
      env "l_lo" * env "r_hi" ≤ env "o_s" * 2 ^ (env "o_w" - 1) := by
  simp only [pMul, ands, P.eval, E.eval, v, n, Nat.ble_eq, Bool.and_eq_true] at h
  obtain ⟨a, b, c, d, e, f⟩ := h
  exact ⟨a, b, c, d, e, f⟩
theorem qacc_sound (env : Env) (h : pQAcc.eval env = true) :
    env "i_s" ≤ 1 ∧ 1 ≤ env "acc_w" ∧ env "s_hi" < 2 ^ (env "acc_w" - env "i_s") ∧
      env "s_lo" ≤ env "i_s" * 2 ^ (env "acc_w" - 1) := pFit_sound _ _ _ _ env h
theorem qout_sound (env : Env) (h : pQOut.eval env = true) :
    env "o_s" ≤ 1 ∧ 1 ≤ env "o_w" ∧ env "s_hi" < 2 ^ (env "o_w" - env "o_s") * 2 ^ env "shift" ∧
      env "s_lo" ≤ env "o_s" * 2 ^ (env "o_w" - 1) * 2 ^ env "shift" := by
  simp only [pQOut, ands, P.eval, E.eval, v, n, Nat.ble_eq, Bool.and_eq_true] at h
  obtain ⟨a, b, c, d⟩ := h
  exact ⟨a, b, c, d⟩
theorem gap_sound (env : Env) (h : pGap.eval env = true) :
    env "o_s" ≤ 1 ∧ 1 ≤ env "o_w" ∧ env "s_hi" < 2 ^ (env "o_w" - env "o_s") ∧
      env "s_lo" ≤ env "o_s" * 2 ^ (env "o_w" - 1) := pFit_sound _ _ _ _ env h

/-! ## 4. 分类表 -/

def tTypes (what : String) : H :=
  .trust ("模型的 " ++ what ++ " 是 FINN 流程推出来的那个(harness 读回节点属性 / 张量类型;模型 ≡ C++ 的类型参数)")

def hNoact (fold acc : Lean.Name) : List H := [
  .scope "noActivation = 1 的情形(PassThroughActivation<TO>,TAcc = TO)", tTypes "TAcc(= outputDataType)",
  .lemma fold 0, .lemma fold 1, .lemma fold 2, .lemma fold 3,
  .struct "acc_hi 是每路和的上界:qonnx calculate_matvec_accumulator_range(权重 × 输入类型端点),formal/secondgen/finn/finn_premvars.py 照它算",
  .struct "acc_lo 是每路和的下界的绝对值(同上)",
  .lemma acc 0, .lemma acc 1, .lemma acc 2, .lemma acc 3]

def hAct (fold acc clip : Lean.Name) (tail : List H) (bip : Bool) : List H := [
  .scope "有阈值的情形(ThresholdsActivation,TAcc = 阈值类型 TT)",
  .scope (if bip then "输出 BIPOLAR 的情形" else "输出不是 BIPOLAR 的情形"),
  tTypes "TAcc(= 阈值类型 tensor_dt_in2)", tTypes "accDataType", tTypes "输出类型(BIPOLAR 按 BINARY 导出)",
  .struct "ActVal = act_pos − act_neg(变量的定义)",
  .lemma fold 0, .lemma fold 1, .lemma fold 2, .lemma fold 3,
  .struct "acc_hi 是每路和的上界(calculate_matvec_accumulator_range)", .struct "acc_lo 是每路和的下界的绝对值",
  .lemma acc 0, .lemma acc 1, .lemma acc 2, .lemma acc 3,
  .lemma clip 0, .lemma clip 1, .lemma clip 2, .lemma clip 3] ++ tail

def finnHypTable : List (Lean.Name × List H) := [
  (``mvau_noact_correct, hNoact ``foldM_sound ``accM_sound),
  (``mvau_act_correct, hAct ``foldM_sound ``accM_sound ``clipM_sound [
    .entry "mvau.thr_type" "FINN 的断言(MVAU.generate_params)", .struct "n_steps 是阈值列数(每行一样长)",
    .struct "numSteps ≥ 1:阈值张量至少一列(节点的 docstring)",
    .lemma ``outM_sound 0, .lemma ``outM_sound 1, .lemma ``outM_sound 2, .lemma ``outM_sound 3] false),
  (``mvau_bip_correct, hAct ``foldM_sound ``accM_sound ``clipM_sound [
    .entry "mvau.thr_type" "FINN 的断言(MVAU.generate_params)", .struct "n_steps 是阈值列数(每行一样长)",
    .lemma ``bipM_sound 0, .lemma ``bipM_sound 1] true),
  (``vvau_noact_correct, hNoact ``foldV_sound ``accV_sound),
  (``vvau_act_correct, hAct ``foldV_sound ``accV_sound ``clipV_sound [
    .entry "vvau.thr_type" "FINN 的断言(VVAU.generate_params)", .struct "n_steps 是阈值列数(每行一样长)",
    .struct "numSteps ≥ 1:阈值张量至少一列(节点的 docstring)",
    .lemma ``outV_sound 0, .lemma ``outV_sound 1, .lemma ``outV_sound 2, .lemma ``outV_sound 3] false),
  (``vvau_bip_correct, hAct ``foldV_sound ``accV_sound ``clipV_sound [
    .entry "vvau.thr_type" "FINN 的断言(VVAU.generate_params)", .struct "n_steps 是阈值列数(每行一样长)",
    .lemma ``bipV_sound 0, .lemma ``bipV_sound 1] true),
  (``thr_correct, [
    .scope "输出不是 BIPOLAR 的情形", tTypes "输出类型", .struct "ActVal = act_pos − act_neg(变量的定义)",
    .struct "输入类型是 QONNX 整数类型(位宽 ≥ 1)", .struct "阈值类型是 QONNX 整数类型(位宽 ≥ 1)",
    .trust "输入是输入类型的值(npy2tensorstream 按类型读)",
    .entry "thr.sorted" "交给核的行排好序", .entry "thr.tt_type" "FINN 的断言(Thresholding_hls.generate_params)",
    .trust "py_prep:round_thresholds.py 的排序、删恒定列、ActVal 加恒满足的列数保持计数(没有证明;可执行模型 thrPrep 在移植验证里和 FINN 推出的 numSteps / ActVal 对照)",
    .struct "n_steps 是原始阈值的列数",
    .lemma ``outT_sound 0, .lemma ``outT_sound 1, .lemma ``outT_sound 2, .lemma ``outT_sound 3]),
  (``rq_correct, [
    tTypes "输出类型", .struct "MIN_VAL = min_int(signed, narrow, bits)(requant_hls.py defines)",
    .struct "MAX_VAL = max_int(signed, narrow, bits)(requant_hls.py defines)",
    .struct "输出类型是 QONNX 整数类型(s ≤ 1)", .struct "输出类型位宽 ≥ 1",
    .entry "rq.exact" "float(x) 精确", .entry "rq.exact" "x·s 精确", .entry "rq.exact" "x·s + b 精确",
    .entry "rq.no_tie" "不是 .5"]),
  (``elt_add_correct, [tTypes "out_dtype", .trust "lhs 是 lhs_dtype 的值", .trust "lhs 是 lhs_dtype 的值(下界)",
    .trust "rhs 是 rhs_dtype 的值", .trust "rhs 是 rhs_dtype 的值(下界)",
    .lemma ``add_sound 0, .lemma ``add_sound 1, .lemma ``add_sound 2, .lemma ``add_sound 3]),
  (``elt_sub_correct, [tTypes "out_dtype", .trust "lhs 是 lhs_dtype 的值", .trust "lhs 是 lhs_dtype 的值(下界)",
    .trust "rhs 是 rhs_dtype 的值", .trust "rhs 是 rhs_dtype 的值(下界)",
    .lemma ``sub_sound 0, .lemma ``sub_sound 1, .lemma ``sub_sound 2, .lemma ``sub_sound 3]),
  (``elt_mul_correct, [tTypes "out_dtype", .trust "lhs 是 lhs_dtype 的值", .trust "lhs 是 lhs_dtype 的值(下界)",
    .trust "rhs 是 rhs_dtype 的值", .trust "rhs 是 rhs_dtype 的值(下界)",
    .lemma ``mul_sound 0, .lemma ``mul_sound 1, .lemma ``mul_sound 2, .lemma ``mul_sound 3,
    .lemma ``mul_sound 4, .lemma ``mul_sound 5]),
  (``maxpool_correct, [
    .struct "PadValue = idt.min()(InferPool)= numeric_limits<TO>::lowest()(finn-hlslib utils.hpp 的特化),TO = idt",
    .trust "真实像素是输入类型的值", .entry "pool.window_real" "窗口里有真实像素"]),
  (``qavg_correct, [
    tTypes "累加器类型 ap_[u]int<AccumBits>(符号随输入,pool_hls.py)", tTypes "输出类型",
    .struct "s_hi 是窗口和的上界(k²·max(idt))", .struct "s_lo 是窗口和的下界的绝对值(k²·|min(idt)|)",
    .lemma ``qacc_sound 0, .lemma ``qacc_sound 1, .lemma ``qacc_sound 2, .lemma ``qacc_sound 3,
    .lemma ``qout_sound 0, .lemma ``qout_sound 1, .lemma ``qout_sound 2, .lemma ``qout_sound 3]),
  (``gap_correct, [
    tTypes "输出类型", .struct "s_hi 是通道和的上界(h·w·max(idt))", .struct "s_lo 是通道和的下界的绝对值",
    .lemma ``gap_sound 0, .lemma ``gap_sound 1, .lemma ``gap_sound 2, .lemma ``gap_sound 3])
]

def pinM : List (String × String) :=
  [("MW", "mw"), ("MH", "mh"), ("SIMD", "simd"), ("PE", "pe"), ("accHi", "acc_hi"), ("accLo", "acc_lo"),
   ("kw", "k_w"), ("ks", "k_s")]
def pinV : List (String × String) :=
  [("MW", "kk"), ("MH", "ch"), ("SIMD", "simd"), ("PE", "pe"), ("accHi", "acc_hi"), ("accLo", "acc_lo"),
   ("kw", "k_w"), ("ks", "k_s")]
def pinAct : List (String × String) := [("aw", "a_w"), ("as", "a_s"), ("actPos", "act_pos"), ("actNeg", "act_neg"), ("ns", "n_steps")]
def pinO : List (String × String) := [("ow", "o_w"), ("os", "o_s")]
def pinElt : List (String × String) := [("lHi", "l_hi"), ("lLo", "l_lo"), ("rHi", "r_hi"), ("rLo", "r_lo"), ("ow", "o_w"), ("os", "o_s")]

def finnPinTable : List (Lean.Name × List (String × String)) := [
  (``mvau_noact_correct, pinM), (``mvau_act_correct, pinM ++ pinAct ++ pinO), (``mvau_bip_correct, pinM ++ pinAct),
  (``vvau_noact_correct, pinV), (``vvau_act_correct, pinV ++ pinAct ++ pinO), (``vvau_bip_correct, pinV ++ pinAct),
  (``thr_correct, pinO ++ [("actPos", "act_pos"), ("actNeg", "act_neg"), ("ns", "n_steps")]),
  (``elt_add_correct, pinElt), (``elt_sub_correct, pinElt), (``elt_mul_correct, pinElt),
  (``qavg_correct, [("sHi", "s_hi"), ("sLo", "s_lo"), ("aw", "acc_w"), ("as", "i_s"), ("shift", "shift")] ++ pinO),
  (``gap_correct, [("sHi", "s_hi"), ("sLo", "s_lo")] ++ pinO)
]

def finnLemmaTable : List (Lean.Name × List H) := [
  (``foldM_sound, [.pred "mvau.fold"]), (``accM_sound, [.pred "mvau.acc_range"]), (``clipM_sound, [.pred "mvau.thr_clip"]),
  (``outM_sound, [.pred "mvau.out_range"]), (``bipM_sound, [.pred "mvau.bip_out"]),
  (``foldV_sound, [.pred "vvau.fold"]), (``accV_sound, [.pred "vvau.acc_range"]), (``clipV_sound, [.pred "vvau.thr_clip"]),
  (``outV_sound, [.pred "vvau.out_range"]), (``bipV_sound, [.pred "vvau.bip_out"]),
  (``outT_sound, [.pred "thr.out_range"]),
  (``add_sound, [.pred "elt.add_range"]), (``sub_sound, [.pred "elt.sub_range"]), (``mul_sound, [.pred "elt.mul_range"]),
  (``qacc_sound, [.pred "pool.avg_acc"]), (``qout_sound, [.pred "pool.avg_out"]), (``gap_sound, [.pred "gap.acc_range"])
]

def finnTrust : List (String × String × String) := [
  ("ap_int", "Lean 的 Ty.wrap ≡ ap_[u]int<w> 的赋值语义;round32 / lrintQ ≡ IEEE float32 / lrintf:没有证明,用 C-sim 对照",
   "Lean's Ty.wrap ≡ ap_[u]int<w> assignment; round32 / lrintQ ≡ IEEE float32 / lrintf: not proved, checked against C-sim"),
  ("kernel_model", "Lean 的核模型 ≡ finn-hlslib 的 C++(mvau / vvau / thresholding / requant / pool.hpp 和 elementwise_binary_hls.py 生成的代码):手抄,没有从 C++ 抽取;通道折叠的轮转(Thresholding / Requant / Pool / GlobalAccPool 的 nf / cnl / fold)和广播的下标映射没有建模",
   "Lean kernel models ≡ the finn-hlslib C++: transcribed by hand; the channel-fold rotation of Thresholding / Requant / Pool / GlobalAccPool and the broadcast index mapping are not modelled"),
  ("py_prep", "round_thresholds.py 对 Thresholding 的排序 / 删恒定列(thrPrep)是转写,保持计数没有证明",
   "round_thresholds.py's sort / drop of constant columns for Thresholding (thrPrep) is transcribed; count preservation is not proved"),
  ("py_params", "formal/secondgen/finn/finn_premvars.py 从 case 和 FINN 推出的属性算配置变量:测试过,不是证明",
   "formal/secondgen/finn/finn_premvars.py computes the configuration variables from a case and FINN's derived attributes: tested, not proved"),
  ("op_types", "MVAU / VVAU 的定理里核和规格用同一个乘积 pr:默认 FINN 交给核的输入 / 权重类型就是声明的类型(BIPOLAR 仍是 BIPOLAR,xnor-popcount)。移植验证发现 VVAU 的 MinimizeWeightBitWidth 把 BIPOLAR 权重改成 INT2 / BINARY,违反这一条(预注册 §7.4,移植时发现)",
   "MVAU / VVAU theorems use one product pr for the kernel and the spec: they assume the input / weight datatypes FINN hands the kernel are the declared ones (BIPOLAR stays BIPOLAR, xnor-popcount). Porting validation found VVAU's MinimizeWeightBitWidth turning BIPOLAR weights into INT2 / BINARY, which breaks this (prereg 7.4, found during porting)"),
  ("hls_stub", "C-sim 用开源的 ap_types(hls4ml d1183177)+ 一个桩(half、hls::lrintf = std::lrintf),不是 Vitis 的头文件",
   "C-sim uses the open ap_types (hls4ml d1183177) plus a stub (half, hls::lrintf = std::lrintf), not the Vitis headers"),
  ("hls_tool", "HLS 综合保持 C++ 语义(厂商工具,不在证明里)", "HLS synthesis preserves the C++ semantics (vendor tool, outside the proofs)")
]

def finnSpec : CoverSpec where
  entryDecls := [``finnEntries]
  entries := finnEntries
  hypTable := finnHypTable
  pinTable := finnPinTable
  lemmaTable := finnLemmaTable
  dseHypTable := []
  bridgeTable := []
  trustBoundary := finnTrust
  generator := "formal/AivadoFormal/SecondGen/FinnPremises.lean (lake exe finnprem --cover); do not edit"

/-! ## 5. 假设完备性(同一个检查器) -/

open Lean Meta Elab Command in
elab "#check_finn_cover" : command => do
  let (errs, json) ← liftTermElabM (coverCheckWith finnSpec)
  unless errs.isEmpty do
    throwError m!"FINN 登记表的假设完备性检查没过({errs.size} 处):\n" ++ "\n".intercalate errs.toList
  elabCommand (← `(def $(mkIdent `finnCoverJson) : String := $(Syntax.mkStrLit json)))

#check_finn_cover

/-! ## 6. 语义(同一个生成器) -/

def FRegistryOK (S : List String) (env : Env) : Prop :=
  ∀ e ∈ finnEntries, e.scope ∈ S → ∀ p, e.pred = some p → P.eval env p = true

theorem fRegGet {S : List String} {env : Env} (h : FRegistryOK S env) (i : Nat) (hi : i < finnEntries.length)
    (hs : finnEntries[i].scope ∈ S) (p : P) (hp : finnEntries[i].pred = some p) : P.eval env p = true :=
  h _ (List.getElem_mem hi) hs p hp

def finnGen : GenSpec where
  cover := finnSpec
  okConst := ``FRegistryOK
  getConst := ``fRegGet
  entriesConst := ``finnEntries
  admName := fun t => `Aivado.SecondGen.Finn.Admissible ++ t.replacePrefix `Aivado.SecondGen.Finn .anonymous
  dseName := fun id t l =>
    (`Aivado.SecondGen.Finn.DseAdmissible).str (id.replace "." "_") |>.str (t.getString! ++ "_" ++ l.getString!)
  soundName := `Aivado.SecondGen.Finn.registry_sound
  generator := "formal/AivadoFormal/SecondGen/FinnPremises.lean (lake exe finnprem --sound); every statement below is a kernel-checked theorem; do not edit"

open Lean Meta Elab Command in
elab "#gen_finn_admissible" : command => do
  let json ← liftTermElabM (genAllWith finnGen)
  elabCommand (← `(def $(mkIdent `finnSoundJson) : String := $(Syntax.mkStrLit json)))

#gen_finn_admissible

/-! ## 7. 输出(登记表 JSON) -/

def finnValidate : List String :=
  let ids := finnEntries.map (·.id)
  let dup := ids.filter fun i => (ids.filter (· == i)).length > 1
  (dup.eraseDups.map fun i => "duplicate id " ++ i) ++
  (finnEntries.filter (·.theorems.isEmpty)).map (fun e => "no theorem: " ++ e.id) ++
  (finnEntries.filter (·.guards.isEmpty)).map (fun e => "no guard: " ++ e.id)

def finnRegistryJson : String :=
  "{\n" ++
  "  \"generator\": \"formal/AivadoFormal/SecondGen/FinnPremises.lean (lake exe finnprem); do not edit\",\n" ++
  "  \"version\": 1,\n" ++
  "  \"target\": \"FINN 893210c3 + finn-hlslib be12614d + QONNX 4c1f9b44 (HLS backend, cppsim)\",\n" ++
  "  \"vars\": [\n" ++ ",\n".intercalate (finnVars.map fun (nm, sc, zh, en) =>
      "    " ++ jobj [("name", jstr nm), ("scope", jstr sc), ("zh", jstr zh), ("en", jstr en)]) ++ "\n  ],\n" ++
  "  \"premises\": [\n" ++ ",\n".intercalate (finnEntries.map Entry.json) ++ "\n  ]\n}"

end Finn
end SecondGen
end Aivado
