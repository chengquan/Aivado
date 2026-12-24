/-
Rtl/Split4kSpec.lean —— 4 KB 读拆分器(src/soc/axi_rd_4kb_split.v)的逐拍参考机,和从网表一路推到 Split4k.lean 的那几条通用定理。

这一份是手写的、和位宽无关的(B = 每拍字节数是参数):
  · SIn / SOut:端口上的数值(1 位的线是 Bool,多位的线是 Nat);
  · S1 / s1Step / s1Out:单笔在途分支的参考机 —— 切块完全用 Split4k.lean 的 spChunk;
  · refine_trace / refine_eq_trace:任何「网表的一拍 ⇒ 参考机的一拍」的单步定理,配上复位,推出整条输入序列上
    网表的端口输出 = 参考机的端口输出(前者带模拟关系,后者是寄存器按数值相等);
  · s1_window_obs:参考机上,每一笔上游突发在下游发出的 AR(地址, 拍数)序列 = spSplit(Split4k.lean 的切块函数);
  · RV / rvStep / rvOut(第 4 节):多笔在途分支按数值写的逐拍机,m_window_obs 是它的窗口定理。
每个参数组合的网表(Rtl/Gen/*.lean,由 yosys 抽出)和这里的单步对应在 Rtl/Proof/*.lean,Rtl/Split4kEquiv.lean 把它们收在一起。
-/
import AivadoFormal.Split4k

namespace Aivado.Rtl.Split4k
open Aivado

/-- 拆分器一拍的输入,按数值看(网表的 In 经 cv 变成它)。 -/
structure SIn where
  rst : Bool
  arvalid : Bool
  arid : Nat
  araddr : Nat
  arlen : Nat
  arburst : Nat
  marready : Bool
  rvalid : Bool
  rlast : Bool
  rready : Bool
  rresp : Nat
  rdata : Nat
  deriving DecidableEq

/-- 拆分器一拍的端口输出,按数值看(网表的 Out 经 obs 变成它)。 -/
structure SOut where
  sArready : Bool
  mArvalid : Bool
  mAraddr : Nat
  mArlen : Nat
  mArid : Nat
  mArburst : Nat
  sRvalid : Bool
  sRlast : Bool
  sRid : Nat
  sRresp : Nat
  sRdata : Nat
  mRready : Bool
  deriving DecidableEq

/-- 这一块的拍数:INCR(burst = 1)按 Split4k.lean 的 spChunk 切到页边界,别的突发类型不拆。 -/
def chunkOf (B burst addr left : Nat) : Nat := if burst = 1 then spChunk B addr left else left

/-- 一块不比剩下的拍数多。 -/
theorem chunkOf_le (B burst addr left : Nat) : chunkOf B burst addr left ≤ left := by
  unfold chunkOf spChunk; split <;> (try split) <;> omega

/-! ## 1. 单笔在途分支的参考机 -/

/-- 状态:ph = 0 空闲(收上游 AR)/ 1 发下游 AR / 2 收这一块的数据;id、burst、addr(这一块的起址)、left(还剩几拍)。 -/
structure S1 where
  ph : Nat
  id : Nat
  burst : Nat
  addr : Nat
  left : Nat
  deriving DecidableEq

def s1Init : S1 := ⟨0, 0, 1, 0, 0⟩

/-- 一拍(复位撤掉以后)。 -/
def s1Step (B : Nat) (σ : S1) (x : SIn) : S1 :=
  if σ.ph = 0 then
    (if x.arvalid then ⟨1, x.arid, x.arburst, x.araddr, x.arlen + 1⟩ else σ)
  else if σ.ph = 1 then
    (if x.marready then { σ with ph := 2 } else σ)
  else if x.rvalid ∧ x.rready ∧ x.rlast then
    (if chunkOf B σ.burst σ.addr σ.left = σ.left then { σ with ph := 0 }
     else { σ with ph := 1, left := σ.left - chunkOf B σ.burst σ.addr σ.left,
                   addr := (σ.addr + chunkOf B σ.burst σ.addr σ.left * B) % 2 ^ 32 })
  else σ

/-- 端口输出。m_arlen = 块的拍数 − 1(8 位);R 通道直通,上游的 RLAST 只在最后一块的末拍给。 -/
def s1Out (B : Nat) (σ : S1) (x : SIn) : SOut :=
  { sArready := decide (σ.ph = 0)
    mArvalid := decide (σ.ph = 1)
    mAraddr := σ.addr
    mArlen := (chunkOf B σ.burst σ.addr σ.left + 255) % 256
    mArid := σ.id
    mArburst := σ.burst
    sRvalid := decide (σ.ph = 2) && x.rvalid
    sRlast := x.rlast && decide (chunkOf B σ.burst σ.addr σ.left = σ.left)
    sRid := σ.id
    sRresp := x.rresp
    sRdata := x.rdata
    mRready := decide (σ.ph = 2) && x.rready }

/-- 参考机上一直成立的量:ph ∈ {0,1,2}、起址按拍对齐、剩下的拍数 ≤ 256(在发 / 收的时候 ≥ 1)。 -/
def Inv1 (B : Nat) (σ : S1) : Prop :=
  σ.ph ≤ 2 ∧ σ.addr % B = 0 ∧ σ.addr < 2 ^ 32 ∧ σ.left ≤ 256 ∧ (σ.ph ≠ 0 → 0 < σ.left) ∧ σ.burst < 4 ∧ σ.id < 16

/-- 环境的前提(文件头里写着的那一条):上游 AR 被收下的那一拍,地址按本级的拍对齐。 -/
def Env1 (B : Nat) (σ : S1) (x : SIn) : Prop :=
  σ.ph = 0 → x.arvalid = true → x.araddr % B = 0

/-! ## 2. 单步对应 ⇒ 整条序列对应(和网表无关的一般定理) -/

/-- 网表的一串状态:第 0 拍任意(上电时寄存器的值不知道),之后每拍走一步。 -/
def runN {St In : Type} (step : St → In → St) (s0 : St) (ins : Nat → In) : Nat → St
  | 0 => s0
  | t + 1 => step (runN step s0 ins t) (ins t)

/-- 参考机的一串状态:第 1 拍(复位那一拍之后)是 σ0。 -/
def specRun {SS SI : Type} (sStep : SS → SI → SS) (σ0 : SS) (xs : Nat → SI) : Nat → SS
  | 0 => σ0
  | 1 => σ0
  | t + 2 => sStep (specRun sStep σ0 xs (t + 1)) (xs (t + 1))

/-- ★一般定理:复位那一拍把网表带进和 σ0 对应的状态;每一拍(复位撤掉、环境守前提)对应保持、端口输出相同 ——
    那么第 0 拍复位、之后一直不复位的任何输入序列上,第 1 拍起每一拍网表的端口输出都等于参考机的端口输出。
    环境的前提在这里是按「网表自己的输出」说的(例:网表给出 AR 就绪、上游给出 AR 有效时地址对齐),不提参考机。 -/
theorem refine_trace {St In Out SS SI SO : Type}
    (step : St → In → St) (out : St → In → Out) (obs : Out → SO) (cv : In → SI)
    (sStep : SS → SI → SS) (sOut : SS → SI → SO) (R : SS → St → Prop) (σ0 : SS)
    (rst : SI → Bool) (env : SO → SI → Prop) (envS : SS → SI → Prop)
    (hreset : ∀ s i, rst (cv i) = true → R σ0 (step s i))
    (hout : ∀ σ s i, R σ s → rst (cv i) = false → obs (out s i) = sOut σ (cv i))
    (henv : ∀ σ x, env (sOut σ x) x → envS σ x)
    (hstep : ∀ σ s i, R σ s → rst (cv i) = false → envS σ (cv i) → R (sStep σ (cv i)) (step s i))
    (s0 : St) (ins : Nat → In)
    (h0 : rst (cv (ins 0)) = true) (hr : ∀ t, 1 ≤ t → rst (cv (ins t)) = false)
    (he : ∀ t, 1 ≤ t → env (obs (out (runN step s0 ins t) (ins t))) (cv (ins t))) :
    ∀ t, 1 ≤ t → R (specRun sStep σ0 (fun u => cv (ins u)) t) (runN step s0 ins t) ∧
      obs (out (runN step s0 ins t) (ins t)) = sOut (specRun sStep σ0 (fun u => cv (ins u)) t) (cv (ins t)) := by
  intro t ht
  induction t with
  | zero => omega
  | succ n ih =>
    have hR : R (specRun sStep σ0 (fun u => cv (ins u)) (n + 1)) (runN step s0 ins (n + 1)) := by
      cases n with
      | zero => exact hreset _ _ h0
      | succ m =>
        have ⟨hRm, hom⟩ := ih (by omega)
        have hrm := hr (m + 1) (by omega)
        have hem := he (m + 1) (by omega)
        rw [hom] at hem
        exact hstep _ _ _ hRm hrm (henv _ _ hem)
    exact ⟨hR, hout _ _ _ hR (hr _ ht)⟩

/-- ★一般定理(相等版):网表每一拍(复位撤掉)的下一拍寄存器按数值看 = 参考机走一步、端口输出 = 参考机输出 ——
    那么第 0 拍复位、之后一直不复位时,第 1 拍起每一拍都相等,参考机从「复位那一拍之后的网表」起跑。
    (多笔在途分支用:FIFO 的四格不复位,参考机的起点就取复位后网表的实际值,不对它做假设。) -/
theorem refine_eq_trace {St In Out SS SI SO : Type}
    (step : St → In → St) (out : St → In → Out) (obs : Out → SO) (cv : In → SI) (view : St → SS)
    (sStep : SS → SI → SS) (sOut : SS → SI → SO) (rst : In → Prop)
    (hstep : ∀ s i, ¬ rst i → view (step s i) = sStep (view s) (cv i))
    (hout : ∀ s i, ¬ rst i → obs (out s i) = sOut (view s) (cv i))
    (s0 : St) (ins : Nat → In) (hr : ∀ t, 1 ≤ t → ¬ rst (ins t)) :
    ∀ t, 1 ≤ t → view (runN step s0 ins t) = specRun sStep (view (runN step s0 ins 1)) (fun u => cv (ins u)) t ∧
      obs (out (runN step s0 ins t) (ins t)) =
        sOut (specRun sStep (view (runN step s0 ins 1)) (fun u => cv (ins u)) t) (cv (ins t)) := by
  intro t ht
  have hv : view (runN step s0 ins t) = specRun sStep (view (runN step s0 ins 1)) (fun u => cv (ins u)) t := by
    induction t with
    | zero => omega
    | succ n ih =>
      cases n with
      | zero => rfl
      | succ m =>
        show view (step (runN step s0 ins (m + 1)) (ins (m + 1))) = sStep _ _
        rw [hstep _ _ (hr (m + 1) (by omega)), ih (by omega)]
  exact ⟨hv, by rw [hout _ _ (hr t ht), hv]⟩

/-! ## 3. 参考机上:每一笔上游突发在下游发出的 AR 序列 = Split4k.lean 的 spSplit -/

/-- 非 INCR 不拆(整笔一块);INCR 按 spSplit 切(fuel 256 够用:一笔最多 256 拍、每块至少一拍)。 -/
def spSplitB (B burst addr left : Nat) : List (Nat × Nat) :=
  if burst = 1 then spSplit B 256 addr left else [(addr, left)]

/-- fuel 只要不少于拍数,切出来的块就一样。 -/
theorem spSplit_fuel (B q : Nat) (hB : 0 < B) (hq : 4096 = B * q) :
    ∀ (f f' addr left : Nat), addr % B = 0 → left ≤ f → left ≤ f' → spSplit B f addr left = spSplit B f' addr left := by
  intro f
  induction f with
  | zero =>
    intro f' addr left _ h1 _
    have : left = 0 := by omega
    subst this; cases f' <;> simp [spSplit]
  | succ f ih =>
    intro f' addr left ha h1 h2
    cases f' with
    | zero => have : left = 0 := by omega
              subst this; simp [spSplit]
    | succ f' =>
      by_cases hl : left = 0
      · subst hl; simp [spSplit]
      · obtain ⟨c1, c2, _, c4⟩ := sp_chunk_ok B q addr left hB hq ha (by omega)
        by_cases hc : spChunk B addr left = left
        · simp [spSplit, hl, hc]
        · simp only [spSplit, hl, hc, ↓reduceIte]
          rw [ih f' _ _ c4 (by omega) (by omega)]

/-- 还没发出去的块(参考机的「计划」):ph = 1 时从这一块起全部;ph = 2 时这一块之后的;空闲时没有。 -/
def plan1 (B : Nat) (σ : S1) : List (Nat × Nat) :=
  if σ.ph = 1 then spSplitB B σ.burst σ.addr σ.left
  else if σ.ph = 2 ∧ chunkOf B σ.burst σ.addr σ.left ≠ σ.left then
    spSplitB B σ.burst (σ.addr + chunkOf B σ.burst σ.addr σ.left * B) (σ.left - chunkOf B σ.burst σ.addr σ.left)
  else []

/-- 一拍里下游 AR 握手发出的那一块(起址, 拍数 = m_arlen + 1),按端口看;没有握手就是空表。 -/
def arOf (o : SOut) (x : SIn) : List (Nat × Nat) :=
  if o.mArvalid = true ∧ x.marready = true then [(o.mAraddr, o.mArlen + 1)] else []

/-- 从第 u 拍起 n 拍里下游 AR 握手发出的块,按时间先后。 -/
def issued (os : Nat → SOut) (xs : Nat → SIn) (u : Nat) : Nat → List (Nat × Nat)
  | 0 => []
  | n + 1 => issued os xs u n ++ arOf (os (u + n)) (xs (u + n))

/-- spSplit 往下走一层(fuel 是字面量时不让 simp 一路展开到底)。 -/
theorem spSplit_succ (B fuel addr left : Nat) : spSplit B (fuel + 1) addr left =
    if left = 0 then [] else if spChunk B addr left = left then [(addr, left)]
    else (addr, spChunk B addr left) :: spSplit B fuel (addr + spChunk B addr left * B) (left - spChunk B addr left) := by
  rfl

/-- 拆块的那一拍:计划的头一块就是这一拍发出去的块,剩下的就是下一拍的计划。 -/
theorem plan1_issue (B q : Nat) (hB : 0 < B) (hq : 4096 = B * q) (σ : S1) (x : SIn)
    (h1 : σ.ph = 1) (ha : σ.addr % B = 0) (hl : 0 < σ.left) (hl2 : σ.left ≤ 256) (hm : x.marready = true) :
    plan1 B σ = arOf (s1Out B σ x) x ++ plan1 B (s1Step B σ x) := by
  have hcl := chunkOf_le B σ.burst σ.addr σ.left
  have hc0 : 0 < chunkOf B σ.burst σ.addr σ.left := by
    unfold chunkOf; split
    · exact (sp_chunk_ok B q σ.addr σ.left hB hq ha hl).1
    · exact hl
  have hlen : (chunkOf B σ.burst σ.addr σ.left + 255) % 256 + 1 = chunkOf B σ.burst σ.addr σ.left := by omega
  have e1 : arOf (s1Out B σ x) x = [(σ.addr, chunkOf B σ.burst σ.addr σ.left)] := by
    simp [arOf, s1Out, h1, hm, hlen]
  have e2 : s1Step B σ x = { σ with ph := 2 } := by simp [s1Step, h1, hm]
  rw [e1, e2]
  simp only [plan1, h1, ↓reduceIte, List.singleton_append, show (2 : Nat) ≠ 1 from by decide, true_and]
  unfold spSplitB
  by_cases hb : σ.burst = 1
  · have hce : chunkOf B σ.burst σ.addr σ.left = spChunk B σ.addr σ.left := by simp [chunkOf, hb]
    rw [hce] at hc0 hcl ⊢
    simp only [hb, ↓reduceIte]
    obtain ⟨_, _, _, c4⟩ := sp_chunk_ok B q σ.addr σ.left hB hq ha hl
    rw [show (256 : Nat) = 255 + 1 from rfl, spSplit_succ]
    by_cases hc : spChunk B σ.addr σ.left = σ.left
    · simp only [Nat.pos_iff_ne_zero.mp hl, hc, ↓reduceIte, ne_eq, not_true_eq_false]
    · simp only [Nat.pos_iff_ne_zero.mp hl, hc, ↓reduceIte, ne_eq, not_false_eq_true]
      rw [spSplit_fuel B q hB hq 255 (255 + 1) _ _ c4 (by omega) (by omega)]
  · have hce : chunkOf B σ.burst σ.addr σ.left = σ.left := by simp [chunkOf, hb]
    simp [hb, hce]

/-- 参考机的不变式在一拍之后还成立(B 整除 4096 时)。 -/
theorem inv1_step (B q : Nat) (_hB : 0 < B) (hq : 4096 = B * q) (σ : S1) (x : SIn) (hi : Inv1 B σ) (he : Env1 B σ x)
    (hx : x.arid < 16 ∧ x.araddr < 2 ^ 32 ∧ x.arlen < 256 ∧ x.arburst < 4) : Inv1 B (s1Step B σ x) := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := hi
  obtain ⟨x1, x2, x3, x4⟩ := hx
  have hcl := chunkOf_le B σ.burst σ.addr σ.left
  have hdvd : (2 ^ 32 : Nat) = B * (q * 2 ^ 20) := by rw [← Nat.mul_assoc, ← hq]
  by_cases p0 : σ.ph = 0
  · by_cases hv : x.arvalid = true
    · have e : s1Step B σ x = ⟨1, x.arid, x.arburst, x.araddr, x.arlen + 1⟩ := by simp [s1Step, p0, hv]
      rw [e]; have := he p0 hv
      exact ⟨by simp, this, x2, by simp only; omega, fun _ => by simp only; omega, x4, x1⟩
    · have e : s1Step B σ x = σ := by simp [s1Step, p0, hv]
      rw [e]; exact ⟨h1, h2, h3, h4, h5, h6, h7⟩
  · have h5' := h5 p0
    by_cases p1 : σ.ph = 1
    · by_cases hm : x.marready = true
      · have e : s1Step B σ x = { σ with ph := 2 } := by simp [s1Step, p1, hm]
        rw [e]; exact ⟨by simp, h2, h3, h4, fun _ => h5', h6, h7⟩
      · have e : s1Step B σ x = σ := by simp [s1Step, p1, hm]
        rw [e]; exact ⟨h1, h2, h3, h4, h5, h6, h7⟩
    · have p2 : σ.ph = 2 := by omega
      by_cases hr : x.rvalid = true ∧ x.rready = true ∧ x.rlast = true
      · by_cases hc : chunkOf B σ.burst σ.addr σ.left = σ.left
        · have e : s1Step B σ x = { σ with ph := 0 } := by simp [s1Step, p2, hr, hc]
          rw [e]; exact ⟨by simp, h2, h3, h4, fun h => absurd rfl h, h6, h7⟩
        · have e : s1Step B σ x = ⟨1, σ.id, σ.burst, (σ.addr + chunkOf B σ.burst σ.addr σ.left * B) % 2 ^ 32,
              σ.left - chunkOf B σ.burst σ.addr σ.left⟩ := by simp [s1Step, p2, hr, hc]
          rw [e]
          have hm : (σ.addr + chunkOf B σ.burst σ.addr σ.left * B) % 2 ^ 32 % B = 0 := by
            rw [Nat.mod_mod_of_dvd _ ⟨q * 2 ^ 20, hdvd⟩, Nat.add_mul_mod_self_right]; exact h2
          exact ⟨by simp, hm, Nat.mod_lt _ (by decide), by simp only; omega, fun _ => by simp only; omega, h6, h7⟩
      · have e : s1Step B σ x = σ := by
          simp only [s1Step, p2, show (2 : Nat) ≠ 0 from by decide, show (2 : Nat) ≠ 1 from by decide, ↓reduceIte]
          simp [hr]
        rw [e]; exact ⟨h1, h2, h3, h4, h5, h6, h7⟩

/-- ★窗口定理(参考机上):第 t0 拍收下一笔上游突发(a + 拍数 × B 不超过 2^32;对齐由不变式带来),之后 n 拍都还没回到空闲 ——
    那么这 n 拍里下游发出的块,接上还没发的计划,正好是 spSplitB B burst a (arlen + 1);并且一直在这一笔里(burst 不变、
    「起址 + 剩下的拍数 × B」不变)。 -/
theorem s1_window (B q : Nat) (hB : 0 < B) (hq : 4096 = B * q) (σ : Nat → S1) (xs : Nat → SIn) (t0 : Nat)
    (hrun : ∀ t, t0 ≤ t → σ (t + 1) = s1Step B (σ t) (xs t))
    (hinv : ∀ t, t0 ≤ t → Inv1 B (σ t))
    (hp0 : (σ t0).ph = 0) (hv : (xs t0).arvalid = true)
    (hwrap : (xs t0).araddr + ((xs t0).arlen + 1) * B ≤ 2 ^ 32) :
    ∀ n, (∀ k, k < n → (σ (t0 + 1 + k)).ph ≠ 0) →
      issued (fun t => s1Out B (σ t) (xs t)) xs (t0 + 1) n ++ plan1 B (σ (t0 + 1 + n)) =
        spSplitB B (xs t0).arburst (xs t0).araddr ((xs t0).arlen + 1) ∧
      ((σ (t0 + 1 + n)).ph ≠ 0 → (σ (t0 + 1 + n)).burst = (xs t0).arburst ∧
        (σ (t0 + 1 + n)).addr + (σ (t0 + 1 + n)).left * B = (xs t0).araddr + ((xs t0).arlen + 1) * B) := by
  intro n
  induction n with
  | zero =>
    intro _
    have e := hrun t0 (Nat.le_refl _)
    simp only [s1Step, hp0, ↓reduceIte, hv] at e
    refine ⟨?_, fun _ => ⟨?_, ?_⟩⟩ <;> simp [issued, e, plan1]
  | succ n ih =>
    intro hk
    obtain ⟨ihp, ihi⟩ := ih (fun k hk' => hk k (by omega))
    have hne := hk n (by omega)
    obtain ⟨hb, hsum⟩ := ihi hne
    have hi := hinv (t0 + 1 + n) (by omega)
    obtain ⟨i1, i2, i3, i4, i5, i6, i7⟩ := hi
    have e := hrun (t0 + 1 + n) (by omega)
    rw [show t0 + 1 + (n + 1) = t0 + 1 + n + 1 by omega, e]
    simp only [issued, List.append_assoc]
    generalize σ (t0 + 1 + n) = σn at *
    generalize xs (t0 + 1 + n) = xn at *
    have hcl := chunkOf_le B σn.burst σn.addr σn.left
    by_cases p1 : σn.ph = 1
    · by_cases hm : xn.marready = true
      · rw [← plan1_issue B q hB hq σn xn p1 i2 (i5 hne) i4 hm]
        refine ⟨ihp, fun _ => ?_⟩
        simp only [s1Step, p1, ↓reduceIte, hm, show (1 : Nat) ≠ 0 from by decide]
        exact ⟨hb, hsum⟩
      · have hs : s1Step B σn xn = σn := by simp [s1Step, p1, hm]
        have ha : arOf (s1Out B σn xn) xn = [] := by simp [arOf, s1Out, hm]
        rw [hs, ha, List.nil_append]
        exact ⟨ihp, fun _ => ⟨hb, hsum⟩⟩
    · have p2 : σn.ph = 2 := by omega
      have ha : arOf (s1Out B σn xn) xn = [] := by simp [arOf, s1Out, p2]
      rw [ha, List.nil_append]
      by_cases hr : xn.rvalid = true ∧ xn.rready = true ∧ xn.rlast = true
      · by_cases hc : chunkOf B σn.burst σn.addr σn.left = σn.left
        · have hs : s1Step B σn xn = { σn with ph := 0 } := by simp [s1Step, p2, hr, hc]
          rw [hs]
          refine ⟨?_, fun h => absurd rfl h⟩
          rw [← ihp]; simp [plan1, p2, hc]
        · have hlt : chunkOf B σn.burst σn.addr σn.left < σn.left := by omega
          have hnw : σn.addr + chunkOf B σn.burst σn.addr σn.left * B < 2 ^ 32 := by
            have : chunkOf B σn.burst σn.addr σn.left * B < σn.left * B := Nat.mul_lt_mul_of_pos_right hlt hB
            omega
          have hs : s1Step B σn xn = ⟨1, σn.id, σn.burst, σn.addr + chunkOf B σn.burst σn.addr σn.left * B,
              σn.left - chunkOf B σn.burst σn.addr σn.left⟩ := by
            simp [s1Step, p2, hr, hc, Nat.mod_eq_of_lt hnw]
          rw [hs]
          refine ⟨?_, fun _ => ⟨hb, ?_⟩⟩
          · rw [← ihp]; simp [plan1, p2, hc]
          · simp only
            rw [Nat.sub_mul]
            have : chunkOf B σn.burst σn.addr σn.left * B ≤ σn.left * B := Nat.mul_le_mul_right B hcl
            omega
      · have hs : s1Step B σn xn = σn := by
          simp only [s1Step, p2, show (2 : Nat) ≠ 0 from by decide, show (2 : Nat) ≠ 1 from by decide,
            ↓reduceIte]; simp [hr]
        rw [hs]
        exact ⟨ihp, fun _ => ⟨hb, hsum⟩⟩

theorem issued_congr (os os' : Nat → SOut) (xs : Nat → SIn) (u : Nat) :
    ∀ n, (∀ k, k < n → os (u + k) = os' (u + k)) → issued os xs u n = issued os' xs u n := by
  intro n
  induction n with
  | zero => intro _; rfl
  | succ n ih =>
    intro h
    simp only [issued]
    rw [ih (fun k hk => h k (by omega)), h n (by omega)]

/-- ★窗口定理(按端口说):只要某个电路第 1 拍起每一拍的端口输出 os t 都等于参考机的(参考机从复位态起、吃同样的输入),
    参考机的不变式一直成立 —— 那么第 t0 拍它收下一笔上游 AR(AR 就绪且有效,地址 + 拍数 × B 不超过 2^32),
    之后 n 拍 AR 就绪一直是 0、第 t0+1+n 拍回到 1:这 n 拍里下游 AR 握手发出的(起址, 拍数)序列 = spSplitB。 -/
theorem s1_window_obs (B q : Nat) (hB : 0 < B) (hq : 4096 = B * q) (os : Nat → SOut) (xs : Nat → SIn)
    (hobs : ∀ t, 1 ≤ t → os t = s1Out B (specRun (s1Step B) s1Init xs t) (xs t))
    (hinv : ∀ t, 1 ≤ t → Inv1 B (specRun (s1Step B) s1Init xs t))
    (t0 : Nat) (ht0 : 1 ≤ t0) (hacc : (os t0).sArready = true) (hv : (xs t0).arvalid = true)
    (hwrap : (xs t0).araddr + ((xs t0).arlen + 1) * B ≤ 2 ^ 32)
    (n : Nat) (hbusy : ∀ k, k < n → (os (t0 + 1 + k)).sArready = false) (hdone : (os (t0 + 1 + n)).sArready = true) :
    issued os xs (t0 + 1) n = spSplitB B (xs t0).arburst (xs t0).araddr ((xs t0).arlen + 1) := by
  let σ := specRun (s1Step B) s1Init xs
  have hrun : ∀ t, t0 ≤ t → σ (t + 1) = s1Step B (σ t) (xs t) := by
    intro t ht
    obtain ⟨m, rfl⟩ : ∃ m, t = m + 1 := ⟨t - 1, by omega⟩
    rfl
  have hph : ∀ t, 1 ≤ t → (os t).sArready = decide ((σ t).ph = 0) := by
    intro t ht; rw [hobs t ht]; rfl
  have hp0 : (σ t0).ph = 0 := by have := hph t0 ht0; rw [hacc] at this; simpa using this.symm
  have hk : ∀ k, k < n → (σ (t0 + 1 + k)).ph ≠ 0 := by
    intro k hk'
    have := hph (t0 + 1 + k) (by omega); rw [hbusy k hk'] at this; simpa using this.symm
  have hn : (σ (t0 + 1 + n)).ph = 0 := by
    have := hph (t0 + 1 + n) (by omega); rw [hdone] at this; simpa using this.symm
  obtain ⟨hw, _⟩ := s1_window B q hB hq σ xs t0 hrun (fun t ht => hinv t (by omega)) hp0 hv hwrap n hk
  have hpl : plan1 B (σ (t0 + 1 + n)) = [] := by simp [plan1, hn]
  rw [hpl, List.append_nil] at hw
  rw [← hw]
  exact issued_congr _ _ xs (t0 + 1) n (fun k _ => hobs (t0 + 1 + k) (by omega))

/-- 推论(INCR 那一笔):下游发出的每一块都非空、不跨 4 KB 页、首尾相接,拍数加起来正好是上游那一笔(Split4k.lean 的两条定理)。 -/
theorem s1_window_obs_ok (B q : Nat) (hB : 0 < B) (hq : 4096 = B * q) (os : Nat → SOut) (xs : Nat → SIn)
    (hobs : ∀ t, 1 ≤ t → os t = s1Out B (specRun (s1Step B) s1Init xs t) (xs t))
    (hinv : ∀ t, 1 ≤ t → Inv1 B (specRun (s1Step B) s1Init xs t))
    (t0 : Nat) (ht0 : 1 ≤ t0) (hacc : (os t0).sArready = true) (hv : (xs t0).arvalid = true)
    (hal : (xs t0).araddr % B = 0) (hincr : (xs t0).arburst = 1) (hlen : (xs t0).arlen < 256)
    (hwrap : (xs t0).araddr + ((xs t0).arlen + 1) * B ≤ 2 ^ 32)
    (n : Nat) (hbusy : ∀ k, k < n → (os (t0 + 1 + k)).sArready = false) (hdone : (os (t0 + 1 + n)).sArready = true) :
    spOk B (issued os xs (t0 + 1) n) ∧ spBeats (issued os xs (t0 + 1) n) = (xs t0).arlen + 1 := by
  rw [s1_window_obs B q hB hq os xs hobs hinv t0 ht0 hacc hv hwrap n hbusy hdone]
  simp only [spSplitB, hincr, ↓reduceIte]
  exact ⟨sp_split_ok B q hB hq 256 _ _ hal, sp_split_beats B q hB hq 256 _ _ hal (by omega)⟩

/-! ## 4. 多笔在途分支:按数值写的逐拍机(环形缓冲照原样,只把位向量换成自然数)

网表(Rtl/Gen/Split4kM_*.lean)和这台机器是逐拍、逐个寄存器相等的(每个参数组合各证一次,Rtl/Proof/Split4kM_*.lean);
它到「切块计划 + 一个先进先出的标志队列」的抽象(第 5 节)是和位宽无关的,在这里证一次。 -/

/-- 寄存器按数值:hb = have_burst(0 / 1),outst = 在途块数(3 位),W / R = 标志 FIFO 的写 / 读指针连同绕圈位(0..7),
    m0..m3 = FIFO 的四格(每格 5 位 = {本块是不是这一笔的最后一块, id})。 -/
structure RV where
  hb : Nat
  outst : Nat
  id : Nat
  burst : Nat
  addr : Nat
  left : Nat
  W : Nat
  R : Nat
  m0 : Nat
  m1 : Nat
  m2 : Nat
  m3 : Nat
  deriving DecidableEq

/-- 第 j 格(j 取模 4)。 -/
def RV.mem (v : RV) (j : Nat) : Nat :=
  if j % 4 = 0 then v.m0 else if j % 4 = 1 then v.m1 else if j % 4 = 2 then v.m2 else v.m3

/-- FIFO 里有几项。 -/
def RV.cnt (v : RV) : Nat := (v.W + 8 - v.R) % 8

/-- 这一拍下游 AR 有效:有一笔没发完、在途 < 4、FIFO 没满。 -/
def RV.marv (v : RV) : Prop := v.hb = 1 ∧ v.outst < 4 ∧ v.cnt ≠ 4

instance (v : RV) : Decidable v.marv := by unfold RV.marv; infer_instance

/-- 收上游 AR(上游握手)。 -/
def RV.sfire (v : RV) (x : SIn) : Bool := x.arvalid && decide (v.hb ≠ 1)

/-- 下游 AR 握手(同时压一项进 FIFO)。 -/
def RV.wen (v : RV) (x : SIn) : Bool := decide v.marv && x.marready

/-- 一块的末拍被上游收下(弹一项)。 -/
def RV.ren (v : RV) (x : SIn) : Bool := decide (v.cnt ≠ 0) && x.rvalid && x.rready && x.rlast

/-- 一拍(复位撤掉以后)。wen = 下游 AR 握手(同时压一项进 FIFO);ren = 一块的末拍被上游收下(弹一项);sfire = 收上游 AR。 -/
def rvStep (B : Nat) (v : RV) (x : SIn) : RV :=
  let c := chunkOf B v.burst v.addr v.left
  let wen := v.wen x
  let ren := v.ren x
  let sfire := v.sfire x
  let e := (if c = v.left then 16 else 0) + v.id
  { hb := if sfire then 1 else if wen then (if c = v.left then 0 else v.hb) else v.hb
    outst := (v.outst + (if wen then 1 else 0) + 8 - (if ren then 1 else 0)) % 8
    id := if sfire then x.arid else v.id
    burst := if sfire then x.arburst else v.burst
    addr := if sfire then x.araddr else if wen && decide (c ≠ v.left) then (v.addr + c * B) % 2 ^ 32 else v.addr
    left := if sfire then x.arlen + 1 else if wen && decide (c ≠ v.left) then v.left - c else v.left
    W := if wen then (v.W + 1) % 8 else v.W
    R := if ren then (v.R + 1) % 8 else v.R
    m0 := if wen && decide (v.W % 4 = 0) then e else v.m0
    m1 := if wen && decide (v.W % 4 = 1) then e else v.m1
    m2 := if wen && decide (v.W % 4 = 2) then e else v.m2
    m3 := if wen && decide (v.W % 4 = 3) then e else v.m3 }

/-- 端口输出。上游的 RID / RLAST 取 FIFO 队头那一格(FIFO 空时那一格是旧值,这时 RVALID = 0)。 -/
def rvOut (B : Nat) (v : RV) (x : SIn) : SOut :=
  { sArready := decide (v.hb ≠ 1)
    mArvalid := decide v.marv
    mAraddr := v.addr
    mArlen := (chunkOf B v.burst v.addr v.left + 255) % 256
    mArid := v.id
    mArburst := v.burst
    sRvalid := x.rvalid && decide (v.cnt ≠ 0)
    sRlast := x.rlast && decide (v.mem v.R / 16 % 2 = 1)
    sRid := v.mem v.R % 16
    sRresp := x.rresp
    sRdata := x.rdata
    mRready := x.rready && decide (v.cnt ≠ 0) }

/-- 拆块的一层:INCR、起址对齐、0 < 拍数 ≤ 256 时,切块计划 = 这一块 :: 剩下的计划(非 INCR 时只有一块)。 -/
theorem spSplitB_cons (B q : Nat) (hB : 0 < B) (hq : 4096 = B * q) (burst addr left : Nat)
    (ha : addr % B = 0) (hl : 0 < left) (hl2 : left ≤ 256) :
    spSplitB B burst addr left = (addr, chunkOf B burst addr left) ::
      (if chunkOf B burst addr left = left then []
       else spSplitB B burst (addr + chunkOf B burst addr left * B) (left - chunkOf B burst addr left)) := by
  unfold spSplitB
  by_cases hb : burst = 1
  · have hce : chunkOf B burst addr left = spChunk B addr left := by simp [chunkOf, hb]
    rw [hce]
    simp only [hb, ↓reduceIte]
    obtain ⟨c1, c2, _, c4⟩ := sp_chunk_ok B q addr left hB hq ha hl
    rw [show (256 : Nat) = 255 + 1 from rfl, spSplit_succ]
    by_cases hc : spChunk B addr left = left
    · simp only [Nat.pos_iff_ne_zero.mp hl, hc, ↓reduceIte]
    · simp only [Nat.pos_iff_ne_zero.mp hl, hc, ↓reduceIte]
      rw [spSplit_fuel B q hB hq 255 (255 + 1) _ _ c4 (by omega) (by omega)]
  · have hce : chunkOf B burst addr left = left := by simp [chunkOf, hb]
    simp [hb, hce]

/-- 多笔在途分支上一直成立的量。 -/
def InvM (B : Nat) (v : RV) : Prop :=
  v.hb < 2 ∧ v.addr % B = 0 ∧ v.addr < 2 ^ 32 ∧ v.left ≤ 256 ∧ (v.hb = 1 → 0 < v.left) ∧ v.burst < 4 ∧ v.id < 16

/-- 输入取值的范围(网表的输入是定宽的位向量,自动成立)。 -/
def InRange (x : SIn) : Prop := x.arid < 16 ∧ x.araddr < 2 ^ 32 ∧ x.arlen < 256 ∧ x.arburst < 4

theorem invM_step (B q : Nat) (hq : 4096 = B * q) (v : RV) (x : SIn) (hi : InvM B v)
    (he : v.hb ≠ 1 → x.arvalid = true → x.araddr % B = 0) (hx : InRange x) : InvM B (rvStep B v x) := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := hi
  obtain ⟨x1, x2, x3, x4⟩ := hx
  have hcl := chunkOf_le B v.burst v.addr v.left
  have hdvd : (2 ^ 32 : Nat) = B * (q * 2 ^ 20) := by rw [← Nat.mul_assoc, ← hq]
  have hm : (v.addr + chunkOf B v.burst v.addr v.left * B) % 2 ^ 32 % B = 0 := by
    rw [Nat.mod_mod_of_dvd _ ⟨q * 2 ^ 20, hdvd⟩, Nat.add_mul_mod_self_right]; exact h2
  have hlt : (v.addr + chunkOf B v.burst v.addr v.left * B) % 2 ^ 32 < 2 ^ 32 := Nat.mod_lt _ (by decide)
  by_cases hs : x.arvalid = true ∧ v.hb ≠ 1
  · have := he hs.2 hs.1
    simp only [InvM, rvStep, RV.sfire, RV.wen, hs, decide_true, Bool.and_self, ↓reduceIte, ne_eq, not_false_eq_true]
    simp at hs ⊢; omega
  · have hs' : (x.arvalid && decide (v.hb ≠ 1)) = false := by
      cases h : x.arvalid <;> simp_all
    simp only [InvM, rvStep, RV.sfire, RV.wen, hs', Bool.false_eq_true, ↓reduceIte]
    by_cases hw : (decide v.marv && x.marready) = true
    · have hb1 : v.hb = 1 := by simp [RV.marv] at hw; exact hw.1.1
      by_cases hc : chunkOf B v.burst v.addr v.left = v.left
      · simp [hw, hc]; omega
      · simp [hw, hc]; refine ⟨by omega, hm, hlt, by omega, fun _ => by omega, h6, h7⟩
    · simp only [hw, Bool.false_and, Bool.false_eq_true, ↓reduceIte]
      exact ⟨h1, h2, h3, h4, h5, h6, h7⟩

/-- 多笔在途分支的「计划」:有一笔还没发完时,从当前块起的全部块。 -/
def planM (B : Nat) (v : RV) : List (Nat × Nat) := if v.hb = 1 then spSplitB B v.burst v.addr v.left else []

/-- ★窗口定理(多笔在途,按端口说):某个电路第 1 拍起端口输出 = rvOut(rvStep 从 v0 起跑),v0 满足不变式;
    输入在范围内、收下的 AR 地址对齐。第 t0 拍收下一笔上游 AR(a + 拍数 × B ≤ 2^32),之后 n 拍 AR 就绪为 0、
    第 t0+1+n 拍回到 1 —— 这 n 拍里下游 AR 握手发出的(起址, 拍数)序列 = spSplitB。 -/
theorem m_window_obs (B q : Nat) (hB : 0 < B) (hq : 4096 = B * q) (os : Nat → SOut) (xs : Nat → SIn) (v0 : RV)
    (hv0 : InvM B v0)
    (hobs : ∀ t, 1 ≤ t → os t = rvOut B (specRun (rvStep B) v0 xs t) (xs t))
    (hrange : ∀ t, InRange (xs t))
    (henv : ∀ t, 1 ≤ t → (os t).sArready = true → (xs t).arvalid = true → (xs t).araddr % B = 0)
    (t0 : Nat) (ht0 : 1 ≤ t0) (hacc : (os t0).sArready = true) (hv : (xs t0).arvalid = true)
    (hwrap : (xs t0).araddr + ((xs t0).arlen + 1) * B ≤ 2 ^ 32)
    (n : Nat) (hbusy : ∀ k, k < n → (os (t0 + 1 + k)).sArready = false) (hdone : (os (t0 + 1 + n)).sArready = true) :
    issued os xs (t0 + 1) n = spSplitB B (xs t0).arburst (xs t0).araddr ((xs t0).arlen + 1) := by
  obtain ⟨σ, hσ⟩ : ∃ σ, σ = specRun (rvStep B) v0 xs := ⟨_, rfl⟩
  have hobs' : ∀ t, 1 ≤ t → os t = rvOut B (σ t) (xs t) := by intro t ht; rw [hσ]; exact hobs t ht
  have hrun : ∀ t, 1 ≤ t → σ (t + 1) = rvStep B (σ t) (xs t) := by
    intro t ht
    obtain ⟨m, rfl⟩ : ∃ m, t = m + 1 := ⟨t - 1, by omega⟩
    rw [hσ]; rfl
  have hph : ∀ t, 1 ≤ t → (os t).sArready = decide ((σ t).hb ≠ 1) := by
    intro t ht; rw [hobs' t ht]; rfl
  have hinv : ∀ t, 1 ≤ t → InvM B (σ t) := by
    intro t ht
    induction t with
    | zero => omega
    | succ m ih =>
      cases m with
      | zero => rw [hσ]; exact hv0
      | succ k =>
        rw [hrun (k + 1) (by omega)]
        refine invM_step B q hq _ _ (ih (by omega)) (fun h1 h2 => henv (k + 1) (by omega) ?_ h2) (hrange _)
        rw [hph (k + 1) (by omega)]; simpa using h1
  have hb0 : (σ t0).hb ≠ 1 := by have := hph t0 ht0; rw [hacc] at this; simpa using this.symm
  have key : ∀ m, (∀ k, k < m → (σ (t0 + 1 + k)).hb = 1) →
      issued os xs (t0 + 1) m ++ planM B (σ (t0 + 1 + m)) = spSplitB B (xs t0).arburst (xs t0).araddr ((xs t0).arlen + 1) ∧
      ((σ (t0 + 1 + m)).hb = 1 → (σ (t0 + 1 + m)).burst = (xs t0).arburst ∧
        (σ (t0 + 1 + m)).addr + (σ (t0 + 1 + m)).left * B = (xs t0).araddr + ((xs t0).arlen + 1) * B) := by
    intro m
    induction m with
    | zero =>
      intro _
      have e := hrun t0 ht0
      simp only [Nat.add_zero]
      rw [e]
      refine ⟨?_, fun _ => ⟨?_, ?_⟩⟩ <;> simp [issued, planM, rvStep, RV.sfire, RV.wen, RV.ren, hv, hb0]
    | succ m ih =>
      intro hk
      obtain ⟨ihp, ihi⟩ := ih (fun k hk' => hk k (by omega))
      have hb1 := hk m (by omega)
      obtain ⟨hb, hsum⟩ := ihi hb1
      obtain ⟨i1, i2, i3, i4, i5, i6, i7⟩ := hinv (t0 + 1 + m) (by omega)
      have e := hrun (t0 + 1 + m) (by omega)
      rw [show t0 + 1 + (m + 1) = t0 + 1 + m + 1 by omega, e]
      simp only [issued, List.append_assoc]
      rw [hobs' (t0 + 1 + m) (by omega)]
      generalize σ (t0 + 1 + m) = w at *
      generalize xs (t0 + 1 + m) = x at *
      have hcl := chunkOf_le B w.burst w.addr w.left
      have hl0 := i5 hb1
      have hsf : (x.arvalid && decide (w.hb ≠ 1)) = false := by simp [hb1]
      by_cases hw : w.marv ∧ x.marready = true
      · have hc0 : 0 < chunkOf B w.burst w.addr w.left := by
          unfold chunkOf; split
          · exact (sp_chunk_ok B q w.addr w.left hB hq i2 hl0).1
          · exact hl0
        have hlen : (chunkOf B w.burst w.addr w.left + 255) % 256 + 1 = chunkOf B w.burst w.addr w.left := by omega
        have ha : arOf (rvOut B w x) x = [(w.addr, chunkOf B w.burst w.addr w.left)] := by
          simp only [arOf, rvOut, hlen, decide_eq_true hw.1, hw.2, and_self, ↓reduceIte]
        rw [ha]
        have hcons := spSplitB_cons B q hB hq w.burst w.addr w.left i2 hl0 i4
        by_cases hc : chunkOf B w.burst w.addr w.left = w.left
        · have hp : planM B (rvStep B w x) = [] := by simp [planM, rvStep, RV.sfire, RV.wen, RV.ren, hb1, hw.1, hw.2, hc]
          rw [hp]
          refine ⟨?_, fun h => by simp [rvStep, RV.sfire, RV.wen, RV.ren, hb1, hw.1, hw.2, hc] at h⟩
          rw [← ihp]; simp [planM, hb1, hcons, hc]
        · have hlt : chunkOf B w.burst w.addr w.left < w.left := by omega
          have hnw : w.addr + chunkOf B w.burst w.addr w.left * B < 2 ^ 32 := by
            have : chunkOf B w.burst w.addr w.left * B < w.left * B := Nat.mul_lt_mul_of_pos_right hlt hB
            omega
          have e1 : (rvStep B w x).hb = 1 := by simp [rvStep, RV.sfire, RV.wen, RV.ren, hb1, hw.1, hw.2, hc]
          have e2 : (rvStep B w x).burst = w.burst := by simp [rvStep, RV.sfire, hb1]
          have e3 : (rvStep B w x).addr = w.addr + chunkOf B w.burst w.addr w.left * B := by
            simp [rvStep, RV.sfire, RV.wen, RV.ren, hb1, hw.1, hw.2, hc, Nat.mod_eq_of_lt hnw]
          have e4 : (rvStep B w x).left = w.left - chunkOf B w.burst w.addr w.left := by
            simp [rvStep, RV.sfire, RV.wen, RV.ren, hb1, hw.1, hw.2, hc]
          have hp : planM B (rvStep B w x) = spSplitB B w.burst (w.addr + chunkOf B w.burst w.addr w.left * B)
              (w.left - chunkOf B w.burst w.addr w.left) := by simp only [planM, e1, e2, e3, e4, ↓reduceIte]
          rw [hp]
          refine ⟨?_, fun _ => ⟨?_, ?_⟩⟩
          · rw [← ihp]; simp [planM, hb1, hcons, hc]
          · rw [e2]; exact hb
          · rw [e3, e4, Nat.sub_mul]
            have : chunkOf B w.burst w.addr w.left * B ≤ w.left * B := Nat.mul_le_mul_right B hcl
            omega
      · have ha : arOf (rvOut B w x) x = [] := by
          simp only [arOf, rvOut]; simp only [decide_eq_true_eq]; simp only [hw, ↓reduceIte]
        have hw' : (decide w.marv && x.marready) = false := by
          cases h : x.marready <;> simp_all
        have e1 : (rvStep B w x).hb = w.hb := by simp [rvStep, RV.sfire, RV.wen, RV.ren, hb1, hw']
        have e2 : (rvStep B w x).burst = w.burst := by simp [rvStep, RV.sfire, hb1]
        have e3 : (rvStep B w x).addr = w.addr := by simp [rvStep, RV.sfire, RV.wen, RV.ren, hb1, hw']
        have e4 : (rvStep B w x).left = w.left := by simp [rvStep, RV.sfire, RV.wen, RV.ren, hb1, hw']
        have hp : planM B (rvStep B w x) = planM B w := by simp only [planM, e1, e2, e3, e4]
        rw [ha, List.nil_append, hp]
        exact ⟨ihp, fun _ => by rw [e2, e3, e4]; exact ⟨hb, hsum⟩⟩
  have hk : ∀ k, k < n → (σ (t0 + 1 + k)).hb = 1 := by
    intro k hk'
    have := hph (t0 + 1 + k) (by omega); rw [hbusy k hk'] at this
    have h2 := (hinv (t0 + 1 + k) (by omega)).1
    simp at this; omega
  have hn : (σ (t0 + 1 + n)).hb ≠ 1 := by
    have := hph (t0 + 1 + n) (by omega); rw [hdone] at this; simpa using this.symm
  obtain ⟨hw, _⟩ := key n hk
  have hpl : planM B (σ (t0 + 1 + n)) = [] := by simp [planM, hn]
  rw [hpl, List.append_nil] at hw
  exact hw

end Aivado.Rtl.Split4k
