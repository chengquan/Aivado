/-
HeadLoop.lean —— 矩阵乘算子的「多 head」循环(src/operator/ops/gemm/gemm_ctrl_top.v 第 5 段)。
  谁在用:交付的 GPT-2 / Qwen 固件(-DMULTITILE,acc_gpt2.c 的 mvm_tile_multi):一次 op 里 Weight_Head = 输出通道组数,
  每个 head 是内层引擎(gemm_top)完整的一次运行 —— 权重 / 输出基址每个 head 加一个步长(WT_HEAD_STRIDE / OUT_SURFACE_STRIDE),激活基址加 IN_SURFACE_STRIDE(固件给 0)。

硬件的做法:sCONV_cnt 数 head;内层写回完成(sCONV2mcif_wr_rsp_complete)时,不是最后一个 head 就推进(head_adv),是最后一个就宣告完成
(last_sCONV_done)。三件事 —— op 的 start、head 推进、op 完成 —— 都要等权重 DMA 空闲(dma_wt_busy = 0),等的时候各用一个 pend 位记着
(作者 2026-08 的 hold-start / hold-done 修法:不等的话下一个 head 的 start 会打在还没排完补零尾巴的搬运模块上被吞掉)。

这里证的是:**不管 dma_wt_busy 怎么来**,只要外面守两条规矩(一次 op 结束前软件不再发 start;内层每启动一次只回一个完成),
这段逻辑就等于一个很简单的规格 hgStep —— 第 k 个 head 启动时计数是 k、基址是「初值 + k × 步长」,正好启动 Weight_Head 次之后宣告完成一次,
一个事件也不丢、不多(hl_refines / hl_run_refines)。Weight_Head = 0 时永远不会完成(hl_wh0_never_done)—— 硬件不检查,是前提。
对拍:formal/cosim/run_mvm.sh 的 MVMSET=36..39(期望值逐 head 用第七轮的 mvmOut)。
-/
import AivadoFormal.Int4

namespace Aivado

/-- 第 5 段的寄存器:head 计数、三个 pend 位、运行基址(三个基址写法相同,这里记一个)。 -/
structure HL where
  cnt : Nat
  advPend : Bool
  startPend : Bool
  donePend : Bool
  base : Nat
deriving DecidableEq, Repr

/-- 每拍的输入:sCONV_start、sCONV2mcif_wr_rsp_complete、dma_wt_busy。 -/
structure HLIn where
  start : Bool
  complete : Bool
  busy : Bool
deriving DecidableEq, Repr

/-- sCONV_cnt == Weight_Head − 1(RTL 里是 32 位的减法,Weight_Head = 0 时等号永远不成立;cnt + 1 = wh 同样)。 -/
def hlIsMax (wh : Nat) (s : HL) : Bool := s.cnt + 1 == wh
def hlAdvRaw (wh : Nat) (s : HL) (i : HLIn) : Bool := i.complete && !hlIsMax wh s
def hlAdv (wh : Nat) (s : HL) (i : HLIn) : Bool := (hlAdvRaw wh s i || s.advPend) && !i.busy
def hlStartOk (s : HL) (i : HLIn) : Bool := (i.start || s.startPend) && !i.busy
def hlDoneRaw (wh : Nat) (s : HL) (i : HLIn) : Bool := i.complete && hlIsMax wh s
/-- last_sCONV_done:整个 op 完成的那一拍。 -/
def hlDone (wh : Nat) (s : HL) (i : HLIn) : Bool := (hlDoneRaw wh s i || s.donePend) && !i.busy
/-- sCONV_cnt_will_update_now:延 3 拍后就是内层引擎的 start。 -/
def hlGo (wh : Nat) (s : HL) (i : HLIn) : Bool := hlStartOk s i || hlAdv wh s i

/-- 一拍。base0 = CSR 里的基址,stride = 每个 head 的步长。 -/
def hlStep (wh base0 stride : Nat) (s : HL) (i : HLIn) : HL :=
  { cnt := if i.start || hlDone wh s i then 0 else if hlAdv wh s i then s.cnt + 1 else s.cnt
    advPend := if hlAdvRaw wh s i && i.busy then true else if hlAdv wh s i then false else s.advPend
    startPend := if i.start && i.busy then true else if hlStartOk s i then false else s.startPend
    donePend := if hlDoneRaw wh s i && i.busy then true else if hlDone wh s i then false else s.donePend
    base := if i.start || hlDone wh s i then base0 else if hlAdv wh s i then s.base + stride else s.base }

/-- 规格的状态:空闲;第 k 个 head 等着启动(权重 DMA 还忙);第 k 个 head 在跑;最后一个 head 写完了、等着宣告完成。 -/
inductive HG where
  | idle
  | waitGo (k : Nat)
  | armed (k : Nat)
  | waitDone
deriving DecidableEq, Repr

/-- 规格的一拍:返回(下一个状态, 这一拍启动内层, 这一拍宣告完成)。 -/
def hgStep (wh : Nat) : HG → HLIn → HG × Bool × Bool
  | .idle, i => if i.start then (if i.busy then (.waitGo 0, false, false) else (.armed 0, true, false)) else (.idle, false, false)
  | .waitGo k, i => if i.busy then (.waitGo k, false, false) else (.armed k, true, false)
  | .armed k, i =>
      if i.complete then
        (if k + 1 == wh then (if i.busy then (.waitDone, false, false) else (.idle, false, true))
         else (if i.busy then (.waitGo (k + 1), false, false) else (.armed (k + 1), true, false)))
      else (.armed k, false, false)
  | .waitDone, i => if i.busy then (.waitDone, false, false) else (.idle, false, true)

/-- 外面守的两条规矩:op 没结束软件不再发 start;内层只在跑着的时候回完成。 -/
def hgEnv : HG → HLIn → Prop
  | .idle, i => i.complete = false
  | .armed _, i => i.start = false
  | _, i => i.start = false ∧ i.complete = false

/-- 规格状态与寄存器的对应。在跑第 k 个 head 时:计数 = k,基址 = base0 + k × stride,三个 pend 位都是 0。 -/
def hgRel (wh base0 stride : Nat) : HG → HL → Prop
  | .idle, s => s.advPend = false ∧ s.startPend = false ∧ s.donePend = false
  | .waitGo 0, s => s.startPend = true ∧ s.advPend = false ∧ s.donePend = false ∧ s.cnt = 0 ∧ s.base = base0
  | .waitGo (k + 1), s => s.advPend = true ∧ s.startPend = false ∧ s.donePend = false ∧ s.cnt = k ∧ s.base = base0 + k * stride ∧ k + 1 < wh
  | .armed k, s => s.advPend = false ∧ s.startPend = false ∧ s.donePend = false ∧ s.cnt = k ∧ s.base = base0 + k * stride ∧ k < wh
  | .waitDone, s => s.donePend = true ∧ s.advPend = false ∧ s.startPend = false ∧ s.cnt + 1 = wh

/-- ★一拍的精化:寄存器与规格对应、外面守规矩、Weight_Head ≥ 1,则这一拍「启动内层」「宣告完成」两个输出与规格相同,下一拍仍然对应。
    dma_wt_busy 任意。 -/
theorem hl_refines (wh base0 stride : Nat) (hwh : 1 ≤ wh) (g : HG) (s : HL) (i : HLIn)
    (hr : hgRel wh base0 stride g s) (he : hgEnv g i) :
    hgRel wh base0 stride (hgStep wh g i).1 (hlStep wh base0 stride s i) ∧
    hlGo wh s i = (hgStep wh g i).2.1 ∧ hlDone wh s i = (hgStep wh g i).2.2 := by
  obtain ⟨st, cp, bz⟩ := i
  cases g with
  | idle =>
    obtain ⟨h1, h2, h3⟩ := hr
    simp only [hgEnv] at he
    subst he
    cases st <;> cases bz <;>
      simp [hgStep, hgRel, hlStep, hlGo, hlDone, hlDoneRaw, hlAdv, hlAdvRaw, hlStartOk, hlIsMax, h1, h2, h3] <;> omega
  | waitGo k =>
    obtain ⟨hs, hc⟩ := he
    simp only at hs hc
    subst hs; subst hc
    cases k with
    | zero =>
      obtain ⟨h1, h2, h3, h4, h5⟩ := hr
      cases bz <;>
        simp [hgStep, hgRel, hlStep, hlGo, hlDone, hlDoneRaw, hlAdv, hlAdvRaw, hlStartOk, hlIsMax, h1, h2, h3, h4, h5] <;> omega
    | succ k =>
      obtain ⟨h1, h2, h3, h4, h5, h6⟩ := hr
      cases bz <;>
        simp [hgStep, hgRel, hlStep, hlGo, hlDone, hlDoneRaw, hlAdv, hlAdvRaw, hlStartOk, hlIsMax, h1, h2, h3, h4, h5, h6, Nat.add_mul] <;> omega
  | armed k =>
    obtain ⟨h1, h2, h3, h4, h5, h6⟩ := hr
    simp only [hgEnv] at he
    subst he
    by_cases hm : k + 1 = wh
    · cases cp <;> cases bz <;>
        simp [hgStep, hgRel, hlStep, hlGo, hlDone, hlDoneRaw, hlAdv, hlAdvRaw, hlStartOk, hlIsMax, h1, h2, h3, h4, h5, h6, hm] <;> omega
    · cases cp <;> cases bz <;>
        simp [hgStep, hgRel, hlStep, hlGo, hlDone, hlDoneRaw, hlAdv, hlAdvRaw, hlStartOk, hlIsMax, h1, h2, h3, h4, h5, h6, hm, Nat.add_mul] <;> omega
  | waitDone =>
    obtain ⟨hs, hc⟩ := he
    simp only at hs hc
    subst hs; subst hc
    obtain ⟨h1, h2, h3, h4⟩ := hr
    cases bz <;>
      simp [hgStep, hgRel, hlStep, hlGo, hlDone, hlDoneRaw, hlAdv, hlAdvRaw, hlStartOk, hlIsMax, h1, h2, h3, h4]

/-- 一串输入下寄存器模型的输出:每拍(启动内层, 宣告完成)。 -/
def hlRun (wh base0 stride : Nat) : HL → List HLIn → List (Bool × Bool)
  | _, [] => []
  | s, i :: is => (hlGo wh s i, hlDone wh s i) :: hlRun wh base0 stride (hlStep wh base0 stride s i) is

/-- 规格的输出。 -/
def hgRun (wh : Nat) : HG → List HLIn → List (Bool × Bool)
  | _, [] => []
  | g, i :: is => (hgStep wh g i).2 :: hgRun wh (hgStep wh g i).1 is

/-- 整串输入都守规矩(按规格的状态一拍一拍看)。 -/
def hgEnvRun (wh : Nat) : HG → List HLIn → Prop
  | _, [] => True
  | g, i :: is => hgEnv g i ∧ hgEnvRun wh (hgStep wh g i).1 is

/-- ★任意长的一串输入:寄存器模型的两个输出逐拍等于规格的。 -/
theorem hl_run_refines (wh base0 stride : Nat) (hwh : 1 ≤ wh) (is : List HLIn) :
    ∀ (g : HG) (s : HL), hgRel wh base0 stride g s → hgEnvRun wh g is →
      hlRun wh base0 stride s is = hgRun wh g is := by
  induction is with
  | nil => intro g s _ _; rfl
  | cons i is ih =>
    intro g s hr he
    obtain ⟨he1, he2⟩ := he
    obtain ⟨r1, r2, r3⟩ := hl_refines wh base0 stride hwh g s i hr he1
    simp only [hlRun, hgRun]
    rw [ih _ _ r1 he2, r2, r3]

/-- 规格里「完成」只会从「在跑最后一个 head」或「等着宣告」出来:宣告完成的那一拍,head 号 + 1 = Weight_Head。 -/
theorem hg_done_last (wh : Nat) (g : HG) (i : HLIn) (h : (hgStep wh g i).2.2 = true) :
    g = .waitDone ∨ ∃ k, g = .armed k ∧ k + 1 = wh := by
  cases g with
  | idle => simp only [hgStep] at h; split at h <;> (try split at h) <;> simp at h
  | waitGo k => simp only [hgStep] at h; split at h <;> simp at h
  | armed k =>
    right; refine ⟨k, rfl, ?_⟩
    obtain ⟨st, cp, bz⟩ := i
    by_cases hm : k + 1 = wh
    · exact hm
    · cases cp <;> cases bz <;> simp_all [hgStep]
  | waitDone => left; rfl

/-- 规格里每启动一次,head 号加 1(从空闲启动的是第 0 个)。 -/
theorem hg_go_next (wh : Nat) (g : HG) (i : HLIn) (h : (hgStep wh g i).2.1 = true) :
    (g = .idle ∧ (hgStep wh g i).1 = .armed 0) ∨ (∃ k, g = .waitGo k ∧ (hgStep wh g i).1 = .armed k) ∨
    (∃ k, g = .armed k ∧ (hgStep wh g i).1 = .armed (k + 1)) := by
  cases g with
  | idle =>
    left; refine ⟨rfl, ?_⟩
    simp only [hgStep] at h ⊢
    split at h <;> (try split at h) <;> simp_all
  | waitGo k =>
    right; left; refine ⟨k, rfl, ?_⟩
    simp only [hgStep] at h ⊢
    split at h <;> simp_all
  | armed k =>
    right; right; refine ⟨k, rfl, ?_⟩
    obtain ⟨st, cp, bz⟩ := i
    by_cases hm : (k + 1 == wh) = true <;> cases cp <;> cases bz <;> simp_all [hgStep]
  | waitDone => simp only [hgStep] at h; split at h <;> simp at h

/-- Weight_Head = 0:没有 pend 着的完成时,这一拍不会宣告完成;而且下一拍仍然没有 pend 着的完成 —— 永远完成不了。 -/
theorem hl_wh0_never_done (base0 stride : Nat) (s : HL) (i : HLIn) (h : s.donePend = false) :
    hlDone 0 s i = false ∧ (hlStep 0 base0 stride s i).donePend = false := by
  simp [hlDone, hlDoneRaw, hlIsMax, hlStep, h]

/-! ## 预取下一个 head 的权重读(GEMM_WT_PREFETCH > 0,2026-12-09)

gemm_ctrl_top.v 给权重 loader 两根线:wt_pf_ok = 「这不是最后一个 head」(和 F2W / FP16 / 不开 bias 相与),
wt_pf_base = 运行基址 + 步长;loader 在本 head 的最后一条读命令被收下时锁存 wt_pf_base,先发下一个 head 的前几条命令。
loader 的 busy 不算预取的命令 —— 对上面的精化定理没有影响:hl_refines 对任意的 dma_wt_busy 成立。
这里补的是:在跑第 k 个 head 时(规格 armed k),
  hl_prefetch_ok    预取允许 ⇔ 还有第 k + 1 个 head(最后一个 head 不预取,op 结束时 FIFO 里没有剩拍);
  hl_prefetch_base  预取用的基址 = 第 k + 1 个 head 启动时的基址(base0 + (k+1)·stride,见 hgRel 的 waitGo / armed (k+1))。
loader 里命令的拆分(预取发前 P 条、go 之后从第 P 条接着发)不重不漏:pf_split_cover。 -/

/-- wt_pf_ok 的 head 部分:sCONV_cnt 不是最后一个。 -/
def hlPfOk (wh : Nat) (s : HL) : Bool := !hlIsMax wh s

/-- wt_pf_base。 -/
def hlPfBase (stride : Nat) (s : HL) : Nat := s.base + stride

theorem hl_prefetch_ok (wh base0 stride k : Nat) (s : HL) (hr : hgRel wh base0 stride (.armed k) s) :
    hlPfOk wh s = true ↔ k + 1 < wh := by
  obtain ⟨_, _, _, h4, _, h6⟩ := hr
  simp only [hlPfOk, hlIsMax, h4, Bool.not_eq_true', beq_eq_false_iff_ne, ne_eq]
  omega

theorem hl_prefetch_base (wh base0 stride k : Nat) (s : HL) (hr : hgRel wh base0 stride (.armed k) s) :
    hlPfBase stride s = base0 + (k + 1) * stride := by
  obtain ⟨_, _, _, _, h5, _⟩ := hr
  simp only [hlPfBase, h5, Nat.succ_mul, Nat.add_assoc]

/-- ★预取发前 min(P, n) 条(编号 0 …),go 之后从那里接着发剩下的:合起来正好是 0 … n−1 各一次。 -/
theorem pf_split_cover (P n : Nat) :
    List.range' 0 (min P n) ++ List.range' (min P n) (n - min P n) = List.range n := by
  have h := (@List.range'_append 0 (min P n) (n - min P n) 1).symm
  simp only [Nat.one_mul, Nat.zero_add] at h
  rw [List.range_eq_range', ← h]
  congr 1
  omega

/-- 具体的一趟(可以直接算):Weight_Head = 3,第 1 个 head 写完时权重 DMA 还忙两拍,最后一个 head 写完时忙一拍。
    输出里正好三次启动、一次完成。 -/
example :
    let b : Bool → Bool → Bool → HLIn := fun st cp bz => ⟨st, cp, bz⟩
    hlRun 3 100 7 ⟨0, false, false, false, 0⟩
      [b true false false, b false false false, b false true true, b false false true, b false false false,
       b false true false, b false false false, b false true true, b false false false] =
      [(true, false), (false, false), (false, false), (false, false), (true, false),
       (true, false), (false, false), (false, false), (false, true)] := by decide

end Aivado
