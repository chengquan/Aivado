/-
Int4Flow.lean —— INT4 权重解压器(src/operator/ops/gemm/dma/gemm_int4_dequant.v)的握手:双缓冲(正在吐的 hold + 预收的 skid)、
  暂存的下一组 scale(新组的第一个权重拍装进 hold 时才生效)。数值部分(一个 INT4 × scale)在 Int4.lean;这里只管「哪一拍、用哪个 scale、
  按什么次序吐出来」(第四十八轮)。int4_en = 1(直通时 in_rdy = out_rdy、out = in,没有状态)。

「硬件模型」step:照 RTL 的 always 块和 assign 逐字写一拍。输入:上游 vld / 是不是 scale 拍 / 包,下游 rdy。拍和 scale 用自然数当名字
  (内容不重要,要证的是哪个拍配哪个 scale、次序)。一个权重拍展开成两对(第 0、1 个输入通道一对 = 半拍 0,第 2、3 个一对 = 半拍 2),
  一次输出握手带走一对。

规格(抽象状态):还欠着没吐的对的队列 q(每项 = (拍, 半拍, scale)),和「下一个权重拍会用的 scale」cur。
  · 收下一个 scale 拍:cur := 它;
  · 收下一个权重拍 w:q 后面接 (w, 0, cur)、(w, 2, cur);
  · 一次输出握手:吐的正是 q 的头一项,q 去掉头。
证明的是(inv_step / refine_step):在不变式 Inv 下,硬件走一拍正好是规格走一拍(abs 映射);输出握手那拍 out 就是 q 的头
  (out_is_head)。于是任意的上游 / 下游节奏下,输出的对的序列 = 按输入次序、每个权重拍两对、各用它之前最后一个 scale 拍
  —— 不丢、不重、不乱序、scale 不串组(scale 先到、上一组还在吐时也不影响上一组)。
  另外:下游一直 rdy 时 skid 两拍内腾空、上游的权重拍最多等两拍(progress_*)。
-/
namespace Int4Flow

structure S where
  sreg  : Nat     -- scale_reg:正在吐的这一组的 scale
  snext : Nat     -- scale_next:暂存的下一组 scale
  snv   : Bool    -- scale_next_vld
  ngp   : Bool    -- ngrp_pend:下一个权重拍是新组首拍
  hold  : Nat     -- wt_hold
  emit  : Nat     -- 0 / 2
  emg   : Bool    -- emitting
  nxt   : Nat     -- wt_next(skid)
  nv    : Bool    -- wt_next_vld
  nng   : Bool    -- wt_next_ngrp
deriving DecidableEq, Repr

def init : S := ⟨0, 0, false, false, 0, 0, false, 0, false, false⟩

/-- 一拍的输入:上游 vld、是不是 scale 拍、包;下游 rdy。 -/
structure In where
  vld : Bool
  isS : Bool
  pkt : Nat
  rdy : Bool

-- RTL 的组合信号
def holdFree (s : S) (i : In) : Bool := !s.emg || (s.emg && i.rdy && s.emit == 2)
def takeScale (s : S) (i : In) : Bool := i.vld && i.isS && !s.snv
def wtOffer (s : S) (i : In) : Bool := i.vld && !i.isS && !s.nv
def takeSkid (s : S) (i : In) : Bool := holdFree s i && s.nv
def takeDirect (s : S) (i : In) : Bool := holdFree s i && !s.nv && wtOffer s i
def toSkid (s : S) (i : In) : Bool := !holdFree s i && wtOffer s i
def outHs (s : S) (i : In) : Bool := s.emg && i.rdy

/-- 一拍(照 always 块的次序:后写的覆盖先写的)。 -/
def step (s : S) (i : In) : S :=
  -- 1. take_scale
  let s1 := if takeScale s i then { s with snext := i.pkt, snv := true, ngp := true } else s
  -- 2. take_to_skid(ngp 在 ~take_scale 时清;权重拍和 scale 拍不会同拍,所以就是清)
  let s2 := if toSkid s i then { s1 with nxt := i.pkt, nv := true, nng := s.ngp,
                                         ngp := if takeScale s i then s1.ngp else false } else s1
  -- 3. hold 的三选一
  if takeSkid s i then
    let s3 := { s2 with hold := s.nxt, nv := false, emit := 0, emg := true }
    if s.nng then { s3 with sreg := s.snext, snv := false } else s3
  else if takeDirect s i then
    let s3 := { s2 with hold := i.pkt, emit := 0, emg := true }
    if s.ngp && !takeScale s i then { s3 with sreg := s.snext, snv := false, ngp := false } else s3
  else if s.emg && i.rdy then
    { s2 with emg := if s.emit == 2 then false else s2.emg, emit := (s.emit + 2) % 4 }
  else s2

/-- 不变式。 -/
def Inv (s : S) : Prop :=
  (s.emit = 0 ∨ s.emit = 2) ∧
  (s.nv = true → s.emg = true) ∧
  (s.ngp = true → s.snv = true) ∧
  (s.nv = true → s.nng = true → s.snv = true ∧ s.ngp = false) ∧
  (s.snv = true → s.ngp = true ∨ (s.nv = true ∧ s.nng = true)) ∧
  (s.emg = false → s.emit = 0)

theorem inv_init : Inv init := by simp [Inv, init]

/-- 一个权重拍展开成的两对。 -/
def pairs (w sc : Nat) : List (Nat × Nat × Nat) := [(w, 0, sc), (w, 2, sc)]

/-- 抽象:还欠着的对。 -/
def absQ (s : S) : List (Nat × Nat × Nat) :=
  (if s.emg then (if s.emit = 0 then pairs s.hold s.sreg else [(s.hold, 2, s.sreg)]) else []) ++
  (if s.nv then pairs s.nxt (if s.nng then s.snext else s.sreg) else [])

/-- 抽象:下一个权重拍会用的 scale。 -/
def absCur (s : S) : Nat := if s.ngp || (s.nv && s.nng) then s.snext else s.sreg

/-- 这一拍收下了一个权重拍(in_rdy 对权重拍成立且 vld)。 -/
def acceptW (s : S) (i : In) : Bool := wtOffer s i
/-- 这一拍收下了一个 scale 拍。 -/
def acceptS (s : S) (i : In) : Bool := takeScale s i

theorem inv_step (s : S) (i : In) (h : Inv s) : Inv (step s i) := by
  obtain ⟨he, h1, h2, h3, h4, h5⟩ := h
  cases i with | mk vld isS pkt rdy =>
  cases s with | mk sreg snext snv ngp hold emit emg nxt nv nng =>
  simp only at he h1 h2 h3 h4 h5
  revert h1 h2 h3 h4 h5
  rcases he with he | he <;> subst he <;>
  cases vld <;> cases isS <;> cases rdy <;> cases snv <;> cases ngp <;> cases emg <;> cases nv <;> cases nng <;>
  simp [Inv, step, takeScale, toSkid, takeSkid, takeDirect, holdFree, wtOffer]

theorem refine_step (s : S) (i : In) (h : Inv s) :
    absQ (step s i) =
      (if outHs s i then (absQ s).tail else absQ s) ++ (if acceptW s i then pairs i.pkt (absCur s) else []) ∧
    absCur (step s i) = (if acceptS s i then i.pkt else absCur s) := by
  obtain ⟨he, h1, h2, h3, h4, h5⟩ := h
  cases i with | mk vld isS pkt rdy =>
  cases s with | mk sreg snext snv ngp hold emit emg nxt nv nng =>
  simp only at he h1 h2 h3 h4 h5
  revert h1 h2 h3 h4 h5
  rcases he with he | he <;> subst he <;>
  cases vld <;> cases isS <;> cases rdy <;> cases snv <;> cases ngp <;> cases emg <;> cases nv <;> cases nng <;>
  simp [absQ, absCur, pairs, step, outHs, acceptW, acceptS, takeScale, toSkid, takeSkid, takeDirect, holdFree, wtOffer]

/-- 输出握手那拍吐的(out_pkt 的拍 / 半拍 / scale)就是 q 的头。 -/
theorem out_is_head (s : S) (i : In) (h : Inv s) (ho : outHs s i = true) :
    (absQ s).head? = some (s.hold, s.emit, s.sreg) := by
  obtain ⟨he, h1, h2, h3, h4, h5⟩ := h
  cases s with | mk sreg snext snv ngp hold emit emg nxt nv nng =>
  simp only [outHs, Bool.and_eq_true] at ho
  simp only at he ho
  obtain ⟨hg, _⟩ := ho
  subst hg
  rcases he with he | he <;> subst he <;> simp [absQ, pairs]

/-- 吐着的时候队列不空;队列空当且仅当既不在吐、skid 也空。 -/
theorem absQ_nil_iff (s : S) (h : Inv s) : absQ s = [] ↔ (s.emg = false ∧ s.nv = false) := by
  obtain ⟨he, h1, _, _, _, _⟩ := h
  cases s with | mk sreg snext snv ngp hold emit emg nxt nv nng =>
  simp only at he h1
  cases emg <;> cases nv <;> rcases he with he | he <;> subst he <;> simp_all [absQ, pairs]

/-! ## 下游一直 rdy 时的进度 -/

/-- 下游 rdy、上游这拍没有东西:吐着的那一拍两拍内吐完,skid 一拍内装进 hold。 -/
def idle (rdy : Bool) : In := ⟨false, false, 0, rdy⟩

theorem progress_skid (s : S) (h : Inv s) (hv : s.nv = true) :
    (step (step s (idle true)) (idle true)).nv = false := by
  obtain ⟨he, h1, h2, h3, h4, h5⟩ := h
  cases s with | mk sreg snext snv ngp hold emit emg nxt nv nng =>
  simp only at he h1 hv
  subst hv
  have := h1 rfl
  subst this
  rcases he with he | he <;> subst he <;> cases snv <;> cases ngp <;> cases nng <;>
  simp [step, idle, takeScale, toSkid, takeSkid, takeDirect, holdFree, wtOffer]

/-- 下游 rdy、skid 空:这一拍上游的权重拍一定被收下(in_rdy = 1)。 -/
theorem progress_accept (s : S) (i : In) (hv : s.nv = false) (hw : i.vld = true) (hns : i.isS = false) :
    acceptW s i = true := by
  cases s; cases i; simp_all [acceptW, wtOffer]

/-! ## 例子:scale 先到、上一组还在吐 -/

/-- 组 A(scale 10)的权重拍 1 正在吐时,组 B 的 scale 20 和权重拍 2 先后到:拍 1 的两对都用 10,拍 2 的两对用 20。 -/
example :
    let s0 := step init ⟨true, true, 10, false⟩            -- scale 10
    let s1 := step s0 ⟨true, false, 1, false⟩               -- 拍 1 直接装进 hold
    let s2 := step s1 ⟨true, true, 20, false⟩               -- scale 20 暂存
    let s3 := step s2 ⟨true, false, 2, false⟩               -- 拍 2 进 skid(还在吐拍 1)
    absQ s3 = [(1, 0, 10), (1, 2, 10), (2, 0, 20), (2, 2, 20)] := by
  decide

end Int4Flow
