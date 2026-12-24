/-
Arb2Rr.lean —— 平台 512 位读口的两家仲裁器 axi_rd_arb2_rr.v(src/operator/common/axi):按突发轮流(2026-12-09,gemm-rd512)。

模型取在「突发被收下」这一级:RTL 的 ARVALID 一拉起就锁住这次的主直到握手(AXI 要求),所以「这次给谁」只在
没有锁的那一拍按 (两家的 ARVALID, 上一次给了谁) 决定一次,之后不变 —— 收下时的主就是 rrPick 的结果。
  rrPick v0 v1 last   两家都要 → 给上一次没拿到的那家;只有一家要 → 给它(都不要时随便,不会收下)。
证明的是:
  rr_wait_one     一家在某次收下时要、但没给它,下一次收下时只要它还在要,就给它 —— 等待上界一个突发(没有饿死);
  rr_alt          两家一直都要时,收下的主逐次交替;
  rr_only         只有一家要时给它(不会白等);
  route_filter    R 按次序 FIFO 的队头选路:下游按收下的次序回数,每家收到的突发序列 = 收下序列里属于它的那些、次序不变。
对拍:formal/cosim/run_arb2_rr.sh(tb_arb2_rr.v 的 W 检查就是 rr_wait_one,D 检查就是 route_filter),变异 4 个全部抓到。
-/
namespace Aivado
namespace Arb2Rr

/-- 这次给谁:false = 主口 0(MX),true = 主口 1(GEMM)。 -/
def rrPick (v0 v1 last : Bool) : Bool := if v0 && v1 then !last else v1

/-- 某一家这一拍要不要。 -/
def wants (k v0 v1 : Bool) : Bool := if k then v1 else v0

/-- ★等待上界一个突发:k 在这次要、没拿到;下一次(last 已经是这次的主)k 还要,就给 k。 -/
theorem rr_wait_one (k v0 v1 last v0' v1' : Bool)
    (hk : wants k v0 v1 = true) (hn : rrPick v0 v1 last ≠ k) (hk' : wants k v0' v1' = true) :
    rrPick v0' v1' (rrPick v0 v1 last) = k := by
  cases k <;> cases v0 <;> cases v1 <;> cases last <;> cases v0' <;> cases v1' <;>
    simp_all [rrPick, wants]

/-- ★两家一直都要:逐次交替。 -/
theorem rr_alt (last : Bool) : rrPick true true (rrPick true true last) = last := by
  cases last <;> rfl

/-- ★只有一家要时给它。 -/
theorem rr_only (k last : Bool) : rrPick (!k) k last = k ∧ wants k (!k) k = true := by
  cases k <;> cases last <;> simp [rrPick, wants]

/-- 收下的突发:主号 + 内容。下游按收下的次序回数;R 按次序 FIFO 的队头选路 = 依次把每个突发交给它的主。 -/
def route {α : Type} : List (Bool × α) → Bool → List α
  | [], _ => []
  | (g, x) :: rest, k => if g = k then x :: route rest k else route rest k

/-- ★每家收到的突发序列 = 收下序列里属于它的那些、次序不变(没有串到别家、没有丢、没有换序)。 -/
theorem route_filter {α : Type} (l : List (Bool × α)) (k : Bool) :
    route l k = (l.filter (fun p => p.1 == k)).map Prod.snd := by
  induction l with
  | nil => rfl
  | cons p rest ih =>
    obtain ⟨g, x⟩ := p
    by_cases h : g = k
    · subst h; simp [route, ih]
    · have : (g == k) = false := by simpa using h
      simp [route, h, ih, this]

end Arb2Rr
end Aivado
