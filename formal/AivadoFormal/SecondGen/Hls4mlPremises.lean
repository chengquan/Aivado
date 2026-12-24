import Lean
import AivadoFormal.PremiseSound
import AivadoFormal.SecondGen.Hls4mlDense

/-
  hls4ml Dense 的前提登记表(改进清单第 57 条,2026-12-10):和 Aivado 的登记表同一种格式(`Premise.Entry`、
  同一个表达式语言 `E` / `P`,只多用了 `sub` / `pow2` 两个算子),同一个检查器(`coverCheckWith`,PremiseCover.lean)、
  同一个生成器(`genAllWith`,PremiseSound.lean)。这个文件只给数据:谓词、登记项、连接引理、分类表;
  `#check_hls4ml_cover` / `#gen_hls4ml_admissible` 在 `lake build` 时跑,不过就编不过。

  配置变量(环境 `Env` 的名字;`formal/secondgen/hls4ml_dense.py` 从 hls4ml 的层属性和精度类型取值):
    n_in, n_out, rf                       Dense 的输入 / 输出宽、ReuseFactor(hls4ml 改过以后的)
    x_w, x_f, x_s                         输入 data_T 的总位宽、小数位(= 宽 − 整数位)、有符号(1 / 0)
    w_w, w_f, w_s / b_w, b_f, b_s         权重 weight_t、偏置 bias_t,同上
    a_w, a_f, a_s                         累加器 accum_t,同上
  作用域:`layer:dense_resource`(Strategy = Resource 的 Dense 层)、`layer:dense`(每个 Dense 层)。
-/

namespace Aivado
namespace SecondGen
namespace Hls4ml

open Aivado.Premise

/-! ## 1. 谓词 -/

/-- RF ≥ 1;RF ≤ n_in 时 RF 整除 n_in(rf_leq_nin 核);RF > n_in 时 n_in 整除 RF、RF ≤ n_in·n_out(rf_gt_nin_rem0 核)。 -/
def pRfFold : P :=
  ands [.lt (n 0) (v "rf"),
        .imp (.le (v "rf") (v "n_in")) (.eq (.mod (v "n_in") (v "rf")) (n 0)),
        .imp (.lt (v "n_in") (v "rf"))
          (.and (.eq (.mod (v "rf") (v "n_in")) (n 0)) (.le (v "rf") (.mul (v "n_in") (v "n_out"))))]

/-- 小数位对齐:累加器的小数位不少于乘积(x_f + w_f)和偏置的(否则 static_cast 截掉低位,累加不是准确的)。 -/
def pAccFrac : P := .and (.le (.add (v "x_f") (v "w_f")) (v "a_f")) (.le (v "b_f") (v "a_f"))

/-- 累加器放得下最坏情况的和(四条 = 正向 / 负向各两个候选的最大值;A = 2^(x_w − x_s) 等,`acc_exact` 的注释)。 -/
def pAccRange : P :=
  let A := E.pow2 (.sub (v "x_w") (v "x_s"))
  let B := E.pow2 (.sub (v "w_w") (v "w_s"))
  let C := E.pow2 (.sub (v "b_w") (v "b_s"))
  let s1 := E.pow2 (.sub (v "a_f") (.add (v "x_f") (v "w_f")))
  let s2 := E.pow2 (.sub (v "a_f") (v "b_f"))
  let Pa := E.pow2 (.sub (v "a_w") (v "a_s"))
  let Na := E.mul (v "a_s") (.pow2 (.sub (v "a_w") (n 1)))
  ands [.le (v "x_s") (n 1), .le (v "w_s") (n 1), .le (v "b_s") (n 1), .le (v "a_s") (n 1), .le (v "a_s") (v "a_w"),
        .lt (.add (.mul (.mul (v "n_in") (.mul (.sub A (n 1)) (.sub B (n 1)))) s1) (.mul (.sub C (n 1)) s2)) Pa,
        .lt (.add (.mul (.mul (v "n_in") (.mul (.mul (v "x_s") (v "w_s")) (.mul A B))) s1) (.mul (.sub C (n 1)) s2)) Pa,
        .le (.add (.mul (.mul (v "n_in") (.mul (v "x_s") (.mul A (.sub B (n 1))))) s1) (.mul (.mul (v "b_s") C) s2)) Na,
        .le (.add (.mul (.mul (v "n_in") (.mul (v "w_s") (.mul B (.sub A (n 1))))) s1) (.mul (.mul (v "b_s") C) s2)) Na]

/-! ## 2. 登记项 -/

def hlsEntries : List Entry := [
  { id := "dense.rf_fold", scope := "layer:dense_resource",
    zh := "Resource 策略的 Dense:RF ≥ 1;RF ≤ n_in 时 RF 整除 n_in;RF > n_in 时 n_in 整除 RF 且 RF ≤ n_in·n_out(两个核各自的折叠才对)",
    en := "a Resource-strategy Dense layer: RF ≥ 1; RF divides n_in when RF ≤ n_in; n_in divides RF and RF ≤ n_in·n_out when RF > n_in (each kernel folds correctly)",
    pred := some pRfFold,
    theorems := [``leq_correct, ``rem0_correct],
    breaks := [``leq_bad_5_2_3],
    dseProof := [``hls_valid_rf_fold],
    guards := [g .static "hls4ml: backends/fpga/fpga_backend.py _validate_reuse_factor / set_closest_reuse_factor (invalid RF -> closest valid RF + WARNING)",
               g .elab "hls4ml: templates/vivado/nnet_utils/nnet_dense_resource.h assert (C-sim only; weaker than this premise)"],
    gap := "C 的 assert 比前提松(放行 n_in = 5、n_out = 2、RF = 3,结果错,leq_bad_5_2_3);Python 的检查比前提严" ++
           "(RF > n_in 时还要求 RF 整除 n_in·n_out,源码注释说是为了 QoR,拒掉的配置算得对,rem0_2_3_4_exact)" },
  { id := "dense.acc_frac", scope := "layer:dense",
    zh := "累加器的小数位不少于乘积(x_f + w_f)和偏置(b_f)的:static_cast 到 accum_t 不截位",
    en := "the accumulator has at least as many fractional bits as the product (x_f + w_f) and the bias (b_f): the static_cast to accum_t truncates nothing",
    pred := some pAccFrac,
    theorems := [``acc_exact],
    guards := [g .dse "hls4ml: model/optimizer/passes/infer_precision.py _infer_common_precision (only when accum is 'auto')"],
    gap := "accum 精度显式给出、或 granularity = 'model'(config_from_*_model 的缺省)时 hls4ml 不查;截位可以是用户要的量化," ++
           "这一项说的只是「累加是准确的」" },
  { id := "dense.acc_range", scope := "layer:dense",
    zh := "累加器放得下最坏情况的 b + Σ x·w(各类型取值范围的端点):AP_WRAP 不回绕",
    en := "the accumulator holds the worst-case b + Σ x·w over the value ranges of the types: AP_WRAP never wraps",
    pred := some pAccRange,
    theorems := [``acc_exact],
    breaks := [``acc_default_overflow],
    guards := [g .dse "hls4ml: model/optimizer/passes/infer_precision.py _infer_common_precision (only when accum is 'auto')"],
    gap := "hls4ml 对显式给的、缺省的(granularity = 'model' 时 accum = ap_fixed<16,6>)、被 Model.Precision.maximum 截过的 accum " ++
           "都不查,回绕是静默的(C-sim 输出 0 而不是 64,acc_default_overflow)" }
]

/-- 变量表:名字、作用域、中文、英文。 -/
def hlsVars : List (String × String × String × String) := [
  ("n_in", "layer:dense layer:dense_resource", "Dense 的输入宽", "Dense input width"),
  ("n_out", "layer:dense_resource", "Dense 的输出宽", "Dense output width"),
  ("rf", "layer:dense_resource", "ReuseFactor(hls4ml 改过以后的)", "ReuseFactor (after hls4ml's correction)"),
  ("x_w", "layer:dense", "输入 data_T 的总位宽", "input data_T total width"),
  ("x_f", "layer:dense", "输入的小数位(宽 − 整数位)", "input fractional bits (width − integer bits)"),
  ("x_s", "layer:dense", "输入有符号(1 / 0)", "input signed (1 / 0)"),
  ("w_w", "layer:dense", "weight_t 的总位宽", "weight_t total width"),
  ("w_f", "layer:dense", "weight_t 的小数位", "weight_t fractional bits"),
  ("w_s", "layer:dense", "weight_t 有符号", "weight_t signed"),
  ("b_w", "layer:dense", "bias_t 的总位宽", "bias_t total width"),
  ("b_f", "layer:dense", "bias_t 的小数位", "bias_t fractional bits"),
  ("b_s", "layer:dense", "bias_t 有符号", "bias_t signed"),
  ("a_w", "layer:dense", "accum_t 的总位宽", "accum_t total width"),
  ("a_f", "layer:dense", "accum_t 的小数位", "accum_t fractional bits"),
  ("a_s", "layer:dense", "accum_t 有符号", "accum_t signed")]

/-! ## 3. 连接引理(谓词为真 ⇒ 定理的那条假设,写成和定理假设逐字相同的形状) -/

set_option linter.unusedSimpArgs false

/-- dense.rf_fold + RF ≤ n_in ⇒ `leq_correct` 的 0 < RF、RF 整除 n_in。 -/
theorem rfLeq_sound (env : Env) (h : pRfFold.eval env = true) (hle : env "rf" ≤ env "n_in") :
    0 < env "rf" ∧ env "n_in" % env "rf" = 0 := by
  simp [pRfFold, ands, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq, Bool.eq_false_iff, ne_eq] at h
  obtain ⟨h0, h1, _⟩ := h
  refine ⟨by omega, ?_⟩
  rcases h1 with h1 | h1
  · omega
  · exact h1

/-- dense.rf_fold + RF > n_in ⇒ `rem0_correct` 的 0 < n_in、n_in 整除 RF、RF ≤ n_in·n_out。 -/
theorem rfGt_sound (env : Env) (h : pRfFold.eval env = true) (hgt : env "n_in" < env "rf") :
    0 < env "n_in" ∧ env "rf" % env "n_in" = 0 ∧ env "rf" ≤ env "n_in" * env "n_out" := by
  simp [pRfFold, ands, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq, Bool.eq_false_iff, ne_eq] at h
  obtain ⟨h0, _, h2⟩ := h
  rcases h2 with h2 | ⟨hm, hl⟩
  · omega
  · refine ⟨?_, hm, hl⟩
    rcases Nat.eq_zero_or_pos (env "n_in") with hz | hz
    · rw [hz, Nat.mod_zero] at hm; omega
    · exact hz

theorem accFrac_sound (env : Env) (h : pAccFrac.eval env = true) :
    env "x_f" + env "w_f" ≤ env "a_f" ∧ env "b_f" ≤ env "a_f" := by
  simp [pAccFrac, P.eval, E.eval, v, Nat.ble_eq] at h
  exact h

theorem accRange_sound (env : Env) (h : pAccRange.eval env = true) :
    env "x_s" ≤ 1 ∧ env "w_s" ≤ 1 ∧ env "b_s" ≤ 1 ∧ env "a_s" ≤ 1 ∧ env "a_s" ≤ env "a_w" ∧
    env "n_in" * ((2 ^ (env "x_w" - env "x_s") - 1) * (2 ^ (env "w_w" - env "w_s") - 1)) * 2 ^ (env "a_f" - (env "x_f" + env "w_f"))
      + (2 ^ (env "b_w" - env "b_s") - 1) * 2 ^ (env "a_f" - env "b_f") < 2 ^ (env "a_w" - env "a_s") ∧
    env "n_in" * (env "x_s" * env "w_s" * (2 ^ (env "x_w" - env "x_s") * 2 ^ (env "w_w" - env "w_s")))
      * 2 ^ (env "a_f" - (env "x_f" + env "w_f"))
      + (2 ^ (env "b_w" - env "b_s") - 1) * 2 ^ (env "a_f" - env "b_f") < 2 ^ (env "a_w" - env "a_s") ∧
    env "n_in" * (env "x_s" * (2 ^ (env "x_w" - env "x_s") * (2 ^ (env "w_w" - env "w_s") - 1)))
      * 2 ^ (env "a_f" - (env "x_f" + env "w_f"))
      + env "b_s" * 2 ^ (env "b_w" - env "b_s") * 2 ^ (env "a_f" - env "b_f") ≤ env "a_s" * 2 ^ (env "a_w" - 1) ∧
    env "n_in" * (env "w_s" * (2 ^ (env "w_w" - env "w_s") * (2 ^ (env "x_w" - env "x_s") - 1)))
      * 2 ^ (env "a_f" - (env "x_f" + env "w_f"))
      + env "b_s" * 2 ^ (env "b_w" - env "b_s") * 2 ^ (env "a_f" - env "b_f") ≤ env "a_s" * 2 ^ (env "a_w" - 1) := by
  simp only [pAccRange, ands, P.eval, E.eval, v, n, Nat.ble_eq, Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9⟩ := h
  exact ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9⟩

/-- 桥引理(hls4ml 的选择 ⇒ 谓词):`hls_valid_rf_fold` 的结论就是 dense.rf_fold 的谓词。 -/
theorem rfFold_of_hls (env : Env) (nin nout rf : Nat) (h1 : env "n_in" = nin) (h2 : env "n_out" = nout)
    (h3 : env "rf" = rf) (c0 : 0 < rf) (c1 : rf ≤ nin → nin % rf = 0)
    (c2 : nin < rf → rf % nin = 0 ∧ rf ≤ nin * nout) : pRfFold.eval env = true := by
  simp [pRfFold, ands, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq, Bool.eq_false_iff, ne_eq]
  rw [h1, h2, h3]
  refine ⟨c0, ?_, ?_⟩
  · by_cases hle : rf ≤ nin
    · exact Or.inr (c1 hle)
    · exact Or.inl (by omega)
  · by_cases hgt : nin < rf
    · exact Or.inr (c2 hgt)
    · exact Or.inl (by omega)

/-! ## 4. 分类表 -/

def wType (s : String) : String :=
  s ++ " 的码是这个 C++ 类型(ap_fixed / ap_ufixed)的值:类型本身保证范围(模型 ≡ ap_fixed 语义的边界,C-sim 对照)"

def hlsHypTable : List (Lean.Name × List H) := [
  (``leq_correct, [
    .lemma ``rfLeq_sound 0,
    .scope "RF ≤ n_in 时 hls4ml 才用这个核(backends/vivado/passes/core_templates.py:reuse_factor <= n_in → DenseResource_rf_leq_nin)",
    .lemma ``rfLeq_sound 1,
    .quant "j < n_out:第 j 个输出"]),
  (``rem0_correct, [
    .lemma ``rfGt_sound 0,
    .scope "RF > n_in 时 hls4ml 才用这个核(core_templates.py:否则 DenseResource_rf_gt_nin_rem0)",
    .lemma ``rfGt_sound 1, .lemma ``rfGt_sound 2,
    .quant "j < n_out:第 j 个输出"]),
  (``acc_exact, [
    .lemma ``accRange_sound 0, .lemma ``accRange_sound 1, .lemma ``accRange_sound 3, .lemma ``accRange_sound 4,
    .trust (wType "输入"), .trust (wType "权重"), .trust (wType "偏置"),
    .lemma ``accFrac_sound 0, .lemma ``accFrac_sound 1,
    .lemma ``accRange_sound 5, .lemma ``accRange_sound 6, .lemma ``accRange_sound 7, .lemma ``accRange_sound 8])
]

def hlsPinTable : List (Lean.Name × List (String × String)) := [
  (``leq_correct, [("nin", "n_in"), ("rf", "rf")]),
  (``rem0_correct, [("nin", "n_in"), ("nout", "n_out"), ("rf", "rf")]),
  (``acc_exact, [("n", "n_in"), ("xw", "x_w"), ("xf", "x_f"), ("xs", "x_s"), ("ww", "w_w"), ("wf", "w_f"), ("ws", "w_s"),
                 ("bw", "b_w"), ("bf", "b_f"), ("bs", "b_s"), ("aw", "a_w"), ("af", "a_f"), ("as", "a_s")])
]

def hlsLemmaTable : List (Lean.Name × List H) := [
  (``rfLeq_sound, [.pred "dense.rf_fold", .scope "情形:RF ≤ n_in(rf_leq_nin 核)"]),
  (``rfGt_sound, [.pred "dense.rf_fold", .scope "情形:RF > n_in(rf_gt_nin_rem0 核)"]),
  (``accFrac_sound, [.pred "dense.acc_frac"]),
  (``accRange_sound, [.pred "dense.acc_range"])
]

def hlsDseHypTable : List (Lean.Name × List H) := [
  (``hls_valid_rf_fold, [
    .scope "n_in > 0:Dense 层的输入宽(从模型的层来)",
    .scope "n_out > 0:Dense 层的输出宽",
    .scope "rf 是 hls4ml 选的 RF:set_closest_reuse_factor 只从 get_valid_reuse_factors(= _validate_reuse_factor 为真)里挑"])
]

def hlsBridgeTable : List (Lean.Name × Lean.Name × List H) := [
  (``rfFold_of_hls, ``hls_valid_rf_fold, [
    .bind "n_in = 层的 n_in", .bind "n_out = 层的 n_out", .bind "rf = 层的 reuse_factor(hls4ml 改过以后的)",
    .thm ``hls_valid_rf_fold 0 "RF ≥ 1", .thm ``hls_valid_rf_fold 1 "RF ≤ n_in → RF 整除 n_in",
    .thm ``hls_valid_rf_fold 2 "RF > n_in → n_in 整除 RF ∧ RF ≤ n_in·n_out"])
]

def hlsTrust : List (String × String × String) := [
  ("ap_fixed", "Lean 的 castFrac / wrapA ≡ ap_fixed<W,I,AP_TRN,AP_WRAP> 的语义:没有证明,用 C-sim 对照(反例的输出和 C-sim 逐值相同)",
   "Lean's castFrac / wrapA ≡ ap_fixed<W,I,AP_TRN,AP_WRAP> semantics: not proved, checked against C-sim (the counterexample outputs match C-sim value for value)"),
  ("kernel_model", "Lean 的核模型 ≡ nnet_dense_resource.h 的 C++:手抄(逐条照抄计数器更新),没有从 C++ 抽取",
   "Lean kernel models ≡ the C++ in nnet_dense_resource.h: transcribed by hand (counter updates copied statement by statement), not extracted"),
  ("py_params", "Python 侧从 hls4ml 的层取参数(formal/secondgen/hls4ml_dense.py)是测试过的,不是证明",
   "Python parameter extraction from hls4ml layers (formal/secondgen/hls4ml_dense.py) is tested, not proved"),
  ("hls_tool", "HLS 综合保持 C++ 语义(厂商工具,不在证明里)",
   "HLS synthesis preserves the C++ semantics (a vendor tool, outside the proofs)")
]

def hlsSpec : CoverSpec where
  entryDecls := [``hlsEntries]
  entries := hlsEntries
  hypTable := hlsHypTable
  pinTable := hlsPinTable
  lemmaTable := hlsLemmaTable
  dseHypTable := hlsDseHypTable
  bridgeTable := hlsBridgeTable
  trustBoundary := hlsTrust
  generator := "formal/AivadoFormal/SecondGen/Hls4mlPremises.lean (lake exe hls4mlprem --cover); do not edit"

/-! ## 5. 假设完备性(同一个检查器) -/

open Lean Meta Elab Command in
elab "#check_hls4ml_cover" : command => do
  let (errs, json) ← liftTermElabM (coverCheckWith hlsSpec)
  unless errs.isEmpty do
    throwError m!"hls4ml 登记表的假设完备性检查没过({errs.size} 处):\n" ++ "\n".intercalate errs.toList
  elabCommand (← `(def $(mkIdent `hlsCoverJson) : String := $(Syntax.mkStrLit json)))

#check_hls4ml_cover

/-! ## 6. 语义(同一个生成器):`Admissible.*`、`DseAdmissible.*`、`registry_sound` -/

/-- 作用域 S 上的 hls4ml 登记表在 env 上成立(和 `Premise.RegistryOK` 同一个定义,换了登记项表)。 -/
def HRegistryOK (S : List String) (env : Env) : Prop :=
  ∀ e ∈ hlsEntries, e.scope ∈ S → ∀ p, e.pred = some p → P.eval env p = true

theorem hRegGet {S : List String} {env : Env} (h : HRegistryOK S env) (i : Nat) (hi : i < hlsEntries.length)
    (hs : hlsEntries[i].scope ∈ S) (p : P) (hp : hlsEntries[i].pred = some p) : P.eval env p = true :=
  h _ (List.getElem_mem hi) hs p hp

def hlsGen : GenSpec where
  cover := hlsSpec
  okConst := ``HRegistryOK
  getConst := ``hRegGet
  entriesConst := ``hlsEntries
  admName := fun t => `Aivado.SecondGen.Hls4ml.Admissible ++ t.replacePrefix `Aivado.SecondGen.Hls4ml .anonymous
  dseName := fun id t l =>
    (`Aivado.SecondGen.Hls4ml.DseAdmissible).str (id.replace "." "_") |>.str (t.getString! ++ "_" ++ l.getString!)
  soundName := `Aivado.SecondGen.Hls4ml.registry_sound
  generator := "formal/AivadoFormal/SecondGen/Hls4mlPremises.lean (lake exe hls4mlprem --sound); every statement below is a kernel-checked theorem; do not edit"

open Lean Meta Elab Command in
elab "#gen_hls4ml_admissible" : command => do
  let json ← liftTermElabM (genAllWith hlsGen)
  elabCommand (← `(def $(mkIdent `hlsSoundJson) : String := $(Syntax.mkStrLit json)))

#gen_hls4ml_admissible

/-! ## 7. 输出(登记表 JSON;`lake exe hls4mlprem` 印它) -/

def hlsValidate : List String :=
  let ids := hlsEntries.map (·.id)
  let dup := ids.filter fun i => (ids.filter (· == i)).length > 1
  (dup.eraseDups.map fun i => "duplicate id " ++ i) ++
  (hlsEntries.filter (·.theorems.isEmpty)).map (fun e => "no theorem: " ++ e.id) ++
  (hlsEntries.filter (·.guards.isEmpty)).map (fun e => "no guard: " ++ e.id)

def hlsRegistryJson : String :=
  "{\n" ++
  "  \"generator\": \"formal/AivadoFormal/SecondGen/Hls4mlPremises.lean (lake exe hls4mlprem); do not edit\",\n" ++
  "  \"version\": 1,\n" ++
  "  \"target\": \"hls4ml 1.3.1 Dense (Vivado/Vitis backend, io_parallel)\",\n" ++
  "  \"vars\": [\n" ++ ",\n".intercalate (hlsVars.map fun (nm, sc, zh, en) =>
      "    " ++ jobj [("name", jstr nm), ("scope", jstr sc), ("zh", jstr zh), ("en", jstr en)]) ++ "\n  ],\n" ++
  "  \"premises\": [\n" ++ ",\n".intercalate (hlsEntries.map Entry.json) ++ "\n  ]\n}"

end Hls4ml
end SecondGen
end Aivado
