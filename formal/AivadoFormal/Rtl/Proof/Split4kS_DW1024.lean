/-
由 formal/rtl/extract.py 按模板 formal/rtl/templates/Split4kS.lean.in 生成(每个参数组合同一份证明,只换模块名和每拍字节数),
不要手改,改模板。
Split4kS_DW1024:单笔在途分支,每拍 128 字节。网表(Rtl/Gen/Split4kS_DW1024.lean)和参考机 s1Step / s1Out(Rtl/Split4kSpec.lean)的对应:
  · chunk_toNat  网表里的 chunk_w(这一块的拍数)= Split4k.lean 的 spChunk(INCR 时);
  · out_ok       端口输出逐位相同;step_ok  一拍之后对应还成立;reset_ok  复位那一拍之后对应成立;
  · refines      ★任何输入序列上(第 0 拍复位、之后不复位、收下的 AR 地址按拍对齐),第 1 拍起每一拍网表的全部端口输出 = 参考机的;
  · window       ★每一笔上游突发在下游发出的 AR(地址, 拍数)序列 = spSplitB(INCR 时 = spSplit:不跨页、首尾相接、拍数不多不少)。
-/
import AivadoFormal.Rtl.Gen.Split4kS_DW1024
import AivadoFormal.Rtl.BtorLemmas
import AivadoFormal.Rtl.Split4kSpec

set_option linter.unusedSimpArgs false

namespace Aivado.Rtl.Gen.Split4kS_DW1024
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

def R (σ : S1) (s : St) : Prop :=
  Inv1 128 σ ∧ s.st.toNat = σ.ph ∧ s.id_q.toNat = σ.id ∧ s.burst_q.toNat = σ.burst ∧
    s.addr_q.toNat = σ.addr ∧ s.left_q.toNat = σ.left

theorem chunk_toNat (s : St) (i : In) (hr : i.rst_i = 0#1) (ha : s.addr_q.toNat % 128 = 0)
    (hl : s.left_q.toNat ≤ 256) :
    (chunk_w s i).toNat = chunkOf 128 s.burst_q.toNat s.addr_q.toNat s.left_q.toNat := by
  simp only [rtl_simp, hr, ite_zero, toNat_ite, band_one, eq_one, neq_one, ult_one, ulte_one, ugt_one, ugte_one,
    toNat_concat, toNat_slice, toNat_sub, toNat_const, Nat.reducePow, Nat.reduceMod, Nat.reduceMul]
  unfold chunkOf spChunk spBound
  have := s.addr_q.isLt; have := s.left_q.isLt; have := s.burst_q.isLt
  repeat' split
  all_goals omega

/-- 展开到「寄存器 + 输入 + chunk_w」为止(chunk_w 由 chunk_toNat 换成 spChunk)。 -/
theorem out_ok (σ : S1) (s : St) (i : In) (hR : R σ s) (hr : i.rst_i = 0#1) :
    obs (out s i) = s1Out 128 σ (cv i) := by
  obtain ⟨⟨hph, ha, ha32, hl, hl0, hb, hid⟩, hst, hidq, hbq, haq, hlq⟩ := hR
  have hc := chunk_toNat s i hr (by omega) (by omega)
  rw [haq, hlq, hbq] at hc
  have hcl := chunkOf_le 128 σ.burst σ.addr σ.left
  simp only [obs, out, s1Out, cv, SOut.mk.injEq]
  simp only [m_rready_o, m_arvalid_o, m_arlen_o, s_rvalid_o, s_rlast_o, s_arready_o]
  simp only [st, left_q, addr_q, burst_q, id_q, last_chunk, hr, ite_zero, toNat_ite, band_one, eq_one, bnot_one,
    redor_one, toNat_sub, toNat_slice, toNat_const, hc, hst, hidq, hbq, haq, hlq, Nat.reducePow, Nat.reduceMod,
    Bool.decide_and]
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> (try simp) <;> omega

theorem step_ok (σ : S1) (s : St) (i : In) (hR : R σ s) (hr : i.rst_i = 0#1) (he : Env1 128 σ (cv i)) :
    R (s1Step 128 σ (cv i)) (step s i) := by
  obtain ⟨⟨hph, ha, ha32, hl, hl0, hb, hid⟩, hst, hidq, hbq, haq, hlq⟩ := hR
  have hc := chunk_toNat s i hr (by omega) (by omega)
  rw [haq, hlq, hbq] at hc
  have hcl := chunkOf_le 128 σ.burst σ.addr σ.left
  have := i.s_araddr_i.isLt; have := i.s_arlen_i.isLt; have := i.s_arburst_i.isLt; have := i.s_arid_i.isLt
  unfold Env1 at he
  simp only [cv, decide_eq_true_eq] at he
  rcases (show σ.ph = 0 ∨ σ.ph = 1 ∨ σ.ph = 2 by omega) with h | h | h
  · rcases bv1_cases i.s_arvalid_i with hv | hv
    rotate_left; have := he h hv; rotate_right
    all_goals simp [R, Inv1, s1Step, cv, h, step, next_st, next_left_q, next_addr_q, next_id_q, next_burst_q, st, left_q,
      addr_q, burst_q, id_q, last_chunk, m_rready_o, m_arvalid_o, m_arlen_o, s_rvalid_o, s_rlast_o, s_arready_o,
      hr, hv, ite_zero, toNat_ite, band_one, eq_one, bnot_one, redor_one,
      toNat_add, toNat_sub, toNat_concat, toNat_slice, toNat_const, hc, hst, hidq, hbq, haq, hlq] <;> omega
  · rcases bv1_cases i.m_arready_i with hv | hv <;>
    simp [R, Inv1, s1Step, cv, h, step, next_st, next_left_q, next_addr_q, next_id_q, next_burst_q, st, left_q,
      addr_q, burst_q, id_q, last_chunk, m_rready_o, m_arvalid_o, m_arlen_o, s_rvalid_o, s_rlast_o, s_arready_o,
      hr, hv, ite_zero, toNat_ite, band_one, eq_one, bnot_one, redor_one,
      toNat_add, toNat_sub, toNat_concat, toNat_slice, toNat_const, hc, hst, hidq, hbq, haq, hlq] <;> omega
  · rcases bv1_cases i.m_rvalid_i with h1 | h1 <;> rcases bv1_cases i.s_rready_i with h2 | h2 <;>
    rcases bv1_cases i.m_rlast_i with h3 | h3 <;>
    by_cases hlast : chunkOf 128 σ.burst σ.addr σ.left = σ.left <;>
    simp [R, Inv1, s1Step, cv, h, step, next_st, next_left_q, next_addr_q, next_id_q, next_burst_q, st, left_q,
      addr_q, burst_q, id_q, last_chunk, m_rready_o, m_arvalid_o, m_arlen_o, s_rvalid_o, s_rlast_o, s_arready_o,
      hr, h1, h2, h3, hlast, ite_zero, toNat_ite, band_one, eq_one, bnot_one,
      redor_one, toNat_add, toNat_sub, toNat_concat, toNat_slice, toNat_const, hc, hst, hidq, hbq, haq, hlq] <;>
    omega

theorem reset_ok (s : St) (i : In) (hr : i.rst_i = 1#1) : R s1Init (step s i) := by
  simp [R, Inv1, s1Init, step, next_st, next_left_q, next_addr_q, next_id_q, next_burst_q, hr, ite_one, toNat_const]

/-- 第 0 拍复位、之后不复位;网表给出 AR 就绪、上游给 AR 有效的那几拍地址按拍对齐。 -/
def EnvOK (s0 : St) (ins : Nat → In) : Prop :=
  (ins 0).rst_i = 1#1 ∧ (∀ t, 1 ≤ t → (ins t).rst_i = 0#1) ∧
  ∀ t, 1 ≤ t → (out (runN step s0 ins t) (ins t)).s_arready_o = 1#1 → (ins t).s_arvalid_i = 1#1 →
    (ins t).s_araddr_i.toNat % 128 = 0

/-- ★逐拍对应:EnvOK 下,第 1 拍起每一拍,抽出来的网表的全部端口输出 = 参考机 s1Out 的输出(参考机从复位态起吃同样的输入)。 -/
theorem refines (s0 : St) (ins : Nat → In) (he : EnvOK s0 ins) :
    ∀ t, 1 ≤ t → R (specRun (s1Step 128) s1Init (fun u => cv (ins u)) t) (runN step s0 ins t) ∧
      obs (out (runN step s0 ins t) (ins t)) = s1Out 128 (specRun (s1Step 128) s1Init (fun u => cv (ins u)) t) (cv (ins t)) := by
  obtain ⟨h0, hr, ha⟩ := he
  refine refine_trace step out obs cv (s1Step 128) (s1Out 128) R s1Init SIn.rst
    (fun o x => o.sArready = true → x.arvalid = true → x.araddr % 128 = 0) (Env1 128)
    (fun s i h => reset_ok s i (by simpa [cv] using h))
    (fun σ s i hR h => out_ok σ s i hR (by simpa [cv, bv1_ne_one] using h))
    (fun σ x h hp hv => h (by simp [s1Out, hp]) hv)
    (fun σ s i hR h hE => step_ok σ s i hR (by simpa [cv, bv1_ne_one] using h) hE)
    s0 ins (by simp [cv, h0]) (fun t ht => by simp [cv, hr t ht])
    (fun t ht h1 h2 => ha t ht (by simpa [obs] using h1) (by simpa [cv] using h2))

/-- ★窗口定理(抽出来的网表):第 t0 拍网表收下一笔上游 AR,之后 n 拍 AR 就绪为 0、第 t0+1+n 拍回到 1 ——
    这 n 拍里网表在下游 AR 握手发出的(m_araddr, m_arlen + 1)序列 = spSplitB 128 arburst araddr (arlen + 1);
    INCR 时就是 Split4k.lean 的 spSplit,于是每一块非空、不跨 4 KB 页、首尾相接、拍数之和 = arlen + 1。 -/
theorem window (s0 : St) (ins : Nat → In) (he : EnvOK s0 ins) (t0 : Nat) (ht0 : 1 ≤ t0)
    (hacc : (out (runN step s0 ins t0) (ins t0)).s_arready_o = 1#1) (hv : (ins t0).s_arvalid_i = 1#1)
    (hwrap : (ins t0).s_araddr_i.toNat + ((ins t0).s_arlen_i.toNat + 1) * 128 ≤ 2 ^ 32) (n : Nat)
    (hbusy : ∀ k, k < n → (out (runN step s0 ins (t0 + 1 + k)) (ins (t0 + 1 + k))).s_arready_o = 0#1)
    (hdone : (out (runN step s0 ins (t0 + 1 + n)) (ins (t0 + 1 + n))).s_arready_o = 1#1) :
    issued (fun t => obs (out (runN step s0 ins t) (ins t))) (fun t => cv (ins t)) (t0 + 1) n =
      spSplitB 128 (ins t0).s_arburst_i.toNat (ins t0).s_araddr_i.toNat ((ins t0).s_arlen_i.toNat + 1) ∧
    ((ins t0).s_arburst_i = 1#2 →
      spOk 128 (issued (fun t => obs (out (runN step s0 ins t) (ins t))) (fun t => cv (ins t)) (t0 + 1) n) ∧
      spBeats (issued (fun t => obs (out (runN step s0 ins t) (ins t))) (fun t => cv (ins t)) (t0 + 1) n) =
        (ins t0).s_arlen_i.toNat + 1) := by
  have hR := refines s0 ins he
  have hobs := fun t ht => (hR t ht).2
  have hinv := fun t ht => (hR t ht).1.1
  have hacc' : (obs (out (runN step s0 ins t0) (ins t0))).sArready = true := by simp [obs, hacc]
  have hv' : (cv (ins t0)).arvalid = true := by simp [cv, hv]
  have hbusy' : ∀ k, k < n → (obs (out (runN step s0 ins (t0 + 1 + k)) (ins (t0 + 1 + k)))).sArready = false := by
    intro k hk; simp [obs, hbusy k hk]
  have hdone' : (obs (out (runN step s0 ins (t0 + 1 + n)) (ins (t0 + 1 + n)))).sArready = true := by simp [obs, hdone]
  refine ⟨s1_window_obs 128 32 (by decide) (by decide) _ _ hobs hinv t0 ht0 hacc' hv' hwrap n hbusy' hdone', ?_⟩
  intro hincr
  have hal : (ins t0).s_araddr_i.toNat % 128 = 0 := he.2.2 t0 ht0 hacc hv
  exact s1_window_obs_ok 128 32 (by decide) (by decide) _ _ hobs hinv t0 ht0 hacc' hv' hal
    (by simp [cv, hincr]) (ins t0).s_arlen_i.isLt hwrap n hbusy' hdone'

end Aivado.Rtl.Gen.Split4kS_DW1024
