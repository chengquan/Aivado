/-
  矩阵乘 F2W 的权重搬运(ops/gemm/dma/gemm_dma_wt_f2w.v)里「已载入地址」和补零拍的关系(第二十四轮)。

  每个输出通道组的权重占 R 行(R = 输入通道数向上取整到 TOUT 的倍数);搬运时每个 burst 恒发 128 拍,第 g 组的第 b 拍写到第 g·R + b 行,
  超出输入通道数的拍写成 0。每写一拍就把这一行的行号上报成「已载入地址」,读侧(s_wt_ack)只比较「要读的行 ≤ 已载入地址」。
  R < 128 时,第 g 组的 burst 多写的那些补零拍落在第 g + 1 组的行上,并且把已载入地址推到了 g·R + 127:
  第 g + 1 组的行在它的真数据到来之前就已经「可读」,里面是 0。计算要是先到,读到的就是 0 —— 仿真里看到的「第二组输出全 0」。

  这里只是把这个算术关系写下来(一个组只占一个 burst 的情形);谁先到是仿真量的(formal/README.md 第二十四轮)。
  候选改法:超出本组行数的拍不写、也不上报。
-/
namespace Aivado

/-- 写完第 g 组的 burst 之后的「已载入地址」。fix = false 是现在的 RTL(最后上报的是第 127 拍);fix = true 是候选改法(最后上报的是本组最后一行)。 -/
def f2wHwm (fix : Bool) (R g : Nat) : Nat := if fix then g * R + (R - 1) else g * R + 127

/-- 读第 r 行被放行(s_wt_ack 的判断)。 -/
def f2wReadable (hwm r : Nat) : Bool := decide (r ≤ hwm)

/-- ★现在的 RTL:每组不到 128 行时,第 g 组的 burst 写完,第 g + 1 组的每一行(只要没超出 128 拍的范围)都已经被放行 ——
    而那时第 g + 1 组的真数据一拍都还没有写,这些行里是第 g 组的 burst 补的 0。 -/
theorem f2w_next_group_readable (R g i : Nat) (hi : R + i ≤ 127) :
    f2wReadable (f2wHwm false R g) ((g + 1) * R + i) = true := by
  simp only [f2wReadable, f2wHwm, decide_eq_true_eq, Bool.false_eq_true, ite_false]
  rw [Nat.add_mul, Nat.one_mul]
  omega

/-- 候选改法:第 g 组的 burst 写完,被放行的行都在第 0 .. g 组里;第 g + 1 组的行要等它自己的 burst。 -/
theorem f2w_fix_own_rows (R g r : Nat) (hR : 0 < R) (h : f2wReadable (f2wHwm true R g) r = true) : r < (g + 1) * R := by
  simp only [f2wReadable, f2wHwm, decide_eq_true_eq, ite_true] at h
  rw [Nat.add_mul, Nat.one_mul]
  omega

/-- 候选改法下本组的行照样全部放行(没有少放:本组最后一行也在)。 -/
theorem f2w_fix_group_complete (R g i : Nat) (hi : i < R) :
    f2wReadable (f2wHwm true R g) (g * R + i) = true := by
  simp only [f2wReadable, f2wHwm, decide_eq_true_eq, ite_true]
  omega

end Aivado
