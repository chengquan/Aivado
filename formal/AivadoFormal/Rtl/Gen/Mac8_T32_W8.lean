/-
由 formal/rtl/extract.py 生成,不要手改。
RTL:src/operator/common/core/common_core_mac_int8.v,顶层 common_core_mac_int8,INT8 卷积的点积核(INT8 权重);参数 A_SLOT=8, B_SLOT=8, B_DW=8, MAC_DW=8, TIN=32, TARGET_DELAY=11;宏 无。
yosys:proc; flatten; memory; opt_clean; async2sync; dffunmap; opt_clean; write_btor;再由 formal/rtl/btor2lean.py 逐行翻译。
-/
import AivadoFormal.Rtl.BtorSem

set_option linter.unusedVariables false

namespace Aivado.Rtl.Gen.Mac8_T32_W8
open Aivado.Btor

/-- 一拍的输入(BTOR2 的 input)。 -/
structure In where
  b_i : BitVec 256
  a_i : BitVec 256
  vld_i : BitVec 1
  rst_n : BitVec 1
  clk : BitVec 1

/-- 寄存器(BTOR2 的 state)。 -/
structure St where
  g_pad_out_pad_3 : BitVec 21
  vld_sr : BitVec 11
  g_pad_out_pad_2 : BitVec 21
  g_pad_out_pad_1 : BitVec 21
  g_pad_out_pad_0 : BitVec 21
  tree_out : BitVec 21
  g_tree_4__node_1 : BitVec 21
  g_tree_4__node_0 : BitVec 21
  g_tree_3__node_3 : BitVec 21
  g_tree_3__node_2 : BitVec 21
  g_tree_3__node_1 : BitVec 21
  g_tree_3__node_0 : BitVec 21
  g_tree_2__node_7 : BitVec 21
  g_tree_2__node_6 : BitVec 21
  g_tree_2__node_5 : BitVec 21
  g_tree_2__node_4 : BitVec 21
  g_tree_2__node_3 : BitVec 21
  g_tree_2__node_2 : BitVec 21
  g_tree_2__node_1 : BitVec 21
  g_tree_2__node_0 : BitVec 21
  g_tree_1__node_15 : BitVec 21
  g_tree_1__node_14 : BitVec 21
  g_tree_1__node_13 : BitVec 21
  g_tree_1__node_12 : BitVec 21
  g_tree_1__node_11 : BitVec 21
  g_tree_1__node_10 : BitVec 21
  g_tree_1__node_9 : BitVec 21
  g_tree_1__node_8 : BitVec 21
  g_tree_1__node_7 : BitVec 21
  g_tree_1__node_6 : BitVec 21
  g_tree_1__node_5 : BitVec 21
  g_tree_1__node_4 : BitVec 21
  g_tree_1__node_3 : BitVec 21
  g_tree_1__node_2 : BitVec 21
  g_tree_1__node_1 : BitVec 21
  g_tree_1__node_0 : BitVec 21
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
  a_q : BitVec 256

@[rtl_simp] def g_pad_out_pad_3 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_pad_out_pad_3 (const 21 0))
@[rtl_simp] def vld_sr (s : St) (i : In) : BitVec 11 :=
  (Btor.ite i.rst_n s.vld_sr (const 11 0))
@[rtl_simp] def vld_o (s : St) (i : In) : BitVec 1 :=
  (slice 1 10 10 (vld_sr s i))
@[rtl_simp] def g_pad_out_pad_2 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_pad_out_pad_2 (const 21 0))
@[rtl_simp] def g_pad_out_pad_1 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_pad_out_pad_1 (const 21 0))
@[rtl_simp] def g_pad_out_pad_0 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_pad_out_pad_0 (const 21 0))
@[rtl_simp] def tree_out (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.tree_out (const 21 0))
@[rtl_simp] def g_tree_4__node_1 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_4__node_1 (const 21 0))
@[rtl_simp] def g_tree_4__node_0 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_4__node_0 (const 21 0))
@[rtl_simp] def g_tree_3__node_3 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_3__node_3 (const 21 0))
@[rtl_simp] def g_tree_3__node_2 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_3__node_2 (const 21 0))
@[rtl_simp] def g_tree_3__node_1 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_3__node_1 (const 21 0))
@[rtl_simp] def g_tree_3__node_0 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_3__node_0 (const 21 0))
@[rtl_simp] def g_tree_2__node_7 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_2__node_7 (const 21 0))
@[rtl_simp] def g_tree_2__node_6 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_2__node_6 (const 21 0))
@[rtl_simp] def g_tree_2__node_5 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_2__node_5 (const 21 0))
@[rtl_simp] def g_tree_2__node_4 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_2__node_4 (const 21 0))
@[rtl_simp] def g_tree_2__node_3 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_2__node_3 (const 21 0))
@[rtl_simp] def g_tree_2__node_2 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_2__node_2 (const 21 0))
@[rtl_simp] def g_tree_2__node_1 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_2__node_1 (const 21 0))
@[rtl_simp] def g_tree_2__node_0 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_2__node_0 (const 21 0))
@[rtl_simp] def g_tree_1__node_15 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_15 (const 21 0))
@[rtl_simp] def g_tree_1__node_14 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_14 (const 21 0))
@[rtl_simp] def g_tree_1__node_13 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_13 (const 21 0))
@[rtl_simp] def g_tree_1__node_12 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_12 (const 21 0))
@[rtl_simp] def g_tree_1__node_11 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_11 (const 21 0))
@[rtl_simp] def g_tree_1__node_10 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_10 (const 21 0))
@[rtl_simp] def g_tree_1__node_9 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_9 (const 21 0))
@[rtl_simp] def g_tree_1__node_8 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_8 (const 21 0))
@[rtl_simp] def g_tree_1__node_7 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_7 (const 21 0))
@[rtl_simp] def g_tree_1__node_6 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_6 (const 21 0))
@[rtl_simp] def g_tree_1__node_5 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_5 (const 21 0))
@[rtl_simp] def g_tree_1__node_4 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_4 (const 21 0))
@[rtl_simp] def g_tree_1__node_3 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_3 (const 21 0))
@[rtl_simp] def g_tree_1__node_2 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_2 (const 21 0))
@[rtl_simp] def g_tree_1__node_1 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_1 (const 21 0))
@[rtl_simp] def g_tree_1__node_0 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n s.g_tree_1__node_0 (const 21 0))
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
@[rtl_simp] def tree_lv0_31 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_31 s i)) (concat 20 (slice 1 15 15 (mul_q_31 s i)) (concat 19 (slice 1 15 15 (mul_q_31 s i)) (concat 18 (slice 1 15 15 (mul_q_31 s i)) (concat 17 (slice 1 15 15 (mul_q_31 s i)) (mul_q_31 s i))))))
@[rtl_simp] def tree_lv0_30 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_30 s i)) (concat 20 (slice 1 15 15 (mul_q_30 s i)) (concat 19 (slice 1 15 15 (mul_q_30 s i)) (concat 18 (slice 1 15 15 (mul_q_30 s i)) (concat 17 (slice 1 15 15 (mul_q_30 s i)) (mul_q_30 s i))))))
@[rtl_simp] def tree_lv0_29 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_29 s i)) (concat 20 (slice 1 15 15 (mul_q_29 s i)) (concat 19 (slice 1 15 15 (mul_q_29 s i)) (concat 18 (slice 1 15 15 (mul_q_29 s i)) (concat 17 (slice 1 15 15 (mul_q_29 s i)) (mul_q_29 s i))))))
@[rtl_simp] def tree_lv0_28 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_28 s i)) (concat 20 (slice 1 15 15 (mul_q_28 s i)) (concat 19 (slice 1 15 15 (mul_q_28 s i)) (concat 18 (slice 1 15 15 (mul_q_28 s i)) (concat 17 (slice 1 15 15 (mul_q_28 s i)) (mul_q_28 s i))))))
@[rtl_simp] def tree_lv0_27 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_27 s i)) (concat 20 (slice 1 15 15 (mul_q_27 s i)) (concat 19 (slice 1 15 15 (mul_q_27 s i)) (concat 18 (slice 1 15 15 (mul_q_27 s i)) (concat 17 (slice 1 15 15 (mul_q_27 s i)) (mul_q_27 s i))))))
@[rtl_simp] def tree_lv0_26 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_26 s i)) (concat 20 (slice 1 15 15 (mul_q_26 s i)) (concat 19 (slice 1 15 15 (mul_q_26 s i)) (concat 18 (slice 1 15 15 (mul_q_26 s i)) (concat 17 (slice 1 15 15 (mul_q_26 s i)) (mul_q_26 s i))))))
@[rtl_simp] def tree_lv0_25 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_25 s i)) (concat 20 (slice 1 15 15 (mul_q_25 s i)) (concat 19 (slice 1 15 15 (mul_q_25 s i)) (concat 18 (slice 1 15 15 (mul_q_25 s i)) (concat 17 (slice 1 15 15 (mul_q_25 s i)) (mul_q_25 s i))))))
@[rtl_simp] def tree_lv0_24 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_24 s i)) (concat 20 (slice 1 15 15 (mul_q_24 s i)) (concat 19 (slice 1 15 15 (mul_q_24 s i)) (concat 18 (slice 1 15 15 (mul_q_24 s i)) (concat 17 (slice 1 15 15 (mul_q_24 s i)) (mul_q_24 s i))))))
@[rtl_simp] def tree_lv0_23 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_23 s i)) (concat 20 (slice 1 15 15 (mul_q_23 s i)) (concat 19 (slice 1 15 15 (mul_q_23 s i)) (concat 18 (slice 1 15 15 (mul_q_23 s i)) (concat 17 (slice 1 15 15 (mul_q_23 s i)) (mul_q_23 s i))))))
@[rtl_simp] def tree_lv0_22 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_22 s i)) (concat 20 (slice 1 15 15 (mul_q_22 s i)) (concat 19 (slice 1 15 15 (mul_q_22 s i)) (concat 18 (slice 1 15 15 (mul_q_22 s i)) (concat 17 (slice 1 15 15 (mul_q_22 s i)) (mul_q_22 s i))))))
@[rtl_simp] def tree_lv0_21 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_21 s i)) (concat 20 (slice 1 15 15 (mul_q_21 s i)) (concat 19 (slice 1 15 15 (mul_q_21 s i)) (concat 18 (slice 1 15 15 (mul_q_21 s i)) (concat 17 (slice 1 15 15 (mul_q_21 s i)) (mul_q_21 s i))))))
@[rtl_simp] def tree_lv0_20 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_20 s i)) (concat 20 (slice 1 15 15 (mul_q_20 s i)) (concat 19 (slice 1 15 15 (mul_q_20 s i)) (concat 18 (slice 1 15 15 (mul_q_20 s i)) (concat 17 (slice 1 15 15 (mul_q_20 s i)) (mul_q_20 s i))))))
@[rtl_simp] def tree_lv0_19 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_19 s i)) (concat 20 (slice 1 15 15 (mul_q_19 s i)) (concat 19 (slice 1 15 15 (mul_q_19 s i)) (concat 18 (slice 1 15 15 (mul_q_19 s i)) (concat 17 (slice 1 15 15 (mul_q_19 s i)) (mul_q_19 s i))))))
@[rtl_simp] def tree_lv0_18 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_18 s i)) (concat 20 (slice 1 15 15 (mul_q_18 s i)) (concat 19 (slice 1 15 15 (mul_q_18 s i)) (concat 18 (slice 1 15 15 (mul_q_18 s i)) (concat 17 (slice 1 15 15 (mul_q_18 s i)) (mul_q_18 s i))))))
@[rtl_simp] def tree_lv0_17 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_17 s i)) (concat 20 (slice 1 15 15 (mul_q_17 s i)) (concat 19 (slice 1 15 15 (mul_q_17 s i)) (concat 18 (slice 1 15 15 (mul_q_17 s i)) (concat 17 (slice 1 15 15 (mul_q_17 s i)) (mul_q_17 s i))))))
@[rtl_simp] def tree_lv0_16 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_16 s i)) (concat 20 (slice 1 15 15 (mul_q_16 s i)) (concat 19 (slice 1 15 15 (mul_q_16 s i)) (concat 18 (slice 1 15 15 (mul_q_16 s i)) (concat 17 (slice 1 15 15 (mul_q_16 s i)) (mul_q_16 s i))))))
@[rtl_simp] def tree_lv0_15 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_15 s i)) (concat 20 (slice 1 15 15 (mul_q_15 s i)) (concat 19 (slice 1 15 15 (mul_q_15 s i)) (concat 18 (slice 1 15 15 (mul_q_15 s i)) (concat 17 (slice 1 15 15 (mul_q_15 s i)) (mul_q_15 s i))))))
@[rtl_simp] def tree_lv0_14 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_14 s i)) (concat 20 (slice 1 15 15 (mul_q_14 s i)) (concat 19 (slice 1 15 15 (mul_q_14 s i)) (concat 18 (slice 1 15 15 (mul_q_14 s i)) (concat 17 (slice 1 15 15 (mul_q_14 s i)) (mul_q_14 s i))))))
@[rtl_simp] def tree_lv0_13 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_13 s i)) (concat 20 (slice 1 15 15 (mul_q_13 s i)) (concat 19 (slice 1 15 15 (mul_q_13 s i)) (concat 18 (slice 1 15 15 (mul_q_13 s i)) (concat 17 (slice 1 15 15 (mul_q_13 s i)) (mul_q_13 s i))))))
@[rtl_simp] def tree_lv0_12 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_12 s i)) (concat 20 (slice 1 15 15 (mul_q_12 s i)) (concat 19 (slice 1 15 15 (mul_q_12 s i)) (concat 18 (slice 1 15 15 (mul_q_12 s i)) (concat 17 (slice 1 15 15 (mul_q_12 s i)) (mul_q_12 s i))))))
@[rtl_simp] def tree_lv0_11 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_11 s i)) (concat 20 (slice 1 15 15 (mul_q_11 s i)) (concat 19 (slice 1 15 15 (mul_q_11 s i)) (concat 18 (slice 1 15 15 (mul_q_11 s i)) (concat 17 (slice 1 15 15 (mul_q_11 s i)) (mul_q_11 s i))))))
@[rtl_simp] def tree_lv0_10 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_10 s i)) (concat 20 (slice 1 15 15 (mul_q_10 s i)) (concat 19 (slice 1 15 15 (mul_q_10 s i)) (concat 18 (slice 1 15 15 (mul_q_10 s i)) (concat 17 (slice 1 15 15 (mul_q_10 s i)) (mul_q_10 s i))))))
@[rtl_simp] def tree_lv0_9 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_9 s i)) (concat 20 (slice 1 15 15 (mul_q_9 s i)) (concat 19 (slice 1 15 15 (mul_q_9 s i)) (concat 18 (slice 1 15 15 (mul_q_9 s i)) (concat 17 (slice 1 15 15 (mul_q_9 s i)) (mul_q_9 s i))))))
@[rtl_simp] def tree_lv0_8 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_8 s i)) (concat 20 (slice 1 15 15 (mul_q_8 s i)) (concat 19 (slice 1 15 15 (mul_q_8 s i)) (concat 18 (slice 1 15 15 (mul_q_8 s i)) (concat 17 (slice 1 15 15 (mul_q_8 s i)) (mul_q_8 s i))))))
@[rtl_simp] def tree_lv0_7 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_7 s i)) (concat 20 (slice 1 15 15 (mul_q_7 s i)) (concat 19 (slice 1 15 15 (mul_q_7 s i)) (concat 18 (slice 1 15 15 (mul_q_7 s i)) (concat 17 (slice 1 15 15 (mul_q_7 s i)) (mul_q_7 s i))))))
@[rtl_simp] def tree_lv0_6 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_6 s i)) (concat 20 (slice 1 15 15 (mul_q_6 s i)) (concat 19 (slice 1 15 15 (mul_q_6 s i)) (concat 18 (slice 1 15 15 (mul_q_6 s i)) (concat 17 (slice 1 15 15 (mul_q_6 s i)) (mul_q_6 s i))))))
@[rtl_simp] def tree_lv0_5 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_5 s i)) (concat 20 (slice 1 15 15 (mul_q_5 s i)) (concat 19 (slice 1 15 15 (mul_q_5 s i)) (concat 18 (slice 1 15 15 (mul_q_5 s i)) (concat 17 (slice 1 15 15 (mul_q_5 s i)) (mul_q_5 s i))))))
@[rtl_simp] def tree_lv0_4 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_4 s i)) (concat 20 (slice 1 15 15 (mul_q_4 s i)) (concat 19 (slice 1 15 15 (mul_q_4 s i)) (concat 18 (slice 1 15 15 (mul_q_4 s i)) (concat 17 (slice 1 15 15 (mul_q_4 s i)) (mul_q_4 s i))))))
@[rtl_simp] def tree_lv0_3 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_3 s i)) (concat 20 (slice 1 15 15 (mul_q_3 s i)) (concat 19 (slice 1 15 15 (mul_q_3 s i)) (concat 18 (slice 1 15 15 (mul_q_3 s i)) (concat 17 (slice 1 15 15 (mul_q_3 s i)) (mul_q_3 s i))))))
@[rtl_simp] def tree_lv0_2 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_2 s i)) (concat 20 (slice 1 15 15 (mul_q_2 s i)) (concat 19 (slice 1 15 15 (mul_q_2 s i)) (concat 18 (slice 1 15 15 (mul_q_2 s i)) (concat 17 (slice 1 15 15 (mul_q_2 s i)) (mul_q_2 s i))))))
@[rtl_simp] def tree_lv0_1 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_1 s i)) (concat 20 (slice 1 15 15 (mul_q_1 s i)) (concat 19 (slice 1 15 15 (mul_q_1 s i)) (concat 18 (slice 1 15 15 (mul_q_1 s i)) (concat 17 (slice 1 15 15 (mul_q_1 s i)) (mul_q_1 s i))))))
@[rtl_simp] def tree_lv0_0 (s : St) (i : In) : BitVec 21 :=
  (concat 21 (slice 1 15 15 (mul_q_0 s i)) (concat 20 (slice 1 15 15 (mul_q_0 s i)) (concat 19 (slice 1 15 15 (mul_q_0 s i)) (concat 18 (slice 1 15 15 (mul_q_0 s i)) (concat 17 (slice 1 15 15 (mul_q_0 s i)) (mul_q_0 s i))))))
@[rtl_simp] def b_q (s : St) (i : In) : BitVec 256 :=
  (Btor.ite i.rst_n s.b_q (const 256 0))
@[rtl_simp] def g_mul_31__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 255 248 (b_q s i))
@[rtl_simp] def a_q (s : St) (i : In) : BitVec 256 :=
  (Btor.ite i.rst_n s.a_q (const 256 0))
@[rtl_simp] def g_mul_31__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 255 248 (a_q s i))
@[rtl_simp] def g_mul_30__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 247 240 (b_q s i))
@[rtl_simp] def g_mul_30__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 247 240 (a_q s i))
@[rtl_simp] def g_mul_29__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 239 232 (b_q s i))
@[rtl_simp] def g_mul_29__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 239 232 (a_q s i))
@[rtl_simp] def g_mul_28__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 231 224 (b_q s i))
@[rtl_simp] def g_mul_28__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 231 224 (a_q s i))
@[rtl_simp] def g_mul_27__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 223 216 (b_q s i))
@[rtl_simp] def g_mul_27__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 223 216 (a_q s i))
@[rtl_simp] def g_mul_26__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 215 208 (b_q s i))
@[rtl_simp] def g_mul_26__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 215 208 (a_q s i))
@[rtl_simp] def g_mul_25__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 207 200 (b_q s i))
@[rtl_simp] def g_mul_25__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 207 200 (a_q s i))
@[rtl_simp] def g_mul_24__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 199 192 (b_q s i))
@[rtl_simp] def g_mul_24__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 199 192 (a_q s i))
@[rtl_simp] def g_mul_23__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 191 184 (b_q s i))
@[rtl_simp] def g_mul_23__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 191 184 (a_q s i))
@[rtl_simp] def g_mul_22__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 183 176 (b_q s i))
@[rtl_simp] def g_mul_22__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 183 176 (a_q s i))
@[rtl_simp] def g_mul_21__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 175 168 (b_q s i))
@[rtl_simp] def g_mul_21__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 175 168 (a_q s i))
@[rtl_simp] def g_mul_20__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 167 160 (b_q s i))
@[rtl_simp] def g_mul_20__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 167 160 (a_q s i))
@[rtl_simp] def g_mul_19__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 159 152 (b_q s i))
@[rtl_simp] def g_mul_19__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 159 152 (a_q s i))
@[rtl_simp] def g_mul_18__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 151 144 (b_q s i))
@[rtl_simp] def g_mul_18__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 151 144 (a_q s i))
@[rtl_simp] def g_mul_17__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 143 136 (b_q s i))
@[rtl_simp] def g_mul_17__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 143 136 (a_q s i))
@[rtl_simp] def g_mul_16__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 135 128 (b_q s i))
@[rtl_simp] def g_mul_16__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 135 128 (a_q s i))
@[rtl_simp] def g_mul_15__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 127 120 (b_q s i))
@[rtl_simp] def g_mul_15__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 127 120 (a_q s i))
@[rtl_simp] def g_mul_14__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 119 112 (b_q s i))
@[rtl_simp] def g_mul_14__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 119 112 (a_q s i))
@[rtl_simp] def g_mul_13__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 111 104 (b_q s i))
@[rtl_simp] def g_mul_13__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 111 104 (a_q s i))
@[rtl_simp] def g_mul_12__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 103 96 (b_q s i))
@[rtl_simp] def g_mul_12__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 103 96 (a_q s i))
@[rtl_simp] def g_mul_11__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 95 88 (b_q s i))
@[rtl_simp] def g_mul_11__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 95 88 (a_q s i))
@[rtl_simp] def g_mul_10__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 87 80 (b_q s i))
@[rtl_simp] def g_mul_10__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 87 80 (a_q s i))
@[rtl_simp] def g_mul_9__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 79 72 (b_q s i))
@[rtl_simp] def g_mul_9__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 79 72 (a_q s i))
@[rtl_simp] def g_mul_8__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 71 64 (b_q s i))
@[rtl_simp] def g_mul_8__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 71 64 (a_q s i))
@[rtl_simp] def g_mul_7__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 63 56 (b_q s i))
@[rtl_simp] def g_mul_7__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 63 56 (a_q s i))
@[rtl_simp] def g_mul_6__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 55 48 (b_q s i))
@[rtl_simp] def g_mul_6__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 55 48 (a_q s i))
@[rtl_simp] def g_mul_5__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 47 40 (b_q s i))
@[rtl_simp] def g_mul_5__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 47 40 (a_q s i))
@[rtl_simp] def g_mul_4__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 39 32 (b_q s i))
@[rtl_simp] def g_mul_4__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 39 32 (a_q s i))
@[rtl_simp] def g_mul_3__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 31 24 (b_q s i))
@[rtl_simp] def g_mul_3__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 31 24 (a_q s i))
@[rtl_simp] def g_mul_2__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 23 16 (b_q s i))
@[rtl_simp] def g_mul_2__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 23 16 (a_q s i))
@[rtl_simp] def g_mul_1__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 15 8 (b_q s i))
@[rtl_simp] def g_mul_1__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 15 8 (a_q s i))
@[rtl_simp] def g_mul_0__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 7 0 (b_q s i))
@[rtl_simp] def g_mul_0__av (s : St) (i : In) : BitVec 8 :=
  (slice 8 7 0 (a_q s i))

@[rtl_simp] def next_g_pad_out_pad_3 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (g_pad_out_pad_2 s i) (const 21 0))
@[rtl_simp] def next_vld_sr (s : St) (i : In) : BitVec 11 :=
  (Btor.ite i.rst_n (concat 11 (slice 10 9 0 (vld_sr s i)) i.vld_i) (const 11 0))
@[rtl_simp] def next_g_pad_out_pad_2 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (g_pad_out_pad_1 s i) (const 21 0))
@[rtl_simp] def next_g_pad_out_pad_1 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (g_pad_out_pad_0 s i) (const 21 0))
@[rtl_simp] def next_g_pad_out_pad_0 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (tree_out s i) (const 21 0))
@[rtl_simp] def next_tree_out (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (g_tree_4__node_0 s i) (g_tree_4__node_1 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_4__node_1 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (g_tree_3__node_2 s i) (g_tree_3__node_3 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_4__node_0 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (g_tree_3__node_0 s i) (g_tree_3__node_1 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_3__node_3 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (g_tree_2__node_6 s i) (g_tree_2__node_7 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_3__node_2 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (g_tree_2__node_4 s i) (g_tree_2__node_5 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_3__node_1 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (g_tree_2__node_2 s i) (g_tree_2__node_3 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_3__node_0 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (g_tree_2__node_0 s i) (g_tree_2__node_1 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_2__node_7 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_14 s i) (g_tree_1__node_15 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_2__node_6 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_12 s i) (g_tree_1__node_13 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_2__node_5 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_10 s i) (g_tree_1__node_11 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_2__node_4 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_8 s i) (g_tree_1__node_9 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_2__node_3 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_6 s i) (g_tree_1__node_7 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_2__node_2 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_4 s i) (g_tree_1__node_5 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_2__node_1 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_2 s i) (g_tree_1__node_3 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_2__node_0 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_0 s i) (g_tree_1__node_1 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_15 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_30 s i) (tree_lv0_31 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_14 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_28 s i) (tree_lv0_29 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_13 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_26 s i) (tree_lv0_27 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_12 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_24 s i) (tree_lv0_25 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_11 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_22 s i) (tree_lv0_23 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_10 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_20 s i) (tree_lv0_21 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_9 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_18 s i) (tree_lv0_19 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_8 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_16 s i) (tree_lv0_17 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_7 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_14 s i) (tree_lv0_15 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_6 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_12 s i) (tree_lv0_13 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_5 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_10 s i) (tree_lv0_11 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_4 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_8 s i) (tree_lv0_9 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_3 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_6 s i) (tree_lv0_7 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_2 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_4 s i) (tree_lv0_5 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_1 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_2 s i) (tree_lv0_3 s i)) (const 21 0))
@[rtl_simp] def next_g_tree_1__node_0 (s : St) (i : In) : BitVec 21 :=
  (Btor.ite i.rst_n (add (tree_lv0_0 s i) (tree_lv0_1 s i)) (const 21 0))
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
@[rtl_simp] def next_a_q (s : St) (i : In) : BitVec 256 :=
  (Btor.ite i.rst_n i.a_i (const 256 0))

/-- 一拍:所有寄存器同时换成 next。 -/
@[rtl_simp] def step (s : St) (i : In) : St :=
  { g_pad_out_pad_3 := next_g_pad_out_pad_3 s i,
    vld_sr := next_vld_sr s i,
    g_pad_out_pad_2 := next_g_pad_out_pad_2 s i,
    g_pad_out_pad_1 := next_g_pad_out_pad_1 s i,
    g_pad_out_pad_0 := next_g_pad_out_pad_0 s i,
    tree_out := next_tree_out s i,
    g_tree_4__node_1 := next_g_tree_4__node_1 s i,
    g_tree_4__node_0 := next_g_tree_4__node_0 s i,
    g_tree_3__node_3 := next_g_tree_3__node_3 s i,
    g_tree_3__node_2 := next_g_tree_3__node_2 s i,
    g_tree_3__node_1 := next_g_tree_3__node_1 s i,
    g_tree_3__node_0 := next_g_tree_3__node_0 s i,
    g_tree_2__node_7 := next_g_tree_2__node_7 s i,
    g_tree_2__node_6 := next_g_tree_2__node_6 s i,
    g_tree_2__node_5 := next_g_tree_2__node_5 s i,
    g_tree_2__node_4 := next_g_tree_2__node_4 s i,
    g_tree_2__node_3 := next_g_tree_2__node_3 s i,
    g_tree_2__node_2 := next_g_tree_2__node_2 s i,
    g_tree_2__node_1 := next_g_tree_2__node_1 s i,
    g_tree_2__node_0 := next_g_tree_2__node_0 s i,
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
  out_o : BitVec 21
  vld_o : BitVec 1

@[rtl_simp] def out (s : St) (i : In) : Out :=
  { out_o := (g_pad_out_pad_3 s i),
    vld_o := (vld_o s i) }

end Aivado.Rtl.Gen.Mac8_T32_W8
