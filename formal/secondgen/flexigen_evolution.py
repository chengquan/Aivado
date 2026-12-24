#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""flexigen_evolution.py —— 定理演化 / 漏登记场景(改进清单第 65 条,场景 E1),在 FlexiGen VersaCore 的登记表上真跑。

每个场景 = 一个开发者的改动(对 formal/AivadoFormal/SecondGen/FlexiGenArray.lean、FlexiGenJob.lean(第 73 条)和 FlexiGenPremises.lean 的逐字替换,
每个锚点必须恰好出现一次,源文件漂了脚本就报错),拼成一个独立的 .lean 文件(不进 lake 的库,不影响 `lake build`),
在 formal/ 里 `lake env lean` 编一遍,记下:编过没有、覆盖检查(`#check_flexigen_cover`)报了什么、生成的
`Admissible.array_correct` 有几条剩余假设。FlexiGen 自己的 require 不读定理,改模型 / 定理时它们一行不变(下面每个场景
另用 flexigen_versacore 的转写数一下它们接受、新前提拒绝的配置)。

    python formal/secondgen/flexigen_evolution.py            # 跑全部场景(WSL 里的 lake env lean,每个约 10-50 s),印 JSON(= flexigen_evolution.json)
    python formal/secondgen/flexigen_evolution.py --only E1a.2j,E2a   # 只跑这几个
    python formal/secondgen/flexigen_evolution.py --keep D   # 另把拼好的 .lean 文件留在目录 D

场景:
  E0   不改(检查脚本本身对:必须编过)
  E1a  加有符号 / 无符号模式(AdderTree.scala 的注释里写了「For UIntUIntOp」,DataType 只有有符号的 IntType):
       `array_correct` 多一个参数 sgn,宽度假设从 dw ≤ cw 变成 dw ≤ cw ∨ (sgn = 0 ∧ aw + bw ≤ cw)(无符号时乘积放得下就行)
         .1 登记表不动                         → 期望编不过(假设和连接引理的结论不是同一个命题)
       作业层(FlexiGenJob.lean)只跟上签名(sgn = 1),仍要 dw ≤ cw;array_step / array_cin 的行接在 accWidth_sound 上
         .2 谓词照新假设登记(加 sgn、a_w、b_w) → 期望编不过(第 73 条以前编过):放宽后的谓词推不出作业层要的 dw ≤ cw,
            检查报在 array_step / array_cin 上 —— 下游定理的依赖被抓到
         .2j 另登记一项 versacore.job_width(谓词 d_w ≤ c_w,连接引理 jobWidth_sound),作业层的行改接它 → 期望编过
         .3 谓词不动,只把连接引理的结论改成新假设(旧谓词更严,Or.inl) → 期望编不过(第 73 条以前编过):同样卡在作业层的行上
  E1b  改累加器语义:累加器(和加法树)按 AccW 位跑,D 取低 Dw 位(FlexiGen 现在是 Accumulator(outputTypeD, outputTypeD));
       `array_correct` 的结论多一个合取项(累加器寄存器本身 = GEMM mod 2^AccW),假设从 dw ≤ cw 变成 accw ≤ cw、dw ≤ accw 两条
         .1 登记表不动                         → 期望编不过(6 条假设,表里 5 条)
         .2 登记 acc_w 和新谓词                → 期望编不过(第 73 条以前编过):作业层的行钉的是 dw ↦ d_w,接上的是 acc_w ≤ c_w
         .2j 再把作业层的钉住改成 dw ↦ acc_w(作业层的 tree / 累加器按 AccW 位跑) → 期望编过
         .3 偷懒:只补一行 scope 让条数对上     → 期望编不过(旧连接引理把 accw 当成 d_w 接上了,钉住的 dw 没接上)
         .4 两条新假设都归成 scope              → 期望编不过(有谓词的登记项没有连接引理;dw、cw 没钉住)
  E1c  加一条新定理(E1b 的结论,另起名字)但不写进登记表 → 编过:受保护集合由登记表定义,新定理不在里面(第 62 条要补的地方)
  E2   作业层的运行期前提(第 73 条,登记项 versacore.k_nonzero / c_reuse / zero_point,`.entry` 类):
         a 删掉 job_correct 的 c_reuse 一行            → 期望编不过(9 条假设,表里 8 条)
         b c_reuse 一行改归 scope                       → 期望编过:归类本身是人审的,检查只看理由非空(弱点,照记)
         c 登记项 zero_point 改名,行里还引旧名           → 期望编不过(没有这个登记项)
         d 给运行期登记项 c_reuse 一个生成期谓词          → 期望编不过(有谓词的项要连接引理)
         e job_correct 多一条假设(0 < T),表不动          → 期望编不过(10 条假设,表里 9 条)
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
FORMAL = os.path.join(ROOT, "formal")
ARRAY = os.path.join(FORMAL, "AivadoFormal", "SecondGen", "FlexiGenArray.lean")
JOB = os.path.join(FORMAL, "AivadoFormal", "SecondGen", "FlexiGenJob.lean")
PREM = os.path.join(FORMAL, "AivadoFormal", "SecondGen", "FlexiGenPremises.lean")
sys.path.insert(0, HERE)


# ------------------------------------------------------------------ E1a:有符号 / 无符号模式

E1A_ARRAY = [
    ("""/-- 乘法器的操作数:总线切片(Aw 位)`asTypeOf(SInt(Cw))` —— Aw ≤ Cw 时符号扩展,Aw > Cw 时截成 Cw 位再按有符号读。 -/
def opnd (aw cw : Nat) (a : Int) : Int := if aw ≤ cw then sx aw (bits aw a) else sx cw (bits cw (bits aw a))""",
     """/-- 乘法器的操作数(E1a:模式 sgn,1 = 有符号 `asTypeOf(SInt(Cw))`,0 = 无符号 `asTypeOf(UInt(Cw))`,零扩展 / 截断)。 -/
def opnd (sgn aw cw : Nat) (a : Int) : Int :=
  if sgn = 0 then bits cw (bits aw a) else if aw ≤ cw then sx aw (bits aw a) else sx cw (bits cw (bits aw a))

/-- 元素的值:sgn = 0 时无符号读,否则有符号读。 -/
def vl (sgn w : Nat) (a : Int) : Int := if sgn = 0 then bits w a else sval w a"""),
    ("def mulOut (mu ku nu P aw bw cw : Nat)", "def mulOut (sgn mu ku nu P aw bw cw : Nat)"),
    ("bits cw (opnd aw cw (A (i / ku / nu % mu * ku + i % ku)) * opnd bw cw (B (i / ku % nu * ku + i % ku)))",
     "bits cw (opnd sgn aw cw (A (i / ku / nu % mu * ku + i % ku)) * opnd sgn bw cw (B (i / ku % nu * ku + i % ku)))"),
    ("def acc (mu ku nu P s aw bw cw dw : Nat)", "def acc (sgn mu ku nu P s aw bw cw dw : Nat)"),
    ("| t + 1 => add dw (tree dw (mulOut mu ku nu P aw bw cw (A t) (B t)) s j) (acc mu ku nu P s aw bw cw dw A B C j t)",
     "| t + 1 => add dw (tree dw (mulOut sgn mu ku nu P aw bw cw (A t) (B t)) s j) (acc sgn mu ku nu P s aw bw cw dw A B C j t)"),
    ("""theorem opnd_cong (aw cw : Nat) (a : Int) : opnd aw cw a % M cw = sval aw a % M cw := by
  unfold opnd sval
  split""",
     """theorem opnd_cong (sgn aw cw : Nat) (a : Int) : opnd sgn aw cw a % M cw = vl sgn aw a % M cw := by
  unfold opnd vl
  by_cases h0 : sgn = 0
  · simp only [h0, ↓reduceIte]
    unfold bits
    rw [Int.emod_emod]
  simp only [h0, ↓reduceIte]
  unfold sval
  split"""),
    ("""theorem prod_cong {dw cw : Nat} (h : dw ≤ cw) (aw bw : Nat) (a b : Int) :
    bits cw (opnd aw cw a * opnd bw cw b) % M dw = (sval aw a * sval bw b) % M dw := by
  unfold bits
  rw [emod_down h]
  apply cong_down h
  rw [Int.mul_emod, opnd_cong, opnd_cong, ← Int.mul_emod]""",
     """theorem bits_nonneg (w : Nat) (x : Int) : 0 ≤ bits w x := Int.emod_nonneg _ (by have := M_pos w; omega)

theorem bits_lt (w : Nat) (x : Int) : bits w x < M w := Int.emod_lt_of_pos _ (M_pos w)

theorem M_le {a b : Nat} (h : a ≤ b) : M a ≤ M b := by
  unfold M; exact Int.ofNat_le.mpr (Nat.pow_le_pow_right (by decide) h)

theorem M_add (a b : Nat) : M (a + b) = M a * M b := by
  unfold M; rw [Nat.pow_add]; exact Int.natCast_mul _ _

theorem bits_small {w c : Nat} (h : w ≤ c) (x : Int) : bits c (bits w x) = bits w x :=
  Int.emod_eq_of_lt (bits_nonneg w x) (Int.lt_of_lt_of_le (bits_lt w x) (M_le h))

/-- 无符号、Aw + Bw ≤ Cw:乘积放得下,Cw 位里不截。 -/
theorem prod_exact {aw bw cw : Nat} (h : aw + bw ≤ cw) (x y : Int)
    (hx0 : 0 ≤ x) (hx : x < M aw) (hy0 : 0 ≤ y) (hy : y < M bw) : bits cw (x * y) = x * y := by
  have h1 : x * y ≤ x * M bw := Int.mul_le_mul_of_nonneg_left (Int.le_of_lt hy) hx0
  have h2 : x * M bw < M aw * M bw := Int.mul_lt_mul_of_pos_right hx (M_pos bw)
  have h3 : M aw * M bw ≤ M cw := by rw [← M_add]; exact M_le h
  exact Int.emod_eq_of_lt (Int.mul_nonneg hx0 hy0) (Int.lt_of_le_of_lt h1 (Int.lt_of_lt_of_le h2 h3))

theorem prod_cong {sgn aw bw cw dw : Nat} (h : dw ≤ cw ∨ (sgn = 0 ∧ aw + bw ≤ cw)) (a b : Int) :
    bits cw (opnd sgn aw cw a * opnd sgn bw cw b) % M dw = (vl sgn aw a * vl sgn bw b) % M dw := by
  rcases h with hdc | ⟨h0, hab⟩
  · unfold bits
    rw [emod_down hdc]
    apply cong_down hdc
    rw [Int.mul_emod, opnd_cong, opnd_cong, ← Int.mul_emod]
  · have ha : opnd sgn aw cw a = bits aw a := by unfold opnd; simp only [h0, ↓reduceIte]; exact bits_small (by omega) a
    have hb : opnd sgn bw cw b = bits bw b := by unfold opnd; simp only [h0, ↓reduceIte]; exact bits_small (by omega) b
    have hva : vl sgn aw a = bits aw a := by unfold vl; simp only [h0, ↓reduceIte]
    have hvb : vl sgn bw b = bits bw b := by unfold vl; simp only [h0, ↓reduceIte]
    rw [ha, hb, hva, hvb, prod_exact hab _ _ (bits_nonneg aw a) (bits_lt aw a) (bits_nonneg bw b) (bits_lt bw b)]

/-- C 通道:Dw ≤ Cw,或者无符号(零扩展就是对的)。 -/
theorem c_cong {sgn cw dw : Nat} (h : dw ≤ cw ∨ sgn = 0) (c : Int) :
    bits dw (bits cw c) = bits dw (vl sgn cw c) := by
  by_cases h0 : sgn = 0
  · unfold vl; simp only [h0, ↓reduceIte]
  · have hdc : dw ≤ cw := by
      rcases h with h | h
      · exact h
      · exact absurd h h0
    unfold vl; simp only [h0, ↓reduceIte]
    unfold bits sval bits
    apply cong_down hdc
    rw [sx_emod]"""),
    ("""theorem step_eq (mu ku nu P s aw bw cw dw : Nat) (A B : Nat → Int)
    (hku : ku = 2 ^ s) (hP : mu * ku * nu ≤ P) (hdc : dw ≤ cw)
    (m n : Nat) (hm : m < mu) (hn : n < nu) :
    tree dw (mulOut mu ku nu P aw bw cw A B) s (m * nu + n) =
      sumR ku (fun k => sval aw (A (m * ku + k)) * sval bw (B (n * ku + k))) % M dw := by""",
     """theorem step_eq (sgn mu ku nu P s aw bw cw dw : Nat) (A B : Nat → Int)
    (hku : ku = 2 ^ s) (hP : mu * ku * nu ≤ P) (hdc : dw ≤ cw ∨ (sgn = 0 ∧ aw + bw ≤ cw))
    (m n : Nat) (hm : m < mu) (hn : n < nu) :
    tree dw (mulOut sgn mu ku nu P aw bw cw A B) s (m * nu + n) =
      sumR ku (fun k => vl sgn aw (A (m * ku + k)) * vl sgn bw (B (n * ku + k))) % M dw := by"""),
    ("rw [← sumR_emod 0 _ _ ku, ← sumR_emod 0 (fun k => sval aw (A (m * ku + k)) * sval bw (B (n * ku + k))) _ ku]",
     "rw [← sumR_emod 0 _ _ ku, ← sumR_emod 0 (fun k => vl sgn aw (A (m * ku + k)) * vl sgn bw (B (n * ku + k))) _ ku]"),
    ("  exact prod_cong hdc aw bw _ _", "  exact prod_cong hdc _ _"),
    ("""theorem array_correct (mu ku nu P s aw bw cw dw : Nat) (A B : Nat → Nat → Int) (C : Nat → Int)
    (hku : ku = 2 ^ s) (hP : mu * ku * nu ≤ P) (hdc : dw ≤ cw)
    (m n : Nat) (hm : m < mu) (hn : n < nu) (K : Nat) :
    acc mu ku nu P s aw bw cw dw A B C (m * nu + n) K =
      bits dw (sval cw (C (m * nu + n)) +
        sumR K (fun t => sumR ku (fun k => sval aw (A t (m * ku + k)) * sval bw (B t (n * ku + k))))) := by""",
     """theorem array_correct (sgn mu ku nu P s aw bw cw dw : Nat) (A B : Nat → Nat → Int) (C : Nat → Int)
    (hku : ku = 2 ^ s) (hP : mu * ku * nu ≤ P) (hdc : dw ≤ cw ∨ (sgn = 0 ∧ aw + bw ≤ cw))
    (m n : Nat) (hm : m < mu) (hn : n < nu) (K : Nat) :
    acc sgn mu ku nu P s aw bw cw dw A B C (m * nu + n) K =
      bits dw (vl sgn cw (C (m * nu + n)) +
        sumR K (fun t => sumR ku (fun k => vl sgn aw (A t (m * ku + k)) * vl sgn bw (B t (n * ku + k))))) := by"""),
    ("""    simp only [acc, cIn, hj, hjP, and_self, ite_true, sumR, Int.add_zero]
    unfold bits sval bits
    rw [emod_down hdc]
    apply cong_down hdc
    rw [sx_emod, Int.emod_emod]""",
     """    simp only [acc, cIn, hj, hjP, and_self, ite_true, sumR, Int.add_zero]
    exact c_cong (hdc.imp id (fun h => h.1)) _"""),
    ("rw [add_eq, ih, step_eq mu ku nu P s aw bw cw dw (A K) (B K) hku hP hdc m n hm hn]",
     "rw [add_eq, ih, step_eq sgn mu ku nu P s aw bw cw dw (A K) (B K) hku hP hdc m n hm hn]"),
    ("acc 1 1 1 1 0 8 8 16 32 (fun _ _ => 253)", "acc 1 1 1 1 1 0 8 8 16 32 (fun _ _ => 253)"),
    ("acc 2 3 1 8 2 8 8 32 32 (fun _ _ => 1)", "acc 1 2 3 1 8 2 8 8 32 32 (fun _ _ => 1)"),
    ("acc 2 2 2 8 1 8 8 16 32 A B C j 1", "acc 1 2 2 2 8 1 8 8 16 32 A B C j 1"),
    ("end FlexiGen\nend SecondGen", """/-- E1a 的反例:无符号、Cw = 8 < Dw = 16、Aw + Bw = 16 > Cw:200 × 200 = 40000 在 8 位里截成 64。 -/
theorem bad_unsigned_c8_d16 :
    acc 0 1 1 1 1 0 8 8 8 16 (fun _ _ => 200) (fun _ _ => 200) (fun _ => 0) 0 1 = 64 ∧
    bits 16 (vl 0 8 0 + sumR 1 (fun _ => sumR 1 (fun _ => vl 0 8 200 * vl 0 8 200))) = 40000 := by
  decide

end FlexiGen
end SecondGen"""),
]

PIN_OLD = """  (``array_correct, [("mu", "mu"), ("ku", "ku"), ("nu", "nu"), ("P", "p"), ("s", "ku_lg"), ("cw", "c_w"), ("dw", "d_w")])"""
VARS_TAIL = """  ("d_arr", "versacore:shape", "阵列 D 口宽(snax_versacore_array_output_d_width)", "array D port width (snax_versacore_array_output_d_width)")]"""
SOUND_OLD = """theorem accWidth_sound (env : Env) (h : pAccWidth.eval env = true) : env "d_w" ≤ env "c_w" := by
  simp [pAccWidth, P.eval, E.eval, v, Nat.ble_eq] at h
  exact h"""

E1A_REG_PRED = [
    ("def pAccWidth : P := .le (v \"d_w\") (v \"c_w\")",
     "def pAccWidth : P := .or (.le (v \"d_w\") (v \"c_w\")) (.and (.eq (v \"sgn\") (n 0)) (.le (.add (v \"a_w\") (v \"b_w\")) (v \"c_w\")))"),
    (SOUND_OLD, """theorem accWidth_sound (env : Env) (h : pAccWidth.eval env = true) :
    env "d_w" ≤ env "c_w" ∨ (env "sgn" = 0 ∧ env "a_w" + env "b_w" ≤ env "c_w") := by
  simp [pAccWidth, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq] at h
  omega"""),
    ("breaks := [``bad_c16_d32],", "breaks := [``bad_c16_d32, ``bad_unsigned_c8_d16],"),
    (PIN_OLD, PIN_OLD[:-2] + ", (\"sgn\", \"sgn\"), (\"aw\", \"a_w\"), (\"bw\", \"b_w\")])"),
    (VARS_TAIL, VARS_TAIL[:-1] + """,
  ("sgn", "versacore:shape", "整数模式:1 有符号、0 无符号", "integer mode: 1 signed, 0 unsigned"),
  ("a_w", "versacore:shape", "A 的元素位宽", "A element width"),
  ("b_w", "versacore:shape", "B 的元素位宽", "B element width")]"""),
]

E1A_REG_STRICT = [
    (SOUND_OLD, """theorem accWidth_sound (env : Env) (h : pAccWidth.eval env = true) :
    env "d_w" ≤ env "c_w" ∨ (env "sgn" = 0 ∧ env "a_w" + env "b_w" ≤ env "c_w") := by
  simp [pAccWidth, P.eval, E.eval, v, Nat.ble_eq] at h
  exact Or.inl h"""),
    (PIN_OLD, PIN_OLD[:-2] + ", (\"sgn\", \"sgn\"), (\"aw\", \"a_w\"), (\"bw\", \"b_w\")])"),
]

# E1a 下作业层(FlexiGenJob.lean)不动语义,只跟上签名:仍是有符号模式(sgn = 1)的定理,宽度假设仍是 dw ≤ cw
E1A_JOB = [
    ("    tree dw (mulOut mu ku nu P aw bw cw A B) s (m * nu + n) =",
     "    tree dw (mulOut 1 mu ku nu P aw bw cw A B) s (m * nu + n) ="),
    ("  fun A B m n hm hn => step_eq mu ku nu P s aw bw cw dw A B hku hP hdc m n hm hn",
     """  fun A B m n hm hn => by
    have h := step_eq 1 mu ku nu P s aw bw cw dw A B hku hP (Or.inl hdc) m n hm hn
    simp only [vl, Nat.one_ne_zero, ↓reduceIte] at h
    exact h"""),
    ("(fun i => tree dw (mulOut mu ku nu P aw bw cw (A i) (B i)) s lane)",
     "(fun i => tree dw (mulOut 1 mu ku nu P aw bw cw (A i) (B i)) s lane)"),
    ("fun i => tree dw (mulOut mu ku nu P aw bw cw (A i) (B i)) s (m * nu + n)",
     "fun i => tree dw (mulOut 1 mu ku nu P aw bw cw (A i) (B i)) s (m * nu + n)"),
]

# E1a.2j:谓词放宽后作业层仍只证了有符号 / dw ≤ cw —— 另登记一项生成期前提把作业层接上(老条件,作用域 job 的定理)
JOBW_ROWS_OLD = """  (``array_step, [.lemma ``shape_sound 0, .lemma ``shape_sound 1, .lemma ``accWidth_sound 0]),
  (``array_cin, [.lemma ``shape_sound 0, .lemma ``shape_sound 1, .lemma ``accWidth_sound 0]),"""
E1A_REG_JOBW = E1A_REG_PRED + [
    ("""def fgEntries : List Entry := [""", """def pJobWidth : P := .le (v "d_w") (v "c_w")

def fgEntries : List Entry := ["""),
    ("""  { id := "versacore.k_nonzero",""", """  { id := "versacore.job_width", scope := "versacore:shape",
    zh := "作业定理只证了有符号模式:Dw ≤ Cw", en := "the job theorem covers the signed mode only: Dw ≤ Cw",
    pred := some pJobWidth, theorems := [``array_step, ``array_cin], breaks := [``bad_c16_d32],
    guards := [g .static "this registry only"], gap := "E1a 场景:放宽后的 acc_width 不再推出作业层要的 Dw ≤ Cw" },
  { id := "versacore.k_nonzero","""),
    ("""theorem dSerial_sound (env : Env)""", """theorem jobWidth_sound (env : Env) (h : pJobWidth.eval env = true) : env "d_w" ≤ env "c_w" := by
  simp [pJobWidth, P.eval, E.eval, v, Nat.ble_eq] at h
  exact h

theorem dSerial_sound (env : Env)"""),
    (JOBW_ROWS_OLD, JOBW_ROWS_OLD.replace("accWidth_sound", "jobWidth_sound")),
    ("""  (``dSerial_sound, [.pred "versacore.d_serial"])""", """  (``dSerial_sound, [.pred "versacore.d_serial"]),
  (``jobWidth_sound, [.pred "versacore.job_width"])"""),
]

# ------------------------------------------------------------------ E1b:累加器位宽和 D 分开

E1B_NEW_THM = """
/-- E1b:累加器(和加法树)按 AccW 位跑(`Accumulator(accType, accType)`),D 取累加器的低 Dw 位。 -/
def dOut (mu ku nu P s aw bw cw accw dw : Nat) (A B : Nat → Nat → Int) (C : Nat → Int) (j K : Nat) : Int :=
  bits dw (acc mu ku nu P s aw bw cw accw A B C j K)

theorem NAME (mu ku nu P s aw bw cw accw dw : Nat) (A B : Nat → Nat → Int) (C : Nat → Int)
    (hku : ku = 2 ^ s) (hP : mu * ku * nu ≤ P) (hac : accw ≤ cw) (hda : dw ≤ accw)
    (m n : Nat) (hm : m < mu) (hn : n < nu) (K : Nat) :
    acc mu ku nu P s aw bw cw accw A B C (m * nu + n) K =
        bits accw (sval cw (C (m * nu + n)) +
          sumR K (fun t => sumR ku (fun k => sval aw (A t (m * ku + k)) * sval bw (B t (n * ku + k))))) ∧
    dOut mu ku nu P s aw bw cw accw dw A B C (m * nu + n) K =
        bits dw (sval cw (C (m * nu + n)) +
          sumR K (fun t => sumR ku (fun k => sval aw (A t (m * ku + k)) * sval bw (B t (n * ku + k))))) := by
  have h := CORE mu ku nu P s aw bw cw accw A B C hku hP hac m n hm hn K
  refine ⟨h, ?_⟩
  unfold dOut
  rw [h]
  unfold bits
  exact emod_down hda _

/-! ## 5. 反例 -/"""

E1B_ARRAY = [
    ("""theorem array_correct (mu ku nu P s aw bw cw dw : Nat)""", """theorem array_core (mu ku nu P s aw bw cw dw : Nat)"""),
    ("/-! ## 5. 反例 -/", E1B_NEW_THM.replace("NAME", "array_correct").replace("CORE", "array_core")),
]

E1B_REG_PRED = [
    ("def pAccWidth : P := .le (v \"d_w\") (v \"c_w\")",
     "def pAccWidth : P := .and (.le (v \"acc_w\") (v \"c_w\")) (.le (v \"d_w\") (v \"acc_w\"))"),
    (SOUND_OLD, """theorem accWidth_sound (env : Env) (h : pAccWidth.eval env = true) :
    env "acc_w" ≤ env "c_w" ∧ env "d_w" ≤ env "acc_w" := by
  simp [pAccWidth, P.eval, E.eval, v, Nat.ble_eq] at h
  exact h"""),
    (""".lemma ``shape_sound 0, .lemma ``shape_sound 1, .lemma ``accWidth_sound 0,""",
     """.lemma ``shape_sound 0, .lemma ``shape_sound 1, .lemma ``accWidth_sound 0, .lemma ``accWidth_sound 1,"""),
    (PIN_OLD, PIN_OLD[:-2] + ", (\"accw\", \"acc_w\")])"),
    (VARS_TAIL, VARS_TAIL[:-1] + """,
  ("acc_w", "versacore:shape", "累加器位宽", "accumulator width")]"""),
]

E1B_REG_SCOPE1 = [   # 偷懒的修法:只补一行让条数对上
    (""".lemma ``shape_sound 0, .lemma ``shape_sound 1, .lemma ``accWidth_sound 0,""",
     """.lemma ``shape_sound 0, .lemma ``shape_sound 1, .lemma ``accWidth_sound 0, .scope "D 不宽于累加器",""")]

E1B_REG_SCOPE2 = [   # 两条新假设都归成 scope(不接谓词)
    (""".lemma ``shape_sound 0, .lemma ``shape_sound 1, .lemma ``accWidth_sound 0,""",
     """.lemma ``shape_sound 0, .lemma ``shape_sound 1, .scope "累加器不宽于 C", .scope "D 不宽于累加器",""")]

E1C_ARRAY = [
    ("/-! ## 5. 反例 -/", E1B_NEW_THM.replace("NAME", "array_correct_accw").replace("CORE", "array_correct")
     .replace("def dOut", "def dOutAcc").replace("unfold dOut", "unfold dOutAcc").replace("    dOut mu", "    dOutAcc mu")),
]

# E1b.2j:作业层的 tree / 累加器按 AccW 位跑,把 array_step / array_cin 的 dw 钉到 acc_w 上
PIN_STEP = """  (``array_step, [("mu", "mu"), ("ku", "ku"), ("nu", "nu"), ("P", "p"), ("s", "ku_lg"), ("cw", "c_w"), ("dw", "d_w")]),"""
PIN_CIN = """  (``array_cin, [("mu", "mu"), ("ku", "ku"), ("nu", "nu"), ("P", "p"), ("s", "ku_lg"), ("cw", "c_w"), ("dw", "d_w")]),"""
E1B_REG_PINFIX = E1B_REG_PRED + [
    (PIN_STEP, PIN_STEP.replace('("dw", "d_w")', '("dw", "acc_w")')),
    (PIN_CIN, PIN_CIN.replace('("dw", "d_w")', '("dw", "acc_w")')),
]

# ------------------------------------------------------------------ E2:运行期登记项(第 73 条)
ROW_REUSE = """    .entry "versacore.c_reuse" "运行期:take_in_new_c = 1,或者作业只有一块(驱动的义务,FlexiGen 不查)","""
E2A_REG = [(ROW_REUSE + "\n", "")]
E2B_REG = [(ROW_REUSE, """    .scope "take_in_new_c = 1,或者作业只有一块",""")]
ZP_ENTRY_HEAD = """  { id := "versacore.zero_point", scope := "versacore:job","""
E2C_REG = [(ZP_ENTRY_HEAD, ZP_ENTRY_HEAD.replace("versacore.zero_point", "versacore.zero_point_old"))]
E2D_REG = [("""    pred := none,
    theorems := [``job_correct],
    breaks := [``bad_reuse_two_tiles],""", """    pred := some pAccWidth,
    theorems := [``job_correct],
    breaks := [``bad_reuse_two_tiles],""")]
E2E_JOB = [("(hreuse : tnc = 1 ∨ T ≤ 1)", "(hreuse : tnc = 1 ∨ T ≤ 1) (hT : 0 < T)")]

SCENARIOS = [   # (id, 改动, Array 的替换, 登记表的替换, Job 的替换, 期望)
    ("E0", "unchanged (harness check)", [], [], [], "pass"),
    ("E1a.1", "signed/unsigned mode; registry unchanged", E1A_ARRAY, [], E1A_JOB, "fail"),
    ("E1a.2", "signed/unsigned mode; predicate registered as the new hypothesis (job layer still signed-only)",
     E1A_ARRAY, E1A_REG_PRED, E1A_JOB, "fail"),
    ("E1a.2j", "E1a.2 plus a separate generation-time entry (Dw <= Cw) bound to the job-layer theorems",
     E1A_ARRAY, E1A_REG_JOBW, E1A_JOB, "pass"),
    ("E1a.3", "signed/unsigned mode; old (stricter) predicate kept, connection lemma restated", E1A_ARRAY, E1A_REG_STRICT,
     E1A_JOB, "fail"),
    ("E1b.1", "separate accumulator width; registry unchanged", E1B_ARRAY, [], [], "fail"),
    ("E1b.2", "separate accumulator width; acc_w and predicate registered (job-layer pins still on d_w)",
     E1B_ARRAY, E1B_REG_PRED, [], "fail"),
    ("E1b.2j", "E1b.2 plus job-layer pins moved from d_w to acc_w", E1B_ARRAY, E1B_REG_PINFIX, [], "pass"),
    ("E1b.3", "separate accumulator width; one scope row added so the count matches", E1B_ARRAY, E1B_REG_SCOPE1, [], "fail"),
    ("E1b.4", "separate accumulator width; both new hypotheses classified as scope", E1B_ARRAY, E1B_REG_SCOPE2, [], "fail"),
    ("E1c", "new theorem added, not referenced by any registry entry", E1C_ARRAY, [], [], "pass"),
    ("E2a", "job theorem: the c_reuse row dropped", [], E2A_REG, [], "fail"),
    ("E2b", "job theorem: the c_reuse runtime premise reclassified as scope", [], E2B_REG, [], "pass"),
    ("E2c", "registry entry versacore.zero_point renamed, the job row still cites the old id", [], E2C_REG, [], "fail"),
    ("E2d", "runtime entry versacore.c_reuse given a generation-time predicate", [], E2D_REG, [], "fail"),
    ("E2e", "job theorem gains a hypothesis (0 < T), registry unchanged", [], [], E2E_JOB, "fail"),
]


def patch(text, edits, what):
    for old, new in edits:
        k = text.count(old)
        if k != 1:
            raise SystemExit("%s: anchor occurs %d times: %r" % (what, k, old[:80]))
        text = text.replace(old, new)
    return text


def compose(arr_edits, reg_edits, job_edits=()):
    arr = patch(open(ARRAY, encoding="utf-8").read(), arr_edits, "FlexiGenArray")
    job = patch(open(JOB, encoding="utf-8").read(), list(job_edits), "FlexiGenJob")
    reg = patch(open(PREM, encoding="utf-8").read(), reg_edits, "FlexiGenPremises")
    local = ("import AivadoFormal.SecondGen.FlexiGenArray", "import AivadoFormal.SecondGen.FlexiGenJob")
    imports, body = [], []
    for src in (arr, job, reg):
        for line in src.splitlines():
            if line.startswith("import "):
                if line not in local and line not in imports:
                    imports.append(line)
            else:
                body.append(line)
    return "\n".join(imports) + "\n" + "\n".join(body) + "\n"


def diff_lines(arr_edits, reg_edits, job_edits=()):
    plus = minus = 0
    for old, new in list(arr_edits) + list(reg_edits) + list(job_edits):
        minus += old.count("\n") + 1
        plus += new.count("\n") + 1
    return plus, minus


def _posix(p):
    p = os.path.abspath(p)
    if os.name != "nt":
        return p
    return "/mnt/" + p[0].lower() + p[2:].replace("\\", "/")


def run_lean(path):
    cmd = "source ~/.elan/env 2>/dev/null; cd '%s' && lake env lean '%s'" % (_posix(FORMAL), _posix(path))
    argv = ["wsl.exe", "-e", "bash", "-lc", cmd] if os.name == "nt" else ["bash", "-lc", cmd]
    t0 = time.time()
    p = subprocess.run(argv, capture_output=True, text=True, encoding="utf-8", errors="replace")
    return p.returncode, p.stdout + p.stderr, round(time.time() - t0, 1)


def summarize(out):
    errs = []
    for m in re.finditer(r"error: (.*?)(?=\n\S+\.lean:\d+:\d+: |\Z)", out, re.S):
        errs.append(" ".join(m.group(1).split())[:400])
    return errs


def flexigen_requires_silent():
    """FlexiGen 的 require 在每个场景下都不变:数一下它们接受、各场景新前提拒绝的配置(扫描空间同 flexigen_compare 的 hw)。"""
    import itertools
    import flexigen_versacore as fv
    from flexigen_compare import AB_VALS, CD_VALS, DIM_VALS, P_VALS
    acc = {"E1a_unsigned_new_premise_rejects": 0, "E1b_new_premise_rejects": 0, "flexigen_accepts": 0}
    for P, mu, ku, nu, aw, bw, cw, dw in itertools.product(P_VALS, DIM_VALS, DIM_VALS, DIM_VALS, AB_VALS, AB_VALS,
                                                            CD_VALS, CD_VALS):
        if fv.fg_requires(P, aw, bw, cw, dw, [(mu, ku, nu)], **fv.natural_widths(mu, ku, nu, aw, bw, cw, dw)):
            continue
        acc["flexigen_accepts"] += 1
        if not (dw <= cw or aw + bw <= cw):          # 无符号模式下的新前提
            acc["E1a_unsigned_new_premise_rejects"] += 1
        for accw in CD_VALS:                        # 累加器位宽另取 8 / 16 / 32
            if not (accw <= cw and dw <= accw):
                acc["E1b_new_premise_rejects"] += 1
    acc["E1b_note"] = "counted over (config, acc_w in {8, 16, 32}) pairs"
    return acc


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    keep = argv[argv.index("--keep") + 1] if "--keep" in argv else None
    only = argv[argv.index("--only") + 1].split(",") if "--only" in argv else None
    tmp = tempfile.mkdtemp(prefix="fg_evo_")
    res = []
    try:
        for sid, desc, ae, re_, je, expect in SCENARIOS:
            if only and sid not in only:
                continue
            src = compose(ae, re_, je)
            path = os.path.join(tmp, "FgEvo_%s.lean" % sid.replace(".", "_"))
            open(path, "w", encoding="utf-8", newline="\n").write(src)
            rc, out, secs = run_lean(path)
            errs = summarize(out)
            got = "pass" if rc == 0 else "fail"
            res.append({"id": sid, "change": desc, "edit_lines": {"array": diff_lines(ae, [])[0], "registry": diff_lines([], re_)[0],
                                                                  "job": diff_lines([], [], je)[0]},
                        "expect": expect, "result": got, "as_expected": got == expect, "seconds": secs,
                        "cover_errors": [e for e in errs if "假设完备性" in e or "条假设" in e or "命题" in e][:4],
                        "other_errors": [e for e in errs if not ("假设完备性" in e or "条假设" in e or "命题" in e)][:4]})
            print("%s %s (%s, %.0f s)" % (sid, got, "as expected" if got == expect else "UNEXPECTED", secs), file=sys.stderr)
            if keep:
                os.makedirs(keep, exist_ok=True)
                shutil.copy(path, keep)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    print(json.dumps({"generator": "formal/secondgen/flexigen_evolution.py; do not edit", "scenarios": res,
                      "flexigen_requires": flexigen_requires_silent()}, ensure_ascii=False, indent=1))
    return 0 if all(r["as_expected"] for r in res) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
