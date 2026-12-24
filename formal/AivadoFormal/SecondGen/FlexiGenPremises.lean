import Lean
import AivadoFormal.PremiseSound
import AivadoFormal.SecondGen.FlexiGenJob

/-
  FlexiGen(snax_cluster b999090b)VersaCore 空间阵列的前提登记表(改进清单第 57 条,2026-12-10)。
  和 Aivado / hls4ml 的登记表同一种格式、同一个检查器(`coverCheckWith`)、同一个生成器(`genAllWith`);
  这个文件只给数据。`#check_flexigen_cover` / `#gen_flexigen_admissible` 在 `lake build` 时跑,不过就编不过。

  配置变量(一个空间形状 + 它所在数据类型组的位宽;formal/secondgen/flexigen_versacore.py 从 hjson 的
  snax_versacore_* 取值):
    mu, ku, nu      snax_versacore_spatial_unrolling 里的一个 [Mu, Ku, Nu]
    ku_lg           ⌊log2 Ku⌋(取值时算;谓词要求 2^ku_lg = Ku,即 Ku 是 2 的幂)
    p               这个数据类型组的乘法器数 snax_versacore_mac_num
    c_w, d_w        snax_versacore_input_c_element_width / output_d_element_width
    s_cd, d_arr     snax_versacore_serial_c_d_width / snax_versacore_array_output_d_width(第 73 条加的)
  作用域:`versacore:shape`(每个数据类型组的每个空间形状;生成期,有谓词)。
  第 73 条(外部审稿 v1222 M4)加了作用域 `versacore:job`:一个作业的 CSR(take_in_new_c、temporal_accumulation_times、
  output_times、subtraction_constant_i),软件每个作业写一次,生成时不知道,所以**没有静态谓词**;`job_correct` 里对应的假设归成
  `entry` 类,留在 `Admissible.job_correct` 的剩余假设里,合同把它们列成驱动的运行期义务(formal/secondgen/flexigen_contract.py)。
-/

namespace Aivado
namespace SecondGen
namespace FlexiGen

open Aivado.Premise

/-! ## 1. 谓词 -/

/-- Ku 是 2 的幂(加法树正好跑 log2 Ku 层),Mu·Ku·Nu 个乘法器都存在。 -/
def pShape : P :=
  .and (.eq (.pow2 (v "ku_lg")) (v "ku")) (.le (.mul (.mul (v "mu") (v "ku")) (v "nu")) (v "p"))

/-- 累加器 / 加法树(D)不比乘积和 C 的位宽(C)宽:Cw 位的乘积和 C 按 UInt 接到 Dw 位上,Dw > Cw 时是零扩展。 -/
def pAccWidth : P := .le (v "d_w") (v "c_w")

/-- D 的串行化:串行口 S > 0,一块 Mu·Nu·Dw 位放得进阵列 D 口,超过一拍时 S 整除它。 -/
def pDSerial : P :=
  ands [.lt (n 0) (v "s_cd"), .le (.mul (.mul (v "mu") (v "nu")) (v "d_w")) (v "d_arr"),
        .imp (.lt (v "s_cd") (.mul (.mul (v "mu") (v "nu")) (v "d_w")))
             (.eq (.mod (.mul (.mul (v "mu") (v "nu")) (v "d_w")) (v "s_cd")) (n 0))]

/-! ## 2. 登记项 -/

def fgEntries : List Entry := [
  { id := "versacore.shape", scope := "versacore:shape",
    zh := "空间形状 [Mu, Ku, Nu]:Ku 是 2 的幂,Mu·Ku·Nu 不超过这个数据类型组的乘法器数",
    en := "spatial shape [Mu, Ku, Nu]: Ku is a power of two and Mu·Ku·Nu does not exceed the multiplier count of its data-type group",
    pred := some pShape,
    theorems := [``array_correct],
    breaks := [``bad_ku3],
    guards := [g .elab "FlexiGen: versacore/VersaCore.scala require(isPow2(dim(1))) and require(dim(0) * dim(1) * dim(2) <= multiplierNum)"],
    gap := "FlexiGen 的 require 和这一项相同(展开期就拒绝);另外还要求乘法器数是 2 的幂(AdderTree.scala)、总线位宽够,那两条是展开 / 连线条件,不在模型里" },
  { id := "versacore.acc_width", scope := "versacore:shape",
    zh := "D(加法树 / 累加器)的元素位宽不超过 C(乘积 / C 输入)的:Dw ≤ Cw",
    en := "the D element width (adder tree / accumulator) does not exceed the C element width (products / C input): Dw ≤ Cw",
    pred := some pAccWidth,
    theorems := [``array_correct],
    breaks := [``bad_c16_d32],
    guards := [g .static "this registry only (formal/secondgen/flexigen_versacore.py); FlexiGen's SpatialArrayParamParser and VersaCore require do not relate the C and D widths"],
    gap := "FlexiGen 不查:Cw < Dw 能展开,负的乘积和负的 C 被零扩展,结果错(chiseltest:−32 读成 131040;bad_c16_d32)。" ++
           "交付的 hjson 全部 Cw = Dw,所以现有配置不受影响" },
  { id := "versacore.d_serial", scope := "versacore:shape",
    zh := "D 的串行化:串行口宽 S > 0,一块 Mu·Nu 个 Dw 位输出放得进阵列 D 口,超过一拍时 S 整除 Mu·Nu·Dw(否则拍数取整丢掉块尾)",
    en := "D serialisation: the serial width S is positive, one tile of Mu·Nu Dw-bit outputs fits the array D port, and when it exceeds one beat S divides Mu·Nu·Dw (otherwise the beat count truncates and drops the end of the tile)",
    pred := some pDSerial,
    theorems := [``d_serial_exact],
    breaks := [``bad_d_serial],
    guards := [g .elab "FlexiGen: versacore/VersaCore.scala require(arrayOutputDWidth >= Mu*Nu*Dw), require(realBandwidth % serialOutputDDataWidth == 0 when > serial), require(words <= ratioD)",
               g .firmware "FlexiGen: snitch-forge/versacore_forge.py run(): a tile's Mu*Nu int32 must be whole beats of the serial width (stricter)"],
    gap := "FlexiGen 的 require 和这一项相同(展开期就拒绝);登记表这一项只是把已有的检查记下来、接到定理上。C 一侧有同样的 require,模型只写了 D" },
  { id := "versacore.k_nonzero", scope := "versacore:job",
    zh := "作业的时间累加次数 K(temporal_accumulation_times)≥ 1",
    en := "the job's temporal accumulation count K (temporal_accumulation_times) is at least 1",
    pred := none,
    theorems := [``job_correct],
    breaks := [``bad_k0_hang],
    guards := [g .fsm "FlexiGen: versacore/VersaCore.scala assert(temporal_accumulation_times =/= 0) at config time (Chisel simulation assertion; the synthesised RTL has no check)"],
    gap := "只有仿真里的 assert:综合出来的电路收下 K = 0,dOutputValidCounter 要数到 2^32 − 1 才送 D,作业不结束(bad_k0_hang);" ++
           "驱动 set_versacore_csr 不查;forge 按每块的拍数排 streamer,不单独查 K" },
  { id := "versacore.c_reuse", scope := "versacore:job",
    zh := "不取新的 C(take_in_new_c = 0,接着累加器里的值算)时,作业只能有一块(output_times ≤ 1):累加器只存一块 Mu × Nu 的部分和",
    en := "a job that does not take new C (take_in_new_c = 0, continuing from the accumulators) has at most one tile (output_times ≤ 1): the accumulators hold the partial sums of a single Mu × Nu tile",
    pred := none,
    theorems := [``job_correct],
    breaks := [``bad_reuse_two_tiles],
    guards := [g .firmware "FlexiGen: snitch-forge (snax-versacore-forge.h vc_init) always writes VC_TAKE_IN_NEW_C = 1 (avoids the case; does not check it)"],
    gap := "FlexiGen 不查:VersaCore 收下 take_in_new_c = 0 且 output_times > 1,第 j 块从上一块的结果接着加(bad_reuse_two_tiles);" ++
           "snax-versacore-to-matmul 的第二段(set_versacore_csr(0, K, N·M, …))按逐块 D1 + AB 比对,只用 M = N = 1 测过" },
  { id := "versacore.zero_point", scope := "versacore:job",
    zh := "零点 CSR(subtraction_constant_i,低 8 位 A 的、次 8 位 B 的 int8)译出来是 0:阵列不读这个口",
    en := "the zero-point CSR (subtraction_constant_i: A's int8 in bits 7:0, B's in bits 15:8) decodes to zero: the array never reads this port",
    pred := none,
    theorems := [``job_correct],
    breaks := [``bad_zero_point],
    guards := [],
    gap := "FlexiGen 不查:subtraction_constant_i 接到 SpatialArray 的 in_subtraction 上,阵列里没有读它;驱动 gen_subtraction_config 和" ++
           "golden block_gemm_golden_model 都按零点算(整数路径不查;FP8 golden 有 assert subtraction == 0)。datagen 把随机零点注释掉、写死 0" }
]

def fgVars : List (String × String × String × String) := [
  ("mu", "versacore:shape", "空间形状的 Mu", "spatial shape Mu"),
  ("ku", "versacore:shape", "空间形状的 Ku(空间归约维)", "spatial shape Ku (spatial reduction dimension)"),
  ("nu", "versacore:shape", "空间形状的 Nu", "spatial shape Nu"),
  ("ku_lg", "versacore:shape", "⌊log2 Ku⌋", "floor(log2 Ku)"),
  ("p", "versacore:shape", "这个数据类型组的乘法器数(snax_versacore_mac_num)", "multiplier count of the data-type group (snax_versacore_mac_num)"),
  ("c_w", "versacore:shape", "C 的元素位宽(snax_versacore_input_c_element_width)", "C element width (snax_versacore_input_c_element_width)"),
  ("d_w", "versacore:shape", "D 的元素位宽(snax_versacore_output_d_element_width)", "D element width (snax_versacore_output_d_element_width)"),
  ("s_cd", "versacore:shape", "C / D 的串行口宽(snax_versacore_serial_c_d_width)", "C / D serial width (snax_versacore_serial_c_d_width)"),
  ("d_arr", "versacore:shape", "阵列 D 口宽(snax_versacore_array_output_d_width)", "array D port width (snax_versacore_array_output_d_width)")]

/-! ## 3. 连接引理 -/

set_option linter.unusedSimpArgs false

theorem shape_sound (env : Env) (h : pShape.eval env = true) :
    env "ku" = 2 ^ env "ku_lg" ∧ env "mu" * env "ku" * env "nu" ≤ env "p" := by
  simp [pShape, P.eval, E.eval, v, Nat.ble_eq, Nat.beq_eq] at h
  exact ⟨h.1.symm, h.2⟩

theorem accWidth_sound (env : Env) (h : pAccWidth.eval env = true) : env "d_w" ≤ env "c_w" := by
  simp [pAccWidth, P.eval, E.eval, v, Nat.ble_eq] at h
  exact h

theorem dSerial_sound (env : Env) (h : pDSerial.eval env = true) :
    0 < env "s_cd" ∧ env "mu" * env "nu" * env "d_w" ≤ env "d_arr" ∧
    (env "s_cd" < env "mu" * env "nu" * env "d_w" → env "mu" * env "nu" * env "d_w" % env "s_cd" = 0) := by
  simp [pDSerial, ands, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq] at h
  refine ⟨by omega, h.2.1, fun hl => ?_⟩
  rcases h.2.2 with h1 | h1
  · have ht : (env "s_cd" + 1).ble (env "mu" * env "nu" * env "d_w") = true := by rw [Nat.ble_eq]; exact hl
    rw [ht] at h1; contradiction
  · exact h1

/-! ## 4. 分类表 -/

def fgHypTable : List (Lean.Name × List H) := [
  (``array_correct, [
    .lemma ``shape_sound 0, .lemma ``shape_sound 1, .lemma ``accWidth_sound 0,
    .quant "m < Mu:第 m 行输出", .quant "n < Nu:第 n 列输出"]),
  (``array_step, [.lemma ``shape_sound 0, .lemma ``shape_sound 1, .lemma ``accWidth_sound 0]),
  (``array_cin, [.lemma ``shape_sound 0, .lemma ``shape_sound 1, .lemma ``accWidth_sound 0]),
  (``job_correct, [
    .thm ``array_step 0 "每一步加法树在输出 (m, n) 上的值是那一拍的点积(空间阵列定理,要 versacore.shape / acc_width)",
    .thm ``array_cin 0 "C 的通道接到 Dw 位累加器后模 2^Dw 等于 C 的 Cw 位有符号值(要 versacore.shape / acc_width)",
    .entry "versacore.k_nonzero" "运行期:作业的 K ≥ 1(驱动的义务;FlexiGen 只在仿真里 assert)",
    .scope "temporal_accumulation_times 是 32 位 CSR(configWidth = 32),写进去的值都 < 2^32",
    .entry "versacore.c_reuse" "运行期:take_in_new_c = 1,或者作业只有一块(驱动的义务,FlexiGen 不查)",
    .entry "versacore.zero_point" "运行期:零点 CSR 译出来是 0(驱动的义务,FlexiGen 不查)",
    .quant "j < T:作业的第 j 块", .quant "m < Mu:第 m 行输出", .quant "n < Nu:第 n 列输出"]),
  (``d_serial_exact, [.lemma ``dSerial_sound 0, .lemma ``dSerial_sound 1, .lemma ``dSerial_sound 2])
]

def fgPinTable : List (Lean.Name × List (String × String)) := [
  (``array_correct, [("mu", "mu"), ("ku", "ku"), ("nu", "nu"), ("P", "p"), ("s", "ku_lg"), ("cw", "c_w"), ("dw", "d_w")]),
  (``array_step, [("mu", "mu"), ("ku", "ku"), ("nu", "nu"), ("P", "p"), ("s", "ku_lg"), ("cw", "c_w"), ("dw", "d_w")]),
  (``array_cin, [("mu", "mu"), ("ku", "ku"), ("nu", "nu"), ("P", "p"), ("s", "ku_lg"), ("cw", "c_w"), ("dw", "d_w")]),
  (``d_serial_exact, [("mu", "mu"), ("nu", "nu"), ("dw", "d_w"), ("S", "s_cd"), ("dArr", "d_arr")])
]

def fgLemmaTable : List (Lean.Name × List H) := [
  (``shape_sound, [.pred "versacore.shape"]),
  (``accWidth_sound, [.pred "versacore.acc_width"]),
  (``dSerial_sound, [.pred "versacore.d_serial"])
]

def fgTrust : List (String × String × String) := [
  ("chisel_model", "Lean 的 opnd / mulOut / tree / add / acc ≡ versacore/*.scala 的 Chisel:手抄,没有从 FIRRTL 抽取;" ++
     "反例和 chiseltest 逐值相同(model_eq_chiseltest_c16_d32)",
   "Lean opnd / mulOut / tree / add / acc ≡ the Chisel in versacore/*.scala: transcribed by hand, not extracted from FIRRTL; " ++
     "the counterexample matches chiseltest value for value (model_eq_chiseltest_c16_d32)"),
  ("control", "握手 / 流水(DecoupledCut、串并转换)按顺序把第 i 拍的 A、B 送到第 i 步、C 按拍序送到累加器,dOutputValidCounter 和 computeFireCounter " ++
     "数的是同一串步:不在模型里(计数器、accAddExtIn、送出条件是照抄的,FlexiGenJob.lean),由 FlexiGen 自己的测试和第 73 条的 chiseltest 覆盖",
   "handshakes / pipeline (DecoupledCut, serial-parallel converters) deliver beat i's A, B to step i and C beats to the accumulators in order, and " ++
     "dOutputValidCounter counts the same steps as computeFireCounter: outside the model (the counters, accAddExtIn and the emit condition are " ++
     "transcribed, FlexiGenJob.lean), covered by FlexiGen's own tests and the tracker-row-73 chiseltests"),
  ("py_params", "Python 侧从 hjson 取参数(formal/secondgen/flexigen_versacore.py)是测试过的,不是证明",
   "Python parameter extraction from the hjson (formal/secondgen/flexigen_versacore.py) is tested, not proved")
]

def fgSpec : CoverSpec where
  entryDecls := [``fgEntries]
  entries := fgEntries
  hypTable := fgHypTable
  pinTable := fgPinTable
  lemmaTable := fgLemmaTable
  dseHypTable := []
  bridgeTable := []
  trustBoundary := fgTrust
  generator := "formal/AivadoFormal/SecondGen/FlexiGenPremises.lean (lake exe flexigenprem --cover); do not edit"

/-! ## 5. 假设完备性 -/

open Lean Meta Elab Command in
elab "#check_flexigen_cover" : command => do
  let (errs, json) ← liftTermElabM (coverCheckWith fgSpec)
  unless errs.isEmpty do
    throwError m!"FlexiGen 登记表的假设完备性检查没过({errs.size} 处):\n" ++ "\n".intercalate errs.toList
  elabCommand (← `(def $(mkIdent `fgCoverJson) : String := $(Syntax.mkStrLit json)))

#check_flexigen_cover

/-! ## 6. 语义:`Admissible.*`、`registry_sound` -/

def FRegistryOK (S : List String) (env : Env) : Prop :=
  ∀ e ∈ fgEntries, e.scope ∈ S → ∀ p, e.pred = some p → P.eval env p = true

theorem fRegGet {S : List String} {env : Env} (h : FRegistryOK S env) (i : Nat) (hi : i < fgEntries.length)
    (hs : fgEntries[i].scope ∈ S) (p : P) (hp : fgEntries[i].pred = some p) : P.eval env p = true :=
  h _ (List.getElem_mem hi) hs p hp

def fgGen : GenSpec where
  cover := fgSpec
  okConst := ``FRegistryOK
  getConst := ``fRegGet
  entriesConst := ``fgEntries
  admName := fun t => `Aivado.SecondGen.FlexiGen.Admissible ++ t.replacePrefix `Aivado.SecondGen.FlexiGen .anonymous
  dseName := fun id t l =>
    (`Aivado.SecondGen.FlexiGen.DseAdmissible).str (id.replace "." "_") |>.str (t.getString! ++ "_" ++ l.getString!)
  soundName := `Aivado.SecondGen.FlexiGen.registry_sound
  generator := "formal/AivadoFormal/SecondGen/FlexiGenPremises.lean (lake exe flexigenprem --sound); every statement below is a kernel-checked theorem; do not edit"

open Lean Meta Elab Command in
elab "#gen_flexigen_admissible" : command => do
  let json ← liftTermElabM (genAllWith fgGen)
  elabCommand (← `(def $(mkIdent `fgSoundJson) : String := $(Syntax.mkStrLit json)))

#gen_flexigen_admissible

/-! ## 7. 输出 -/

def fgRegistryJson : String :=
  "{\n" ++
  "  \"generator\": \"formal/AivadoFormal/SecondGen/FlexiGenPremises.lean (lake exe flexigenprem); do not edit\",\n" ++
  "  \"version\": 2,\n" ++
  "  \"target\": \"FlexiGen (KULeuven-MICAS/snax_cluster b999090b) VersaCore spatial array, integer path\",\n" ++
  "  \"vars\": [\n" ++ ",\n".intercalate (fgVars.map fun (nm, sc, zh, en) =>
      "    " ++ jobj [("name", jstr nm), ("scope", jstr sc), ("zh", jstr zh), ("en", jstr en)]) ++ "\n  ],\n" ++
  "  \"premises\": [\n" ++ ",\n".intercalate (fgEntries.map Entry.json) ++ "\n  ]\n}"

end FlexiGen
end SecondGen
end Aivado
