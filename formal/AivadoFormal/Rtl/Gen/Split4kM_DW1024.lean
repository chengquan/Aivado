/-
由 formal/rtl/extract.py 生成,不要手改。
RTL:src/soc/axi_rd_4kb_split.v + src/operator/common/misc/common_misc_hs_fifo.v,顶层 axi_rd_4kb_split,多笔在途分支(SPLIT_MULTI_OUTSTANDING);参数 DW=1024, IDW=4;宏 SPLIT_MULTI_OUTSTANDING。
yosys:proc; flatten; memory; opt_clean; async2sync; dffunmap; opt_clean; write_btor;再由 formal/rtl/btor2lean.py 逐行翻译。
-/
import AivadoFormal.Rtl.BtorSem

set_option linter.unusedVariables false

namespace Aivado.Rtl.Gen.Split4kM_DW1024
open Aivado.Btor

/-- 一拍的输入(BTOR2 的 input)。 -/
structure In where
  m_rvalid_i : BitVec 1
  m_rlast_i : BitVec 1
  m_rresp_i : BitVec 2
  m_rdata_i : BitVec 1024
  m_rid_i : BitVec 4
  m_arready_i : BitVec 1
  s_rready_i : BitVec 1
  s_arvalid_i : BitVec 1
  s_arburst_i : BitVec 2
  s_arlen_i : BitVec 8
  s_araddr_i : BitVec 32
  s_arid_i : BitVec 4
  rst_i : BitVec 1
  clk_i : BitVec 1
  undef236 : BitVec 5
  undef239 : BitVec 2

/-- 寄存器(BTOR2 的 state)。 -/
structure St where
  u_flag_fifo_w_pointer : BitVec 2
  u_flag_fifo_r_pointer : BitVec 2
  u_flag_fifo_w_wrap : BitVec 1
  u_flag_fifo_r_wrap : BitVec 1
  have_burst : BitVec 1
  outst : BitVec 3
  burst_q : BitVec 2
  left_q : BitVec 9
  addr_q : BitVec 32
  id_q : BitVec 4
  u_flag_fifo_mem_0 : BitVec 5
  u_flag_fifo_mem_1 : BitVec 5
  u_flag_fifo_mem_2 : BitVec 5
  u_flag_fifo_mem_3 : BitVec 5

@[rtl_simp] def u_flag_fifo_rst_n (s : St) (i : In) : BitVec 1 :=
  (bnot i.rst_i)
@[rtl_simp] def u_flag_fifo_w_pointer (s : St) (i : In) : BitVec 2 :=
  (Btor.ite (u_flag_fifo_rst_n s i) s.u_flag_fifo_w_pointer (const 2 0))
@[rtl_simp] def u_flag_fifo_r_pointer (s : St) (i : In) : BitVec 2 :=
  (Btor.ite (u_flag_fifo_rst_n s i) s.u_flag_fifo_r_pointer (const 2 0))
@[rtl_simp] def u_flag_fifo_w_wrap (s : St) (i : In) : BitVec 1 :=
  (Btor.ite (u_flag_fifo_rst_n s i) s.u_flag_fifo_w_wrap (const 1 0))
@[rtl_simp] def u_flag_fifo_r_wrap (s : St) (i : In) : BitVec 1 :=
  (Btor.ite (u_flag_fifo_rst_n s i) s.u_flag_fifo_r_wrap (const 1 0))
@[rtl_simp] def u_flag_fifo_empty (s : St) (i : In) : BitVec 1 :=
  (band (eq (u_flag_fifo_w_pointer s i) (u_flag_fifo_r_pointer s i)) (bxnor (u_flag_fifo_w_wrap s i) (u_flag_fifo_r_wrap s i)))
@[rtl_simp] def flag_out_vld (s : St) (i : In) : BitVec 1 :=
  (bnot (u_flag_fifo_empty s i))
@[rtl_simp] def m_rready_o (s : St) (i : In) : BitVec 1 :=
  (band i.s_rready_i (flag_out_vld s i))
@[rtl_simp] def have_burst (s : St) (i : In) : BitVec 1 :=
  (Btor.ite i.rst_i (const 1 0) s.have_burst)
@[rtl_simp] def outst (s : St) (i : In) : BitVec 3 :=
  (Btor.ite i.rst_i (const 3 0) s.outst)
@[rtl_simp] def u_flag_fifo_full (s : St) (i : In) : BitVec 1 :=
  (band (eq (u_flag_fifo_w_pointer s i) (u_flag_fifo_r_pointer s i)) (bxor (u_flag_fifo_w_wrap s i) (u_flag_fifo_r_wrap s i)))
@[rtl_simp] def flag_in_rdy (s : St) (i : In) : BitVec 1 :=
  (bnot (u_flag_fifo_full s i))
@[rtl_simp] def m_arvalid_o (s : St) (i : In) : BitVec 1 :=
  (band (band (have_burst s i) (ult (outst s i) (const 3 4))) (flag_in_rdy s i))
@[rtl_simp] def burst_q (s : St) (i : In) : BitVec 2 :=
  (Btor.ite i.rst_i (const 2 1) s.burst_q)
@[rtl_simp] def left_q (s : St) (i : In) : BitVec 9 :=
  (Btor.ite i.rst_i (const 9 0) s.left_q)
@[rtl_simp] def addr_q (s : St) (i : In) : BitVec 32 :=
  (Btor.ite i.rst_i (const 32 0) s.addr_q)
@[rtl_simp] def bound_bytes (s : St) (i : In) : BitVec 13 :=
  (sub (const 13 4096) (concat 13 (const 1 0) (slice 12 11 0 (addr_q s i))))
@[rtl_simp] def bound_beats (s : St) (i : In) : BitVec 13 :=
  (concat 13 (const 7 0) (slice 6 12 7 (bound_bytes s i)))
@[rtl_simp] def do_split (s : St) (i : In) : BitVec 1 :=
  (band (eq (burst_q s i) (const 2 1)) (ugt (concat 13 (const 4 0) (left_q s i)) (bound_beats s i)))
@[rtl_simp] def chunk_w (s : St) (i : In) : BitVec 9 :=
  (Btor.ite (do_split s i) (concat 9 (const 3 0) (slice 6 12 7 (bound_bytes s i))) (left_q s i))
@[rtl_simp] def m_arlen_o (s : St) (i : In) : BitVec 8 :=
  (sub (slice 8 7 0 (chunk_w s i)) (const 8 1))
@[rtl_simp] def id_q (s : St) (i : In) : BitVec 4 :=
  (Btor.ite i.rst_i (const 4 0) s.id_q)
@[rtl_simp] def s_rvalid_o (s : St) (i : In) : BitVec 1 :=
  (band i.m_rvalid_i (flag_out_vld s i))
@[rtl_simp] def u_flag_fifo_data_out (s : St) (i : In) : BitVec 5 :=
  (Btor.ite (slice 1 1 1 (u_flag_fifo_r_pointer s i)) (Btor.ite (slice 1 0 0 (u_flag_fifo_r_pointer s i)) s.u_flag_fifo_mem_3 s.u_flag_fifo_mem_2) (Btor.ite (slice 1 0 0 (u_flag_fifo_r_pointer s i)) s.u_flag_fifo_mem_1 s.u_flag_fifo_mem_0))
@[rtl_simp] def flag_last_head (s : St) (i : In) : BitVec 1 :=
  (slice 1 4 4 (u_flag_fifo_data_out s i))
@[rtl_simp] def s_rlast_o (s : St) (i : In) : BitVec 1 :=
  (band i.m_rlast_i (flag_last_head s i))
@[rtl_simp] def flag_id_head (s : St) (i : In) : BitVec 4 :=
  (slice 4 3 0 (u_flag_fifo_data_out s i))
@[rtl_simp] def s_arready_o (s : St) (i : In) : BitVec 1 :=
  (bnot (have_burst s i))
@[rtl_simp] def chunk_rlast (s : St) (i : In) : BitVec 1 :=
  (band (band i.m_rvalid_i (m_rready_o s i)) i.m_rlast_i)
@[rtl_simp] def u_flag_fifo_rd_en (s : St) (i : In) : BitVec 1 :=
  (band (flag_out_vld s i) (chunk_rlast s i))
@[rtl_simp] def m_ar_fire (s : St) (i : In) : BitVec 1 :=
  (band (m_arvalid_o s i) i.m_arready_i)
@[rtl_simp] def u_flag_fifo_wr_en (s : St) (i : In) : BitVec 1 :=
  (band (m_ar_fire s i) (flag_in_rdy s i))
@[rtl_simp] def chunk_last (s : St) (i : In) : BitVec 1 :=
  (eq (chunk_w s i) (left_q s i))
@[rtl_simp] def u_flag_fifo_data_in (s : St) (i : In) : BitVec 5 :=
  (concat 5 (chunk_last s i) (id_q s i))
@[rtl_simp] def s_ar_fire (s : St) (i : In) : BitVec 1 :=
  (band i.s_arvalid_i (s_arready_o s i))

@[rtl_simp] def next_u_flag_fifo_w_pointer (s : St) (i : In) : BitVec 2 :=
  (Btor.ite (u_flag_fifo_rst_n s i) (Btor.ite (u_flag_fifo_wr_en s i) (Btor.ite (eq (u_flag_fifo_w_pointer s i) (const 2 3)) (const 2 0) (slice 2 1 0 (add (uext 32 (u_flag_fifo_w_pointer s i)) (const 32 1)))) (u_flag_fifo_w_pointer s i)) (const 2 0))
@[rtl_simp] def next_u_flag_fifo_r_pointer (s : St) (i : In) : BitVec 2 :=
  (Btor.ite (u_flag_fifo_rst_n s i) (Btor.ite (u_flag_fifo_rd_en s i) (Btor.ite (eq (u_flag_fifo_r_pointer s i) (const 2 3)) (const 2 0) (slice 2 1 0 (add (uext 32 (u_flag_fifo_r_pointer s i)) (const 32 1)))) (u_flag_fifo_r_pointer s i)) (const 2 0))
@[rtl_simp] def next_u_flag_fifo_w_wrap (s : St) (i : In) : BitVec 1 :=
  (Btor.ite (u_flag_fifo_rst_n s i) (Btor.ite (u_flag_fifo_wr_en s i) (Btor.ite (eq (u_flag_fifo_w_pointer s i) (const 2 3)) (bnot (u_flag_fifo_w_wrap s i)) (u_flag_fifo_w_wrap s i)) (u_flag_fifo_w_wrap s i)) (const 1 0))
@[rtl_simp] def next_u_flag_fifo_r_wrap (s : St) (i : In) : BitVec 1 :=
  (Btor.ite (u_flag_fifo_rst_n s i) (Btor.ite (u_flag_fifo_rd_en s i) (Btor.ite (eq (u_flag_fifo_r_pointer s i) (const 2 3)) (bnot (u_flag_fifo_r_wrap s i)) (u_flag_fifo_r_wrap s i)) (u_flag_fifo_r_wrap s i)) (const 1 0))
@[rtl_simp] def next_have_burst (s : St) (i : In) : BitVec 1 :=
  (Btor.ite i.rst_i (const 1 0) (Btor.ite (s_ar_fire s i) (const 1 1) (Btor.ite (m_ar_fire s i) (Btor.ite (chunk_last s i) (const 1 0) (have_burst s i)) (have_burst s i))))
@[rtl_simp] def next_outst (s : St) (i : In) : BitVec 3 :=
  (Btor.ite i.rst_i (const 3 0) (sub (add (outst s i) (Btor.ite (m_ar_fire s i) (const 3 1) (const 3 0))) (Btor.ite (chunk_rlast s i) (const 3 1) (const 3 0))))
@[rtl_simp] def next_burst_q (s : St) (i : In) : BitVec 2 :=
  (Btor.ite i.rst_i (const 2 1) (Btor.ite (s_ar_fire s i) i.s_arburst_i (burst_q s i)))
@[rtl_simp] def next_left_q (s : St) (i : In) : BitVec 9 :=
  (Btor.ite i.rst_i (const 9 0) (Btor.ite (s_ar_fire s i) (add (concat 9 (const 1 0) i.s_arlen_i) (const 9 1)) (Btor.ite (m_ar_fire s i) (Btor.ite (chunk_last s i) (left_q s i) (sub (left_q s i) (chunk_w s i))) (left_q s i))))
@[rtl_simp] def next_addr_q (s : St) (i : In) : BitVec 32 :=
  (Btor.ite i.rst_i (const 32 0) (Btor.ite (s_ar_fire s i) i.s_araddr_i (Btor.ite (m_ar_fire s i) (Btor.ite (chunk_last s i) (addr_q s i) (add (addr_q s i) (concat 32 (const 16 0) (concat 16 (chunk_w s i) (const 7 0))))) (addr_q s i))))
@[rtl_simp] def next_id_q (s : St) (i : In) : BitVec 4 :=
  (Btor.ite i.rst_i (const 4 0) (Btor.ite (s_ar_fire s i) i.s_arid_i (id_q s i)))
@[rtl_simp] def next_u_flag_fifo_mem_0 (s : St) (i : In) : BitVec 5 :=
  (concat 5 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0))) (slice 1 4 4 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 4 4 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 4 4 s.u_flag_fifo_mem_0)) (concat 4 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0))) (slice 1 3 3 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 3 3 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 3 3 s.u_flag_fifo_mem_0)) (concat 3 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0))) (slice 1 2 2 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 2 2 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 2 2 s.u_flag_fifo_mem_0)) (concat 2 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0))) (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 1 1 s.u_flag_fifo_mem_0)) (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0))) (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 0 0 s.u_flag_fifo_mem_0))))))
@[rtl_simp] def next_u_flag_fifo_mem_1 (s : St) (i : In) : BitVec 5 :=
  (concat 5 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0))) (slice 1 4 4 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 4 4 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 4 4 s.u_flag_fifo_mem_1)) (concat 4 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0))) (slice 1 3 3 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 3 3 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 3 3 s.u_flag_fifo_mem_1)) (concat 3 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0))) (slice 1 2 2 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 2 2 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 2 2 s.u_flag_fifo_mem_1)) (concat 2 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0))) (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 1 1 s.u_flag_fifo_mem_1)) (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0))) (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 0 0 s.u_flag_fifo_mem_1))))))
@[rtl_simp] def next_u_flag_fifo_mem_2 (s : St) (i : In) : BitVec 5 :=
  (concat 5 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1))) (slice 1 4 4 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 4 4 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 4 4 s.u_flag_fifo_mem_2)) (concat 4 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1))) (slice 1 3 3 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 3 3 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 3 3 s.u_flag_fifo_mem_2)) (concat 3 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1))) (slice 1 2 2 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 2 2 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 2 2 s.u_flag_fifo_mem_2)) (concat 2 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1))) (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 1 1 s.u_flag_fifo_mem_2)) (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 0)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1))) (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 0 0 s.u_flag_fifo_mem_2))))))
@[rtl_simp] def next_u_flag_fifo_mem_3 (s : St) (i : In) : BitVec 5 :=
  (concat 5 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1))) (slice 1 4 4 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 4 4 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 4 4 s.u_flag_fifo_mem_3)) (concat 4 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1))) (slice 1 3 3 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 3 3 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 3 3 s.u_flag_fifo_mem_3)) (concat 3 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1))) (slice 1 2 2 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 2 2 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 2 2 s.u_flag_fifo_mem_3)) (concat 2 (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1))) (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 1 1 s.u_flag_fifo_mem_3)) (Btor.ite (band (band (eq (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1)) (eq (slice 1 1 1 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_w_pointer s i) i.undef239)) (const 1 1))) (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (const 5 31) (const 5 0)))) (slice 1 0 0 (Btor.ite (u_flag_fifo_wr_en s i) (u_flag_fifo_data_in s i) i.undef236)) (slice 1 0 0 s.u_flag_fifo_mem_3))))))

/-- 一拍:所有寄存器同时换成 next。 -/
@[rtl_simp] def step (s : St) (i : In) : St :=
  { u_flag_fifo_w_pointer := next_u_flag_fifo_w_pointer s i,
    u_flag_fifo_r_pointer := next_u_flag_fifo_r_pointer s i,
    u_flag_fifo_w_wrap := next_u_flag_fifo_w_wrap s i,
    u_flag_fifo_r_wrap := next_u_flag_fifo_r_wrap s i,
    have_burst := next_have_burst s i,
    outst := next_outst s i,
    burst_q := next_burst_q s i,
    left_q := next_left_q s i,
    addr_q := next_addr_q s i,
    id_q := next_id_q s i,
    u_flag_fifo_mem_0 := next_u_flag_fifo_mem_0 s i,
    u_flag_fifo_mem_1 := next_u_flag_fifo_mem_1 s i,
    u_flag_fifo_mem_2 := next_u_flag_fifo_mem_2 s i,
    u_flag_fifo_mem_3 := next_u_flag_fifo_mem_3 s i }

/-- 端口输出(BTOR2 的 output)。 -/
structure Out where
  m_rready_o : BitVec 1
  m_arvalid_o : BitVec 1
  m_arburst_o : BitVec 2
  m_arlen_o : BitVec 8
  m_araddr_o : BitVec 32
  m_arid_o : BitVec 4
  s_rvalid_o : BitVec 1
  s_rlast_o : BitVec 1
  s_rresp_o : BitVec 2
  s_rdata_o : BitVec 1024
  s_rid_o : BitVec 4
  s_arready_o : BitVec 1

@[rtl_simp] def out (s : St) (i : In) : Out :=
  { m_rready_o := (m_rready_o s i),
    m_arvalid_o := (m_arvalid_o s i),
    m_arburst_o := (burst_q s i),
    m_arlen_o := (m_arlen_o s i),
    m_araddr_o := (addr_q s i),
    m_arid_o := (id_q s i),
    s_rvalid_o := (s_rvalid_o s i),
    s_rlast_o := (s_rlast_o s i),
    s_rresp_o := i.m_rresp_i,
    s_rdata_o := i.m_rdata_i,
    s_rid_o := (flag_id_head s i),
    s_arready_o := (s_arready_o s i) }

end Aivado.Rtl.Gen.Split4kM_DW1024
