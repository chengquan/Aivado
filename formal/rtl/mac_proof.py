#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""mac_proof.py —— INT8 点积核 common_core_mac_int8 的证明文件生成器(extract.py 调它;不在信任基里)。

拆分器的证明对所有 DW 是同一段文字,用 templates/*.lean.in 换几个数就行;点积核不一样:寄存器的个数随 TIN 变
(TIN 个乘积、TIN/2 + TIN/4 + … 个加法树节点),所以证明里「把寄存器按级排成列表」那几段、窗口定理里逐拍的步骤
要按 TIN 写出来。这里只生成证明的文字,写错了的后果是 Lean 证不过(lake build 红),不会把错的东西当成证过。

证明的结构(每个组合一样):
  lv0 .. lvK      寄存器按级排成列表(第 0 级 TIN 个乘积、第 K = clog2(TIN) 级是 tree_out);
  step_*          复位撤掉时一拍里每一级怎么从上一级来(位向量那一层,只是展开网表);
  refines         每一级的整数值 = 模型(Int8Mac.lean)的 pairSum / 乘积,条件是上一级不溢出;
  window          从任意状态起 TARGET_DELAY 拍之后,输出的有符号值 = Int8Mac.dot。
共用的引理在 formal/AivadoFormal/Rtl/MacSpec.lean。
"""


def mac_proof_text(name, tin, bdw, bslot, desc, ow=None):
    """ow:部分和位宽,默认 16 + clog2(TIN);extract.py 从生成的网表里读(反例对照改了位宽时证明照着网表写,
    证不过的地方就落在「不溢出」那几步上,而不是类型对不上)。"""
    lv = tin.bit_length() - 1
    assert 1 << lv == tin
    if ow is None:
        ow = 16 + lv
    #   conv_core_col_pair 传 TARGET_DELAY = 6 + clog2(TIN);核自己 CORE_DELAY = 2 + clog2(TIN) → 输出补 4 拍
    pad = 4
    d = 2 + lv + pad
    adw = 8 * tin
    bw = bslot * tin

    def fields(j):
        if j == 0:
            return ["s.mul_q_%d" % k for k in range(tin)]
        if j == lv:
            return ["s.tree_out"]
        return ["s.g_tree_%d__node_%d" % (j, k) for k in range(tin >> j)]

    o = []
    w = o.append
    w("/-")
    w("Rtl/Proof/%s.lean —— 由 formal/rtl/extract.py 按 Mac8 的生成器写出,不要手改。" % name)
    w("")
    w("%s:common_core_mac_int8,TIN = %d、权重 %d 位(槽宽 %d)、部分和 OUT_DW = %d 位、"
      "加法树 %d 级、总延迟 %d 拍。" % (desc, tin, bdw, bslot, ow, lv, d))
    w("两条主定理:")
    w("  · refines:复位撤掉时一拍里每一级寄存器和模型(Int8Mac.lean)对得上 —— 乘积寄存器 = 两个通道的有符号数相乘,")
    w("    加法树第 j+1 级 = 模型的 pairSum(第 j 级)(第 j 级落在 [−16256·2^j, 16384·2^j] 里时,也就是不溢出时),")
    w("    补拍寄存器逐级照搬,输出 = 最后一级补拍;")
    w("  · window:从任意状态起,复位撤掉的 %d 拍之后,输出的有符号值 = 第一拍送进来的激活和权重的点积" % d)
    w("    (Int8Mac.dot,激活取 8 位、权重取 %d 位,都当有符号数)。不需要任何关于初始状态的假设:" % bdw)
    w("    这是一条纯前馈流水,%d 拍之后每个寄存器都只取决于输入。" % d)
    w("vld_o 那条延迟线不在定理里(唯一的例化点 conv_core_col_pair 不接它)。")
    w("-/")
    w("import AivadoFormal.Rtl.Gen.%s" % name)
    w("import AivadoFormal.Rtl.MacSpec")
    w("")
    w("namespace Aivado.Rtl.Gen.%s" % name)
    w("open Aivado Aivado.Btor Aivado.Rtl.MacSpec")
    w("")
    w("-- TIN = 64 时列表有 64 项、窗口定理里的状态套了 11 层 step,展开时递归深度超过默认值")
    w("set_option maxRecDepth 100000")
    w("")
    w("/-! ### 寄存器按级排成列表(第 0 级是 TIN 个乘积,第 %d 级是加法树末级 tree_out) -/" % lv)
    w("")
    for j in range(lv + 1):
        width = 16 if j == 0 else ow
        w("def lv%d (s : St) : List (BitVec %d) :=" % (j, width))
        fs = fields(j)
        lines = []
        for k in range(0, len(fs), 8):
            lines.append(", ".join(fs[k:k + 8]))
        w("  [" + ",\n   ".join(lines) + "]")
        w("")
    w("/-- 模型这边的乘积:第 k 个激活(8 位)× 第 k 个权重(%d 位),都当有符号数。 -/" % bdw)
    w("abbrev P (a : BitVec %d) (b : BitVec %d) : List Int := prods %d 8 8 %d %d a b" % (adw, bw, tin, bdw, bslot))
    w("")
    w("theorem P_eq (a : BitVec %d) (b : BitVec %d) : P a b =" % (adw, bw))
    items = ["lane 8 8 %d a * lane %d %d %d b" % (k, bdw, bslot, k) for k in range(tin)]
    lines = []
    for k in range(0, len(items), 4):
        lines.append(", ".join(items[k:k + 4]))
    w("    [" + ",\n     ".join(lines) + "] := rfl")
    w("")
    w("/-! ### 每一拍(复位撤掉时),位向量那一层 -/")
    w("")
    w("theorem step_a (s : St) (i : In) (hr : i.rst_n = 1#1) : (step s i).a_q = i.a_i := by")
    w("  simp [step, next_a_q, Btor.ite, hr]")
    w("theorem step_b (s : St) (i : In) (hr : i.rst_n = 1#1) : (step s i).b_q = i.b_i := by")
    w("  simp [step, next_b_q, Btor.ite, hr]")
    w("")
    w("theorem step_lv0 (s : St) (i : In) (hr : i.rst_n = 1#1) : ints (lv0 (step s i)) = P s.a_q s.b_q := by")
    w("  rw [P_eq]")
    w("  simp only [lv0, ints, List.map_cons, List.map_nil, rtl_simp, Btor.ite, hr, ite_true]")
    if bdw == 8:
        w("  simp only [mul_sext_toInt]")
    else:
        w("  simp (disch := decide) only [concat_sign_slice0, concat_sign_slice, mul_sext_toInt, BitVec.toInt_signExtend_of_le]")
    w("  rfl")
    w("")
    w("theorem step_lv1 (s : St) (i : In) (hr : i.rst_n = 1#1) :")
    w("    lv1 (step s i) = pairAdd ((lv0 s).map (fun x => x.signExtend %d)) := by" % ow)
    w("  simp only [lv1, lv0, List.map_cons, List.map_nil, rtl_simp, Btor.ite, hr, ite_true, pairAdd, Btor.add]")
    w("  simp (disch := decide) only [concat_sign0, concat_sign]")
    w("")
    for j in range(2, lv + 1):
        w("theorem step_lv%d (s : St) (i : In) (hr : i.rst_n = 1#1) : lv%d (step s i) = pairAdd (lv%d s) := by"
          % (j, j, j - 1))
        w("  simp only [lv%d, lv%d, rtl_simp, Btor.ite, hr, ite_true, pairAdd, Btor.add]"
          % (j, j - 1))
        w("")
    w("theorem step_pad0 (s : St) (i : In) (hr : i.rst_n = 1#1) : (step s i).g_pad_out_pad_0 = s.tree_out := by")
    w("  simp [step, next_g_pad_out_pad_0, tree_out, Btor.ite, hr]")
    for k in range(1, pad):
        w("theorem step_pad%d (s : St) (i : In) (hr : i.rst_n = 1#1) :" % k)
        w("    (step s i).g_pad_out_pad_%d = s.g_pad_out_pad_%d := by" % (k, k - 1))
        w("  simp [step, next_g_pad_out_pad_%d, g_pad_out_pad_%d, Btor.ite, hr]" % (k, k - 1))
    w("theorem out_eq (s : St) (i : In) (hr : i.rst_n = 1#1) : (out s i).out_o = s.g_pad_out_pad_%d := by" % (pad - 1))
    w("  simp [out, g_pad_out_pad_%d, Btor.ite, hr]" % (pad - 1))
    w("")
    w("/-! ### 主定理 -/")
    w("")
    w("/-- ★一拍的对应(复位撤掉时):乘积寄存器 = 模型的乘积;加法树第 j+1 级 = 模型的 pairSum(第 j 级),")
    w("    条件是第 j 级落在 [−16256·2^j, 16384·2^j] 里(模型的 tree_no_overflow:从乘积一级级加上来的值都满足);")
    w("    补拍寄存器逐级照搬;输出 = 最后一级补拍。 -/")
    w("theorem refines (s : St) (i : In) (hr : i.rst_n = 1#1) :")
    w("    ints (lv0 (step s i)) = P s.a_q s.b_q ∧")
    for j in range(lv):
        w("    (AllIn (-16256 * 2 ^ %d) (16384 * 2 ^ %d) (ints (lv%d s)) → ints (lv%d (step s i)) = pairSum (ints (lv%d s))) ∧"
          % (j, j, j, j + 1, j))
    w("    (step s i).g_pad_out_pad_0 = s.tree_out ∧")
    for k in range(1, pad):
        w("    (step s i).g_pad_out_pad_%d = s.g_pad_out_pad_%d ∧" % (k, k - 1))
    w("    (out s i).out_o = s.g_pad_out_pad_%d := by" % (pad - 1))
    w("  refine ⟨step_lv0 s i hr, ?_⟩")
    w("  refine ⟨fun h => ?_, ?_⟩")
    w("  · rw [step_lv1 s i hr, pairAdd_ints (lo := -16256 * 2 ^ 0) (hi := 16384 * 2 ^ 0) (by decide) (by decide) _")
    w("      (by rw [ints_map_sext _ _ (by decide)]; exact h), ints_map_sext _ _ (by decide)]")
    for j in range(1, lv):
        w("  refine ⟨fun h => ?_, ?_⟩")
        w("  · rw [step_lv%d s i hr, pairAdd_ints (by decide) (by decide) _ h]" % (j + 1))
    w("  exact ⟨step_pad0 s i hr, %sout_eq s i hr⟩" % "".join("step_pad%d s i hr, " % k for k in range(1, pad)))
    w("")
    xs = ["x%d" % k for k in range(1, d)]
    w("/-- ★窗口:从任意状态 s 起,送进 x0 和后面 %d 拍(复位都撤掉),第 %d 拍的输出 out_o 的有符号值" % (d - 1, d))
    w("    = x0 送进来的激活和权重的点积 Int8Mac.dot(TIN = %d)。不需要初始状态的假设。 -/" % tin)
    w("theorem window (s : St) (x0 : In) (xs : List In) (io : In) (hlen : xs.length = %d)" % (d - 1))
    w("    (h0 : x0.rst_n = 1#1) (hxs : ∀ x ∈ xs, x.rst_n = 1#1) (ho : io.rst_n = 1#1) :")
    w("    (out (xs.foldl step (step s x0)) io).out_o.toInt =")
    w("      dot %d (fun k => lane 8 8 k x0.a_i) (fun k => lane %d %d k x0.b_i) := by" % (tin, bdw, bslot))
    w("  match xs, hlen with")
    w("  | [%s], _ =>" % ", ".join(xs))
    for k in range(1, d):
        w("    have h%d := hxs x%d (by simp)" % (k, k))
    w("    simp only [List.foldl]")
    # 状态 s_k = step ... ;tree_out 在 s_{2+lv},补拍在其后
    w("    rw [out_eq _ _ ho%s, step_pad0 _ _ h%d]" % ("".join(", step_pad%d _ _ h%d" % (k, 2 + lv + k)
                                                         for k in range(pad - 1, 0, -1)), 2 + lv))
    w("    generalize hs2 : step (step s x0) x1 = s2")
    w("    have hP : ints (lv0 s2) = P x0.a_i x0.b_i := by")
    w("      rw [← hs2, step_lv0 _ _ h1, step_a _ _ h0, step_b _ _ h0]")
    w("    have hb : AllIn (-16256) 16384 (ints ((lv0 s2).map (fun x => x.signExtend %d))) := by" % ow)
    w("      rw [ints_map_sext _ _ (by decide), hP]")
    w("      exact prods_allIn%s _ _ _ _ _" % ("8" if bdw == 8 else "4"))
    chain = "lv%d (%s) = treeBV %d ((lv0 s2).map (fun x => x.signExtend %d))" % (
        lv, "STATE", lv, ow)
    st = "s2"
    for k in range(2, 2 + lv):
        st = "step (%s) x%d" % (st, k)
    w("    have ht : " + chain.replace("STATE", st) + " := by")
    w("      rw [%s]; simp only [treeBV]" % ", ".join("step_lv%d _ _ h%d" % (j, 1 + j) for j in range(lv, 0, -1)))
    w("    have hi := congrArg ints ht")
    w("    rw [treeBV_ints %d (-16256) 16384 _ (by decide) (by decide) (by decide) (by decide) hb," % lv)
    w("      ints_map_sext _ _ (by decide), hP,")
    w("      tree_eq_sum %d _ (by simp [P, prods_length])] at hi" % lv)
    w("    simp only [lv%d, ints, List.map_cons, List.map_nil, List.cons.injEq, and_true] at hi" % lv)
    w("    rw [hi, prods_sum]")
    w("")
    w("end Aivado.Rtl.Gen.%s" % name)
    return "\n".join(o) + "\n"
