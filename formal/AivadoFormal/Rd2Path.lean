/-
Rd2Path.lean —— 512 位读口拆两条 256 位读路的 src/soc/axi_rd_2path.v(第五十六轮,multi-hp)。

「硬件」:上游(MX 的读 DMA)一笔 512 位突发 len + 1 拍;sel 每收一笔翻一次,第 i 笔给第 i mod 2 条路,
  那条路上是同一个首地址、arlen = {len[6:0], 1}(= 2·(len + 1) − 1)的 256 位突发。收下之前先在那条路的接收 FIFO
  里按 512 位的拍数预留 len + 1 项;次序 FIFO 记 {路号, len}。每条路回来的 256 位拍两两拼成 512 位(先来的在低半)进本路 FIFO;
  出口按次序 FIFO 的队头从对应那条路取 len + 1 拍,最后一拍给 RLAST。

证明的是:
  A. 分路     sel_eq:第 n 笔给第 n mod 2 条路;arlen_enc / bytes_same:下游突发的拍数、覆盖的字节段和上游那一笔一样(len < 128);
              mx_no_cross:上游 64 字节对齐、len + 1 ≤ 64 − a[11:6](MX 读 DMA 的切法)⇒ 不跨 4 KB,下游也就不跨;
              unaligned_cross:不对齐时同一个切法会让下游跨页(所以 DMA 把地址截到 64 字节对齐,RTL 文件头写了这条前提)。
  B. 拼回     merge_correct:每条路按自己收到的次序回数据时,出口按次序 FIFO 取出来的正好是各笔按上游次序首尾相接 —— 不丢、不重、不串;
              pair_bursts:一条路上每笔都是偶数拍时,两两拼拍不会跨笔,拼出来的就是各笔各自拼好再接起来。
  C. 信用     credit_inv / push_room:每条路 free + 已预留未到 + FIFO 里 = 深度;于是有数据要进 FIFO 时 FIFO 一定没满
              (下游 RREADY 实际恒 1,两条路互不阻塞)。
-/
namespace Rd2Path

/-! ### A. 分路 -/

/-- 收了 n 笔之后 sel 的值(复位 0,每笔翻一次)。 -/
def selN : Nat → Bool
  | 0 => false
  | n + 1 => !selN n

theorem sel_eq (n : Nat) : selN n = (n % 2 == 1) := by
  induction n with
  | zero => rfl
  | succ n ih =>
    simp only [selN, ih]
    rcases Nat.mod_two_eq_zero_or_one n with h | h <;> simp [h, Nat.add_mod]

/-- RTL 的 arlen = {len[6:0], 1'b1}。 -/
def arlenOut (len : Nat) : Nat := len % 128 * 2 + 1

theorem arlen_enc (len : Nat) (h : len < 128) : arlenOut len + 1 = 2 * (len + 1) ∧ arlenOut len < 256 := by
  simp only [arlenOut, Nat.mod_eq_of_lt h]
  omega

/-- 下游 2·(len+1) 拍 × 32 字节 = 上游 len+1 拍 × 64 字节:同一个首地址、同一段字节。 -/
theorem bytes_same (len : Nat) (h : len < 128) : 32 * (arlenOut len + 1) = 64 * (len + 1) := by
  rw [(arlen_enc len h).1]
  omega

/-- MX 读 DMA(RD_DW = 512)的切法:地址 64 字节对齐,一笔至多到 4 KB 边界(64 − a[11:6] 拍)⇒ 不跨页。 -/
theorem mx_no_cross (a len : Nat) (ha : a % 64 = 0) (hl : len + 1 ≤ 64 - a % 4096 / 64) :
    a % 4096 + 64 * (len + 1) ≤ 4096 := by
  have h1 : a % 4096 % 64 = 0 := by
    rw [Nat.mod_mod_of_dvd a (by decide : 64 ∣ 4096)]; exact ha
  have h2 := Nat.div_add_mod (a % 4096) 64
  have h3 : a % 4096 < 4096 := Nat.mod_lt _ (by decide)
  omega

/-- 不对齐时同一个切法会跨页:a = 0xFE0(a[11:6] = 63,允许 1 拍),下游 64 字节从 0xFE0 读到 0x101F。 -/
theorem unaligned_cross : let a := 0xFE0; let len := 0
    len + 1 ≤ 64 - a % 4096 / 64 ∧ a % 4096 + 32 * (arlenOut len + 1) > 4096 := by
  decide

/-! ### B. 拼回 -/

/-- 出口:按次序 FIFO 的 {路号, 拍数} 从两条路的队列里取。 -/
def merge {α : Type} : List (Bool × Nat) → List α → List α → List α
  | [], _, _ => []
  | (t, n) :: rest, q0, q1 =>
    if t then q1.take n ++ merge rest q0 (q1.drop n)
    else q0.take n ++ merge rest (q0.drop n) q1

/-- 一条路上(路号 = t 的那些笔)按次序接起来的数据。 -/
def pathData {α : Type} (t : Bool) (bs : List (Bool × List α)) : List α :=
  (bs.filter (fun b => b.1 == t)).flatMap (fun b => b.2)

theorem merge_correct {α : Type} (bs : List (Bool × List α)) :
    merge (bs.map (fun b => (b.1, b.2.length))) (pathData false bs) (pathData true bs) = bs.flatMap (fun b => b.2) := by
  induction bs with
  | nil => rfl
  | cons b rest ih =>
    obtain ⟨t, xs⟩ := b
    cases t with
    | false =>
      simp only [List.map_cons, merge, Bool.false_eq_true, ↓reduceIte, pathData, List.filter_cons, beq_self_eq_true,
        List.flatMap_cons, List.take_left', List.drop_left']
      simp only [pathData] at ih
      simp only [show (false == true) = false from rfl, Bool.false_eq_true, ↓reduceIte]
      rw [ih]
    | true =>
      simp only [List.map_cons, merge, ↓reduceIte, pathData, List.filter_cons, beq_self_eq_true,
        List.flatMap_cons, List.take_left', List.drop_left']
      simp only [pathData] at ih
      simp only [show (true == false) = false from rfl, Bool.false_eq_true, ↓reduceIte]
      rw [ih]

/-- 两拍拼一拍(先来的是低半)。 -/
def pair {α : Type} : List α → List (α × α)
  | a :: b :: r => (a, b) :: pair r
  | _ => []

theorem pair_append {α : Type} : ∀ (xs ys : List α), xs.length % 2 = 0 → pair (xs ++ ys) = pair xs ++ pair ys
  | [], _, _ => by simp [pair]
  | [_], _, h => by simp at h
  | a :: b :: r, ys, h => by
    simp only [List.cons_append, pair, List.cons.injEq, true_and]
    exact pair_append r ys (by simp at h; omega)

theorem pair_length {α : Type} : ∀ (xs : List α), (pair xs).length = xs.length / 2
  | [] => by simp [pair]
  | [_] => by simp [pair]
  | a :: b :: r => by
    simp only [pair, List.length_cons, pair_length r]
    omega

/-- 一条路上每笔都是偶数拍(2·(len+1)):拼拍不跨笔。 -/
theorem pair_bursts {α : Type} : ∀ (bs : List (List α)), (∀ x ∈ bs, x.length % 2 = 0) →
    pair bs.flatten = (bs.map pair).flatten
  | [], _ => by simp [pair]
  | x :: rest, h => by
    simp only [List.flatten_cons, List.map_cons]
    rw [pair_append x _ (h x (by simp)), pair_bursts rest (fun y hy => h y (by simp [hy]))]

/-! ### B2. 读响应(2026-12-09 补):拼拍时取较重的那个

RTL 原来上游 RRESP 恒 OKAY:下游哪一拍报读错误(SLVERR / DECERR),上游都看不到 —— 和位宽转换器吞读错误
(Lean 台账第 24 处)是同一类。改成每条路拼拍时取两拍里较重的响应(AXI 的编码 OKAY 0 < EXOKAY 1 < SLVERR 2 < DECERR 3,
取数值大的),跟数据一起进 FIFO。数据次序那几条定理(`merge_correct`、`pair_bursts`)对元素类型是泛型的,
拍带上 (数据, 响应) 照样成立;这里补的是「取较重」这条规则本身和「错误一拍都不丢」。 -/

/-- 两拍响应里较重的那个。 -/
def worst (a b : Nat) : Nat := max a b

/-- 一条路两拍拼一拍:数据 {高半, 低半},响应取较重(RTL 的 `{wr, m_rdata, lo_q}`)。 -/
def joinR {α : Type} (lo hi : α × Nat) : (α × α) × Nat := ((hi.1, lo.1), worst lo.2 hi.2)

/-- 2026-12-09 之前的 RTL:上游响应恒 OKAY。 -/
def joinOld {α : Type} (lo hi : α × Nat) : (α × α) × Nat := ((hi.1, lo.1), 0)

theorem worst_err_left (a b : Nat) (h : 2 ≤ a) : 2 ≤ worst a b := by
  simp only [worst]; omega

theorem worst_err_right (a b : Nat) (h : 2 ≤ b) : 2 ≤ worst a b := by
  simp only [worst]; omega

theorem worst_okay (a b : Nat) : worst a b = 0 ↔ a = 0 ∧ b = 0 := by
  simp only [worst]; omega

theorem worst_code (a b : Nat) (ha : a < 4) (hb : b < 4) : worst a b < 4 ∧ (worst a b = a ∨ worst a b = b) := by
  simp only [worst]; omega

/-- 反例:旧的做法把低半那拍的 SLVERR 报成 OKAY,新的报 SLVERR。 -/
theorem old_swallows : (joinOld ((0 : Nat), 2) ((0 : Nat), 0)).2 = 0 ∧ (joinR ((0 : Nat), 2) ((0 : Nat), 0)).2 = 2 := by
  decide

/-- 一条路上的拍按两两拼:每个拼出来的拍,响应是那两拍里较重的。 -/
def pairR {α : Type} (xs : List (α × Nat)) : List ((α × α) × Nat) := (pair xs).map (fun q => joinR q.1 q.2)

/-- 偶数拍的流里任何一拍在 `pair` 里都有它的那一对。 -/
theorem mem_pair {α : Type} : ∀ (xs : List α) (x : α), xs.length % 2 = 0 → x ∈ xs →
    ∃ q ∈ pair xs, x = q.1 ∨ x = q.2
  | [], _, _, hx => by simp at hx
  | [_], _, h, _ => by simp at h
  | a :: b :: r, x, h, hx => by
    simp only [List.mem_cons] at hx
    rcases hx with rfl | rfl | hr
    · exact ⟨(x, b), by simp [pair], Or.inl rfl⟩
    · exact ⟨(a, x), by simp [pair], Or.inr rfl⟩
    · obtain ⟨q, hq, he⟩ := mem_pair r x (by simp at h; omega) hr
      exact ⟨q, by simp [pair, hq], he⟩

/-- 错误一拍都不丢:偶数拍的流里只要有一拍报错(≥ SLVERR),拼出来的流里就有一拍报错。 -/
theorem pairR_keeps_err {α : Type} (xs : List (α × Nat)) (h : xs.length % 2 = 0)
    (he : ∃ x ∈ xs, 2 ≤ x.2) : ∃ y ∈ pairR xs, 2 ≤ y.2 := by
  obtain ⟨x, hx, h2⟩ := he
  obtain ⟨q, hq, hxq⟩ := mem_pair xs x h hx
  refine ⟨joinR q.1 q.2, List.mem_map.mpr ⟨q, hq, rfl⟩, ?_⟩
  rcases hxq with rfl | rfl
  · exact worst_err_left _ _ h2
  · exact worst_err_right _ _ h2

/-- 反过来:全是 OKAY 的流拼出来也全是 OKAY(不凭空造错误)。 -/
theorem pairR_okay {α : Type} (xs : List (α × Nat)) (h : ∀ x ∈ xs, x.2 = 0) : ∀ y ∈ pairR xs, y.2 = 0 := by
  intro y hy
  obtain ⟨q, hq, rfl⟩ := List.mem_map.mp hy
  have key : ∀ (zs : List (α × Nat)), (∀ z ∈ zs, z.2 = 0) → ∀ q ∈ pair zs, q.1.2 = 0 ∧ q.2.2 = 0 := by
    intro zs
    induction zs using pair.induct with
    | case1 a b r ih =>
      intro hz q hq
      simp only [pair, List.mem_cons] at hq
      rcases hq with rfl | hq
      · exact ⟨hz a (by simp), hz b (by simp)⟩
      · exact ih (fun z hzm => hz z (by simp [hzm])) q hq
    | case2 zs hne =>
      intro _ q hq
      cases zs with
      | nil => simp [pair] at hq
      | cons a t => cases t with
        | nil => simp [pair] at hq
        | cons b r => exact absurd rfl (hne a b r)
  have := key xs h q hq
  simp only [joinR, worst]
  omega

/-! ### C. 信用 -/

/-- 一条路:还没预留出去的项、已预留但数据还没进 FIFO 的项、FIFO 里的项(都按 512 位一项)。 -/
structure Path where
  free : Nat
  rsv  : Nat
  cnt  : Nat

/-- 一拍:可能收一笔(预留 n 项,要 free ≥ n)、可能进一项(要有已预留的)、可能出一项(要 FIFO 非空)。 -/
def step (p : Path) (res : Option Nat) (push pop : Bool) : Path :=
  { free := p.free - (res.getD 0) + (if pop then 1 else 0)
    rsv  := p.rsv + (res.getD 0) - (if push then 1 else 0)
    cnt  := p.cnt + (if push then 1 else 0) - (if pop then 1 else 0) }

def Inv (D : Nat) (p : Path) : Prop := p.free + p.rsv + p.cnt = D

def Legal (p : Path) (res : Option Nat) (push pop : Bool) : Prop :=
  (res.getD 0 ≤ p.free) ∧ (push = true → 0 < p.rsv) ∧ (pop = true → 0 < p.cnt)

theorem credit_inv (D : Nat) (p : Path) (res : Option Nat) (push pop : Bool)
    (hi : Inv D p) (hl : Legal p res push pop) : Inv D (step p res push pop) := by
  obtain ⟨h1, h2, h3⟩ := hl
  simp only [Inv, step] at hi ⊢
  cases push <;> cases pop <;> simp at h2 h3 ⊢ <;> omega

/-- 有数据要进 FIFO(已预留的还有)时,FIFO 一定没满:RREADY 实际恒 1。 -/
theorem push_room (D : Nat) (p : Path) (hi : Inv D p) (hr : 0 < p.rsv) : p.cnt < D := by
  simp only [Inv] at hi
  omega

end Rd2Path
