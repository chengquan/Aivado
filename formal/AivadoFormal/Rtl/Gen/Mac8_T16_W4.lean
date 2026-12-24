/-
由 formal/rtl/extract.py 生成,不要手改。
RTL:src/operator/common/core/common_core_mac_int8.v,顶层 common_core_mac_int8,INT8 卷积的点积核(INT4 权重档 W4A8);参数 A_SLOT=8, B_SLOT=4, B_DW=4, MAC_DW=8, TIN=16, TARGET_DELAY=10;宏 无。
yosys:proc; flatten; memory; opt_clean; async2sync; dffunmap; opt_clean; write_btor;再由 formal/rtl/btor2lean.py 逐行翻译。
-/
import AivadoFormal.Rtl.BtorSem

set_option linter.unusedVariables false

namespace Aivado.Rtl.Gen.Mac8_T16_W4
open Aivado.Btor

/-- 一拍的输入(BTOR2 的 input)。 -/
structure In where
  b_i : BitVec 64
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
  b_q : BitVec 64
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
@[rtl_simp] def b_q (s : St) (i : In) : BitVec 64 :=
  (Btor.ite i.rst_n s.b_q (const 64 0))
@[rtl_simp] def g_mul_15__bv (s : St) (i : In) : BitVec 8 :=
  (concat 8 (slice 1 63 63 (b_q s i)) (concat 7 (slice 1 63 63 (b_q s i)) (concat 6 (slice 1 63 63 (b_q s i)) (concat 5 (slice 1 63 63 (b_q s i)) (slice 4 63 60 (b_q s i))))))
@[rtl_simp] def g_mul_15__bw (s : St) (i : In) : BitVec 4 :=
  (slice 4 63 60 (b_q s i))
@[rtl_simp] def a_q (s : St) (i : In) : BitVec 128 :=
  (Btor.ite i.rst_n s.a_q (const 128 0))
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
@[rtl_simp] def next_b_q (s : St) (i : In) : BitVec 64 :=
  (Btor.ite i.rst_n i.b_i (const 64 0))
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

end Aivado.Rtl.Gen.Mac8_T16_W4
