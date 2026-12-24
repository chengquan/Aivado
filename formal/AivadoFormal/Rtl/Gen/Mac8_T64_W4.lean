/-
由 formal/rtl/extract.py 生成,不要手改。
RTL:src/operator/common/core/common_core_mac_int8.v,顶层 common_core_mac_int8,INT8 卷积的点积核(INT4 权重档 W4A8);参数 A_SLOT=8, B_SLOT=4, B_DW=4, MAC_DW=8, TIN=64, TARGET_DELAY=12;宏 无。
yosys:proc; flatten; memory; opt_clean; async2sync; dffunmap; opt_clean; write_btor;再由 formal/rtl/btor2lean.py 逐行翻译。
-/
import AivadoFormal.Rtl.BtorSem

set_option linter.unusedVariables false

namespace Aivado.Rtl.Gen.Mac8_T64_W4
open Aivado.Btor

/-- 一拍的输入(BTOR2 的 input)。 -/
structure In where
  b_i : BitVec 256
  a_i : BitVec 512
  vld_i : BitVec 1
  rst_n : BitVec 1
  clk : BitVec 1

/-- 寄存器(BTOR2 的 state)。 -/
structure St where
  g_pad_out_pad_3 : BitVec 22
  vld_sr : BitVec 12
  g_pad_out_pad_2 : BitVec 22
  g_pad_out_pad_1 : BitVec 22
  g_pad_out_pad_0 : BitVec 22
  tree_out : BitVec 22
  g_tree_5__node_1 : BitVec 22
  g_tree_5__node_0 : BitVec 22
  g_tree_4__node_3 : BitVec 22
  g_tree_4__node_2 : BitVec 22
  g_tree_4__node_1 : BitVec 22
  g_tree_4__node_0 : BitVec 22
  g_tree_3__node_7 : BitVec 22
  g_tree_3__node_6 : BitVec 22
  g_tree_3__node_5 : BitVec 22
  g_tree_3__node_4 : BitVec 22
  g_tree_3__node_3 : BitVec 22
  g_tree_3__node_2 : BitVec 22
  g_tree_3__node_1 : BitVec 22
  g_tree_3__node_0 : BitVec 22
  g_tree_2__node_15 : BitVec 22
  g_tree_2__node_14 : BitVec 22
  g_tree_2__node_13 : BitVec 22
  g_tree_2__node_12 : BitVec 22
  g_tree_2__node_11 : BitVec 22
  g_tree_2__node_10 : BitVec 22
  g_tree_2__node_9 : BitVec 22
  g_tree_2__node_8 : BitVec 22
  g_tree_2__node_7 : BitVec 22
  g_tree_2__node_6 : BitVec 22
  g_tree_2__node_5 : BitVec 22
  g_tree_2__node_4 : BitVec 22
  g_tree_2__node_3 : BitVec 22
  g_tree_2__node_2 : BitVec 22
  g_tree_2__node_1 : BitVec 22
  g_tree_2__node_0 : BitVec 22
  g_tree_1__node_31 : BitVec 22
  g_tree_1__node_30 : BitVec 22
  g_tree_1__node_29 : BitVec 22
  g_tree_1__node_28 : BitVec 22
  g_tree_1__node_27 : BitVec 22
  g_tree_1__node_26 : BitVec 22
  g_tree_1__node_25 : BitVec 22
  g_tree_1__node_24 : BitVec 22
  g_tree_1__node_23 : BitVec 22
  g_tree_1__node_22 : BitVec 22
  g_tree_1__node_21 : BitVec 22
  g_tree_1__node_20 : BitVec 22
  g_tree_1__node_19 : BitVec 22
  g_tree_1__node_18 : BitVec 22
  g_tree_1__node_17 : BitVec 22
  g_tree_1__node_16 : BitVec 22
  g_tree_1__node_15 : BitVec 22
  g_tree_1__node_14 : BitVec 22
  g_tree_1__node_13 : BitVec 22
  g_tree_1__node_12 : BitVec 22
  g_tree_1__node_11 : BitVec 22
  g_tree_1__node_10 : BitVec 22
  g_tree_1__node_9 : BitVec 22
  g_tree_1__node_8 : BitVec 22
  g_tree_1__node_7 : BitVec 22
  g_tree_1__node_6 : BitVec 22
  g_tree_1__node_5 : BitVec 22
  g_tree_1__node_4 : BitVec 22
  g_tree_1__node_3 : BitVec 22
  g_tree_1__node_2 : BitVec 22
  g_tree_1__node_1 : BitVec 22
  g_tree_1__node_0 : BitVec 22
  mul_q_63 : BitVec 16
  mul_q_62 : BitVec 16
  mul_q_61 : BitVec 16
  mul_q_60 : BitVec 16
  mul_q_59 : BitVec 16
  mul_q_58 : BitVec 16
  mul_q_57 : BitVec 16
  mul_q_56 : BitVec 16
  mul_q_55 : BitVec 16
  mul_q_54 : BitVec 16
  mul_q_53 : BitVec 16
  mul_q_52 : BitVec 16
  mul_q_51 : BitVec 16
  mul_q_50 : BitVec 16
  mul_q_49 : BitVec 16
  mul_q_48 : BitVec 16
  mul_q_47 : BitVec 16
  mul_q_46 : BitVec 16
  mul_q_45 : BitVec 16
  mul_q_44 : BitVec 16
  mul_q_43 : BitVec 16
  mul_q_42 : BitVec 16
  mul_q_41 : BitVec 16
  mul_q_40 : BitVec 16
  mul_q_39 : BitVec 16
  mul_q_38 : BitVec 16
  mul_q_37 : BitVec 16
  mul_q_36 : BitVec 16
  mul_q_35 : BitVec 16
  mul_q_34 : BitVec 16
  mul_q_33 : BitVec 16
  mul_q_32 : BitVec 16
  mul_q_31 : BitVec 16
  mul_q_30 : BitVec 16
  mul_q_29 : BitVec 16
  mul_q_28 : BitVec 16
  mul_q_27 : BitVec 16
  mul_q_26 : BitVec 16
  mul_q_25 : BitVec 16
  mul_q_24 : BitVec 16
  mul_q_23 : BitVec 16
  mul_q_22 : BitVec 16
  mul_q_21 : BitVec 16
  mul_q_20 : BitVec 16
  mul_q_19 : BitVec 16
  mul_q_18 : BitVec 16
  mul_q_17 : BitVec 16
  mul_q_16 : BitVec 16
  mul_q_15 : BitVec 16
  mul_q_14 : BitVec 16
  mul_q_13 : BitVec 16
  mul_q_12 : BitVec 16
  mul_q_11 : BitVec 16
  mul_q_10 : BitVec 16
  mul_q_9 : BitVec 16
  mul_q_8 : BitVec 16
  mul_q_7 : BitVec 16
  mul_q_6 : BitVec 16
  mul_q_5 : BitVec 16
  mul_q_4 : BitVec 16
  mul_q_3 : BitVec 16
  mul_q_2 : BitVec 16
  mul_q_1 : BitVec 16
  mul_q_0 : BitVec 16
  b_q : BitVec 256
  a_q : BitVec 512

@[rtl_simp] def g_pad_out_pad_3 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_pad_out_pad_3 (const 22 0))
@[rtl_simp] def vld_sr (s : St) (i : In) : BitVec 12 :=
  (Btor.ite i.rst_n s.vld_sr (const 12 0))
@[rtl_simp] def vld_o (s : St) (i : In) : BitVec 1 :=
  (slice 1 11 11 (vld_sr s i))
@[rtl_simp] def g_pad_out_pad_2 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_pad_out_pad_2 (const 22 0))
@[rtl_simp] def g_pad_out_pad_1 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_pad_out_pad_1 (const 22 0))
@[rtl_simp] def g_pad_out_pad_0 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_pad_out_pad_0 (const 22 0))
@[rtl_simp] def tree_out (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.tree_out (const 22 0))
@[rtl_simp] def g_tree_5__node_1 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_5__node_1 (const 22 0))
@[rtl_simp] def g_tree_5__node_0 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_5__node_0 (const 22 0))
@[rtl_simp] def g_tree_4__node_3 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_4__node_3 (const 22 0))
@[rtl_simp] def g_tree_4__node_2 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_4__node_2 (const 22 0))
@[rtl_simp] def g_tree_4__node_1 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_4__node_1 (const 22 0))
@[rtl_simp] def g_tree_4__node_0 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_4__node_0 (const 22 0))
@[rtl_simp] def g_tree_3__node_7 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_3__node_7 (const 22 0))
@[rtl_simp] def g_tree_3__node_6 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_3__node_6 (const 22 0))
@[rtl_simp] def g_tree_3__node_5 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_3__node_5 (const 22 0))
@[rtl_simp] def g_tree_3__node_4 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_3__node_4 (const 22 0))
@[rtl_simp] def g_tree_3__node_3 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_3__node_3 (const 22 0))
@[rtl_simp] def g_tree_3__node_2 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_3__node_2 (const 22 0))
@[rtl_simp] def g_tree_3__node_1 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_3__node_1 (const 22 0))
@[rtl_simp] def g_tree_3__node_0 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_3__node_0 (const 22 0))
@[rtl_simp] def g_tree_2__node_15 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_15 (const 22 0))
@[rtl_simp] def g_tree_2__node_14 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_14 (const 22 0))
@[rtl_simp] def g_tree_2__node_13 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_13 (const 22 0))
@[rtl_simp] def g_tree_2__node_12 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_12 (const 22 0))
@[rtl_simp] def g_tree_2__node_11 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_11 (const 22 0))
@[rtl_simp] def g_tree_2__node_10 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_10 (const 22 0))
@[rtl_simp] def g_tree_2__node_9 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_9 (const 22 0))
@[rtl_simp] def g_tree_2__node_8 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_8 (const 22 0))
@[rtl_simp] def g_tree_2__node_7 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_7 (const 22 0))
@[rtl_simp] def g_tree_2__node_6 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_6 (const 22 0))
@[rtl_simp] def g_tree_2__node_5 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_5 (const 22 0))
@[rtl_simp] def g_tree_2__node_4 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_4 (const 22 0))
@[rtl_simp] def g_tree_2__node_3 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_3 (const 22 0))
@[rtl_simp] def g_tree_2__node_2 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_2 (const 22 0))
@[rtl_simp] def g_tree_2__node_1 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_1 (const 22 0))
@[rtl_simp] def g_tree_2__node_0 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_2__node_0 (const 22 0))
@[rtl_simp] def g_tree_1__node_31 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_31 (const 22 0))
@[rtl_simp] def g_tree_1__node_30 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_30 (const 22 0))
@[rtl_simp] def g_tree_1__node_29 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_29 (const 22 0))
@[rtl_simp] def g_tree_1__node_28 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_28 (const 22 0))
@[rtl_simp] def g_tree_1__node_27 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_27 (const 22 0))
@[rtl_simp] def g_tree_1__node_26 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_26 (const 22 0))
@[rtl_simp] def g_tree_1__node_25 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_25 (const 22 0))
@[rtl_simp] def g_tree_1__node_24 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_24 (const 22 0))
@[rtl_simp] def g_tree_1__node_23 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_23 (const 22 0))
@[rtl_simp] def g_tree_1__node_22 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_22 (const 22 0))
@[rtl_simp] def g_tree_1__node_21 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_21 (const 22 0))
@[rtl_simp] def g_tree_1__node_20 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_20 (const 22 0))
@[rtl_simp] def g_tree_1__node_19 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_19 (const 22 0))
@[rtl_simp] def g_tree_1__node_18 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_18 (const 22 0))
@[rtl_simp] def g_tree_1__node_17 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_17 (const 22 0))
@[rtl_simp] def g_tree_1__node_16 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_16 (const 22 0))
@[rtl_simp] def g_tree_1__node_15 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_15 (const 22 0))
@[rtl_simp] def g_tree_1__node_14 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_14 (const 22 0))
@[rtl_simp] def g_tree_1__node_13 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_13 (const 22 0))
@[rtl_simp] def g_tree_1__node_12 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_12 (const 22 0))
@[rtl_simp] def g_tree_1__node_11 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_11 (const 22 0))
@[rtl_simp] def g_tree_1__node_10 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_10 (const 22 0))
@[rtl_simp] def g_tree_1__node_9 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_9 (const 22 0))
@[rtl_simp] def g_tree_1__node_8 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_8 (const 22 0))
@[rtl_simp] def g_tree_1__node_7 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_7 (const 22 0))
@[rtl_simp] def g_tree_1__node_6 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_6 (const 22 0))
@[rtl_simp] def g_tree_1__node_5 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_5 (const 22 0))
@[rtl_simp] def g_tree_1__node_4 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_4 (const 22 0))
@[rtl_simp] def g_tree_1__node_3 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_3 (const 22 0))
@[rtl_simp] def g_tree_1__node_2 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_2 (const 22 0))
@[rtl_simp] def g_tree_1__node_1 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_1 (const 22 0))
@[rtl_simp] def g_tree_1__node_0 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n s.g_tree_1__node_0 (const 22 0))
@[rtl_simp] def mul_q_63 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_63 (const 16 0))
@[rtl_simp] def mul_q_62 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_62 (const 16 0))
@[rtl_simp] def mul_q_61 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_61 (const 16 0))
@[rtl_simp] def mul_q_60 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_60 (const 16 0))
@[rtl_simp] def mul_q_59 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_59 (const 16 0))
@[rtl_simp] def mul_q_58 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_58 (const 16 0))
@[rtl_simp] def mul_q_57 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_57 (const 16 0))
@[rtl_simp] def mul_q_56 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_56 (const 16 0))
@[rtl_simp] def mul_q_55 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_55 (const 16 0))
@[rtl_simp] def mul_q_54 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_54 (const 16 0))
@[rtl_simp] def mul_q_53 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_53 (const 16 0))
@[rtl_simp] def mul_q_52 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_52 (const 16 0))
@[rtl_simp] def mul_q_51 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_51 (const 16 0))
@[rtl_simp] def mul_q_50 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_50 (const 16 0))
@[rtl_simp] def mul_q_49 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_49 (const 16 0))
@[rtl_simp] def mul_q_48 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_48 (const 16 0))
@[rtl_simp] def mul_q_47 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_47 (const 16 0))
@[rtl_simp] def mul_q_46 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_46 (const 16 0))
@[rtl_simp] def mul_q_45 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_45 (const 16 0))
@[rtl_simp] def mul_q_44 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_44 (const 16 0))
@[rtl_simp] def mul_q_43 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_43 (const 16 0))
@[rtl_simp] def mul_q_42 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_42 (const 16 0))
@[rtl_simp] def mul_q_41 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_41 (const 16 0))
@[rtl_simp] def mul_q_40 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_40 (const 16 0))
@[rtl_simp] def mul_q_39 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_39 (const 16 0))
@[rtl_simp] def mul_q_38 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_38 (const 16 0))
@[rtl_simp] def mul_q_37 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_37 (const 16 0))
@[rtl_simp] def mul_q_36 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_36 (const 16 0))
@[rtl_simp] def mul_q_35 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_35 (const 16 0))
@[rtl_simp] def mul_q_34 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_34 (const 16 0))
@[rtl_simp] def mul_q_33 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_33 (const 16 0))
@[rtl_simp] def mul_q_32 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_32 (const 16 0))
@[rtl_simp] def mul_q_31 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_31 (const 16 0))
@[rtl_simp] def mul_q_30 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_30 (const 16 0))
@[rtl_simp] def mul_q_29 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_29 (const 16 0))
@[rtl_simp] def mul_q_28 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_28 (const 16 0))
@[rtl_simp] def mul_q_27 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_27 (const 16 0))
@[rtl_simp] def mul_q_26 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_26 (const 16 0))
@[rtl_simp] def mul_q_25 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_25 (const 16 0))
@[rtl_simp] def mul_q_24 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_24 (const 16 0))
@[rtl_simp] def mul_q_23 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_23 (const 16 0))
@[rtl_simp] def mul_q_22 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_22 (const 16 0))
@[rtl_simp] def mul_q_21 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_21 (const 16 0))
@[rtl_simp] def mul_q_20 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_20 (const 16 0))
@[rtl_simp] def mul_q_19 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_19 (const 16 0))
@[rtl_simp] def mul_q_18 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_18 (const 16 0))
@[rtl_simp] def mul_q_17 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_17 (const 16 0))
@[rtl_simp] def mul_q_16 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_16 (const 16 0))
@[rtl_simp] def mul_q_15 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_15 (const 16 0))
@[rtl_simp] def mul_q_14 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_14 (const 16 0))
@[rtl_simp] def mul_q_13 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_13 (const 16 0))
@[rtl_simp] def mul_q_12 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_12 (const 16 0))
@[rtl_simp] def mul_q_11 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_11 (const 16 0))
@[rtl_simp] def mul_q_10 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_10 (const 16 0))
@[rtl_simp] def mul_q_9 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_9 (const 16 0))
@[rtl_simp] def mul_q_8 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_8 (const 16 0))
@[rtl_simp] def mul_q_7 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_7 (const 16 0))
@[rtl_simp] def mul_q_6 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_6 (const 16 0))
@[rtl_simp] def mul_q_5 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_5 (const 16 0))
@[rtl_simp] def mul_q_4 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_4 (const 16 0))
@[rtl_simp] def mul_q_3 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_3 (const 16 0))
@[rtl_simp] def mul_q_2 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_2 (const 16 0))
@[rtl_simp] def mul_q_1 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_1 (const 16 0))
@[rtl_simp] def mul_q_0 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n s.mul_q_0 (const 16 0))
@[rtl_simp] def tree_lv0_63 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_63 s i)) (concat 21 (slice 1 15 15 (mul_q_63 s i)) (concat 20 (slice 1 15 15 (mul_q_63 s i)) (concat 19 (slice 1 15 15 (mul_q_63 s i)) (concat 18 (slice 1 15 15 (mul_q_63 s i)) (concat 17 (slice 1 15 15 (mul_q_63 s i)) (mul_q_63 s i)))))))
@[rtl_simp] def tree_lv0_62 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_62 s i)) (concat 21 (slice 1 15 15 (mul_q_62 s i)) (concat 20 (slice 1 15 15 (mul_q_62 s i)) (concat 19 (slice 1 15 15 (mul_q_62 s i)) (concat 18 (slice 1 15 15 (mul_q_62 s i)) (concat 17 (slice 1 15 15 (mul_q_62 s i)) (mul_q_62 s i)))))))
@[rtl_simp] def tree_lv0_61 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_61 s i)) (concat 21 (slice 1 15 15 (mul_q_61 s i)) (concat 20 (slice 1 15 15 (mul_q_61 s i)) (concat 19 (slice 1 15 15 (mul_q_61 s i)) (concat 18 (slice 1 15 15 (mul_q_61 s i)) (concat 17 (slice 1 15 15 (mul_q_61 s i)) (mul_q_61 s i)))))))
@[rtl_simp] def tree_lv0_60 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_60 s i)) (concat 21 (slice 1 15 15 (mul_q_60 s i)) (concat 20 (slice 1 15 15 (mul_q_60 s i)) (concat 19 (slice 1 15 15 (mul_q_60 s i)) (concat 18 (slice 1 15 15 (mul_q_60 s i)) (concat 17 (slice 1 15 15 (mul_q_60 s i)) (mul_q_60 s i)))))))
@[rtl_simp] def tree_lv0_59 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_59 s i)) (concat 21 (slice 1 15 15 (mul_q_59 s i)) (concat 20 (slice 1 15 15 (mul_q_59 s i)) (concat 19 (slice 1 15 15 (mul_q_59 s i)) (concat 18 (slice 1 15 15 (mul_q_59 s i)) (concat 17 (slice 1 15 15 (mul_q_59 s i)) (mul_q_59 s i)))))))
@[rtl_simp] def tree_lv0_58 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_58 s i)) (concat 21 (slice 1 15 15 (mul_q_58 s i)) (concat 20 (slice 1 15 15 (mul_q_58 s i)) (concat 19 (slice 1 15 15 (mul_q_58 s i)) (concat 18 (slice 1 15 15 (mul_q_58 s i)) (concat 17 (slice 1 15 15 (mul_q_58 s i)) (mul_q_58 s i)))))))
@[rtl_simp] def tree_lv0_57 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_57 s i)) (concat 21 (slice 1 15 15 (mul_q_57 s i)) (concat 20 (slice 1 15 15 (mul_q_57 s i)) (concat 19 (slice 1 15 15 (mul_q_57 s i)) (concat 18 (slice 1 15 15 (mul_q_57 s i)) (concat 17 (slice 1 15 15 (mul_q_57 s i)) (mul_q_57 s i)))))))
@[rtl_simp] def tree_lv0_56 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_56 s i)) (concat 21 (slice 1 15 15 (mul_q_56 s i)) (concat 20 (slice 1 15 15 (mul_q_56 s i)) (concat 19 (slice 1 15 15 (mul_q_56 s i)) (concat 18 (slice 1 15 15 (mul_q_56 s i)) (concat 17 (slice 1 15 15 (mul_q_56 s i)) (mul_q_56 s i)))))))
@[rtl_simp] def tree_lv0_55 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_55 s i)) (concat 21 (slice 1 15 15 (mul_q_55 s i)) (concat 20 (slice 1 15 15 (mul_q_55 s i)) (concat 19 (slice 1 15 15 (mul_q_55 s i)) (concat 18 (slice 1 15 15 (mul_q_55 s i)) (concat 17 (slice 1 15 15 (mul_q_55 s i)) (mul_q_55 s i)))))))
@[rtl_simp] def tree_lv0_54 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_54 s i)) (concat 21 (slice 1 15 15 (mul_q_54 s i)) (concat 20 (slice 1 15 15 (mul_q_54 s i)) (concat 19 (slice 1 15 15 (mul_q_54 s i)) (concat 18 (slice 1 15 15 (mul_q_54 s i)) (concat 17 (slice 1 15 15 (mul_q_54 s i)) (mul_q_54 s i)))))))
@[rtl_simp] def tree_lv0_53 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_53 s i)) (concat 21 (slice 1 15 15 (mul_q_53 s i)) (concat 20 (slice 1 15 15 (mul_q_53 s i)) (concat 19 (slice 1 15 15 (mul_q_53 s i)) (concat 18 (slice 1 15 15 (mul_q_53 s i)) (concat 17 (slice 1 15 15 (mul_q_53 s i)) (mul_q_53 s i)))))))
@[rtl_simp] def tree_lv0_52 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_52 s i)) (concat 21 (slice 1 15 15 (mul_q_52 s i)) (concat 20 (slice 1 15 15 (mul_q_52 s i)) (concat 19 (slice 1 15 15 (mul_q_52 s i)) (concat 18 (slice 1 15 15 (mul_q_52 s i)) (concat 17 (slice 1 15 15 (mul_q_52 s i)) (mul_q_52 s i)))))))
@[rtl_simp] def tree_lv0_51 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_51 s i)) (concat 21 (slice 1 15 15 (mul_q_51 s i)) (concat 20 (slice 1 15 15 (mul_q_51 s i)) (concat 19 (slice 1 15 15 (mul_q_51 s i)) (concat 18 (slice 1 15 15 (mul_q_51 s i)) (concat 17 (slice 1 15 15 (mul_q_51 s i)) (mul_q_51 s i)))))))
@[rtl_simp] def tree_lv0_50 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_50 s i)) (concat 21 (slice 1 15 15 (mul_q_50 s i)) (concat 20 (slice 1 15 15 (mul_q_50 s i)) (concat 19 (slice 1 15 15 (mul_q_50 s i)) (concat 18 (slice 1 15 15 (mul_q_50 s i)) (concat 17 (slice 1 15 15 (mul_q_50 s i)) (mul_q_50 s i)))))))
@[rtl_simp] def tree_lv0_49 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_49 s i)) (concat 21 (slice 1 15 15 (mul_q_49 s i)) (concat 20 (slice 1 15 15 (mul_q_49 s i)) (concat 19 (slice 1 15 15 (mul_q_49 s i)) (concat 18 (slice 1 15 15 (mul_q_49 s i)) (concat 17 (slice 1 15 15 (mul_q_49 s i)) (mul_q_49 s i)))))))
@[rtl_simp] def tree_lv0_48 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_48 s i)) (concat 21 (slice 1 15 15 (mul_q_48 s i)) (concat 20 (slice 1 15 15 (mul_q_48 s i)) (concat 19 (slice 1 15 15 (mul_q_48 s i)) (concat 18 (slice 1 15 15 (mul_q_48 s i)) (concat 17 (slice 1 15 15 (mul_q_48 s i)) (mul_q_48 s i)))))))
@[rtl_simp] def tree_lv0_47 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_47 s i)) (concat 21 (slice 1 15 15 (mul_q_47 s i)) (concat 20 (slice 1 15 15 (mul_q_47 s i)) (concat 19 (slice 1 15 15 (mul_q_47 s i)) (concat 18 (slice 1 15 15 (mul_q_47 s i)) (concat 17 (slice 1 15 15 (mul_q_47 s i)) (mul_q_47 s i)))))))
@[rtl_simp] def tree_lv0_46 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_46 s i)) (concat 21 (slice 1 15 15 (mul_q_46 s i)) (concat 20 (slice 1 15 15 (mul_q_46 s i)) (concat 19 (slice 1 15 15 (mul_q_46 s i)) (concat 18 (slice 1 15 15 (mul_q_46 s i)) (concat 17 (slice 1 15 15 (mul_q_46 s i)) (mul_q_46 s i)))))))
@[rtl_simp] def tree_lv0_45 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_45 s i)) (concat 21 (slice 1 15 15 (mul_q_45 s i)) (concat 20 (slice 1 15 15 (mul_q_45 s i)) (concat 19 (slice 1 15 15 (mul_q_45 s i)) (concat 18 (slice 1 15 15 (mul_q_45 s i)) (concat 17 (slice 1 15 15 (mul_q_45 s i)) (mul_q_45 s i)))))))
@[rtl_simp] def tree_lv0_44 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_44 s i)) (concat 21 (slice 1 15 15 (mul_q_44 s i)) (concat 20 (slice 1 15 15 (mul_q_44 s i)) (concat 19 (slice 1 15 15 (mul_q_44 s i)) (concat 18 (slice 1 15 15 (mul_q_44 s i)) (concat 17 (slice 1 15 15 (mul_q_44 s i)) (mul_q_44 s i)))))))
@[rtl_simp] def tree_lv0_43 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_43 s i)) (concat 21 (slice 1 15 15 (mul_q_43 s i)) (concat 20 (slice 1 15 15 (mul_q_43 s i)) (concat 19 (slice 1 15 15 (mul_q_43 s i)) (concat 18 (slice 1 15 15 (mul_q_43 s i)) (concat 17 (slice 1 15 15 (mul_q_43 s i)) (mul_q_43 s i)))))))
@[rtl_simp] def tree_lv0_42 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_42 s i)) (concat 21 (slice 1 15 15 (mul_q_42 s i)) (concat 20 (slice 1 15 15 (mul_q_42 s i)) (concat 19 (slice 1 15 15 (mul_q_42 s i)) (concat 18 (slice 1 15 15 (mul_q_42 s i)) (concat 17 (slice 1 15 15 (mul_q_42 s i)) (mul_q_42 s i)))))))
@[rtl_simp] def tree_lv0_41 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_41 s i)) (concat 21 (slice 1 15 15 (mul_q_41 s i)) (concat 20 (slice 1 15 15 (mul_q_41 s i)) (concat 19 (slice 1 15 15 (mul_q_41 s i)) (concat 18 (slice 1 15 15 (mul_q_41 s i)) (concat 17 (slice 1 15 15 (mul_q_41 s i)) (mul_q_41 s i)))))))
@[rtl_simp] def tree_lv0_40 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_40 s i)) (concat 21 (slice 1 15 15 (mul_q_40 s i)) (concat 20 (slice 1 15 15 (mul_q_40 s i)) (concat 19 (slice 1 15 15 (mul_q_40 s i)) (concat 18 (slice 1 15 15 (mul_q_40 s i)) (concat 17 (slice 1 15 15 (mul_q_40 s i)) (mul_q_40 s i)))))))
@[rtl_simp] def tree_lv0_39 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_39 s i)) (concat 21 (slice 1 15 15 (mul_q_39 s i)) (concat 20 (slice 1 15 15 (mul_q_39 s i)) (concat 19 (slice 1 15 15 (mul_q_39 s i)) (concat 18 (slice 1 15 15 (mul_q_39 s i)) (concat 17 (slice 1 15 15 (mul_q_39 s i)) (mul_q_39 s i)))))))
@[rtl_simp] def tree_lv0_38 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_38 s i)) (concat 21 (slice 1 15 15 (mul_q_38 s i)) (concat 20 (slice 1 15 15 (mul_q_38 s i)) (concat 19 (slice 1 15 15 (mul_q_38 s i)) (concat 18 (slice 1 15 15 (mul_q_38 s i)) (concat 17 (slice 1 15 15 (mul_q_38 s i)) (mul_q_38 s i)))))))
@[rtl_simp] def tree_lv0_37 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_37 s i)) (concat 21 (slice 1 15 15 (mul_q_37 s i)) (concat 20 (slice 1 15 15 (mul_q_37 s i)) (concat 19 (slice 1 15 15 (mul_q_37 s i)) (concat 18 (slice 1 15 15 (mul_q_37 s i)) (concat 17 (slice 1 15 15 (mul_q_37 s i)) (mul_q_37 s i)))))))
@[rtl_simp] def tree_lv0_36 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_36 s i)) (concat 21 (slice 1 15 15 (mul_q_36 s i)) (concat 20 (slice 1 15 15 (mul_q_36 s i)) (concat 19 (slice 1 15 15 (mul_q_36 s i)) (concat 18 (slice 1 15 15 (mul_q_36 s i)) (concat 17 (slice 1 15 15 (mul_q_36 s i)) (mul_q_36 s i)))))))
@[rtl_simp] def tree_lv0_35 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_35 s i)) (concat 21 (slice 1 15 15 (mul_q_35 s i)) (concat 20 (slice 1 15 15 (mul_q_35 s i)) (concat 19 (slice 1 15 15 (mul_q_35 s i)) (concat 18 (slice 1 15 15 (mul_q_35 s i)) (concat 17 (slice 1 15 15 (mul_q_35 s i)) (mul_q_35 s i)))))))
@[rtl_simp] def tree_lv0_34 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_34 s i)) (concat 21 (slice 1 15 15 (mul_q_34 s i)) (concat 20 (slice 1 15 15 (mul_q_34 s i)) (concat 19 (slice 1 15 15 (mul_q_34 s i)) (concat 18 (slice 1 15 15 (mul_q_34 s i)) (concat 17 (slice 1 15 15 (mul_q_34 s i)) (mul_q_34 s i)))))))
@[rtl_simp] def tree_lv0_33 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_33 s i)) (concat 21 (slice 1 15 15 (mul_q_33 s i)) (concat 20 (slice 1 15 15 (mul_q_33 s i)) (concat 19 (slice 1 15 15 (mul_q_33 s i)) (concat 18 (slice 1 15 15 (mul_q_33 s i)) (concat 17 (slice 1 15 15 (mul_q_33 s i)) (mul_q_33 s i)))))))
@[rtl_simp] def tree_lv0_32 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_32 s i)) (concat 21 (slice 1 15 15 (mul_q_32 s i)) (concat 20 (slice 1 15 15 (mul_q_32 s i)) (concat 19 (slice 1 15 15 (mul_q_32 s i)) (concat 18 (slice 1 15 15 (mul_q_32 s i)) (concat 17 (slice 1 15 15 (mul_q_32 s i)) (mul_q_32 s i)))))))
@[rtl_simp] def tree_lv0_31 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_31 s i)) (concat 21 (slice 1 15 15 (mul_q_31 s i)) (concat 20 (slice 1 15 15 (mul_q_31 s i)) (concat 19 (slice 1 15 15 (mul_q_31 s i)) (concat 18 (slice 1 15 15 (mul_q_31 s i)) (concat 17 (slice 1 15 15 (mul_q_31 s i)) (mul_q_31 s i)))))))
@[rtl_simp] def tree_lv0_30 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_30 s i)) (concat 21 (slice 1 15 15 (mul_q_30 s i)) (concat 20 (slice 1 15 15 (mul_q_30 s i)) (concat 19 (slice 1 15 15 (mul_q_30 s i)) (concat 18 (slice 1 15 15 (mul_q_30 s i)) (concat 17 (slice 1 15 15 (mul_q_30 s i)) (mul_q_30 s i)))))))
@[rtl_simp] def tree_lv0_29 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_29 s i)) (concat 21 (slice 1 15 15 (mul_q_29 s i)) (concat 20 (slice 1 15 15 (mul_q_29 s i)) (concat 19 (slice 1 15 15 (mul_q_29 s i)) (concat 18 (slice 1 15 15 (mul_q_29 s i)) (concat 17 (slice 1 15 15 (mul_q_29 s i)) (mul_q_29 s i)))))))
@[rtl_simp] def tree_lv0_28 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_28 s i)) (concat 21 (slice 1 15 15 (mul_q_28 s i)) (concat 20 (slice 1 15 15 (mul_q_28 s i)) (concat 19 (slice 1 15 15 (mul_q_28 s i)) (concat 18 (slice 1 15 15 (mul_q_28 s i)) (concat 17 (slice 1 15 15 (mul_q_28 s i)) (mul_q_28 s i)))))))
@[rtl_simp] def tree_lv0_27 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_27 s i)) (concat 21 (slice 1 15 15 (mul_q_27 s i)) (concat 20 (slice 1 15 15 (mul_q_27 s i)) (concat 19 (slice 1 15 15 (mul_q_27 s i)) (concat 18 (slice 1 15 15 (mul_q_27 s i)) (concat 17 (slice 1 15 15 (mul_q_27 s i)) (mul_q_27 s i)))))))
@[rtl_simp] def tree_lv0_26 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_26 s i)) (concat 21 (slice 1 15 15 (mul_q_26 s i)) (concat 20 (slice 1 15 15 (mul_q_26 s i)) (concat 19 (slice 1 15 15 (mul_q_26 s i)) (concat 18 (slice 1 15 15 (mul_q_26 s i)) (concat 17 (slice 1 15 15 (mul_q_26 s i)) (mul_q_26 s i)))))))
@[rtl_simp] def tree_lv0_25 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_25 s i)) (concat 21 (slice 1 15 15 (mul_q_25 s i)) (concat 20 (slice 1 15 15 (mul_q_25 s i)) (concat 19 (slice 1 15 15 (mul_q_25 s i)) (concat 18 (slice 1 15 15 (mul_q_25 s i)) (concat 17 (slice 1 15 15 (mul_q_25 s i)) (mul_q_25 s i)))))))
@[rtl_simp] def tree_lv0_24 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_24 s i)) (concat 21 (slice 1 15 15 (mul_q_24 s i)) (concat 20 (slice 1 15 15 (mul_q_24 s i)) (concat 19 (slice 1 15 15 (mul_q_24 s i)) (concat 18 (slice 1 15 15 (mul_q_24 s i)) (concat 17 (slice 1 15 15 (mul_q_24 s i)) (mul_q_24 s i)))))))
@[rtl_simp] def tree_lv0_23 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_23 s i)) (concat 21 (slice 1 15 15 (mul_q_23 s i)) (concat 20 (slice 1 15 15 (mul_q_23 s i)) (concat 19 (slice 1 15 15 (mul_q_23 s i)) (concat 18 (slice 1 15 15 (mul_q_23 s i)) (concat 17 (slice 1 15 15 (mul_q_23 s i)) (mul_q_23 s i)))))))
@[rtl_simp] def tree_lv0_22 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_22 s i)) (concat 21 (slice 1 15 15 (mul_q_22 s i)) (concat 20 (slice 1 15 15 (mul_q_22 s i)) (concat 19 (slice 1 15 15 (mul_q_22 s i)) (concat 18 (slice 1 15 15 (mul_q_22 s i)) (concat 17 (slice 1 15 15 (mul_q_22 s i)) (mul_q_22 s i)))))))
@[rtl_simp] def tree_lv0_21 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_21 s i)) (concat 21 (slice 1 15 15 (mul_q_21 s i)) (concat 20 (slice 1 15 15 (mul_q_21 s i)) (concat 19 (slice 1 15 15 (mul_q_21 s i)) (concat 18 (slice 1 15 15 (mul_q_21 s i)) (concat 17 (slice 1 15 15 (mul_q_21 s i)) (mul_q_21 s i)))))))
@[rtl_simp] def tree_lv0_20 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_20 s i)) (concat 21 (slice 1 15 15 (mul_q_20 s i)) (concat 20 (slice 1 15 15 (mul_q_20 s i)) (concat 19 (slice 1 15 15 (mul_q_20 s i)) (concat 18 (slice 1 15 15 (mul_q_20 s i)) (concat 17 (slice 1 15 15 (mul_q_20 s i)) (mul_q_20 s i)))))))
@[rtl_simp] def tree_lv0_19 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_19 s i)) (concat 21 (slice 1 15 15 (mul_q_19 s i)) (concat 20 (slice 1 15 15 (mul_q_19 s i)) (concat 19 (slice 1 15 15 (mul_q_19 s i)) (concat 18 (slice 1 15 15 (mul_q_19 s i)) (concat 17 (slice 1 15 15 (mul_q_19 s i)) (mul_q_19 s i)))))))
@[rtl_simp] def tree_lv0_18 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_18 s i)) (concat 21 (slice 1 15 15 (mul_q_18 s i)) (concat 20 (slice 1 15 15 (mul_q_18 s i)) (concat 19 (slice 1 15 15 (mul_q_18 s i)) (concat 18 (slice 1 15 15 (mul_q_18 s i)) (concat 17 (slice 1 15 15 (mul_q_18 s i)) (mul_q_18 s i)))))))
@[rtl_simp] def tree_lv0_17 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_17 s i)) (concat 21 (slice 1 15 15 (mul_q_17 s i)) (concat 20 (slice 1 15 15 (mul_q_17 s i)) (concat 19 (slice 1 15 15 (mul_q_17 s i)) (concat 18 (slice 1 15 15 (mul_q_17 s i)) (concat 17 (slice 1 15 15 (mul_q_17 s i)) (mul_q_17 s i)))))))
@[rtl_simp] def tree_lv0_16 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_16 s i)) (concat 21 (slice 1 15 15 (mul_q_16 s i)) (concat 20 (slice 1 15 15 (mul_q_16 s i)) (concat 19 (slice 1 15 15 (mul_q_16 s i)) (concat 18 (slice 1 15 15 (mul_q_16 s i)) (concat 17 (slice 1 15 15 (mul_q_16 s i)) (mul_q_16 s i)))))))
@[rtl_simp] def tree_lv0_15 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_15 s i)) (concat 21 (slice 1 15 15 (mul_q_15 s i)) (concat 20 (slice 1 15 15 (mul_q_15 s i)) (concat 19 (slice 1 15 15 (mul_q_15 s i)) (concat 18 (slice 1 15 15 (mul_q_15 s i)) (concat 17 (slice 1 15 15 (mul_q_15 s i)) (mul_q_15 s i)))))))
@[rtl_simp] def tree_lv0_14 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_14 s i)) (concat 21 (slice 1 15 15 (mul_q_14 s i)) (concat 20 (slice 1 15 15 (mul_q_14 s i)) (concat 19 (slice 1 15 15 (mul_q_14 s i)) (concat 18 (slice 1 15 15 (mul_q_14 s i)) (concat 17 (slice 1 15 15 (mul_q_14 s i)) (mul_q_14 s i)))))))
@[rtl_simp] def tree_lv0_13 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_13 s i)) (concat 21 (slice 1 15 15 (mul_q_13 s i)) (concat 20 (slice 1 15 15 (mul_q_13 s i)) (concat 19 (slice 1 15 15 (mul_q_13 s i)) (concat 18 (slice 1 15 15 (mul_q_13 s i)) (concat 17 (slice 1 15 15 (mul_q_13 s i)) (mul_q_13 s i)))))))
@[rtl_simp] def tree_lv0_12 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_12 s i)) (concat 21 (slice 1 15 15 (mul_q_12 s i)) (concat 20 (slice 1 15 15 (mul_q_12 s i)) (concat 19 (slice 1 15 15 (mul_q_12 s i)) (concat 18 (slice 1 15 15 (mul_q_12 s i)) (concat 17 (slice 1 15 15 (mul_q_12 s i)) (mul_q_12 s i)))))))
@[rtl_simp] def tree_lv0_11 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_11 s i)) (concat 21 (slice 1 15 15 (mul_q_11 s i)) (concat 20 (slice 1 15 15 (mul_q_11 s i)) (concat 19 (slice 1 15 15 (mul_q_11 s i)) (concat 18 (slice 1 15 15 (mul_q_11 s i)) (concat 17 (slice 1 15 15 (mul_q_11 s i)) (mul_q_11 s i)))))))
@[rtl_simp] def tree_lv0_10 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_10 s i)) (concat 21 (slice 1 15 15 (mul_q_10 s i)) (concat 20 (slice 1 15 15 (mul_q_10 s i)) (concat 19 (slice 1 15 15 (mul_q_10 s i)) (concat 18 (slice 1 15 15 (mul_q_10 s i)) (concat 17 (slice 1 15 15 (mul_q_10 s i)) (mul_q_10 s i)))))))
@[rtl_simp] def tree_lv0_9 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_9 s i)) (concat 21 (slice 1 15 15 (mul_q_9 s i)) (concat 20 (slice 1 15 15 (mul_q_9 s i)) (concat 19 (slice 1 15 15 (mul_q_9 s i)) (concat 18 (slice 1 15 15 (mul_q_9 s i)) (concat 17 (slice 1 15 15 (mul_q_9 s i)) (mul_q_9 s i)))))))
@[rtl_simp] def tree_lv0_8 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_8 s i)) (concat 21 (slice 1 15 15 (mul_q_8 s i)) (concat 20 (slice 1 15 15 (mul_q_8 s i)) (concat 19 (slice 1 15 15 (mul_q_8 s i)) (concat 18 (slice 1 15 15 (mul_q_8 s i)) (concat 17 (slice 1 15 15 (mul_q_8 s i)) (mul_q_8 s i)))))))
@[rtl_simp] def tree_lv0_7 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_7 s i)) (concat 21 (slice 1 15 15 (mul_q_7 s i)) (concat 20 (slice 1 15 15 (mul_q_7 s i)) (concat 19 (slice 1 15 15 (mul_q_7 s i)) (concat 18 (slice 1 15 15 (mul_q_7 s i)) (concat 17 (slice 1 15 15 (mul_q_7 s i)) (mul_q_7 s i)))))))
@[rtl_simp] def tree_lv0_6 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_6 s i)) (concat 21 (slice 1 15 15 (mul_q_6 s i)) (concat 20 (slice 1 15 15 (mul_q_6 s i)) (concat 19 (slice 1 15 15 (mul_q_6 s i)) (concat 18 (slice 1 15 15 (mul_q_6 s i)) (concat 17 (slice 1 15 15 (mul_q_6 s i)) (mul_q_6 s i)))))))
@[rtl_simp] def tree_lv0_5 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_5 s i)) (concat 21 (slice 1 15 15 (mul_q_5 s i)) (concat 20 (slice 1 15 15 (mul_q_5 s i)) (concat 19 (slice 1 15 15 (mul_q_5 s i)) (concat 18 (slice 1 15 15 (mul_q_5 s i)) (concat 17 (slice 1 15 15 (mul_q_5 s i)) (mul_q_5 s i)))))))
@[rtl_simp] def tree_lv0_4 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_4 s i)) (concat 21 (slice 1 15 15 (mul_q_4 s i)) (concat 20 (slice 1 15 15 (mul_q_4 s i)) (concat 19 (slice 1 15 15 (mul_q_4 s i)) (concat 18 (slice 1 15 15 (mul_q_4 s i)) (concat 17 (slice 1 15 15 (mul_q_4 s i)) (mul_q_4 s i)))))))
@[rtl_simp] def tree_lv0_3 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_3 s i)) (concat 21 (slice 1 15 15 (mul_q_3 s i)) (concat 20 (slice 1 15 15 (mul_q_3 s i)) (concat 19 (slice 1 15 15 (mul_q_3 s i)) (concat 18 (slice 1 15 15 (mul_q_3 s i)) (concat 17 (slice 1 15 15 (mul_q_3 s i)) (mul_q_3 s i)))))))
@[rtl_simp] def tree_lv0_2 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_2 s i)) (concat 21 (slice 1 15 15 (mul_q_2 s i)) (concat 20 (slice 1 15 15 (mul_q_2 s i)) (concat 19 (slice 1 15 15 (mul_q_2 s i)) (concat 18 (slice 1 15 15 (mul_q_2 s i)) (concat 17 (slice 1 15 15 (mul_q_2 s i)) (mul_q_2 s i)))))))
@[rtl_simp] def tree_lv0_1 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_1 s i)) (concat 21 (slice 1 15 15 (mul_q_1 s i)) (concat 20 (slice 1 15 15 (mul_q_1 s i)) (concat 19 (slice 1 15 15 (mul_q_1 s i)) (concat 18 (slice 1 15 15 (mul_q_1 s i)) (concat 17 (slice 1 15 15 (mul_q_1 s i)) (mul_q_1 s i)))))))
@[rtl_simp] def tree_lv0_0 (s : St) (i : In) : BitVec 22 :=
  (concat 22 (slice 1 15 15 (mul_q_0 s i)) (concat 21 (slice 1 15 15 (mul_q_0 s i)) (concat 20 (slice 1 15 15 (mul_q_0 s i)) (concat 19 (slice 1 15 15 (mul_q_0 s i)) (concat 18 (slice 1 15 15 (mul_q_0 s i)) (concat 17 (slice 1 15 15 (mul_q_0 s i)) (mul_q_0 s i)))))))
@[rtl_simp] def b_q (s : St) (i : In) : BitVec 256 :=
  (Btor.ite i.rst_n s.b_q (const 256 0))
@[rtl_simp] def g_mul_63__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 255 255 (b_q s i)) (concat 7 (slice 1 255 255 (b_q s i)) (concat 6 (slice 1 255 255 (b_q s i)) (concat 5 (slice 1 255 255 (b_q s i)) (slice 4 255 252 (b_q s i))))))
@[rtl_simp] def g_mul_63__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 255 252 (b_q s i))
@[rtl_simp] def a_q (s : St) (i : In) : BitVec 512 :=
  (Btor.ite i.rst_n s.a_q (const 512 0))
@[rtl_simp] def g_mul_63__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 511 504 (a_q s i))
@[rtl_simp] def g_mul_62__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 251 251 (b_q s i)) (concat 7 (slice 1 251 251 (b_q s i)) (concat 6 (slice 1 251 251 (b_q s i)) (concat 5 (slice 1 251 251 (b_q s i)) (slice 4 251 248 (b_q s i))))))
@[rtl_simp] def g_mul_62__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 251 248 (b_q s i))
@[rtl_simp] def g_mul_62__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 503 496 (a_q s i))
@[rtl_simp] def g_mul_61__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 247 247 (b_q s i)) (concat 7 (slice 1 247 247 (b_q s i)) (concat 6 (slice 1 247 247 (b_q s i)) (concat 5 (slice 1 247 247 (b_q s i)) (slice 4 247 244 (b_q s i))))))
@[rtl_simp] def g_mul_61__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 247 244 (b_q s i))
@[rtl_simp] def g_mul_61__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 495 488 (a_q s i))
@[rtl_simp] def g_mul_60__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 243 243 (b_q s i)) (concat 7 (slice 1 243 243 (b_q s i)) (concat 6 (slice 1 243 243 (b_q s i)) (concat 5 (slice 1 243 243 (b_q s i)) (slice 4 243 240 (b_q s i))))))
@[rtl_simp] def g_mul_60__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 243 240 (b_q s i))
@[rtl_simp] def g_mul_60__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 487 480 (a_q s i))
@[rtl_simp] def g_mul_59__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 239 239 (b_q s i)) (concat 7 (slice 1 239 239 (b_q s i)) (concat 6 (slice 1 239 239 (b_q s i)) (concat 5 (slice 1 239 239 (b_q s i)) (slice 4 239 236 (b_q s i))))))
@[rtl_simp] def g_mul_59__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 239 236 (b_q s i))
@[rtl_simp] def g_mul_59__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 479 472 (a_q s i))
@[rtl_simp] def g_mul_58__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 235 235 (b_q s i)) (concat 7 (slice 1 235 235 (b_q s i)) (concat 6 (slice 1 235 235 (b_q s i)) (concat 5 (slice 1 235 235 (b_q s i)) (slice 4 235 232 (b_q s i))))))
@[rtl_simp] def g_mul_58__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 235 232 (b_q s i))
@[rtl_simp] def g_mul_58__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 471 464 (a_q s i))
@[rtl_simp] def g_mul_57__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 231 231 (b_q s i)) (concat 7 (slice 1 231 231 (b_q s i)) (concat 6 (slice 1 231 231 (b_q s i)) (concat 5 (slice 1 231 231 (b_q s i)) (slice 4 231 228 (b_q s i))))))
@[rtl_simp] def g_mul_57__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 231 228 (b_q s i))
@[rtl_simp] def g_mul_57__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 463 456 (a_q s i))
@[rtl_simp] def g_mul_56__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 227 227 (b_q s i)) (concat 7 (slice 1 227 227 (b_q s i)) (concat 6 (slice 1 227 227 (b_q s i)) (concat 5 (slice 1 227 227 (b_q s i)) (slice 4 227 224 (b_q s i))))))
@[rtl_simp] def g_mul_56__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 227 224 (b_q s i))
@[rtl_simp] def g_mul_56__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 455 448 (a_q s i))
@[rtl_simp] def g_mul_55__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 223 223 (b_q s i)) (concat 7 (slice 1 223 223 (b_q s i)) (concat 6 (slice 1 223 223 (b_q s i)) (concat 5 (slice 1 223 223 (b_q s i)) (slice 4 223 220 (b_q s i))))))
@[rtl_simp] def g_mul_55__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 223 220 (b_q s i))
@[rtl_simp] def g_mul_55__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 447 440 (a_q s i))
@[rtl_simp] def g_mul_54__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 219 219 (b_q s i)) (concat 7 (slice 1 219 219 (b_q s i)) (concat 6 (slice 1 219 219 (b_q s i)) (concat 5 (slice 1 219 219 (b_q s i)) (slice 4 219 216 (b_q s i))))))
@[rtl_simp] def g_mul_54__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 219 216 (b_q s i))
@[rtl_simp] def g_mul_54__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 439 432 (a_q s i))
@[rtl_simp] def g_mul_53__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 215 215 (b_q s i)) (concat 7 (slice 1 215 215 (b_q s i)) (concat 6 (slice 1 215 215 (b_q s i)) (concat 5 (slice 1 215 215 (b_q s i)) (slice 4 215 212 (b_q s i))))))
@[rtl_simp] def g_mul_53__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 215 212 (b_q s i))
@[rtl_simp] def g_mul_53__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 431 424 (a_q s i))
@[rtl_simp] def g_mul_52__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 211 211 (b_q s i)) (concat 7 (slice 1 211 211 (b_q s i)) (concat 6 (slice 1 211 211 (b_q s i)) (concat 5 (slice 1 211 211 (b_q s i)) (slice 4 211 208 (b_q s i))))))
@[rtl_simp] def g_mul_52__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 211 208 (b_q s i))
@[rtl_simp] def g_mul_52__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 423 416 (a_q s i))
@[rtl_simp] def g_mul_51__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 207 207 (b_q s i)) (concat 7 (slice 1 207 207 (b_q s i)) (concat 6 (slice 1 207 207 (b_q s i)) (concat 5 (slice 1 207 207 (b_q s i)) (slice 4 207 204 (b_q s i))))))
@[rtl_simp] def g_mul_51__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 207 204 (b_q s i))
@[rtl_simp] def g_mul_51__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 415 408 (a_q s i))
@[rtl_simp] def g_mul_50__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 203 203 (b_q s i)) (concat 7 (slice 1 203 203 (b_q s i)) (concat 6 (slice 1 203 203 (b_q s i)) (concat 5 (slice 1 203 203 (b_q s i)) (slice 4 203 200 (b_q s i))))))
@[rtl_simp] def g_mul_50__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 203 200 (b_q s i))
@[rtl_simp] def g_mul_50__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 407 400 (a_q s i))
@[rtl_simp] def g_mul_49__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 199 199 (b_q s i)) (concat 7 (slice 1 199 199 (b_q s i)) (concat 6 (slice 1 199 199 (b_q s i)) (concat 5 (slice 1 199 199 (b_q s i)) (slice 4 199 196 (b_q s i))))))
@[rtl_simp] def g_mul_49__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 199 196 (b_q s i))
@[rtl_simp] def g_mul_49__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 399 392 (a_q s i))
@[rtl_simp] def g_mul_48__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 195 195 (b_q s i)) (concat 7 (slice 1 195 195 (b_q s i)) (concat 6 (slice 1 195 195 (b_q s i)) (concat 5 (slice 1 195 195 (b_q s i)) (slice 4 195 192 (b_q s i))))))
@[rtl_simp] def g_mul_48__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 195 192 (b_q s i))
@[rtl_simp] def g_mul_48__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 391 384 (a_q s i))
@[rtl_simp] def g_mul_47__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 191 191 (b_q s i)) (concat 7 (slice 1 191 191 (b_q s i)) (concat 6 (slice 1 191 191 (b_q s i)) (concat 5 (slice 1 191 191 (b_q s i)) (slice 4 191 188 (b_q s i))))))
@[rtl_simp] def g_mul_47__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 191 188 (b_q s i))
@[rtl_simp] def g_mul_47__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 383 376 (a_q s i))
@[rtl_simp] def g_mul_46__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 187 187 (b_q s i)) (concat 7 (slice 1 187 187 (b_q s i)) (concat 6 (slice 1 187 187 (b_q s i)) (concat 5 (slice 1 187 187 (b_q s i)) (slice 4 187 184 (b_q s i))))))
@[rtl_simp] def g_mul_46__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 187 184 (b_q s i))
@[rtl_simp] def g_mul_46__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 375 368 (a_q s i))
@[rtl_simp] def g_mul_45__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 183 183 (b_q s i)) (concat 7 (slice 1 183 183 (b_q s i)) (concat 6 (slice 1 183 183 (b_q s i)) (concat 5 (slice 1 183 183 (b_q s i)) (slice 4 183 180 (b_q s i))))))
@[rtl_simp] def g_mul_45__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 183 180 (b_q s i))
@[rtl_simp] def g_mul_45__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 367 360 (a_q s i))
@[rtl_simp] def g_mul_44__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 179 179 (b_q s i)) (concat 7 (slice 1 179 179 (b_q s i)) (concat 6 (slice 1 179 179 (b_q s i)) (concat 5 (slice 1 179 179 (b_q s i)) (slice 4 179 176 (b_q s i))))))
@[rtl_simp] def g_mul_44__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 179 176 (b_q s i))
@[rtl_simp] def g_mul_44__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 359 352 (a_q s i))
@[rtl_simp] def g_mul_43__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 175 175 (b_q s i)) (concat 7 (slice 1 175 175 (b_q s i)) (concat 6 (slice 1 175 175 (b_q s i)) (concat 5 (slice 1 175 175 (b_q s i)) (slice 4 175 172 (b_q s i))))))
@[rtl_simp] def g_mul_43__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 175 172 (b_q s i))
@[rtl_simp] def g_mul_43__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 351 344 (a_q s i))
@[rtl_simp] def g_mul_42__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 171 171 (b_q s i)) (concat 7 (slice 1 171 171 (b_q s i)) (concat 6 (slice 1 171 171 (b_q s i)) (concat 5 (slice 1 171 171 (b_q s i)) (slice 4 171 168 (b_q s i))))))
@[rtl_simp] def g_mul_42__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 171 168 (b_q s i))
@[rtl_simp] def g_mul_42__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 343 336 (a_q s i))
@[rtl_simp] def g_mul_41__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 167 167 (b_q s i)) (concat 7 (slice 1 167 167 (b_q s i)) (concat 6 (slice 1 167 167 (b_q s i)) (concat 5 (slice 1 167 167 (b_q s i)) (slice 4 167 164 (b_q s i))))))
@[rtl_simp] def g_mul_41__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 167 164 (b_q s i))
@[rtl_simp] def g_mul_41__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 335 328 (a_q s i))
@[rtl_simp] def g_mul_40__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 163 163 (b_q s i)) (concat 7 (slice 1 163 163 (b_q s i)) (concat 6 (slice 1 163 163 (b_q s i)) (concat 5 (slice 1 163 163 (b_q s i)) (slice 4 163 160 (b_q s i))))))
@[rtl_simp] def g_mul_40__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 163 160 (b_q s i))
@[rtl_simp] def g_mul_40__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 327 320 (a_q s i))
@[rtl_simp] def g_mul_39__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 159 159 (b_q s i)) (concat 7 (slice 1 159 159 (b_q s i)) (concat 6 (slice 1 159 159 (b_q s i)) (concat 5 (slice 1 159 159 (b_q s i)) (slice 4 159 156 (b_q s i))))))
@[rtl_simp] def g_mul_39__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 159 156 (b_q s i))
@[rtl_simp] def g_mul_39__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 319 312 (a_q s i))
@[rtl_simp] def g_mul_38__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 155 155 (b_q s i)) (concat 7 (slice 1 155 155 (b_q s i)) (concat 6 (slice 1 155 155 (b_q s i)) (concat 5 (slice 1 155 155 (b_q s i)) (slice 4 155 152 (b_q s i))))))
@[rtl_simp] def g_mul_38__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 155 152 (b_q s i))
@[rtl_simp] def g_mul_38__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 311 304 (a_q s i))
@[rtl_simp] def g_mul_37__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 151 151 (b_q s i)) (concat 7 (slice 1 151 151 (b_q s i)) (concat 6 (slice 1 151 151 (b_q s i)) (concat 5 (slice 1 151 151 (b_q s i)) (slice 4 151 148 (b_q s i))))))
@[rtl_simp] def g_mul_37__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 151 148 (b_q s i))
@[rtl_simp] def g_mul_37__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 303 296 (a_q s i))
@[rtl_simp] def g_mul_36__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 147 147 (b_q s i)) (concat 7 (slice 1 147 147 (b_q s i)) (concat 6 (slice 1 147 147 (b_q s i)) (concat 5 (slice 1 147 147 (b_q s i)) (slice 4 147 144 (b_q s i))))))
@[rtl_simp] def g_mul_36__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 147 144 (b_q s i))
@[rtl_simp] def g_mul_36__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 295 288 (a_q s i))
@[rtl_simp] def g_mul_35__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 143 143 (b_q s i)) (concat 7 (slice 1 143 143 (b_q s i)) (concat 6 (slice 1 143 143 (b_q s i)) (concat 5 (slice 1 143 143 (b_q s i)) (slice 4 143 140 (b_q s i))))))
@[rtl_simp] def g_mul_35__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 143 140 (b_q s i))
@[rtl_simp] def g_mul_35__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 287 280 (a_q s i))
@[rtl_simp] def g_mul_34__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 139 139 (b_q s i)) (concat 7 (slice 1 139 139 (b_q s i)) (concat 6 (slice 1 139 139 (b_q s i)) (concat 5 (slice 1 139 139 (b_q s i)) (slice 4 139 136 (b_q s i))))))
@[rtl_simp] def g_mul_34__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 139 136 (b_q s i))
@[rtl_simp] def g_mul_34__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 279 272 (a_q s i))
@[rtl_simp] def g_mul_33__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 135 135 (b_q s i)) (concat 7 (slice 1 135 135 (b_q s i)) (concat 6 (slice 1 135 135 (b_q s i)) (concat 5 (slice 1 135 135 (b_q s i)) (slice 4 135 132 (b_q s i))))))
@[rtl_simp] def g_mul_33__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 135 132 (b_q s i))
@[rtl_simp] def g_mul_33__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 271 264 (a_q s i))
@[rtl_simp] def g_mul_32__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 131 131 (b_q s i)) (concat 7 (slice 1 131 131 (b_q s i)) (concat 6 (slice 1 131 131 (b_q s i)) (concat 5 (slice 1 131 131 (b_q s i)) (slice 4 131 128 (b_q s i))))))
@[rtl_simp] def g_mul_32__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 131 128 (b_q s i))
@[rtl_simp] def g_mul_32__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 263 256 (a_q s i))
@[rtl_simp] def g_mul_31__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 127 127 (b_q s i)) (concat 7 (slice 1 127 127 (b_q s i)) (concat 6 (slice 1 127 127 (b_q s i)) (concat 5 (slice 1 127 127 (b_q s i)) (slice 4 127 124 (b_q s i))))))
@[rtl_simp] def g_mul_31__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 127 124 (b_q s i))
@[rtl_simp] def g_mul_31__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 255 248 (a_q s i))
@[rtl_simp] def g_mul_30__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 123 123 (b_q s i)) (concat 7 (slice 1 123 123 (b_q s i)) (concat 6 (slice 1 123 123 (b_q s i)) (concat 5 (slice 1 123 123 (b_q s i)) (slice 4 123 120 (b_q s i))))))
@[rtl_simp] def g_mul_30__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 123 120 (b_q s i))
@[rtl_simp] def g_mul_30__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 247 240 (a_q s i))
@[rtl_simp] def g_mul_29__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 119 119 (b_q s i)) (concat 7 (slice 1 119 119 (b_q s i)) (concat 6 (slice 1 119 119 (b_q s i)) (concat 5 (slice 1 119 119 (b_q s i)) (slice 4 119 116 (b_q s i))))))
@[rtl_simp] def g_mul_29__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 119 116 (b_q s i))
@[rtl_simp] def g_mul_29__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 239 232 (a_q s i))
@[rtl_simp] def g_mul_28__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 115 115 (b_q s i)) (concat 7 (slice 1 115 115 (b_q s i)) (concat 6 (slice 1 115 115 (b_q s i)) (concat 5 (slice 1 115 115 (b_q s i)) (slice 4 115 112 (b_q s i))))))
@[rtl_simp] def g_mul_28__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 115 112 (b_q s i))
@[rtl_simp] def g_mul_28__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 231 224 (a_q s i))
@[rtl_simp] def g_mul_27__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 111 111 (b_q s i)) (concat 7 (slice 1 111 111 (b_q s i)) (concat 6 (slice 1 111 111 (b_q s i)) (concat 5 (slice 1 111 111 (b_q s i)) (slice 4 111 108 (b_q s i))))))
@[rtl_simp] def g_mul_27__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 111 108 (b_q s i))
@[rtl_simp] def g_mul_27__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 223 216 (a_q s i))
@[rtl_simp] def g_mul_26__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 107 107 (b_q s i)) (concat 7 (slice 1 107 107 (b_q s i)) (concat 6 (slice 1 107 107 (b_q s i)) (concat 5 (slice 1 107 107 (b_q s i)) (slice 4 107 104 (b_q s i))))))
@[rtl_simp] def g_mul_26__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 107 104 (b_q s i))
@[rtl_simp] def g_mul_26__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 215 208 (a_q s i))
@[rtl_simp] def g_mul_25__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 103 103 (b_q s i)) (concat 7 (slice 1 103 103 (b_q s i)) (concat 6 (slice 1 103 103 (b_q s i)) (concat 5 (slice 1 103 103 (b_q s i)) (slice 4 103 100 (b_q s i))))))
@[rtl_simp] def g_mul_25__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 103 100 (b_q s i))
@[rtl_simp] def g_mul_25__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 207 200 (a_q s i))
@[rtl_simp] def g_mul_24__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 99 99 (b_q s i)) (concat 7 (slice 1 99 99 (b_q s i)) (concat 6 (slice 1 99 99 (b_q s i)) (concat 5 (slice 1 99 99 (b_q s i)) (slice 4 99 96 (b_q s i))))))
@[rtl_simp] def g_mul_24__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 99 96 (b_q s i))
@[rtl_simp] def g_mul_24__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 199 192 (a_q s i))
@[rtl_simp] def g_mul_23__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 95 95 (b_q s i)) (concat 7 (slice 1 95 95 (b_q s i)) (concat 6 (slice 1 95 95 (b_q s i)) (concat 5 (slice 1 95 95 (b_q s i)) (slice 4 95 92 (b_q s i))))))
@[rtl_simp] def g_mul_23__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 95 92 (b_q s i))
@[rtl_simp] def g_mul_23__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 191 184 (a_q s i))
@[rtl_simp] def g_mul_22__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 91 91 (b_q s i)) (concat 7 (slice 1 91 91 (b_q s i)) (concat 6 (slice 1 91 91 (b_q s i)) (concat 5 (slice 1 91 91 (b_q s i)) (slice 4 91 88 (b_q s i))))))
@[rtl_simp] def g_mul_22__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 91 88 (b_q s i))
@[rtl_simp] def g_mul_22__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 183 176 (a_q s i))
@[rtl_simp] def g_mul_21__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 87 87 (b_q s i)) (concat 7 (slice 1 87 87 (b_q s i)) (concat 6 (slice 1 87 87 (b_q s i)) (concat 5 (slice 1 87 87 (b_q s i)) (slice 4 87 84 (b_q s i))))))
@[rtl_simp] def g_mul_21__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 87 84 (b_q s i))
@[rtl_simp] def g_mul_21__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 175 168 (a_q s i))
@[rtl_simp] def g_mul_20__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 83 83 (b_q s i)) (concat 7 (slice 1 83 83 (b_q s i)) (concat 6 (slice 1 83 83 (b_q s i)) (concat 5 (slice 1 83 83 (b_q s i)) (slice 4 83 80 (b_q s i))))))
@[rtl_simp] def g_mul_20__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 83 80 (b_q s i))
@[rtl_simp] def g_mul_20__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 167 160 (a_q s i))
@[rtl_simp] def g_mul_19__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 79 79 (b_q s i)) (concat 7 (slice 1 79 79 (b_q s i)) (concat 6 (slice 1 79 79 (b_q s i)) (concat 5 (slice 1 79 79 (b_q s i)) (slice 4 79 76 (b_q s i))))))
@[rtl_simp] def g_mul_19__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 79 76 (b_q s i))
@[rtl_simp] def g_mul_19__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 159 152 (a_q s i))
@[rtl_simp] def g_mul_18__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 75 75 (b_q s i)) (concat 7 (slice 1 75 75 (b_q s i)) (concat 6 (slice 1 75 75 (b_q s i)) (concat 5 (slice 1 75 75 (b_q s i)) (slice 4 75 72 (b_q s i))))))
@[rtl_simp] def g_mul_18__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 75 72 (b_q s i))
@[rtl_simp] def g_mul_18__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 151 144 (a_q s i))
@[rtl_simp] def g_mul_17__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 71 71 (b_q s i)) (concat 7 (slice 1 71 71 (b_q s i)) (concat 6 (slice 1 71 71 (b_q s i)) (concat 5 (slice 1 71 71 (b_q s i)) (slice 4 71 68 (b_q s i))))))
@[rtl_simp] def g_mul_17__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 71 68 (b_q s i))
@[rtl_simp] def g_mul_17__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 143 136 (a_q s i))
@[rtl_simp] def g_mul_16__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 67 67 (b_q s i)) (concat 7 (slice 1 67 67 (b_q s i)) (concat 6 (slice 1 67 67 (b_q s i)) (concat 5 (slice 1 67 67 (b_q s i)) (slice 4 67 64 (b_q s i))))))
@[rtl_simp] def g_mul_16__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 67 64 (b_q s i))
@[rtl_simp] def g_mul_16__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 135 128 (a_q s i))
@[rtl_simp] def g_mul_15__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 63 63 (b_q s i)) (concat 7 (slice 1 63 63 (b_q s i)) (concat 6 (slice 1 63 63 (b_q s i)) (concat 5 (slice 1 63 63 (b_q s i)) (slice 4 63 60 (b_q s i))))))
@[rtl_simp] def g_mul_15__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 63 60 (b_q s i))
@[rtl_simp] def g_mul_15__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 127 120 (a_q s i))
@[rtl_simp] def g_mul_14__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 59 59 (b_q s i)) (concat 7 (slice 1 59 59 (b_q s i)) (concat 6 (slice 1 59 59 (b_q s i)) (concat 5 (slice 1 59 59 (b_q s i)) (slice 4 59 56 (b_q s i))))))
@[rtl_simp] def g_mul_14__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 59 56 (b_q s i))
@[rtl_simp] def g_mul_14__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 119 112 (a_q s i))
@[rtl_simp] def g_mul_13__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 55 55 (b_q s i)) (concat 7 (slice 1 55 55 (b_q s i)) (concat 6 (slice 1 55 55 (b_q s i)) (concat 5 (slice 1 55 55 (b_q s i)) (slice 4 55 52 (b_q s i))))))
@[rtl_simp] def g_mul_13__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 55 52 (b_q s i))
@[rtl_simp] def g_mul_13__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 111 104 (a_q s i))
@[rtl_simp] def g_mul_12__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 51 51 (b_q s i)) (concat 7 (slice 1 51 51 (b_q s i)) (concat 6 (slice 1 51 51 (b_q s i)) (concat 5 (slice 1 51 51 (b_q s i)) (slice 4 51 48 (b_q s i))))))
@[rtl_simp] def g_mul_12__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 51 48 (b_q s i))
@[rtl_simp] def g_mul_12__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 103 96 (a_q s i))
@[rtl_simp] def g_mul_11__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 47 47 (b_q s i)) (concat 7 (slice 1 47 47 (b_q s i)) (concat 6 (slice 1 47 47 (b_q s i)) (concat 5 (slice 1 47 47 (b_q s i)) (slice 4 47 44 (b_q s i))))))
@[rtl_simp] def g_mul_11__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 47 44 (b_q s i))
@[rtl_simp] def g_mul_11__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 95 88 (a_q s i))
@[rtl_simp] def g_mul_10__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 43 43 (b_q s i)) (concat 7 (slice 1 43 43 (b_q s i)) (concat 6 (slice 1 43 43 (b_q s i)) (concat 5 (slice 1 43 43 (b_q s i)) (slice 4 43 40 (b_q s i))))))
@[rtl_simp] def g_mul_10__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 43 40 (b_q s i))
@[rtl_simp] def g_mul_10__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 87 80 (a_q s i))
@[rtl_simp] def g_mul_9__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 39 39 (b_q s i)) (concat 7 (slice 1 39 39 (b_q s i)) (concat 6 (slice 1 39 39 (b_q s i)) (concat 5 (slice 1 39 39 (b_q s i)) (slice 4 39 36 (b_q s i))))))
@[rtl_simp] def g_mul_9__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 39 36 (b_q s i))
@[rtl_simp] def g_mul_9__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 79 72 (a_q s i))
@[rtl_simp] def g_mul_8__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 35 35 (b_q s i)) (concat 7 (slice 1 35 35 (b_q s i)) (concat 6 (slice 1 35 35 (b_q s i)) (concat 5 (slice 1 35 35 (b_q s i)) (slice 4 35 32 (b_q s i))))))
@[rtl_simp] def g_mul_8__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 35 32 (b_q s i))
@[rtl_simp] def g_mul_8__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 71 64 (a_q s i))
@[rtl_simp] def g_mul_7__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 31 31 (b_q s i)) (concat 7 (slice 1 31 31 (b_q s i)) (concat 6 (slice 1 31 31 (b_q s i)) (concat 5 (slice 1 31 31 (b_q s i)) (slice 4 31 28 (b_q s i))))))
@[rtl_simp] def g_mul_7__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 31 28 (b_q s i))
@[rtl_simp] def g_mul_7__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 63 56 (a_q s i))
@[rtl_simp] def g_mul_6__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 27 27 (b_q s i)) (concat 7 (slice 1 27 27 (b_q s i)) (concat 6 (slice 1 27 27 (b_q s i)) (concat 5 (slice 1 27 27 (b_q s i)) (slice 4 27 24 (b_q s i))))))
@[rtl_simp] def g_mul_6__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 27 24 (b_q s i))
@[rtl_simp] def g_mul_6__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 55 48 (a_q s i))
@[rtl_simp] def g_mul_5__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 23 23 (b_q s i)) (concat 7 (slice 1 23 23 (b_q s i)) (concat 6 (slice 1 23 23 (b_q s i)) (concat 5 (slice 1 23 23 (b_q s i)) (slice 4 23 20 (b_q s i))))))
@[rtl_simp] def g_mul_5__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 23 20 (b_q s i))
@[rtl_simp] def g_mul_5__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 47 40 (a_q s i))
@[rtl_simp] def g_mul_4__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 19 19 (b_q s i)) (concat 7 (slice 1 19 19 (b_q s i)) (concat 6 (slice 1 19 19 (b_q s i)) (concat 5 (slice 1 19 19 (b_q s i)) (slice 4 19 16 (b_q s i))))))
@[rtl_simp] def g_mul_4__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 19 16 (b_q s i))
@[rtl_simp] def g_mul_4__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 39 32 (a_q s i))
@[rtl_simp] def g_mul_3__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 15 15 (b_q s i)) (concat 7 (slice 1 15 15 (b_q s i)) (concat 6 (slice 1 15 15 (b_q s i)) (concat 5 (slice 1 15 15 (b_q s i)) (slice 4 15 12 (b_q s i))))))
@[rtl_simp] def g_mul_3__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 15 12 (b_q s i))
@[rtl_simp] def g_mul_3__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 31 24 (a_q s i))
@[rtl_simp] def g_mul_2__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 11 11 (b_q s i)) (concat 7 (slice 1 11 11 (b_q s i)) (concat 6 (slice 1 11 11 (b_q s i)) (concat 5 (slice 1 11 11 (b_q s i)) (slice 4 11 8 (b_q s i))))))
@[rtl_simp] def g_mul_2__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 11 8 (b_q s i))
@[rtl_simp] def g_mul_2__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 23 16 (a_q s i))
@[rtl_simp] def g_mul_1__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 7 7 (b_q s i)) (concat 7 (slice 1 7 7 (b_q s i)) (concat 6 (slice 1 7 7 (b_q s i)) (concat 5 (slice 1 7 7 (b_q s i)) (slice 4 7 4 (b_q s i))))))
@[rtl_simp] def g_mul_1__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 7 4 (b_q s i))
@[rtl_simp] def g_mul_1__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 15 8 (a_q s i))
@[rtl_simp] def g_mul_0__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 3 3 (b_q s i)) (concat 7 (slice 1 3 3 (b_q s i)) (concat 6 (slice 1 3 3 (b_q s i)) (concat 5 (slice 1 3 3 (b_q s i)) (slice 4 3 0 (b_q s i))))))
@[rtl_simp] def g_mul_0__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 3 0 (b_q s i))
@[rtl_simp] def g_mul_0__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 7 0 (a_q s i))

@[rtl_simp] def next_g_pad_out_pad_3 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (g_pad_out_pad_2 s i) (const 22 0))
@[rtl_simp] def next_vld_sr (s : St) (i : In) : BitVec 12 :=
  (Btor.ite i.rst_n (concat 12 (slice 11 10 0 (vld_sr s i)) i.vld_i) (const 12 0))
@[rtl_simp] def next_g_pad_out_pad_2 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (g_pad_out_pad_1 s i) (const 22 0))
@[rtl_simp] def next_g_pad_out_pad_1 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (g_pad_out_pad_0 s i) (const 22 0))
@[rtl_simp] def next_g_pad_out_pad_0 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (tree_out s i) (const 22 0))
@[rtl_simp] def next_tree_out (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_5__node_0 s i) (g_tree_5__node_1 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_5__node_1 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_4__node_2 s i) (g_tree_4__node_3 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_5__node_0 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_4__node_0 s i) (g_tree_4__node_1 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_4__node_3 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_3__node_6 s i) (g_tree_3__node_7 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_4__node_2 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_3__node_4 s i) (g_tree_3__node_5 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_4__node_1 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_3__node_2 s i) (g_tree_3__node_3 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_4__node_0 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_3__node_0 s i) (g_tree_3__node_1 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_3__node_7 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_2__node_14 s i) (g_tree_2__node_15 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_3__node_6 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_2__node_12 s i) (g_tree_2__node_13 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_3__node_5 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_2__node_10 s i) (g_tree_2__node_11 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_3__node_4 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_2__node_8 s i) (g_tree_2__node_9 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_3__node_3 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_2__node_6 s i) (g_tree_2__node_7 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_3__node_2 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_2__node_4 s i) (g_tree_2__node_5 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_3__node_1 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_2__node_2 s i) (g_tree_2__node_3 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_3__node_0 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_2__node_0 s i) (g_tree_2__node_1 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_15 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_30 s i) (g_tree_1__node_31 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_14 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_28 s i) (g_tree_1__node_29 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_13 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_26 s i) (g_tree_1__node_27 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_12 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_24 s i) (g_tree_1__node_25 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_11 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_22 s i) (g_tree_1__node_23 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_10 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_20 s i) (g_tree_1__node_21 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_9 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_18 s i) (g_tree_1__node_19 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_8 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_16 s i) (g_tree_1__node_17 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_7 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_14 s i) (g_tree_1__node_15 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_6 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_12 s i) (g_tree_1__node_13 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_5 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_10 s i) (g_tree_1__node_11 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_4 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_8 s i) (g_tree_1__node_9 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_3 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_6 s i) (g_tree_1__node_7 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_2 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_4 s i) (g_tree_1__node_5 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_1 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_2 s i) (g_tree_1__node_3 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_2__node_0 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_0 s i) (g_tree_1__node_1 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_31 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_62 s i) (tree_lv0_63 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_30 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_60 s i) (tree_lv0_61 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_29 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_58 s i) (tree_lv0_59 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_28 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_56 s i) (tree_lv0_57 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_27 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_54 s i) (tree_lv0_55 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_26 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_52 s i) (tree_lv0_53 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_25 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_50 s i) (tree_lv0_51 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_24 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_48 s i) (tree_lv0_49 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_23 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_46 s i) (tree_lv0_47 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_22 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_44 s i) (tree_lv0_45 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_21 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_42 s i) (tree_lv0_43 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_20 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_40 s i) (tree_lv0_41 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_19 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_38 s i) (tree_lv0_39 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_18 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_36 s i) (tree_lv0_37 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_17 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_34 s i) (tree_lv0_35 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_16 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_32 s i) (tree_lv0_33 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_15 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_30 s i) (tree_lv0_31 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_14 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_28 s i) (tree_lv0_29 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_13 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_26 s i) (tree_lv0_27 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_12 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_24 s i) (tree_lv0_25 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_11 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_22 s i) (tree_lv0_23 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_10 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_20 s i) (tree_lv0_21 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_9 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_18 s i) (tree_lv0_19 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_8 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_16 s i) (tree_lv0_17 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_7 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_14 s i) (tree_lv0_15 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_6 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_12 s i) (tree_lv0_13 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_5 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_10 s i) (tree_lv0_11 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_4 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_8 s i) (tree_lv0_9 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_3 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_6 s i) (tree_lv0_7 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_2 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_4 s i) (tree_lv0_5 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_1 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_2 s i) (tree_lv0_3 s i)) (const 22 0))
@[rtl_simp] def next_g_tree_1__node_0 (s : St) (i : In) : BitVec 22 :=
  (Btor.ite i.rst_n (add (tree_lv0_0 s i) (tree_lv0_1 s i)) (const 22 0))
@[rtl_simp] def next_mul_q_63 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_63__av s i)) (sext 16 (g_mul_63__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_62 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_62__av s i)) (sext 16 (g_mul_62__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_61 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_61__av s i)) (sext 16 (g_mul_61__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_60 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_60__av s i)) (sext 16 (g_mul_60__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_59 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_59__av s i)) (sext 16 (g_mul_59__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_58 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_58__av s i)) (sext 16 (g_mul_58__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_57 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_57__av s i)) (sext 16 (g_mul_57__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_56 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_56__av s i)) (sext 16 (g_mul_56__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_55 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_55__av s i)) (sext 16 (g_mul_55__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_54 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_54__av s i)) (sext 16 (g_mul_54__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_53 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_53__av s i)) (sext 16 (g_mul_53__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_52 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_52__av s i)) (sext 16 (g_mul_52__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_51 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_51__av s i)) (sext 16 (g_mul_51__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_50 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_50__av s i)) (sext 16 (g_mul_50__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_49 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_49__av s i)) (sext 16 (g_mul_49__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_48 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_48__av s i)) (sext 16 (g_mul_48__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_47 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_47__av s i)) (sext 16 (g_mul_47__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_46 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_46__av s i)) (sext 16 (g_mul_46__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_45 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_45__av s i)) (sext 16 (g_mul_45__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_44 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_44__av s i)) (sext 16 (g_mul_44__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_43 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_43__av s i)) (sext 16 (g_mul_43__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_42 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_42__av s i)) (sext 16 (g_mul_42__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_41 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_41__av s i)) (sext 16 (g_mul_41__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_40 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_40__av s i)) (sext 16 (g_mul_40__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_39 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_39__av s i)) (sext 16 (g_mul_39__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_38 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_38__av s i)) (sext 16 (g_mul_38__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_37 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_37__av s i)) (sext 16 (g_mul_37__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_36 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_36__av s i)) (sext 16 (g_mul_36__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_35 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_35__av s i)) (sext 16 (g_mul_35__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_34 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_34__av s i)) (sext 16 (g_mul_34__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_33 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_33__av s i)) (sext 16 (g_mul_33__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_32 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_32__av s i)) (sext 16 (g_mul_32__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_31 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_31__av s i)) (sext 16 (g_mul_31__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_30 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_30__av s i)) (sext 16 (g_mul_30__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_29 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_29__av s i)) (sext 16 (g_mul_29__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_28 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_28__av s i)) (sext 16 (g_mul_28__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_27 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_27__av s i)) (sext 16 (g_mul_27__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_26 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_26__av s i)) (sext 16 (g_mul_26__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_25 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_25__av s i)) (sext 16 (g_mul_25__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_24 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_24__av s i)) (sext 16 (g_mul_24__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_23 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_23__av s i)) (sext 16 (g_mul_23__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_22 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_22__av s i)) (sext 16 (g_mul_22__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_21 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_21__av s i)) (sext 16 (g_mul_21__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_20 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_20__av s i)) (sext 16 (g_mul_20__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_19 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_19__av s i)) (sext 16 (g_mul_19__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_18 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_18__av s i)) (sext 16 (g_mul_18__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_17 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_17__av s i)) (sext 16 (g_mul_17__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_16 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_16__av s i)) (sext 16 (g_mul_16__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_15 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_15__av s i)) (sext 16 (g_mul_15__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_14 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_14__av s i)) (sext 16 (g_mul_14__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_13 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_13__av s i)) (sext 16 (g_mul_13__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_12 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_12__av s i)) (sext 16 (g_mul_12__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_11 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_11__av s i)) (sext 16 (g_mul_11__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_10 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_10__av s i)) (sext 16 (g_mul_10__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_9 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_9__av s i)) (sext 16 (g_mul_9__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_8 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_8__av s i)) (sext 16 (g_mul_8__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_7 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_7__av s i)) (sext 16 (g_mul_7__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_6 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_6__av s i)) (sext 16 (g_mul_6__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_5 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_5__av s i)) (sext 16 (g_mul_5__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_4 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_4__av s i)) (sext 16 (g_mul_4__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_3 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_3__av s i)) (sext 16 (g_mul_3__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_2 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_2__av s i)) (sext 16 (g_mul_2__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_1 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_1__av s i)) (sext 16 (g_mul_1__bv s i))) (const 16 0))
@[rtl_simp] def next_mul_q_0 (s : St) (i : In) : BitVec 16 :=
  (Btor.ite i.rst_n (mul (sext 16 (g_mul_0__av s i)) (sext 16 (g_mul_0__bv s i))) (const 16 0))
@[rtl_simp] def next_b_q (s : St) (i : In) : BitVec 256 :=
  (Btor.ite i.rst_n i.b_i (const 256 0))
@[rtl_simp] def next_a_q (s : St) (i : In) : BitVec 512 :=
  (Btor.ite i.rst_n i.a_i (const 512 0))

/-- 一拍:所有寄存器同时换成 next。 -/
@[rtl_simp] def step (s : St) (i : In) : St :=
  { g_pad_out_pad_3 := next_g_pad_out_pad_3 s i,
    vld_sr := next_vld_sr s i,
    g_pad_out_pad_2 := next_g_pad_out_pad_2 s i,
    g_pad_out_pad_1 := next_g_pad_out_pad_1 s i,
    g_pad_out_pad_0 := next_g_pad_out_pad_0 s i,
    tree_out := next_tree_out s i,
    g_tree_5__node_1 := next_g_tree_5__node_1 s i,
    g_tree_5__node_0 := next_g_tree_5__node_0 s i,
    g_tree_4__node_3 := next_g_tree_4__node_3 s i,
    g_tree_4__node_2 := next_g_tree_4__node_2 s i,
    g_tree_4__node_1 := next_g_tree_4__node_1 s i,
    g_tree_4__node_0 := next_g_tree_4__node_0 s i,
    g_tree_3__node_7 := next_g_tree_3__node_7 s i,
    g_tree_3__node_6 := next_g_tree_3__node_6 s i,
    g_tree_3__node_5 := next_g_tree_3__node_5 s i,
    g_tree_3__node_4 := next_g_tree_3__node_4 s i,
    g_tree_3__node_3 := next_g_tree_3__node_3 s i,
    g_tree_3__node_2 := next_g_tree_3__node_2 s i,
    g_tree_3__node_1 := next_g_tree_3__node_1 s i,
    g_tree_3__node_0 := next_g_tree_3__node_0 s i,
    g_tree_2__node_15 := next_g_tree_2__node_15 s i,
    g_tree_2__node_14 := next_g_tree_2__node_14 s i,
    g_tree_2__node_13 := next_g_tree_2__node_13 s i,
    g_tree_2__node_12 := next_g_tree_2__node_12 s i,
    g_tree_2__node_11 := next_g_tree_2__node_11 s i,
    g_tree_2__node_10 := next_g_tree_2__node_10 s i,
    g_tree_2__node_9 := next_g_tree_2__node_9 s i,
    g_tree_2__node_8 := next_g_tree_2__node_8 s i,
    g_tree_2__node_7 := next_g_tree_2__node_7 s i,
    g_tree_2__node_6 := next_g_tree_2__node_6 s i,
    g_tree_2__node_5 := next_g_tree_2__node_5 s i,
    g_tree_2__node_4 := next_g_tree_2__node_4 s i,
    g_tree_2__node_3 := next_g_tree_2__node_3 s i,
    g_tree_2__node_2 := next_g_tree_2__node_2 s i,
    g_tree_2__node_1 := next_g_tree_2__node_1 s i,
    g_tree_2__node_0 := next_g_tree_2__node_0 s i,
    g_tree_1__node_31 := next_g_tree_1__node_31 s i,
    g_tree_1__node_30 := next_g_tree_1__node_30 s i,
    g_tree_1__node_29 := next_g_tree_1__node_29 s i,
    g_tree_1__node_28 := next_g_tree_1__node_28 s i,
    g_tree_1__node_27 := next_g_tree_1__node_27 s i,
    g_tree_1__node_26 := next_g_tree_1__node_26 s i,
    g_tree_1__node_25 := next_g_tree_1__node_25 s i,
    g_tree_1__node_24 := next_g_tree_1__node_24 s i,
    g_tree_1__node_23 := next_g_tree_1__node_23 s i,
    g_tree_1__node_22 := next_g_tree_1__node_22 s i,
    g_tree_1__node_21 := next_g_tree_1__node_21 s i,
    g_tree_1__node_20 := next_g_tree_1__node_20 s i,
    g_tree_1__node_19 := next_g_tree_1__node_19 s i,
    g_tree_1__node_18 := next_g_tree_1__node_18 s i,
    g_tree_1__node_17 := next_g_tree_1__node_17 s i,
    g_tree_1__node_16 := next_g_tree_1__node_16 s i,
    g_tree_1__node_15 := next_g_tree_1__node_15 s i,
    g_tree_1__node_14 := next_g_tree_1__node_14 s i,
    g_tree_1__node_13 := next_g_tree_1__node_13 s i,
    g_tree_1__node_12 := next_g_tree_1__node_12 s i,
    g_tree_1__node_11 := next_g_tree_1__node_11 s i,
    g_tree_1__node_10 := next_g_tree_1__node_10 s i,
    g_tree_1__node_9 := next_g_tree_1__node_9 s i,
    g_tree_1__node_8 := next_g_tree_1__node_8 s i,
    g_tree_1__node_7 := next_g_tree_1__node_7 s i,
    g_tree_1__node_6 := next_g_tree_1__node_6 s i,
    g_tree_1__node_5 := next_g_tree_1__node_5 s i,
    g_tree_1__node_4 := next_g_tree_1__node_4 s i,
    g_tree_1__node_3 := next_g_tree_1__node_3 s i,
    g_tree_1__node_2 := next_g_tree_1__node_2 s i,
    g_tree_1__node_1 := next_g_tree_1__node_1 s i,
    g_tree_1__node_0 := next_g_tree_1__node_0 s i,
    mul_q_63 := next_mul_q_63 s i,
    mul_q_62 := next_mul_q_62 s i,
    mul_q_61 := next_mul_q_61 s i,
    mul_q_60 := next_mul_q_60 s i,
    mul_q_59 := next_mul_q_59 s i,
    mul_q_58 := next_mul_q_58 s i,
    mul_q_57 := next_mul_q_57 s i,
    mul_q_56 := next_mul_q_56 s i,
    mul_q_55 := next_mul_q_55 s i,
    mul_q_54 := next_mul_q_54 s i,
    mul_q_53 := next_mul_q_53 s i,
    mul_q_52 := next_mul_q_52 s i,
    mul_q_51 := next_mul_q_51 s i,
    mul_q_50 := next_mul_q_50 s i,
    mul_q_49 := next_mul_q_49 s i,
    mul_q_48 := next_mul_q_48 s i,
    mul_q_47 := next_mul_q_47 s i,
    mul_q_46 := next_mul_q_46 s i,
    mul_q_45 := next_mul_q_45 s i,
    mul_q_44 := next_mul_q_44 s i,
    mul_q_43 := next_mul_q_43 s i,
    mul_q_42 := next_mul_q_42 s i,
    mul_q_41 := next_mul_q_41 s i,
    mul_q_40 := next_mul_q_40 s i,
    mul_q_39 := next_mul_q_39 s i,
    mul_q_38 := next_mul_q_38 s i,
    mul_q_37 := next_mul_q_37 s i,
    mul_q_36 := next_mul_q_36 s i,
    mul_q_35 := next_mul_q_35 s i,
    mul_q_34 := next_mul_q_34 s i,
    mul_q_33 := next_mul_q_33 s i,
    mul_q_32 := next_mul_q_32 s i,
    mul_q_31 := next_mul_q_31 s i,
    mul_q_30 := next_mul_q_30 s i,
    mul_q_29 := next_mul_q_29 s i,
    mul_q_28 := next_mul_q_28 s i,
    mul_q_27 := next_mul_q_27 s i,
    mul_q_26 := next_mul_q_26 s i,
    mul_q_25 := next_mul_q_25 s i,
    mul_q_24 := next_mul_q_24 s i,
    mul_q_23 := next_mul_q_23 s i,
    mul_q_22 := next_mul_q_22 s i,
    mul_q_21 := next_mul_q_21 s i,
    mul_q_20 := next_mul_q_20 s i,
    mul_q_19 := next_mul_q_19 s i,
    mul_q_18 := next_mul_q_18 s i,
    mul_q_17 := next_mul_q_17 s i,
    mul_q_16 := next_mul_q_16 s i,
    mul_q_15 := next_mul_q_15 s i,
    mul_q_14 := next_mul_q_14 s i,
    mul_q_13 := next_mul_q_13 s i,
    mul_q_12 := next_mul_q_12 s i,
    mul_q_11 := next_mul_q_11 s i,
    mul_q_10 := next_mul_q_10 s i,
    mul_q_9 := next_mul_q_9 s i,
    mul_q_8 := next_mul_q_8 s i,
    mul_q_7 := next_mul_q_7 s i,
    mul_q_6 := next_mul_q_6 s i,
    mul_q_5 := next_mul_q_5 s i,
    mul_q_4 := next_mul_q_4 s i,
    mul_q_3 := next_mul_q_3 s i,
    mul_q_2 := next_mul_q_2 s i,
    mul_q_1 := next_mul_q_1 s i,
    mul_q_0 := next_mul_q_0 s i,
    b_q := next_b_q s i,
    a_q := next_a_q s i }

/-- 端口输出(BTOR2 的 output)。 -/
structure Out where
  out_o : BitVec 22
  vld_o : BitVec 1

@[rtl_simp] def out (s : St) (i : In) : Out :=
  { out_o := (g_pad_out_pad_3 s i),
    vld_o := (vld_o s i) }

end Aivado.Rtl.Gen.Mac8_T64_W4
