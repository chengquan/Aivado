/-
由 formal/rtl/extract.py 生成,不要手改。
RTL:src/operator/common/core/common_core_mac_int8.v,顶层 common_core_mac_int8,INT8 卷积的点积核(INT8 权重);参数 A_SLOT=8, B_SLOT=8, B_DW=8, MAC_DW=8, TIN=16, TARGET_DELAY=10;宏 无。
yosys:proc; flatten; memory; opt_clean; async2sync; dffunmap; opt_clean; write_btor;再由 formal/rtl/btor2lean.py 逐行翻译。
-/
import AivadoFormal.Rtl.BtorSem

set_option linter.unusedVariables false

namespace Aivado.Rtl.Gen.Mac8_T16_W8
open Aivado.Btor

/-- 一拍的输入(BTOR2 的 input)。 -/
structure In where
  b_i : BitVec 128
  a_i : BitVec 128
  vld_i : BitVec 1
  rst_n : BitVec 1
  clk : BitVec 1

/-- 寄存器(BTOR2 的 state)。 -/
structure St where
  g_pad_out_pad_3 : BitVec 20
  vld_sr : BitVec 10
  g_pad_out_pad_2 : BitVec 20
  g_pad_out_pad_1 : BitVec 20
  g_pad_out_pad_0 : BitVec 20
  tree_out : BitVec 20
  g_tree_3__node_1 : BitVec 20
  g_tree_3__node_0 : BitVec 20
  g_tree_2__node_3 : BitVec 20
  g_tree_2__node_2 : BitVec 20
  g_tree_2__node_1 : BitVec 20
  g_tree_2__node_0 : BitVec 20
  g_tree_1__node_7 : BitVec 20
  g_tree_1__node_6 : BitVec 20
  g_tree_1__node_5 : BitVec 20
  g_tree_1__node_4 : BitVec 20
  g_tree_1__node_3 : BitVec 20
  g_tree_1__node_2 : BitVec 20
  g_tree_1__node_1 : BitVec 20
  g_tree_1__node_0 : BitVec 20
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
  b_q : BitVec 128
  a_q : BitVec 128

@[rtl_simp] def g_pad_out_pad_3 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_pad_out_pad_3 (const 20 0))
@[rtl_simp] def vld_sr (s : St) (i : In) : BitVec 10 :=
  (Btor.ite i.rst_n s.vld_sr (const 10 0))
@[rtl_simp] def vld_o (s : St) (i : In) : BitVec 1 :=
  (slice 1 9 9 (vld_sr s i))
@[rtl_simp] def g_pad_out_pad_2 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_pad_out_pad_2 (const 20 0))
@[rtl_simp] def g_pad_out_pad_1 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_pad_out_pad_1 (const 20 0))
@[rtl_simp] def g_pad_out_pad_0 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_pad_out_pad_0 (const 20 0))
@[rtl_simp] def tree_out (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.tree_out (const 20 0))
@[rtl_simp] def g_tree_3__node_1 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_tree_3__node_1 (const 20 0))
@[rtl_simp] def g_tree_3__node_0 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_tree_3__node_0 (const 20 0))
@[rtl_simp] def g_tree_2__node_3 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_tree_2__node_3 (const 20 0))
@[rtl_simp] def g_tree_2__node_2 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_tree_2__node_2 (const 20 0))
@[rtl_simp] def g_tree_2__node_1 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_tree_2__node_1 (const 20 0))
@[rtl_simp] def g_tree_2__node_0 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_tree_2__node_0 (const 20 0))
@[rtl_simp] def g_tree_1__node_7 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_tree_1__node_7 (const 20 0))
@[rtl_simp] def g_tree_1__node_6 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_tree_1__node_6 (const 20 0))
@[rtl_simp] def g_tree_1__node_5 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_tree_1__node_5 (const 20 0))
@[rtl_simp] def g_tree_1__node_4 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_tree_1__node_4 (const 20 0))
@[rtl_simp] def g_tree_1__node_3 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_tree_1__node_3 (const 20 0))
@[rtl_simp] def g_tree_1__node_2 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_tree_1__node_2 (const 20 0))
@[rtl_simp] def g_tree_1__node_1 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_tree_1__node_1 (const 20 0))
@[rtl_simp] def g_tree_1__node_0 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n s.g_tree_1__node_0 (const 20 0))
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
@[rtl_simp] def tree_lv0_15 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_15 s i)) (concat 19 (slice 1 15 15 (mul_q_15 s i)) (concat 18 (slice 1 15 15 (mul_q_15 s i)) (concat 17 (slice 1 15 15 (mul_q_15 s i)) (mul_q_15 s i)))))
@[rtl_simp] def tree_lv0_14 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_14 s i)) (concat 19 (slice 1 15 15 (mul_q_14 s i)) (concat 18 (slice 1 15 15 (mul_q_14 s i)) (concat 17 (slice 1 15 15 (mul_q_14 s i)) (mul_q_14 s i)))))
@[rtl_simp] def tree_lv0_13 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_13 s i)) (concat 19 (slice 1 15 15 (mul_q_13 s i)) (concat 18 (slice 1 15 15 (mul_q_13 s i)) (concat 17 (slice 1 15 15 (mul_q_13 s i)) (mul_q_13 s i)))))
@[rtl_simp] def tree_lv0_12 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_12 s i)) (concat 19 (slice 1 15 15 (mul_q_12 s i)) (concat 18 (slice 1 15 15 (mul_q_12 s i)) (concat 17 (slice 1 15 15 (mul_q_12 s i)) (mul_q_12 s i)))))
@[rtl_simp] def tree_lv0_11 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_11 s i)) (concat 19 (slice 1 15 15 (mul_q_11 s i)) (concat 18 (slice 1 15 15 (mul_q_11 s i)) (concat 17 (slice 1 15 15 (mul_q_11 s i)) (mul_q_11 s i)))))
@[rtl_simp] def tree_lv0_10 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_10 s i)) (concat 19 (slice 1 15 15 (mul_q_10 s i)) (concat 18 (slice 1 15 15 (mul_q_10 s i)) (concat 17 (slice 1 15 15 (mul_q_10 s i)) (mul_q_10 s i)))))
@[rtl_simp] def tree_lv0_9 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_9 s i)) (concat 19 (slice 1 15 15 (mul_q_9 s i)) (concat 18 (slice 1 15 15 (mul_q_9 s i)) (concat 17 (slice 1 15 15 (mul_q_9 s i)) (mul_q_9 s i)))))
@[rtl_simp] def tree_lv0_8 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_8 s i)) (concat 19 (slice 1 15 15 (mul_q_8 s i)) (concat 18 (slice 1 15 15 (mul_q_8 s i)) (concat 17 (slice 1 15 15 (mul_q_8 s i)) (mul_q_8 s i)))))
@[rtl_simp] def tree_lv0_7 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_7 s i)) (concat 19 (slice 1 15 15 (mul_q_7 s i)) (concat 18 (slice 1 15 15 (mul_q_7 s i)) (concat 17 (slice 1 15 15 (mul_q_7 s i)) (mul_q_7 s i)))))
@[rtl_simp] def tree_lv0_6 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_6 s i)) (concat 19 (slice 1 15 15 (mul_q_6 s i)) (concat 18 (slice 1 15 15 (mul_q_6 s i)) (concat 17 (slice 1 15 15 (mul_q_6 s i)) (mul_q_6 s i)))))
@[rtl_simp] def tree_lv0_5 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_5 s i)) (concat 19 (slice 1 15 15 (mul_q_5 s i)) (concat 18 (slice 1 15 15 (mul_q_5 s i)) (concat 17 (slice 1 15 15 (mul_q_5 s i)) (mul_q_5 s i)))))
@[rtl_simp] def tree_lv0_4 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_4 s i)) (concat 19 (slice 1 15 15 (mul_q_4 s i)) (concat 18 (slice 1 15 15 (mul_q_4 s i)) (concat 17 (slice 1 15 15 (mul_q_4 s i)) (mul_q_4 s i)))))
@[rtl_simp] def tree_lv0_3 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_3 s i)) (concat 19 (slice 1 15 15 (mul_q_3 s i)) (concat 18 (slice 1 15 15 (mul_q_3 s i)) (concat 17 (slice 1 15 15 (mul_q_3 s i)) (mul_q_3 s i)))))
@[rtl_simp] def tree_lv0_2 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_2 s i)) (concat 19 (slice 1 15 15 (mul_q_2 s i)) (concat 18 (slice 1 15 15 (mul_q_2 s i)) (concat 17 (slice 1 15 15 (mul_q_2 s i)) (mul_q_2 s i)))))
@[rtl_simp] def tree_lv0_1 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_1 s i)) (concat 19 (slice 1 15 15 (mul_q_1 s i)) (concat 18 (slice 1 15 15 (mul_q_1 s i)) (concat 17 (slice 1 15 15 (mul_q_1 s i)) (mul_q_1 s i)))))
@[rtl_simp] def tree_lv0_0 (s : St) (i : In) : BitVec 20 :=
  (concat 20 (slice 1 15 15 (mul_q_0 s i)) (concat 19 (slice 1 15 15 (mul_q_0 s i)) (concat 18 (slice 1 15 15 (mul_q_0 s i)) (concat 17 (slice 1 15 15 (mul_q_0 s i)) (mul_q_0 s i)))))
@[rtl_simp] def b_q (s : St) (i : In) : BitVec 128 :=
  (Btor.ite i.rst_n s.b_q (const 128 0))
@[rtl_simp] def g_mul_15__bv (s : St) (i : In) : BitVec 8 :=
  (slice 8 127 120 (b_q s i))
@[rtl_simp] def a_q (s : St) (i : In) : BitVec 128 :=
  (Btor.ite i.rst_n s.a_q (const 128 0))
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

@[rtl_simp] def next_g_pad_out_pad_3 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (g_pad_out_pad_2 s i) (const 20 0))
@[rtl_simp] def next_vld_sr (s : St) (i : In) : BitVec 10 :=
  (Btor.ite i.rst_n (concat 10 (slice 9 8 0 (vld_sr s i)) i.vld_i) (const 10 0))
@[rtl_simp] def next_g_pad_out_pad_2 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (g_pad_out_pad_1 s i) (const 20 0))
@[rtl_simp] def next_g_pad_out_pad_1 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (g_pad_out_pad_0 s i) (const 20 0))
@[rtl_simp] def next_g_pad_out_pad_0 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (tree_out s i) (const 20 0))
@[rtl_simp] def next_tree_out (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (add (g_tree_3__node_0 s i) (g_tree_3__node_1 s i)) (const 20 0))
@[rtl_simp] def next_g_tree_3__node_1 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (add (g_tree_2__node_2 s i) (g_tree_2__node_3 s i)) (const 20 0))
@[rtl_simp] def next_g_tree_3__node_0 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (add (g_tree_2__node_0 s i) (g_tree_2__node_1 s i)) (const 20 0))
@[rtl_simp] def next_g_tree_2__node_3 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_6 s i) (g_tree_1__node_7 s i)) (const 20 0))
@[rtl_simp] def next_g_tree_2__node_2 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_4 s i) (g_tree_1__node_5 s i)) (const 20 0))
@[rtl_simp] def next_g_tree_2__node_1 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_2 s i) (g_tree_1__node_3 s i)) (const 20 0))
@[rtl_simp] def next_g_tree_2__node_0 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (add (g_tree_1__node_0 s i) (g_tree_1__node_1 s i)) (const 20 0))
@[rtl_simp] def next_g_tree_1__node_7 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (add (tree_lv0_14 s i) (tree_lv0_15 s i)) (const 20 0))
@[rtl_simp] def next_g_tree_1__node_6 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (add (tree_lv0_12 s i) (tree_lv0_13 s i)) (const 20 0))
@[rtl_simp] def next_g_tree_1__node_5 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (add (tree_lv0_10 s i) (tree_lv0_11 s i)) (const 20 0))
@[rtl_simp] def next_g_tree_1__node_4 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (add (tree_lv0_8 s i) (tree_lv0_9 s i)) (const 20 0))
@[rtl_simp] def next_g_tree_1__node_3 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (add (tree_lv0_6 s i) (tree_lv0_7 s i)) (const 20 0))
@[rtl_simp] def next_g_tree_1__node_2 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (add (tree_lv0_4 s i) (tree_lv0_5 s i)) (const 20 0))
@[rtl_simp] def next_g_tree_1__node_1 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (add (tree_lv0_2 s i) (tree_lv0_3 s i)) (const 20 0))
@[rtl_simp] def next_g_tree_1__node_0 (s : St) (i : In) : BitVec 20 :=
  (Btor.ite i.rst_n (add (tree_lv0_0 s i) (tree_lv0_1 s i)) (const 20 0))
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
@[rtl_simp] def next_b_q (s : St) (i : In) : BitVec 128 :=
  (Btor.ite i.rst_n i.b_i (const 128 0))
@[rtl_simp] def next_a_q (s : St) (i : In) : BitVec 128 :=
  (Btor.ite i.rst_n i.a_i (const 128 0))

/-- 一拍:所有寄存器同时换成 next。 -/
@[rtl_simp] def step (s : St) (i : In) : St :=
  { g_pad_out_pad_3 := next_g_pad_out_pad_3 s i,
    vld_sr := next_vld_sr s i,
    g_pad_out_pad_2 := next_g_pad_out_pad_2 s i,
    g_pad_out_pad_1 := next_g_pad_out_pad_1 s i,
    g_pad_out_pad_0 := next_g_pad_out_pad_0 s i,
    tree_out := next_tree_out s i,
    g_tree_3__node_1 := next_g_tree_3__node_1 s i,
    g_tree_3__node_0 := next_g_tree_3__node_0 s i,
    g_tree_2__node_3 := next_g_tree_2__node_3 s i,
    g_tree_2__node_2 := next_g_tree_2__node_2 s i,
    g_tree_2__node_1 := next_g_tree_2__node_1 s i,
    g_tree_2__node_0 := next_g_tree_2__node_0 s i,
    g_tree_1__node_7 := next_g_tree_1__node_7 s i,
    g_tree_1__node_6 := next_g_tree_1__node_6 s i,
    g_tree_1__node_5 := next_g_tree_1__node_5 s i,
    g_tree_1__node_4 := next_g_tree_1__node_4 s i,
    g_tree_1__node_3 := next_g_tree_1__node_3 s i,
    g_tree_1__node_2 := next_g_tree_1__node_2 s i,
    g_tree_1__node_1 := next_g_tree_1__node_1 s i,
    g_tree_1__node_0 := next_g_tree_1__node_0 s i,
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
  out_o : BitVec 20
  vld_o : BitVec 1

@[rtl_simp] def out (s : St) (i : In) : Out :=
  { out_o := (g_pad_out_pad_3 s i),
    vld_o := (vld_o s i) }

end Aivado.Rtl.Gen.Mac8_T16_W8
