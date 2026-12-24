/-
Rtl/Proof/Mac8_T64_W4.lean —— 由 formal/rtl/extract.py 按 Mac8 的生成器写出,不要手改。

INT8 卷积的点积核(INT4 权重档 W4A8):common_core_mac_int8,TIN = 64、权重 4 位(槽宽 4)、部分和 OUT_DW = 22 位、加法树 6 级、总延迟 12 拍。
两条主定理:
  · refines:复位撤掉时一拍里每一级寄存器和模型(Int8Mac.lean)对得上 —— 乘积寄存器 = 两个通道的有符号数相乘,
    加法树第 j+1 级 = 模型的 pairSum(第 j 级)(第 j 级落在 [−16256·2^j, 16384·2^j] 里时,也就是不溢出时),
    补拍寄存器逐级照搬,输出 = 最后一级补拍;
  · window:从任意状态起,复位撤掉的 12 拍之后,输出的有符号值 = 第一拍送进来的激活和权重的点积
    (Int8Mac.dot,激活取 8 位、权重取 4 位,都当有符号数)。不需要任何关于初始状态的假设:
    这是一条纯前馈流水,12 拍之后每个寄存器都只取决于输入。
vld_o 那条延迟线不在定理里(唯一的例化点 conv_core_col_pair 不接它)。
-/
import AivadoFormal.Rtl.Gen.Mac8_T64_W4
import AivadoFormal.Rtl.MacSpec

namespace Aivado.Rtl.Gen.Mac8_T64_W4
open Aivado Aivado.Btor Aivado.Rtl.MacSpec

-- TIN = 64 时列表有 64 项、窗口定理里的状态套了 11 层 step,展开时递归深度超过默认值
set_option maxRecDepth 100000

/-! ### 寄存器按级排成列表(第 0 级是 TIN 个乘积,第 6 级是加法树末级 tree_out) -/

def lv0 (s : St) : List (BitVec 16) :=
  [s.mul_q_0, s.mul_q_1, s.mul_q_2, s.mul_q_3, s.mul_q_4, s.mul_q_5, s.mul_q_6, s.mul_q_7,
   s.mul_q_8, s.mul_q_9, s.mul_q_10, s.mul_q_11, s.mul_q_12, s.mul_q_13, s.mul_q_14, s.mul_q_15,
   s.mul_q_16, s.mul_q_17, s.mul_q_18, s.mul_q_19, s.mul_q_20, s.mul_q_21, s.mul_q_22, s.mul_q_23,
   s.mul_q_24, s.mul_q_25, s.mul_q_26, s.mul_q_27, s.mul_q_28, s.mul_q_29, s.mul_q_30, s.mul_q_31,
   s.mul_q_32, s.mul_q_33, s.mul_q_34, s.mul_q_35, s.mul_q_36, s.mul_q_37, s.mul_q_38, s.mul_q_39,
   s.mul_q_40, s.mul_q_41, s.mul_q_42, s.mul_q_43, s.mul_q_44, s.mul_q_45, s.mul_q_46, s.mul_q_47,
   s.mul_q_48, s.mul_q_49, s.mul_q_50, s.mul_q_51, s.mul_q_52, s.mul_q_53, s.mul_q_54, s.mul_q_55,
   s.mul_q_56, s.mul_q_57, s.mul_q_58, s.mul_q_59, s.mul_q_60, s.mul_q_61, s.mul_q_62, s.mul_q_63]

def lv1 (s : St) : List (BitVec 22) :=
  [s.g_tree_1__node_0, s.g_tree_1__node_1, s.g_tree_1__node_2, s.g_tree_1__node_3, s.g_tree_1__node_4, s.g_tree_1__node_5, s.g_tree_1__node_6, s.g_tree_1__node_7,
   s.g_tree_1__node_8, s.g_tree_1__node_9, s.g_tree_1__node_10, s.g_tree_1__node_11, s.g_tree_1__node_12, s.g_tree_1__node_13, s.g_tree_1__node_14, s.g_tree_1__node_15,
   s.g_tree_1__node_16, s.g_tree_1__node_17, s.g_tree_1__node_18, s.g_tree_1__node_19, s.g_tree_1__node_20, s.g_tree_1__node_21, s.g_tree_1__node_22, s.g_tree_1__node_23,
   s.g_tree_1__node_24, s.g_tree_1__node_25, s.g_tree_1__node_26, s.g_tree_1__node_27, s.g_tree_1__node_28, s.g_tree_1__node_29, s.g_tree_1__node_30, s.g_tree_1__node_31]

def lv2 (s : St) : List (BitVec 22) :=
  [s.g_tree_2__node_0, s.g_tree_2__node_1, s.g_tree_2__node_2, s.g_tree_2__node_3, s.g_tree_2__node_4, s.g_tree_2__node_5, s.g_tree_2__node_6, s.g_tree_2__node_7,
   s.g_tree_2__node_8, s.g_tree_2__node_9, s.g_tree_2__node_10, s.g_tree_2__node_11, s.g_tree_2__node_12, s.g_tree_2__node_13, s.g_tree_2__node_14, s.g_tree_2__node_15]

def lv3 (s : St) : List (BitVec 22) :=
  [s.g_tree_3__node_0, s.g_tree_3__node_1, s.g_tree_3__node_2, s.g_tree_3__node_3, s.g_tree_3__node_4, s.g_tree_3__node_5, s.g_tree_3__node_6, s.g_tree_3__node_7]

def lv4 (s : St) : List (BitVec 22) :=
  [s.g_tree_4__node_0, s.g_tree_4__node_1, s.g_tree_4__node_2, s.g_tree_4__node_3]

def lv5 (s : St) : List (BitVec 22) :=
  [s.g_tree_5__node_0, s.g_tree_5__node_1]

def lv6 (s : St) : List (BitVec 22) :=
  [s.tree_out]

/-- 模型这边的乘积:第 k 个激活(8 位)× 第 k 个权重(4 位),都当有符号数。 -/
abbrev P (a : BitVec 512) (b : BitVec 256) : List Int := prods 64 8 8 4 4 a b

theorem P_eq (a : BitVec 512) (b : BitVec 256) : P a b =
    [lane 8 8 0 a * lane 4 4 0 b, lane 8 8 1 a * lane 4 4 1 b, lane 8 8 2 a * lane 4 4 2 b, lane 8 8 3 a * lane 4 4 3 b,
     lane 8 8 4 a * lane 4 4 4 b, lane 8 8 5 a * lane 4 4 5 b, lane 8 8 6 a * lane 4 4 6 b, lane 8 8 7 a * lane 4 4 7 b,
     lane 8 8 8 a * lane 4 4 8 b, lane 8 8 9 a * lane 4 4 9 b, lane 8 8 10 a * lane 4 4 10 b, lane 8 8 11 a * lane 4 4 11 b,
     lane 8 8 12 a * lane 4 4 12 b, lane 8 8 13 a * lane 4 4 13 b, lane 8 8 14 a * lane 4 4 14 b, lane 8 8 15 a * lane 4 4 15 b,
     lane 8 8 16 a * lane 4 4 16 b, lane 8 8 17 a * lane 4 4 17 b, lane 8 8 18 a * lane 4 4 18 b, lane 8 8 19 a * lane 4 4 19 b,
     lane 8 8 20 a * lane 4 4 20 b, lane 8 8 21 a * lane 4 4 21 b, lane 8 8 22 a * lane 4 4 22 b, lane 8 8 23 a * lane 4 4 23 b,
     lane 8 8 24 a * lane 4 4 24 b, lane 8 8 25 a * lane 4 4 25 b, lane 8 8 26 a * lane 4 4 26 b, lane 8 8 27 a * lane 4 4 27 b,
     lane 8 8 28 a * lane 4 4 28 b, lane 8 8 29 a * lane 4 4 29 b, lane 8 8 30 a * lane 4 4 30 b, lane 8 8 31 a * lane 4 4 31 b,
     lane 8 8 32 a * lane 4 4 32 b, lane 8 8 33 a * lane 4 4 33 b, lane 8 8 34 a * lane 4 4 34 b, lane 8 8 35 a * lane 4 4 35 b,
     lane 8 8 36 a * lane 4 4 36 b, lane 8 8 37 a * lane 4 4 37 b, lane 8 8 38 a * lane 4 4 38 b, lane 8 8 39 a * lane 4 4 39 b,
     lane 8 8 40 a * lane 4 4 40 b, lane 8 8 41 a * lane 4 4 41 b, lane 8 8 42 a * lane 4 4 42 b, lane 8 8 43 a * lane 4 4 43 b,
     lane 8 8 44 a * lane 4 4 44 b, lane 8 8 45 a * lane 4 4 45 b, lane 8 8 46 a * lane 4 4 46 b, lane 8 8 47 a * lane 4 4 47 b,
     lane 8 8 48 a * lane 4 4 48 b, lane 8 8 49 a * lane 4 4 49 b, lane 8 8 50 a * lane 4 4 50 b, lane 8 8 51 a * lane 4 4 51 b,
     lane 8 8 52 a * lane 4 4 52 b, lane 8 8 53 a * lane 4 4 53 b, lane 8 8 54 a * lane 4 4 54 b, lane 8 8 55 a * lane 4 4 55 b,
     lane 8 8 56 a * lane 4 4 56 b, lane 8 8 57 a * lane 4 4 57 b, lane 8 8 58 a * lane 4 4 58 b, lane 8 8 59 a * lane 4 4 59 b,
     lane 8 8 60 a * lane 4 4 60 b, lane 8 8 61 a * lane 4 4 61 b, lane 8 8 62 a * lane 4 4 62 b, lane 8 8 63 a * lane 4 4 63 b] := rfl

/-! ### 每一拍(复位撤掉时),位向量那一层 -/

theorem step_a (s : St) (i : In) (hr : i.rst_n = 1#1) : (step s i).a_q = i.a_i := by
  simp [step, next_a_q, Btor.ite, hr]
theorem step_b (s : St) (i : In) (hr : i.rst_n = 1#1) : (step s i).b_q = i.b_i := by
  simp [step, next_b_q, Btor.ite, hr]

theorem step_lv0 (s : St) (i : In) (hr : i.rst_n = 1#1) : ints (lv0 (step s i)) = P s.a_q s.b_q := by
  rw [P_eq]
  simp only [lv0, ints, List.map_cons, List.map_nil, rtl_simp, Btor.ite, hr, ite_true]
  simp (disch := decide) only [concat_sign_slice0, concat_sign_slice, mul_sext_toInt, BitVec.toInt_signExtend_of_le]
  rfl

theorem step_lv1 (s : St) (i : In) (hr : i.rst_n = 1#1) :
    lv1 (step s i) = pairAdd ((lv0 s).map (fun x => x.signExtend 22)) := by
  simp only [lv1, lv0, List.map_cons, List.map_nil, rtl_simp, Btor.ite, hr, ite_true, pairAdd, Btor.add]
  simp (disch := decide) only [concat_sign0, concat_sign]

theorem step_lv2 (s : St) (i : In) (hr : i.rst_n = 1#1) : lv2 (step s i) = pairAdd (lv1 s) := by
  simp only [lv2, lv1, rtl_simp, Btor.ite, hr, ite_true, pairAdd, Btor.add]

theorem step_lv3 (s : St) (i : In) (hr : i.rst_n = 1#1) : lv3 (step s i) = pairAdd (lv2 s) := by
  simp only [lv3, lv2, rtl_simp, Btor.ite, hr, ite_true, pairAdd, Btor.add]

theorem step_lv4 (s : St) (i : In) (hr : i.rst_n = 1#1) : lv4 (step s i) = pairAdd (lv3 s) := by
  simp only [lv4, lv3, rtl_simp, Btor.ite, hr, ite_true, pairAdd, Btor.add]

theorem step_lv5 (s : St) (i : In) (hr : i.rst_n = 1#1) : lv5 (step s i) = pairAdd (lv4 s) := by
  simp only [lv5, lv4, rtl_simp, Btor.ite, hr, ite_true, pairAdd, Btor.add]

theorem step_lv6 (s : St) (i : In) (hr : i.rst_n = 1#1) : lv6 (step s i) = pairAdd (lv5 s) := by
  simp only [lv6, lv5, rtl_simp, Btor.ite, hr, ite_true, pairAdd, Btor.add]

theorem step_pad0 (s : St) (i : In) (hr : i.rst_n = 1#1) : (step s i).g_pad_out_pad_0 = s.tree_out := by
  simp [step, next_g_pad_out_pad_0, tree_out, Btor.ite, hr]
theorem step_pad1 (s : St) (i : In) (hr : i.rst_n = 1#1) :
    (step s i).g_pad_out_pad_1 = s.g_pad_out_pad_0 := by
  simp [step, next_g_pad_out_pad_1, g_pad_out_pad_0, Btor.ite, hr]
theorem step_pad2 (s : St) (i : In) (hr : i.rst_n = 1#1) :
    (step s i).g_pad_out_pad_2 = s.g_pad_out_pad_1 := by
  simp [step, next_g_pad_out_pad_2, g_pad_out_pad_1, Btor.ite, hr]
theorem step_pad3 (s : St) (i : In) (hr : i.rst_n = 1#1) :
    (step s i).g_pad_out_pad_3 = s.g_pad_out_pad_2 := by
  simp [step, next_g_pad_out_pad_3, g_pad_out_pad_2, Btor.ite, hr]
theorem out_eq (s : St) (i : In) (hr : i.rst_n = 1#1) : (out s i).out_o = s.g_pad_out_pad_3 := by
  simp [out, g_pad_out_pad_3, Btor.ite, hr]

/-! ### 主定理 -/

/-- ★一拍的对应(复位撤掉时):乘积寄存器 = 模型的乘积;加法树第 j+1 级 = 模型的 pairSum(第 j 级),
    条件是第 j 级落在 [−16256·2^j, 16384·2^j] 里(模型的 tree_no_overflow:从乘积一级级加上来的值都满足);
    补拍寄存器逐级照搬;输出 = 最后一级补拍。 -/
theorem refines (s : St) (i : In) (hr : i.rst_n = 1#1) :
    ints (lv0 (step s i)) = P s.a_q s.b_q ∧
    (AllIn (-16256 * 2 ^ 0) (16384 * 2 ^ 0) (ints (lv0 s)) → ints (lv1 (step s i)) = pairSum (ints (lv0 s))) ∧
    (AllIn (-16256 * 2 ^ 1) (16384 * 2 ^ 1) (ints (lv1 s)) → ints (lv2 (step s i)) = pairSum (ints (lv1 s))) ∧
    (AllIn (-16256 * 2 ^ 2) (16384 * 2 ^ 2) (ints (lv2 s)) → ints (lv3 (step s i)) = pairSum (ints (lv2 s))) ∧
    (AllIn (-16256 * 2 ^ 3) (16384 * 2 ^ 3) (ints (lv3 s)) → ints (lv4 (step s i)) = pairSum (ints (lv3 s))) ∧
    (AllIn (-16256 * 2 ^ 4) (16384 * 2 ^ 4) (ints (lv4 s)) → ints (lv5 (step s i)) = pairSum (ints (lv4 s))) ∧
    (AllIn (-16256 * 2 ^ 5) (16384 * 2 ^ 5) (ints (lv5 s)) → ints (lv6 (step s i)) = pairSum (ints (lv5 s))) ∧
    (step s i).g_pad_out_pad_0 = s.tree_out ∧
    (step s i).g_pad_out_pad_1 = s.g_pad_out_pad_0 ∧
    (step s i).g_pad_out_pad_2 = s.g_pad_out_pad_1 ∧
    (step s i).g_pad_out_pad_3 = s.g_pad_out_pad_2 ∧
    (out s i).out_o = s.g_pad_out_pad_3 := by
  refine ⟨step_lv0 s i hr, ?_⟩
  refine ⟨fun h => ?_, ?_⟩
  · rw [step_lv1 s i hr, pairAdd_ints (lo := -16256 * 2 ^ 0) (hi := 16384 * 2 ^ 0) (by decide) (by decide) _
      (by rw [ints_map_sext _ _ (by decide)]; exact h), ints_map_sext _ _ (by decide)]
  refine ⟨fun h => ?_, ?_⟩
  · rw [step_lv2 s i hr, pairAdd_ints (by decide) (by decide) _ h]
  refine ⟨fun h => ?_, ?_⟩
  · rw [step_lv3 s i hr, pairAdd_ints (by decide) (by decide) _ h]
  refine ⟨fun h => ?_, ?_⟩
  · rw [step_lv4 s i hr, pairAdd_ints (by decide) (by decide) _ h]
  refine ⟨fun h => ?_, ?_⟩
  · rw [step_lv5 s i hr, pairAdd_ints (by decide) (by decide) _ h]
  refine ⟨fun h => ?_, ?_⟩
  · rw [step_lv6 s i hr, pairAdd_ints (by decide) (by decide) _ h]
  exact ⟨step_pad0 s i hr, step_pad1 s i hr, step_pad2 s i hr, step_pad3 s i hr, out_eq s i hr⟩

/-- ★窗口:从任意状态 s 起,送进 x0 和后面 11 拍(复位都撤掉),第 12 拍的输出 out_o 的有符号值
    = x0 送进来的激活和权重的点积 Int8Mac.dot(TIN = 64)。不需要初始状态的假设。 -/
theorem window (s : St) (x0 : In) (xs : List In) (io : In) (hlen : xs.length = 11)
    (h0 : x0.rst_n = 1#1) (hxs : ∀ x ∈ xs, x.rst_n = 1#1) (ho : io.rst_n = 1#1) :
    (out (xs.foldl step (step s x0)) io).out_o.toInt =
      dot 64 (fun k => lane 8 8 k x0.a_i) (fun k => lane 4 4 k x0.b_i) := by
  match xs, hlen with
  | [x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11], _ =>
    have h1 := hxs x1 (by simp)
    have h2 := hxs x2 (by simp)
    have h3 := hxs x3 (by simp)
    have h4 := hxs x4 (by simp)
    have h5 := hxs x5 (by simp)
    have h6 := hxs x6 (by simp)
    have h7 := hxs x7 (by simp)
    have h8 := hxs x8 (by simp)
    have h9 := hxs x9 (by simp)
    have h10 := hxs x10 (by simp)
    have h11 := hxs x11 (by simp)
    simp only [List.foldl]
    rw [out_eq _ _ ho, step_pad3 _ _ h11, step_pad2 _ _ h10, step_pad1 _ _ h9, step_pad0 _ _ h8]
    generalize hs2 : step (step s x0) x1 = s2
    have hP : ints (lv0 s2) = P x0.a_i x0.b_i := by
      rw [← hs2, step_lv0 _ _ h1, step_a _ _ h0, step_b _ _ h0]
    have hb : AllIn (-16256) 16384 (ints ((lv0 s2).map (fun x => x.signExtend 22))) := by
      rw [ints_map_sext _ _ (by decide), hP]
      exact prods_allIn4 _ _ _ _ _
    have ht : lv6 (step (step (step (step (step (step (s2) x2) x3) x4) x5) x6) x7) = treeBV 6 ((lv0 s2).map (fun x => x.signExtend 22)) := by
      rw [step_lv6 _ _ h7, step_lv5 _ _ h6, step_lv4 _ _ h5, step_lv3 _ _ h4, step_lv2 _ _ h3, step_lv1 _ _ h2]; simp only [treeBV]
    have hi := congrArg ints ht
    rw [treeBV_ints 6 (-16256) 16384 _ (by decide) (by decide) (by decide) (by decide) hb,
      ints_map_sext _ _ (by decide), hP,
      tree_eq_sum 6 _ (by simp [P, prods_length])] at hi
    simp only [lv6, ints, List.map_cons, List.map_nil, List.cons.injEq, and_true] at hi
    rw [hi, prods_sum]

end Aivado.Rtl.Gen.Mac8_T64_W4
