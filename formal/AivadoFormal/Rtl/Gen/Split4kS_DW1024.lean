/-
由 formal/rtl/extract.py 生成,不要手改。
RTL:src/soc/axi_rd_4kb_split.v,顶层 axi_rd_4kb_split,单笔在途分支;参数 DW=1024, IDW=4;宏 无。
yosys:proc; flatten; memory; opt_clean; async2sync; dffunmap; opt_clean; write_btor;再由 formal/rtl/btor2lean.py 逐行翻译。
-/
import AivadoFormal.Rtl.BtorSem

set_option linter.unusedVariables false

namespace Aivado.Rtl.Gen.Split4kS_DW1024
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

/-- 寄存器(BTOR2 的 state)。 -/
structure St where
  st : BitVec 2
  burst_q : BitVec 2
  left_q : BitVec 9
  addr_q : BitVec 32
  id_q : BitVec 4

@[rtl_simp] def st (s : St) (i : In) : BitVec 2 :=
  (Btor.ite i.rst_i (const 2 0) s.st)
@[rtl_simp] def m_rready_o (s : St) (i : In) : BitVec 1 :=
  (band (eq (st s i) (const 2 2)) i.s_rready_i)
@[rtl_simp] def m_arvalid_o (s : St) (i : In) : BitVec 1 :=
  (eq (st s i) (const 2 1))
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
  (band (eq (st s i) (const 2 2)) i.m_rvalid_i)
@[rtl_simp] def last_chunk (s : St) (i : In) : BitVec 1 :=
  (eq (chunk_w s i) (left_q s i))
@[rtl_simp] def s_rlast_o (s : St) (i : In) : BitVec 1 :=
  (band i.m_rlast_i (last_chunk s i))
@[rtl_simp] def s_arready_o (s : St) (i : In) : BitVec 1 :=
  (bnot (redor (st s i)))

@[rtl_simp] def next_st (s : St) (i : In) : BitVec 2 :=
  (Btor.ite i.rst_i (const 2 0) (Btor.ite (bnot (redor (st s i))) (Btor.ite (band i.s_arvalid_i (s_arready_o s i)) (const 2 1) (st s i)) (Btor.ite (eq (st s i) (const 2 1)) (Btor.ite (band (m_arvalid_o s i) i.m_arready_i) (const 2 2) (st s i)) (Btor.ite (eq (st s i) (const 2 2)) (Btor.ite (band (band i.m_rvalid_i (m_rready_o s i)) i.m_rlast_i) (Btor.ite (last_chunk s i) (const 2 0) (const 2 1)) (st s i)) (const 2 0)))))
@[rtl_simp] def next_burst_q (s : St) (i : In) : BitVec 2 :=
  (Btor.ite i.rst_i (const 2 1) (Btor.ite (bnot (redor (st s i))) (Btor.ite (band i.s_arvalid_i (s_arready_o s i)) i.s_arburst_i (burst_q s i)) (burst_q s i)))
@[rtl_simp] def next_left_q (s : St) (i : In) : BitVec 9 :=
  (Btor.ite i.rst_i (const 9 0) (Btor.ite (bnot (redor (st s i))) (Btor.ite (band i.s_arvalid_i (s_arready_o s i)) (add (concat 9 (const 1 0) i.s_arlen_i) (const 9 1)) (left_q s i)) (Btor.ite (eq (st s i) (const 2 2)) (Btor.ite (band (band i.m_rvalid_i (m_rready_o s i)) i.m_rlast_i) (Btor.ite (last_chunk s i) (left_q s i) (sub (left_q s i) (chunk_w s i))) (left_q s i)) (left_q s i))))
@[rtl_simp] def next_addr_q (s : St) (i : In) : BitVec 32 :=
  (Btor.ite i.rst_i (const 32 0) (Btor.ite (bnot (redor (st s i))) (Btor.ite (band i.s_arvalid_i (s_arready_o s i)) i.s_araddr_i (addr_q s i)) (Btor.ite (eq (st s i) (const 2 2)) (Btor.ite (band (band i.m_rvalid_i (m_rready_o s i)) i.m_rlast_i) (Btor.ite (last_chunk s i) (addr_q s i) (add (addr_q s i) (concat 32 (const 16 0) (concat 16 (chunk_w s i) (const 7 0))))) (addr_q s i)) (addr_q s i))))
@[rtl_simp] def next_id_q (s : St) (i : In) : BitVec 4 :=
  (Btor.ite i.rst_i (const 4 0) (Btor.ite (bnot (redor (st s i))) (Btor.ite (band i.s_arvalid_i (s_arready_o s i)) i.s_arid_i (id_q s i)) (id_q s i)))

/-- 一拍:所有寄存器同时换成 next。 -/
@[rtl_simp] def step (s : St) (i : In) : St :=
  { st := next_st s i,
    burst_q := next_burst_q s i,
    left_q := next_left_q s i,
    addr_q := next_addr_q s i,
    id_q := next_id_q s i }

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
    s_rid_o := (id_q s i),
    s_arready_o := (s_arready_o s i) }

end Aivado.Rtl.Gen.Split4kS_DW1024
