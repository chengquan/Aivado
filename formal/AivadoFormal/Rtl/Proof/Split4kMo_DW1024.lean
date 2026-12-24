/-
由 formal/rtl/extract.py 按模板 formal/rtl/templates/Split4kM.lean.in 生成(每个参数组合同一份证明,只换模块名和每拍字节数),
不要手改,改模板。
Split4kMo_DW1024:卷积权重宽读口用的多笔在途拷贝 axi_rd_4kb_split_mo,每拍 128 字节。网表(Rtl/Gen/Split4kMo_DW1024.lean)和按数值写的逐拍机
rvStep / rvOut(Rtl/Split4kSpec.lean 第 4 节)逐拍、逐个寄存器相等:
  · step_view  ★复位撤掉的任何一拍:view (step s i) = rvStep (view s) (cv i)(没有别的前提;寄存器的任何取值、输入的任何取值,
               包括 yosys 留给「不写的那拍的写地址 / 写数据」的自由输入);
  · out_view   ★同一拍的全部端口输出 = rvOut (view s) (cv i);
  · reset_view 复位那一拍之后的寄存器(FIFO 的四格不复位,任意);
  · refines    ★第 0 拍复位、之后不复位的任何输入序列上,第 1 拍起每一拍寄存器 = rvStep 跑出来的、端口输出 = rvOut;
  · window     ★每一笔上游突发在下游发出的 AR(地址, 拍数)序列 = spSplitB(INCR 时 = Split4k.lean 的 spSplit)。
-/
import AivadoFormal.Rtl.Gen.Split4kMo_DW1024
import AivadoFormal.Rtl.BtorLemmas
import AivadoFormal.Rtl.Split4kSpec

set_option linter.unusedSimpArgs false

namespace Aivado.Rtl.Gen.Split4kMo_DW1024
open Aivado Aivado.Btor Aivado.Rtl.Split4k

def cv (i : In) : SIn :=
  { rst := decide (i.rst_i = 1#1), arvalid := decide (i.s_arvalid_i = 1#1), arid := i.s_arid_i.toNat,
    araddr := i.s_araddr_i.toNat, arlen := i.s_arlen_i.toNat, arburst := i.s_arburst_i.toNat,
    marready := decide (i.m_arready_i = 1#1), rvalid := decide (i.m_rvalid_i = 1#1),
    rlast := decide (i.m_rlast_i = 1#1), rready := decide (i.s_rready_i = 1#1),
    rresp := i.m_rresp_i.toNat, rdata := i.m_rdata_i.toNat }

def obs (o : Out) : SOut :=
  { sArready := decide (o.s_arready_o = 1#1), mArvalid := decide (o.m_arvalid_o = 1#1),
    mAraddr := o.m_araddr_o.toNat, mArlen := o.m_arlen_o.toNat, mArid := o.m_arid_o.toNat,
    mArburst := o.m_arburst_o.toNat, sRvalid := decide (o.s_rvalid_o = 1#1), sRlast := decide (o.s_rlast_o = 1#1),
    sRid := o.s_rid_o.toNat, sRresp := o.s_rresp_o.toNat, sRdata := o.s_rdata_o.toNat,
    mRready := decide (o.m_rready_o = 1#1) }

/-- 寄存器按数值看。 -/
def view (s : St) : RV :=
  { hb := s.have_burst.toNat, outst := s.outst.toNat, id := s.id_q.toNat, burst := s.burst_q.toNat,
    addr := s.addr_q.toNat, left := s.left_q.toNat,
    W := s.u_flag_fifo_w_wrap.toNat * 4 + s.u_flag_fifo_w_pointer.toNat,
    R := s.u_flag_fifo_r_wrap.toNat * 4 + s.u_flag_fifo_r_pointer.toNat,
    m0 := s.u_flag_fifo_mem_0.toNat, m1 := s.u_flag_fifo_mem_1.toNat,
    m2 := s.u_flag_fifo_mem_2.toNat, m3 := s.u_flag_fifo_mem_3.toNat }

/-- 写使能 en 展成 5 位掩码 {31, 0} 之后取第 k 位 = en。 -/
theorem mask_bit (en : BitVec 1) (k : Nat) (hk : k < 5) :
    slice 1 k k (Btor.ite en (const 5 31) (const 5 0)) = en := by
  rcases bv1_cases en with h | h <;> subst h <;>
    (match k, hk with
     | 0, _ => decide | 1, _ => decide | 2, _ => decide | 3, _ => decide | 4, _ => decide)

/-- 5 位数按位拆开再拼回去 = 它自己。 -/
theorem concat_bits5 (x : BitVec 5) :
    concat 5 (slice 1 4 4 x) (concat 4 (slice 1 3 3 x) (concat 3 (slice 1 2 2 x)
      (concat 2 (slice 1 1 1 x) (slice 1 0 0 x)))) = x := by
  apply BitVec.eq_of_toNat_eq
  simp only [toNat_concat, toNat_slice, Nat.reducePow, Nat.pow_zero, Nat.div_one]
  have := x.isLt
  omega

/-- 存储阵列的一格:写使能且写指针指着它时换成写入的数,否则不变(yosys 的 memory_map 按位写的那一串 ite 并回整格)。
    ua / ud 是 yosys 给「不写的那拍」留的自由输入,结论里不出现。 -/
theorem w_mem (j : Nat) (hj : j < 4) (old new : BitVec 5) (a ua : BitVec 2) (d ud : BitVec 5) (en : BitVec 1)
    (hnew : new = concat 5 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite en a ua)) (const 1 (j % 2)))
                (eq (slice 1 1 1 (Btor.ite en a ua)) (const 1 (j / 2)))) (slice 1 4 4 (Btor.ite en (const 5 31) (const 5 0))))
              (slice 1 4 4 (Btor.ite en d ud)) (slice 1 4 4 old))
            (concat 4 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite en a ua)) (const 1 (j % 2)))
                (eq (slice 1 1 1 (Btor.ite en a ua)) (const 1 (j / 2)))) (slice 1 3 3 (Btor.ite en (const 5 31) (const 5 0))))
              (slice 1 3 3 (Btor.ite en d ud)) (slice 1 3 3 old))
            (concat 3 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite en a ua)) (const 1 (j % 2)))
                (eq (slice 1 1 1 (Btor.ite en a ua)) (const 1 (j / 2)))) (slice 1 2 2 (Btor.ite en (const 5 31) (const 5 0))))
              (slice 1 2 2 (Btor.ite en d ud)) (slice 1 2 2 old))
            (concat 2 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite en a ua)) (const 1 (j % 2)))
                (eq (slice 1 1 1 (Btor.ite en a ua)) (const 1 (j / 2)))) (slice 1 1 1 (Btor.ite en (const 5 31) (const 5 0))))
              (slice 1 1 1 (Btor.ite en d ud)) (slice 1 1 1 old))
            (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite en a ua)) (const 1 (j % 2)))
                (eq (slice 1 1 1 (Btor.ite en a ua)) (const 1 (j / 2)))) (slice 1 0 0 (Btor.ite en (const 5 31) (const 5 0))))
              (slice 1 0 0 (Btor.ite en d ud)) (slice 1 0 0 old)))))) :
    new.toNat = if en = 1#1 ∧ a.toNat = j then d.toNat else old.toNat := by
  subst hnew
  rw [mask_bit en 0 (by decide), mask_bit en 1 (by decide), mask_bit en 2 (by decide), mask_bit en 3 (by decide),
    mask_bit en 4 (by decide)]
  generalize hc : band (band (eq (slice 1 0 0 (Btor.ite en a ua)) (const 1 (j % 2)))
    (eq (slice 1 1 1 (Btor.ite en a ua)) (const 1 (j / 2)))) en = c
  have hcj : c = 1#1 ↔ en = 1#1 ∧ a.toNat = j := by
    rw [← hc, band_one, band_one, eq_one, eq_one, toNat_slice, toNat_slice, toNat_const, toNat_const]
    have := a.isLt
    rcases bv1_cases en with he | he <;> subst he
    · simp
    · rw [ite_one]
      generalize a.toNat = x at *
      rcases (show j = 0 ∨ j = 1 ∨ j = 2 ∨ j = 3 by omega) with rfl | rfl | rfl | rfl <;>
        rcases (show x = 0 ∨ x = 1 ∨ x = 2 ∨ x = 3 by omega) with rfl | rfl | rfl | rfl <;> decide
  rcases bv1_cases c with h | h <;> subst h
  · have hn : ¬ (en = 1#1 ∧ a.toNat = j) := fun e => absurd (hcj.2 e) (by decide)
    rw [ite_eq_right_iff.mpr (fun h => absurd h hn)]; simp only [ite_zero, concat_bits5]
  · have hy := hcj.1 rfl
    rw [ite_eq_left_iff.mpr (fun h => absurd hy h)]; simp only [hy.1, ite_one, concat_bits5]

section
variable (s : St) (i : In) (hr : i.rst_i = 0#1)
include hr

/-! 复位撤掉时,带复位的那几根线就是寄存器本身。 -/
theorem w_rn : u_flag_fifo_rst_n s i = 1#1 := by simp [u_flag_fifo_rst_n, hr]; decide
theorem w_wp : u_flag_fifo_w_pointer s i = s.u_flag_fifo_w_pointer := by simp [u_flag_fifo_w_pointer, w_rn s i hr, ite_one]
theorem w_rp : u_flag_fifo_r_pointer s i = s.u_flag_fifo_r_pointer := by simp [u_flag_fifo_r_pointer, w_rn s i hr, ite_one]
theorem w_ww : u_flag_fifo_w_wrap s i = s.u_flag_fifo_w_wrap := by simp [u_flag_fifo_w_wrap, w_rn s i hr, ite_one]
theorem w_rw : u_flag_fifo_r_wrap s i = s.u_flag_fifo_r_wrap := by simp [u_flag_fifo_r_wrap, w_rn s i hr, ite_one]
theorem w_hb : have_burst s i = s.have_burst := by simp [have_burst, hr, ite_zero]
theorem w_os : outst s i = s.outst := by simp [outst, hr, ite_zero]
theorem w_bq : burst_q s i = s.burst_q := by simp [burst_q, hr, ite_zero]
theorem w_lq : left_q s i = s.left_q := by simp [left_q, hr, ite_zero]
theorem w_aq : addr_q s i = s.addr_q := by simp [addr_q, hr, ite_zero]
theorem w_iq : id_q s i = s.id_q := by simp [id_q, hr, ite_zero]

/-- 这一块的拍数 = Split4k.lean 的切块式(不用对齐、不用别的前提)。 -/
theorem w_chunk : (chunk_w s i).toNat = chunkOf 128 s.burst_q.toNat s.addr_q.toNat s.left_q.toNat := by
  simp only [rtl_simp, hr, ite_zero, toNat_ite, band_one, eq_one, neq_one, ult_one, ulte_one, ugt_one, ugte_one,
    toNat_concat, toNat_slice, toNat_sub, toNat_const, Nat.reducePow, Nat.reduceMod, Nat.reduceMul]
  unfold chunkOf spChunk spBound
  have := s.addr_q.isLt; have := s.left_q.isLt; have := s.burst_q.isLt
  repeat' split
  all_goals omega

theorem w_cl : chunk_last s i = 1#1 ↔ chunkOf 128 s.burst_q.toNat s.addr_q.toNat s.left_q.toNat = s.left_q.toNat := by
  rw [chunk_last, eq_one, w_chunk s i hr, w_lq s i hr]

theorem w_empty : flag_out_vld s i = 1#1 ↔ (view s).cnt ≠ 0 := by
  simp only [flag_out_vld, u_flag_fifo_empty, w_wp s i hr, w_rp s i hr, w_ww s i hr, w_rw s i hr, bnot_one, band_one,
    eq_one, bxnor_one, view, RV.cnt]
  have := s.u_flag_fifo_w_pointer.isLt; have := s.u_flag_fifo_r_pointer.isLt
  rcases bv1_cases s.u_flag_fifo_w_wrap with h1 | h1 <;> rcases bv1_cases s.u_flag_fifo_r_wrap with h2 | h2 <;>
    simp only [h1, h2] <;> simp <;> omega

theorem w_rdy : flag_in_rdy s i = 1#1 ↔ (view s).cnt ≠ 4 := by
  simp only [flag_in_rdy, u_flag_fifo_full, w_wp s i hr, w_rp s i hr, w_ww s i hr, w_rw s i hr, bnot_one, band_one,
    eq_one, bxor_one, view, RV.cnt]
  have := s.u_flag_fifo_w_pointer.isLt; have := s.u_flag_fifo_r_pointer.isLt
  rcases bv1_cases s.u_flag_fifo_w_wrap with h1 | h1 <;> rcases bv1_cases s.u_flag_fifo_r_wrap with h2 | h2 <;>
    simp only [h1, h2] <;> simp <;> omega

theorem w_marv : m_arvalid_o s i = 1#1 ↔ (view s).marv := by
  simp only [m_arvalid_o, band_one, w_hb s i hr, w_os s i hr, ult_one, toNat_const, w_rdy s i hr,
    RV.marv, Nat.reducePow, Nat.reduceMod]
  simp only [bv1_one_iff, view, and_assoc]

theorem w_fire : m_ar_fire s i = 1#1 ↔ (view s).marv ∧ i.m_arready_i = 1#1 := by
  rw [m_ar_fire, band_one, w_marv s i hr]

theorem w_wen : u_flag_fifo_wr_en s i = 1#1 ↔ (view s).marv ∧ i.m_arready_i = 1#1 := by
  rw [u_flag_fifo_wr_en, band_one, w_fire s i hr, w_rdy s i hr]
  constructor
  · intro h; exact h.1
  · intro h; exact ⟨h, h.1.2.2⟩

theorem w_crl : chunk_rlast s i = 1#1 ↔
    (i.m_rvalid_i = 1#1 ∧ i.s_rready_i = 1#1 ∧ i.m_rlast_i = 1#1) ∧ (view s).cnt ≠ 0 := by
  simp only [chunk_rlast, m_rready_o, band_one, w_empty s i hr]
  constructor
  · intro ⟨⟨a, b, c⟩, d⟩; exact ⟨⟨a, b, d⟩, c⟩
  · intro ⟨⟨a, b, d⟩, c⟩; exact ⟨⟨a, b, c⟩, d⟩

theorem w_ren : u_flag_fifo_rd_en s i = 1#1 ↔
    (i.m_rvalid_i = 1#1 ∧ i.s_rready_i = 1#1 ∧ i.m_rlast_i = 1#1) ∧ (view s).cnt ≠ 0 := by
  rw [u_flag_fifo_rd_en, band_one, w_crl s i hr, w_empty s i hr]
  constructor
  · intro h; exact h.2
  · intro h; exact ⟨h.2, h⟩

theorem w_sfire : s_ar_fire s i = 1#1 ↔ i.s_arvalid_i = 1#1 ∧ (view s).hb ≠ 1 := by
  simp only [s_ar_fire, s_arready_o, band_one, bnot_one, w_hb s i hr]
  simp only [bv1_one_iff, view]

theorem w_din : (u_flag_fifo_data_in s i).toNat =
    (if chunkOf 128 s.burst_q.toNat s.addr_q.toNat s.left_q.toNat = s.left_q.toNat then 16 else 0) + s.id_q.toNat := by
  rw [u_flag_fifo_data_in, toNat_concat, w_iq s i hr]
  have := s.id_q.isLt
  by_cases h : chunkOf 128 s.burst_q.toNat s.addr_q.toNat s.left_q.toNat = s.left_q.toNat
  · have h1 : chunk_last s i = 1#1 := (w_cl s i hr).2 h
    rw [h1, ite_eq_left_iff.mpr (fun hn => absurd h hn)]; simp; omega
  · have h1 : chunk_last s i = 0#1 := bv1_ne_one.1 (fun e => h ((w_cl s i hr).1 e))
    rw [h1, ite_eq_right_iff.mpr (fun hn => absurd hn h)]; simp; omega

theorem w_dout : (u_flag_fifo_data_out s i).toNat = (view s).mem (view s).R := by
  have hR : (view s).R % 4 = s.u_flag_fifo_r_pointer.toNat := by
    have := s.u_flag_fifo_r_pointer.isLt; simp only [view]; omega
  rw [RV.mem, hR]
  simp only [u_flag_fifo_data_out, w_rp s i hr, toNat_ite, bv1_one_iff, toNat_slice, view]
  have := s.u_flag_fifo_r_pointer.isLt
  generalize s.u_flag_fifo_r_pointer.toNat = r at *
  have : r = 0 ∨ r = 1 ∨ r = 2 ∨ r = 3 := by omega
  rcases this with h | h | h | h <;> subst h <;> simp

theorem w_wen' : u_flag_fifo_wr_en s i = m_ar_fire s i := bv1_eq_of_iff (by rw [w_wen s i hr, w_fire s i hr])
theorem w_ren' : u_flag_fifo_rd_en s i = chunk_rlast s i := bv1_eq_of_iff (by rw [w_ren s i hr, w_crl s i hr])
theorem w_cl' : chunk_last s i = 1#1 ↔ (chunk_w s i).toNat = s.left_q.toNat := by rw [chunk_last, eq_one, w_lq s i hr]
theorem w_din' : (u_flag_fifo_data_in s i).toNat =
    (if (chunk_w s i).toNat = s.left_q.toNat then 16 else 0) + s.id_q.toNat := by rw [w_din s i hr, ← w_chunk s i hr]

/-! 规格机的三个握手事件 = 网表的三根线。 -/
theorem e_sfire : (view s).sfire (cv i) = decide (s_ar_fire s i = 1#1) := by
  simp only [w_sfire s i hr, RV.sfire, cv, Bool.decide_and]
theorem e_wen : (view s).wen (cv i) = decide (m_ar_fire s i = 1#1) := by
  simp only [w_fire s i hr, RV.wen, cv, Bool.decide_and]
theorem e_ren : (view s).ren (cv i) = decide (chunk_rlast s i = 1#1) := by
  simp only [w_crl s i hr, RV.ren, cv, Bool.decide_and]
  cases decide ((view s).cnt ≠ 0) <;> cases decide (i.m_rvalid_i = 1#1) <;> cases decide (i.s_rready_i = 1#1) <;>
    cases decide (i.m_rlast_i = 1#1) <;> rfl

/-- ★一拍(复位撤掉):网表的下一拍寄存器(按数值看)= rvStep。没有别的前提 —— 寄存器、输入(包括 yosys 留的自由输入)取任何值都成立。 -/
theorem step_view : view (step s i) = rvStep 128 (view s) (cv i) := by
  have hm0 := w_mem 0 (by decide) _ (next_u_flag_fifo_mem_0 s i) _ _ _ _ _ rfl
  have hm1 := w_mem 1 (by decide) _ (next_u_flag_fifo_mem_1 s i) _ _ _ _ _ rfl
  have hm2 := w_mem 2 (by decide) _ (next_u_flag_fifo_mem_2 s i) _ _ _ _ _ rfl
  have hm3 := w_mem 3 (by decide) _ (next_u_flag_fifo_mem_3 s i) _ _ _ _ _ rfl
  rw [w_wen' s i hr, w_wp s i hr, w_din' s i hr] at hm0 hm1 hm2 hm3
  have hc : chunkOf 128 (view s).burst (view s).addr (view s).left = (chunk_w s i).toNat := (w_chunk s i hr).symm
  have hW4 : (view s).W % 4 = s.u_flag_fifo_w_pointer.toNat := by
    have := s.u_flag_fifo_w_pointer.isLt; simp only [view]; omega
  have hcl := w_cl' s i hr
  have hcb := chunkOf_le 128 s.burst_q.toNat s.addr_q.toNat s.left_q.toNat
  rw [w_chunk s i hr] at hcl
  simp only [rvStep, e_sfire s i hr, e_wen s i hr, e_ren s i hr, hc, hW4]
  rw [← w_chunk s i hr] at hcl hcb
  simp only [view, step, RV.mk.injEq, hm0, hm1, hm2, hm3,
    next_u_flag_fifo_w_pointer, next_u_flag_fifo_r_pointer, next_u_flag_fifo_w_wrap, next_u_flag_fifo_r_wrap,
    next_have_burst, next_outst, next_burst_q, next_left_q, next_addr_q, next_id_q,
    w_rn s i hr, hr, ite_one, ite_zero, w_wp s i hr, w_rp s i hr, w_ww s i hr, w_rw s i hr, w_hb s i hr, w_os s i hr,
    w_bq s i hr, w_lq s i hr, w_aq s i hr, w_iq s i hr, w_wen' s i hr, w_ren' s i hr]
  have := s.u_flag_fifo_w_pointer.isLt; have := s.u_flag_fifo_r_pointer.isLt; have := s.u_flag_fifo_w_wrap.isLt
  have := s.u_flag_fifo_r_wrap.isLt; have := s.have_burst.isLt; have := s.outst.isLt; have := s.burst_q.isLt
  have := s.left_q.isLt; have := s.addr_q.isLt; have := s.id_q.isLt
  have := i.s_arlen_i.isLt; have := i.s_araddr_i.isLt; have := i.s_arburst_i.isLt; have := i.s_arid_i.isLt
  rcases bv1_cases (s_ar_fire s i) with h1 | h1 <;> rcases bv1_cases (m_ar_fire s i) with h2 | h2 <;>
    rcases bv1_cases (chunk_rlast s i) with h3 | h3 <;> rcases bv1_cases (chunk_last s i) with h4 | h4 <;>
    simp only [h1, h2, h3, h4, cv, ite_one, ite_zero, bv1_zero_ne_one, eq_self_iff_true, true_and, and_true, false_and,
      and_false, true_iff, false_iff, decide_false, decide_true, decide_not, Bool.false_eq_true, ↓reduceIte,
      Bool.true_and, Bool.false_and, Bool.and_true, Bool.and_false, decide_eq_true_eq] at hcl ⊢ <;>
    simp only [toNat_ite, toNat_add, toNat_sub, toNat_concat, toNat_slice, toNat_uext, toNat_const, toNat_bnot1, eq_one,
      hcl, ne_eq, not_true_eq_false, not_false_eq_true, decide_true, decide_false, Bool.and_true, Bool.and_false,
      Bool.false_eq_true, ↓reduceIte, Nat.reducePow, Nat.reduceMod, Nat.pow_zero, Nat.div_one] <;>
    (repeat' apply And.intro) <;> (repeat' split) <;>
    (first | trivial | omega |
      (simp only [decide_eq_true_eq, decide_eq_false_iff_not, Bool.not_eq_true, ne_eq, Decidable.not_not] at * <;> omega))

/-- ★同一拍的端口输出 = rvOut(复位撤掉)。 -/
theorem out_view : obs (out s i) = rvOut 128 (view s) (cv i) := by
  have hc : chunkOf 128 (view s).burst (view s).addr (view s).left = (chunk_w s i).toNat := (w_chunk s i hr).symm
  have hd := w_dout s i hr
  simp only [obs, out, rvOut, cv, hc, SOut.mk.injEq]
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · simp only [s_arready_o, w_hb s i hr, decide_eq_decide, bnot_one]
    simp only [bv1_one_iff, view]
  · simp only [w_marv s i hr]
  · rw [w_aq s i hr]; rfl
  · simp only [m_arlen_o, toNat_sub, toNat_slice, toNat_const, Nat.reducePow, Nat.pow_zero, Nat.div_one, Nat.reduceMod]
    have := (chunk_w s i).isLt; omega
  · rw [w_iq s i hr]; rfl
  · rw [w_bq s i hr]; rfl
  · simp only [s_rvalid_o, band_one, w_empty s i hr, Bool.decide_and]
  · simp only [s_rlast_o, band_one, flag_last_head, Bool.decide_and]
    simp only [bv1_one_iff, toNat_slice, hd, Nat.reducePow, Nat.pow_zero, Nat.div_one]
  · simp only [flag_id_head, toNat_slice, hd, Nat.pow_zero, Nat.div_one, Nat.reducePow]
  · trivial
  · trivial
  · simp only [m_rready_o, band_one, w_empty s i hr, Bool.decide_and]

end

/-- 复位那一拍之后:没有在途的笔、在途块数 0、FIFO 空(读写指针都回 0),地址 / 拍数 / id 回 0、突发类型回 INCR。
    FIFO 的四格不复位,任意。 -/
theorem reset_view (s : St) (i : In) (hr : i.rst_i = 1#1) :
    (view (step s i)).hb = 0 ∧ (view (step s i)).outst = 0 ∧ (view (step s i)).W = 0 ∧ (view (step s i)).R = 0 ∧
    (view (step s i)).burst = 1 ∧ (view (step s i)).addr = 0 ∧ (view (step s i)).left = 0 ∧ (view (step s i)).id = 0 := by
  have hrn : u_flag_fifo_rst_n s i = 0#1 := by simp only [u_flag_fifo_rst_n, hr]; decide
  simp only [view, step, next_have_burst, next_outst, next_u_flag_fifo_w_pointer, next_u_flag_fifo_r_pointer,
    next_u_flag_fifo_w_wrap, next_u_flag_fifo_r_wrap, next_burst_q, next_addr_q, next_left_q, next_id_q, hr, hrn,
    ite_one, ite_zero, toNat_const]
  decide

theorem reset_inv (s : St) (i : In) (hr : i.rst_i = 1#1) : InvM 128 (view (step s i)) := by
  obtain ⟨h1, _, _, _, h5, h6, h7, h8⟩ := reset_view s i hr
  unfold InvM; rw [h1, h5, h6, h7, h8]; decide

/-- ★逐拍对应:第 0 拍复位、之后不复位的任何输入序列上,第 1 拍起每一拍网表的寄存器(按数值看)= 参考机 rvStep 的状态、
    全部端口输出 = rvOut;参考机从复位那一拍之后网表的实际值起跑(FIFO 四格不复位,不对它们做假设)。 -/
theorem refines (s0 : St) (ins : Nat → In) (hr : ∀ t, 1 ≤ t → (ins t).rst_i = 0#1) :
    ∀ t, 1 ≤ t → view (runN step s0 ins t) = specRun (rvStep 128) (view (runN step s0 ins 1)) (fun u => cv (ins u)) t ∧
      obs (out (runN step s0 ins t) (ins t)) =
        rvOut 128 (specRun (rvStep 128) (view (runN step s0 ins 1)) (fun u => cv (ins u)) t) (cv (ins t)) :=
  refine_eq_trace step out obs cv view (rvStep 128) (rvOut 128) (fun i => i.rst_i = 1#1)
    (fun s i h => step_view s i (bv1_ne_one.1 h)) (fun s i h => out_view s i (bv1_ne_one.1 h)) s0 ins
    (fun t ht h => by rw [hr t ht] at h; exact absurd h (by decide))

/-- ★窗口定理(多笔在途分支,抽出来的网表):第 0 拍复位、之后不复位;网表给出 AR 就绪、上游给出 AR 有效时地址按
    128 字节对齐。第 t0 拍网表收下一笔上游 AR,之后 n 拍 AR 就绪为 0、第 t0+1+n 拍回到 1 —— 这 n 拍里网表在下游 AR
    握手发出的(m_araddr, m_arlen + 1)序列 = spSplitB(INCR 时 = Split4k.lean 的 spSplit:每一块非空、不跨 4 KB 页、
    首尾相接、拍数之和 = arlen + 1)。在途块数、FIFO 满、下游 R 通道怎么走都不影响这个结论。 -/
theorem window (s0 : St) (ins : Nat → In) (h0 : (ins 0).rst_i = 1#1) (hr : ∀ t, 1 ≤ t → (ins t).rst_i = 0#1)
    (ha : ∀ t, 1 ≤ t → (out (runN step s0 ins t) (ins t)).s_arready_o = 1#1 → (ins t).s_arvalid_i = 1#1 →
      (ins t).s_araddr_i.toNat % 128 = 0)
    (t0 : Nat) (ht0 : 1 ≤ t0)
    (hacc : (out (runN step s0 ins t0) (ins t0)).s_arready_o = 1#1) (hv : (ins t0).s_arvalid_i = 1#1)
    (hwrap : (ins t0).s_araddr_i.toNat + ((ins t0).s_arlen_i.toNat + 1) * 128 ≤ 2 ^ 32) (n : Nat)
    (hbusy : ∀ k, k < n → (out (runN step s0 ins (t0 + 1 + k)) (ins (t0 + 1 + k))).s_arready_o = 0#1)
    (hdone : (out (runN step s0 ins (t0 + 1 + n)) (ins (t0 + 1 + n))).s_arready_o = 1#1) :
    issued (fun t => obs (out (runN step s0 ins t) (ins t))) (fun t => cv (ins t)) (t0 + 1) n =
      spSplitB 128 (ins t0).s_arburst_i.toNat (ins t0).s_araddr_i.toNat ((ins t0).s_arlen_i.toNat + 1) ∧
    ((ins t0).s_arburst_i = 1#2 → (ins t0).s_araddr_i.toNat % 128 = 0 →
      spOk 128 (issued (fun t => obs (out (runN step s0 ins t) (ins t))) (fun t => cv (ins t)) (t0 + 1) n) ∧
      spBeats (issued (fun t => obs (out (runN step s0 ins t) (ins t))) (fun t => cv (ins t)) (t0 + 1) n) =
        (ins t0).s_arlen_i.toNat + 1) := by
  have hR := refines s0 ins hr
  have hobs := fun t ht => (hR t ht).2
  have hv0 : InvM 128 (view (runN step s0 ins 1)) := reset_inv s0 (ins 0) h0
  have hrange : ∀ t, InRange (cv (ins t)) := fun t =>
    ⟨(ins t).s_arid_i.isLt, (ins t).s_araddr_i.isLt, (ins t).s_arlen_i.isLt, (ins t).s_arburst_i.isLt⟩
  have henv : ∀ t, 1 ≤ t → (obs (out (runN step s0 ins t) (ins t))).sArready = true → (cv (ins t)).arvalid = true →
      (cv (ins t)).araddr % 128 = 0 := fun t ht h1 h2 => ha t ht (by simpa [obs] using h1) (by simpa [cv] using h2)
  have hacc' : (obs (out (runN step s0 ins t0) (ins t0))).sArready = true := by simp [obs, hacc]
  have hv' : (cv (ins t0)).arvalid = true := by simp [cv, hv]
  have hbusy' : ∀ k, k < n → (obs (out (runN step s0 ins (t0 + 1 + k)) (ins (t0 + 1 + k)))).sArready = false := by
    intro k hk; simp [obs, hbusy k hk]
  have hdone' : (obs (out (runN step s0 ins (t0 + 1 + n)) (ins (t0 + 1 + n)))).sArready = true := by simp [obs, hdone]
  have hw := m_window_obs 128 32 (by decide) (by decide) _ _ _ hv0 hobs hrange henv t0 ht0 hacc' hv' hwrap n hbusy' hdone'
  refine ⟨hw, fun hincr hal => ?_⟩
  rw [hw]
  have hb : (ins t0).s_arburst_i.toNat = 1 := by simp [hincr]
  simp only [spSplitB, cv, hb, ↓reduceIte]
  have := (ins t0).s_arlen_i.isLt
  exact ⟨sp_split_ok 128 32 (by decide) (by decide) 256 _ _ hal,
    sp_split_beats 128 32 (by decide) (by decide) 256 _ _ hal (by omega)⟩

end Aivado.Rtl.Gen.Split4kMo_DW1024
