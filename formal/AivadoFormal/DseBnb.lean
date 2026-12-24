import AivadoFormal.DseCert

/-!
# DseBnb —— 分支定界(B&B)选择证书:同一个定义域、同一套代价 / 合法性 / 选法

`DseCert` 的检查器把定义域里的每一点都重算一遍(穷举)。这里是同一个问题的分支定界版本:

* **定义域**就是 `DseCert.domainX`(Tout 档 × Tin × 缓存 × 精度方案 × MX 档 × 读通路,次序同 `unified_best`);
* **代价**:不信任的点(目标 = 层表走一遍、层全建模、不用 MX 档)用 `DseRd.netCostRd`,其余取候选表里的值
  (和 `DseCert.ownRec` 同一条规矩);C_LUTeq / 预算:不用 MX 的点 `luteqRd` / `fitsRd`,用 MX 的点取表里的;
* **合法性**:`DseRd.tLegal`(和 dsecert 一样),再去掉用户加的静态规则和冲突割(都写成坐标盒子);
* **选法**:`DseRd.pick`(两段:每种平台位宽里按 (目标值, C_LUTeq) 取第一个最小,再取最窄的、在全体最好的 (1 + δ) 倍以内的位宽)。

证书是一棵盒子树:根盒子要装下定义域的每一点,内部结点沿一根坐标轴在一个切点处一分为二(`wf` 查子盒子正好是父盒子的两半),
叶子给一条理由:

* `infeas w`:盒子里的点都不合法,理由 w(预算 / 第一档放不下 / 静态 / 规则 / 冲突割);
* `bnd lb k`:盒子里的合法点,目标值都不小于 lb —— lb 由「秩 < k 的那些层的延迟之和」证(层延迟都是自然数,
  部分和 ≤ 全和,`lbSum_le`),再要求 lb 本身已经够把这些点排除(`condLb`);
* `exact v`:盒子里的合法点目标值都是 v(检查器算全量),再按选法的四条逐条查(`condEx`)。

检查器(`check`,编出来就是 `lake exe dsebnb` 里跑的那一个)对定义域**逐点**走树:只在 `bnd` 叶子上算 k 层、
在 `exact` 叶子上算全量,不合法的点只算合法性。定理:

* `check_sound`:检查过了,证书里的选择满足 `Opt` —— 合法;目标值 ≤ (1 + δ) × 每个合法点;更窄的合法位宽没有点在全体最好的
  (1 + δ) 倍以内;同位宽里 (目标值, C_LUTeq) 最小;并列时序号最小;
* `check_root`:定义域里每一点都在根盒子里;`split_partition`:`wf` 的结点,父盒子里每一点恰好在一个子盒子里;
* `sel_opt`(穷举的选法满足同一个 `Opt`)、`opt_unique`(`Opt` 只有一个解)⇒ `bnb_eq_exhaustive`:检查过的证书的选择
  **等于**在整个定义域上穷举做两段选择的结果;没有规则 / 割时就是 `DseRd.tableSelect`(`bnb_eq_tableSelect`);
* 复用(第 6 节):`warm_sound`(旧证书检查过、代价输入相同 ⇒ 复用旧代价事实的增量检查同样可靠)、`warm_reset`
  (RTL 版本哈希变了 ⇒ 增量检查和冷检查逐点相同,什么都不复用)、`why_budget_tighten` / `why_rule_add` / `why_cut_add`
  (不合法的理由在收紧预算 / 加规则 / 加割之后仍然成立)、`fitsRd_mono`。

**没有证的**:搜索程序本身(`DseBnbMain.lean` 里的 best-first,`partial`)—— 它只负责出证书,证书由上面的检查器查。
代价式子和 Python 逐项相同是对拍出来的(`i8ref dse-check`、dsecert),不是定理;信任项(MX 档的代价、请求目标)和 dsecert 一样信任。
-/

namespace Aivado
namespace DseBnb
open Dse DseRd DseCert

/-! ## 1. 坐标和盒子 -/

def tierCode : Option Nat → Nat
  | none => 0
  | some j => j + 1

/-- 一点的 8 个坐标:Tout、Tin、缓存、方案、MX 档(0 = 不用,j + 1 = W 行 j)、平台位宽、GEMM 装载、卷积装载。 -/
def coords (k : KeyX) : List Nat :=
  [k.1.1, k.1.2.1, k.1.2.2.1, k.1.2.2.2.1, tierCode k.2, k.1.2.2.2.2.bits, k.1.2.2.2.2.gw, k.1.2.2.2.2.cw]

def coordsR (r : TRec) : List Nat := [r.tout, r.tin, r.buf, r.cand, tierCode r.tier, r.rd.bits, r.rd.gw, r.rd.cw]

/-- 盒子:每根轴一个半开区间 [lo, hi)。 -/
abbrev Box := List (Nat × Nat)

def inIv (x : Nat) (iv : Nat × Nat) : Bool := decide (iv.1 ≤ x) && decide (x < iv.2)

def inBox : Box → List Nat → Bool
  | [], [] => true
  | iv :: b, x :: xs => inIv x iv && inBox b xs
  | _, _ => false

/-! ## 2. 实例、记录、合法性、规格 -/

/-- 一次选择的全部输入(DseCertMain 读的那几种行 + 规则 / 冲突割)。`tab` = 候选表的 X 行(按键查;只用它的信任项)。 -/
structure Inst where
  board : Board
  prec : Prec
  dw : Bool
  tun : Bool
  withOver : Bool
  mi : MInfo
  ls : List AnyLayer
  cs : List CandInfo
  kms : List KMx
  ws : List WTier
  valueModeled : Bool
  tab : KeyX → Option TRec
  rules : List Box
  cuts : List Box
  all : Bool

def candOf (k : KeyX) : Cand × Rd := ((k.1.1, k.1.2.1, k.1.2.2.1), k.1.2.2.2.2)

def withIdx {α : Type} : List α → Nat → List (α × Nat)
  | [], _ => []
  | x :: xs, n => (x, n) :: withIdx xs (n + 1)

namespace Inst
variable (I : Inst)

def dom : List KeyX := domainX I.board I.prec I.dw I.tun I.withOver I.mi I.cs.length I.ls I.cs I.kms I.ws

def fit : List Nat := (tiers (fun t => fits I.board I.prec I.dw t t none)).1

/-- 目标值信任表里的(MX 档的点、目标不是层表走一遍或有没建模的层)。 -/
def trusted (k : KeyX) : Bool := !(I.valueModeled && k.2.isNone)

def layersAt (k : KeyX) : List AnyLayer := withWb I.ls (I.cs.getD k.1.2.2.2.1 default).wbs

def value (k : KeyX) : Nat :=
  if I.trusted k then ((I.tab k).map (·.value)).getD 0 else netCostRd (I.layersAt k) (candOf k)

/-- 一点的记录(序号 i、目标值 v 由调用方给;其余各项照 `DseCert.ownRec` 的规矩)。 -/
def recAt (i : Nat) (k : KeyX) (v : Nat) : TRec :=
  { idx := i, tout := k.1.1, tin := k.1.2.1, buf := k.1.2.2.1, cand := k.1.2.2.2.1, tier := k.2,
    usesMx := (I.kms.getD k.1.2.2.2.1 default).uses,
    mxRd := ((k.2.map (fun j => I.ws.getD j default)).map (·.rdDw)).getD 256,
    rd := k.1.2.2.2.2, value := v,
    luteq4 := if k.2.isSome then ((I.tab k).map (·.luteq4)).getD none
              else luteqRd I.prec I.dw (k.1.1, k.1.2.1, k.1.2.2.1) k.1.2.2.2.2,
    budgetOk := if k.2.isSome then ((I.tab k).map (·.budgetOk)).getD false
                else fitsRd I.board I.prec I.dw (k.1.1, k.1.2.1, k.1.2.2.1) k.1.2.2.2.2,
    overTier := !(I.fit.contains k.1.1),
    calibrated := ((k.2.map (fun j => I.ws.getD j default)).map (·.calibrated)).getD true,
    fmtOk := (I.cs.getD k.1.2.2.2.1 default).fmtOk }

def ruled (xs : List Nat) : Bool := I.rules.any (fun b => inBox b xs)
def cutd (xs : List Nat) : Bool := I.cuts.any (fun b => inBox b xs)

/-- 合法:dsecert 的 `tLegal`,再去掉落在静态规则盒子、冲突割盒子里的点。 -/
def legal (r : TRec) : Bool := tLegal I.mi I.all r && !I.ruled (coordsR r) && !I.cutd (coordsR r)

/-- 定义域上的全部记录(规格用;检查器从不整张算它)。 -/
def recs : List TRec := (withIdx I.dom 0).map (fun p => I.recAt p.2 p.1 (I.value p.1))

end Inst

def keyR (r : TRec) : Dse.Key := (r.value, r.luteq4)

/-- 选择规格(和 `DseRd.tableSelect_spec` 同样的四条,再加「并列时序号最小」,这样解唯一)。 -/
def Opt (legal : TRec → Bool) (rs : List TRec) (r : TRec) : Prop :=
  r ∈ rs ∧ legal r = true ∧
  (∀ z ∈ rs, legal z = true → r.value * mgDen ≤ z.value * (mgDen + mgNum)) ∧
  (∀ z ∈ rs, legal z = true → z.rd.bits < r.rd.bits →
      ∃ y ∈ rs, legal y = true ∧ y.value * (mgDen + mgNum) < z.value * mgDen) ∧
  (∀ z ∈ rs, legal z = true → z.rd.bits = r.rd.bits → keyLt (keyR z) (keyR r) = false) ∧
  (∀ z ∈ rs, legal z = true → z.rd.bits = r.rd.bits → z.idx < r.idx → keyLt (keyR r) (keyR z) = true)

/-- 穷举的两段选择(`tableSelect` 把合法性换成任意谓词)。 -/
def sel (legal : TRec → Bool) (rs : List TRec) : Option TRec :=
  pick mgNum mgDen platWidths (fun r => r.rd.bits) (fun r => r.value) (fun r => r.luteq4) (rs.filter legal)

theorem sel_tLegal (mi : MInfo) (all : Bool) (rs : List TRec) : sel (tLegal mi all) rs = tableSelect mi all rs := rfl

/-! ## 3. 列表引理 -/

theorem withIdx_mem_fst {α : Type} : ∀ (l : List α) (n : Nat) (p : α × Nat), p ∈ withIdx l n → p.1 ∈ l
  | [], _, _, h => by simp [withIdx] at h
  | x :: xs, n, p, h => by
    simp only [withIdx, List.mem_cons] at h
    rcases h with rfl | h
    · exact List.mem_cons_self
    · exact List.mem_cons_of_mem _ (withIdx_mem_fst xs (n + 1) p h)

theorem withIdx_ge {α : Type} : ∀ (l : List α) (n : Nat) (p : α × Nat), p ∈ withIdx l n → n ≤ p.2
  | [], _, _, h => by simp [withIdx] at h
  | x :: xs, n, p, h => by
    simp only [withIdx, List.mem_cons] at h
    rcases h with rfl | h
    · exact Nat.le_refl _
    · have := withIdx_ge xs (n + 1) p h; omega

theorem withIdx_pairwise {α : Type} : ∀ (l : List α) (n : Nat), (withIdx l n).Pairwise (fun a b => a.2 < b.2)
  | [], _ => List.Pairwise.nil
  | x :: xs, n => by
    simp only [withIdx, List.pairwise_cons]
    exact ⟨fun a ha => by have := withIdx_ge xs (n + 1) a ha; show n < a.2; omega, withIdx_pairwise xs (n + 1)⟩

theorem withIdx_getElem? {α : Type} : ∀ (l : List α) (n i : Nat) (x : α), l[i]? = some x → (x, n + i) ∈ withIdx l n
  | [], _, _, _, h => by simp at h
  | y :: ys, n, 0, x, h => by
    simp only [List.getElem?_cons_zero, Option.some.injEq] at h
    subst h; simp [withIdx]
  | y :: ys, n, i + 1, x, h => by
    simp only [List.getElem?_cons_succ] at h
    have := withIdx_getElem? ys (n + 1) i x h
    simp only [withIdx, List.mem_cons]
    exact Or.inr (by rw [show n + (i + 1) = n + 1 + i by omega]; exact this)

theorem withIdx_of_mem {α : Type} : ∀ (l : List α) (n : Nat) (x : α), x ∈ l → ∃ i, (x, i) ∈ withIdx l n
  | [], _, _, h => by simp at h
  | y :: ys, n, x, h => by
    rcases List.mem_cons.1 h with rfl | h
    · exact ⟨n, by simp [withIdx]⟩
    · obtain ⟨i, hi⟩ := withIdx_of_mem ys (n + 1) x h
      exact ⟨i, by simp only [withIdx, List.mem_cons]; exact Or.inr hi⟩

abbrev IdxInc (rs : List TRec) : Prop := rs.Pairwise (fun a b => a.idx < b.idx)

theorem idxInc_inj : ∀ (rs : List TRec), IdxInc rs → ∀ a ∈ rs, ∀ b ∈ rs, a.idx = b.idx → a = b
  | [], _, a, ha, _, _, _ => by simp at ha
  | x :: xs, h, a, ha, b, hb, he => by
    have hp := List.pairwise_cons.1 h
    rcases List.mem_cons.1 ha with ha | ha <;> rcases List.mem_cons.1 hb with hb | hb
    · rw [ha, hb]
    · rw [ha] at he; have := hp.1 b hb; omega
    · rw [hb] at he; have := hp.1 a ha; omega
    · exact idxInc_inj xs hp.2 a ha b hb he

theorem idxInc_split (rs : List TRec) (h : IdxInc rs) (r : TRec) (hr : r ∈ rs) :
    ∃ pre post, rs = pre ++ r :: post ∧ (∀ u ∈ pre, u.idx < r.idx) ∧ (∀ u ∈ post, r.idx < u.idx) := by
  obtain ⟨s, t, rfl⟩ := List.append_of_mem hr
  have hp := List.pairwise_append.1 h
  refine ⟨s, t, rfl, fun u hu => hp.2.2 u hu r List.mem_cons_self, fun u hu => ?_⟩
  exact (List.pairwise_cons.1 hp.2.1).1 u hu

/-- 第一个最小:返回的 y 在 post 里,pre 里没有 y,那 y 比 pre 里每一个都严格小。 -/
theorem argminFirst_before {α : Type} (key : α → Dse.Key) : ∀ (pre post : List α) (y : α),
    argminFirst key (pre ++ post) = some y → y ∈ post → (∀ z ∈ pre, z ≠ y) →
    ∀ z ∈ pre, keyLt (key y) (key z) = true
  | [], _, _, _, _, _, z, hz => by simp at hz
  | x :: pre, post, y, h, hy, hne, z, hz => by
    simp only [List.cons_append] at h
    unfold argminFirst at h
    cases hm : argminFirst key (pre ++ post) with
    | none =>
      have hne' : pre ++ post ≠ [] := by
        intro he
        rw [List.append_eq_nil_iff] at he
        rw [he.2] at hy
        simp at hy
      have hs := argminFirst_some key _ hne'
      rw [hm] at hs
      simp at hs
    | some w =>
      rw [hm] at h
      by_cases hlt : keyLt (key w) (key x) = true
      · simp only [hlt, ↓reduceIte, Option.some.injEq] at h
        subst h
        rcases List.mem_cons.1 hz with rfl | hz'
        · exact hlt
        · exact argminFirst_before key pre post w hm hy (fun u hu => hne u (List.mem_cons_of_mem _ hu)) z hz'
      · simp only [hlt, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at h
        exact absurd h (hne x List.mem_cons_self)

/-! ## 4. 穷举选法满足 `Opt`,`Opt` 只有一个解 -/

theorem sel_opt (legal : TRec → Bool) (rs : List TRec) (r : TRec) (hpw : IdxInc rs)
    (hw : ∀ z ∈ rs, legal z = true → z.rd.bits ∈ platWidths) (h : sel legal rs = some r) : Opt legal rs r := by
  have h' : pick mgNum mgDen platWidths (fun r : TRec => r.rd.bits) (fun r => r.value) (fun r => r.luteq4)
      (rs.filter legal) = some r := h
  have hm := pick_mem _ _ _ _ _ _ _ r h'
  rw [List.mem_filter] at hm
  refine ⟨hm.1, hm.2, ?_, ?_, ?_, ?_⟩
  · intro z hz hl
    exact pick_within _ _ _ _ _ _ _ r h' z (List.mem_filter.2 ⟨hz, hl⟩)
  · intro z hz hl hlt
    obtain ⟨y, hy, _, hv⟩ :=
      pick_narrowest _ _ _ _ _ _ _ r platWidths_sorted h' z (List.mem_filter.2 ⟨hz, hl⟩) (hw z hz hl) hlt
    exact ⟨y, (List.mem_filter.1 hy).1, (List.mem_filter.1 hy).2, hv⟩
  · intro z hz hl heq
    exact pick_first _ _ _ _ _ _ _ r h' z (List.mem_filter.2 ⟨hz, hl⟩) heq
  · intro z hz hl heq hidx
    unfold pick at h'
    cases hmv : minVal (fun r : TRec => r.value) (rs.filter legal) with
    | none => rw [hmv] at h'; cases h'
    | some top =>
      rw [hmv] at h'
      obtain ⟨w, _, hb, _⟩ := scan_spec _ _ _ _ _ _ _ _ r h'
      have hrw := (bestIn_mem _ _ _ _ _ r hb).2
      unfold bestIn at hb
      have hpw2 : IdxInc ((rs.filter legal).filter (fun r : TRec => r.rd.bits == w)) :=
        (hpw.filter legal).filter _
      have hrL := argminFirst_mem _ _ r hb
      have hzL : z ∈ (rs.filter legal).filter (fun r : TRec => r.rd.bits == w) := by
        simp only [List.mem_filter, beq_iff_eq]
        exact ⟨⟨hz, hl⟩, heq.trans hrw⟩
      obtain ⟨pre, post, hsplit, hpre, hpost⟩ := idxInc_split _ hpw2 r hrL
      have hzpre : z ∈ pre := by
        rw [hsplit] at hzL
        rcases List.mem_append.1 hzL with h1 | h1
        · exact h1
        · rcases List.mem_cons.1 h1 with h2 | h2
          · rw [h2] at hidx; omega
          · have := hpost z h2; omega
      rw [hsplit] at hb
      exact argminFirst_before _ pre (r :: post) r hb List.mem_cons_self
        (fun u hu he => by have := hpre u hu; rw [he] at this; omega) z hzpre

theorem opt_unique (legal : TRec → Bool) (rs : List TRec) (r1 r2 : TRec)
    (hinj : ∀ a ∈ rs, ∀ b ∈ rs, a.idx = b.idx → a = b) (h1 : Opt legal rs r1) (h2 : Opt legal rs r2) : r1 = r2 := by
  obtain ⟨m1, l1, b1, c1, d1, e1⟩ := h1
  obtain ⟨m2, l2, b2, c2, d2, e2⟩ := h2
  have hw : r1.rd.bits = r2.rd.bits := by
    rcases Nat.lt_trichotomy r1.rd.bits r2.rd.bits with h | h | h
    · obtain ⟨y, hy, hly, hv⟩ := c2 r1 m1 l1 h
      have := b1 y hy hly
      simp only [mgDen, mgNum] at this hv
      omega
    · exact h
    · obtain ⟨y, hy, hly, hv⟩ := c1 r2 m2 l2 h
      have := b2 y hy hly
      simp only [mgDen, mgNum] at this hv
      omega
  have k12 := d1 r2 m2 l2 hw.symm
  have k21 := d2 r1 m1 l1 hw
  rcases Nat.lt_trichotomy r1.idx r2.idx with h | h | h
  · have := e2 r1 m1 l1 hw h
    rw [this] at k12; cases k12
  · exact hinj r1 m1 r2 m2 h
  · have := e1 r2 m2 l2 hw.symm h
    rw [this] at k21; cases k21

/-! ## 5. 证书和检查器 -/

/-- 部分和下界:层表里秩 < k 的那些层的延迟之和(`rank` 按层给秩;任意秩都对,秩只决定先算哪几层)。 -/
def lbSum (rank : List Nat) (k : Nat) (ls : List AnyLayer) (x : Cand × Rd) : Nat :=
  (ls.zip rank).foldl (fun acc p => acc + if p.2 < k then layerBestRd p.1 x.1.1 x.1.2.1 x.1.2.2 x.2 else 0) 0

theorem foldl_add_ge (f : AnyLayer → Nat) : ∀ (ls : List AnyLayer) (b : Nat), b ≤ ls.foldl (fun acc l => acc + f l) b
  | [], _ => Nat.le_refl _
  | l :: ls, b => by
    simp only [List.foldl_cons]
    exact Nat.le_trans (Nat.le_add_right _ _) (foldl_add_ge f ls (b + f l))

theorem lbSum_le_aux (f : AnyLayer → Nat) (k : Nat) : ∀ (ls : List AnyLayer) (rank : List Nat) (a b : Nat), a ≤ b →
    (ls.zip rank).foldl (fun acc p => acc + if p.2 < k then f p.1 else 0) a ≤ ls.foldl (fun acc l => acc + f l) b
  | [], _, a, b, h => by simpa using h
  | l :: ls, [], a, b, h => by
    simp only [List.zip_nil_right, List.foldl_nil, List.foldl_cons]
    exact Nat.le_trans h (Nat.le_trans (Nat.le_add_right _ _) (foldl_add_ge f ls _))
  | l :: ls, q :: rank, a, b, h => by
    simp only [List.zip_cons_cons, List.foldl_cons]
    apply lbSum_le_aux f k ls rank
    split <;> omega

/-- ★部分和不超过全和:`lbSum` 是 `netCostRd` 的下界(对任意秩、任意 k)。 -/
theorem lbSum_le (rank : List Nat) (k : Nat) (ls : List AnyLayer) (x : Cand × Rd) :
    lbSum rank k ls x ≤ netCostRd ls x :=
  lbSum_le_aux (fun l => layerBestRd l x.1.1 x.1.2.1 x.1.2.2 x.2) k ls rank 0 0 (Nat.le_refl 0)

namespace Inst
variable (I : Inst)

/-- 一点的下界:信任的点就是表里的值;别的点是部分和。 -/
def lbPt (rank : List Nat) (k : Nat) (key : KeyX) : Nat :=
  if I.trusted key then I.value key else lbSum rank k (I.layersAt key) (candOf key)

theorem lbPt_le (rank : List Nat) (k : Nat) (key : KeyX) : I.lbPt rank k key ≤ I.value key := by
  unfold lbPt value
  split
  · exact Nat.le_refl _
  · exact lbSum_le _ _ _ _

end Inst

/-- 不合法的理由。 -/
inductive Why where
  | budget
  | over
  | static
  | rule
  | cut
  deriving DecidableEq, Repr, Inhabited

/-- 不随预算、规则变的那几条合法性(MX 档标定过、格式面积有数、MX 和读通路的搭配、读通路本树能建 / 合 `array.read_half`)。 -/
def staticOk (I : Inst) (r : TRec) : Bool :=
  r.calibrated && r.fmtOk && mxOk r.usesMx r.mxRd r.rd &&
    (if I.all then rdLegalAll I.mi r.tout r.rd else rdLegal I.mi r.tout r.rd)

theorem tLegal_split (I : Inst) (r : TRec) : tLegal I.mi I.all r = (r.budgetOk && !r.overTier && staticOk I r) := by
  simp only [tLegal, staticOk, Bool.and_assoc]

def whyOk (I : Inst) (r : TRec) : Why → Bool
  | .budget => !r.budgetOk
  | .over => r.overTier
  | .static => !staticOk I r
  | .rule => I.ruled (coordsR r)
  | .cut => I.cutd (coordsR r)

inductive Just where
  | infeas (w : Why)
  | bnd (lb k : Nat)
  | exact (v : Nat)
  deriving Repr, Inhabited

inductive Tree where
  | leaf (box : Box) (j : Just)
  | node (box : Box) (axis cut : Nat) (l r : Tree)
  deriving Repr, Inhabited

def Tree.box : Tree → Box
  | .leaf b _ => b
  | .node b _ _ _ _ => b

/-- 结构检查:每个盒子 8 根轴;内部结点的切点严格在父区间里,左 / 右子盒子 = 父盒子在这根轴上切成 [lo, cut) / [cut, hi)。 -/
def wf : Tree → Bool
  | .leaf b _ => b.length == 8
  | .node b ax c l r =>
    let iv := b.getD ax (0, 0)
    b.length == 8 && decide (ax < 8) && decide (iv.1 < c) && decide (c < iv.2) &&
      l.box == b.set ax (iv.1, c) && r.box == b.set ax (c, iv.2) && wf l && wf r

/-- 一点走树:每一层都要求点在盒子里,按切点往下走,走到的叶子的理由。 -/
def find (xs : List Nat) : Tree → Option Just
  | .leaf b j => if inBox b xs then some j else none
  | .node b ax c l r => if inBox b xs then (if xs.getD ax 0 < c then find xs l else find xs r) else none

/-- 下界 lb 已经够把一个(位宽 bits 的)合法点排除:r = 证书的选择,m = 证书的全体最小点。 -/
def condLb (r m : TRec) (lb bits : Nat) : Bool :=
  decide (r.value * mgDen ≤ lb * (mgDen + mgNum)) &&
  (!(decide (bits < r.rd.bits)) || decide (m.value * (mgDen + mgNum) < lb * mgDen)) &&
  (!(bits == r.rd.bits) || decide (r.value < lb))

/-- 算了全量的点:选法的四条逐条查(目标值 v、C_LUTeq lq、位宽 bits、序号 idx)。 -/
def condEx (r m : TRec) (v : Nat) (lq : Option Nat) (bits idx : Nat) : Bool :=
  decide (r.value * mgDen ≤ v * (mgDen + mgNum)) &&
  (!(decide (bits < r.rd.bits)) || decide (m.value * (mgDen + mgNum) < v * mgDen)) &&
  (!(bits == r.rd.bits) || (!keyLt (v, lq) (keyR r) && (!(decide (idx < r.idx)) || keyLt (keyR r) (v, lq))))

/-- 一点(键, 序号)的检查。 -/
def ptOk (I : Inst) (rank : List Nat) (r m : TRec) (T : Tree) (p : KeyX × Nat) : Bool :=
  let b := I.recAt p.2 p.1 0
  match find (coords p.1) T with
  | none => false
  | some (.infeas w) => !I.legal b && whyOk I b w
  | some (.bnd lb kk) => !I.legal b || (decide (lb ≤ I.lbPt rank kk p.1) && condLb r m lb b.rd.bits)
  | some (.exact v) => !I.legal b || (decide (I.value p.1 = v) && condEx r m v b.luteq4 b.rd.bits p.2)

/-- ★检查器(`lake exe dsebnb` 跑的就是它):证书 = (秩, 树, 选择的序号 ri, 全体最小点的序号 mi)。 -/
def check (I : Inst) (rank : List Nat) (T : Tree) (ri mi : Nat) : Bool :=
  match I.dom[ri]?, I.dom[mi]? with
  | some rk, some mk =>
    let r := I.recAt ri rk (I.value rk)
    let m := I.recAt mi mk (I.value mk)
    wf T && I.legal r && I.legal m && (withIdx I.dom 0).all (ptOk I rank r m T)
  | _, _ => false

/-! ### 5.1 可靠性 -/

theorem legal_recAt (I : Inst) (i j : Nat) (k : KeyX) (v w : Nat) : I.legal (I.recAt i k v) = I.legal (I.recAt j k w) := rfl

theorem recs_idxInc (I : Inst) : IdxInc I.recs := by
  unfold Inst.recs IdxInc
  rw [List.pairwise_map]
  exact (withIdx_pairwise I.dom 0).imp (fun h => h)

theorem legal_widths (I : Inst) (z : TRec) (h : I.legal z = true) : z.rd.bits ∈ platWidths := by
  simp only [Inst.legal, tLegal, Bool.and_eq_true] at h
  have h2 := h.1.1.2
  cases hall : I.all <;> simp only [hall, Bool.false_eq_true, ↓reduceIte, rdLegal, rdLegalAll, Bool.and_eq_true] at h2
  · exact of_decide_eq_true h2.1.1
  · exact of_decide_eq_true h2.1

theorem mem_recs (I : Inst) (z : TRec) (hz : z ∈ I.recs) :
    ∃ p ∈ withIdx I.dom 0, z = I.recAt p.2 p.1 (I.value p.1) := by
  unfold Inst.recs at hz
  obtain ⟨p, hp, rfl⟩ := List.mem_map.1 hz
  exact ⟨p, hp, rfl⟩

theorem recAt_mem (I : Inst) (i : Nat) (k : KeyX) (h : I.dom[i]? = some k) : I.recAt i k (I.value k) ∈ I.recs := by
  have := withIdx_getElem? I.dom 0 i k h
  rw [Nat.zero_add] at this
  exact List.mem_map.2 ⟨(k, i), this, rfl⟩

/-- 下界已证 lb ≤ 目标值时,`condLb` 推出选法的四条。 -/
theorem condLb_sound (rs : List TRec) (legal : TRec → Bool) (r m : TRec) (hm : m ∈ rs) (hml : legal m = true)
    (z : TRec) (lb : Nat) (hlb : lb ≤ z.value) (hc : condLb r m lb z.rd.bits = true) :
    r.value * mgDen ≤ z.value * (mgDen + mgNum) ∧
    (z.rd.bits < r.rd.bits → ∃ y ∈ rs, legal y = true ∧ y.value * (mgDen + mgNum) < z.value * mgDen) ∧
    (z.rd.bits = r.rd.bits → keyLt (keyR z) (keyR r) = false) ∧
    (z.rd.bits = r.rd.bits → z.idx < r.idx → keyLt (keyR r) (keyR z) = true) := by
  simp only [condLb, Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true', decide_eq_true_eq, decide_eq_false_iff_not,
    beq_eq_false_iff_ne, ne_eq] at hc
  obtain ⟨⟨h1, h2⟩, h3⟩ := hc
  simp only [mgDen, mgNum] at *
  refine ⟨by omega, fun hlt => ?_, fun heq => ?_, fun heq _ => ?_⟩
  · rcases h2 with h2 | h2
    · exact absurd hlt h2
    · exact ⟨m, hm, hml, by omega⟩
  · rcases h3 with h3 | h3
    · exact absurd heq h3
    · show (decide (z.value < r.value) || (decide (z.value = r.value) && optLt z.luteq4 r.luteq4)) = false
      have e1 : ¬ z.value < r.value := by omega
      have e2 : ¬ z.value = r.value := by omega
      simp [e1, e2]
  · rcases h3 with h3 | h3
    · exact absurd heq h3
    · show (decide (r.value < z.value) || (decide (r.value = z.value) && optLt r.luteq4 z.luteq4)) = true
      have e1 : r.value < z.value := by omega
      simp [e1]

theorem condEx_sound (rs : List TRec) (legal : TRec → Bool) (r m : TRec) (hm : m ∈ rs) (hml : legal m = true)
    (z : TRec) (hc : condEx r m z.value z.luteq4 z.rd.bits z.idx = true) :
    r.value * mgDen ≤ z.value * (mgDen + mgNum) ∧
    (z.rd.bits < r.rd.bits → ∃ y ∈ rs, legal y = true ∧ y.value * (mgDen + mgNum) < z.value * mgDen) ∧
    (z.rd.bits = r.rd.bits → keyLt (keyR z) (keyR r) = false) ∧
    (z.rd.bits = r.rd.bits → z.idx < r.idx → keyLt (keyR r) (keyR z) = true) := by
  simp only [condEx, Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true', decide_eq_true_eq, decide_eq_false_iff_not,
    beq_eq_false_iff_ne, ne_eq] at hc
  obtain ⟨⟨h1, h2⟩, h3⟩ := hc
  refine ⟨h1, fun hlt => ?_, fun heq => ?_, fun heq hi => ?_⟩
  · rcases h2 with h2 | h2
    · exact absurd hlt h2
    · exact ⟨m, hm, hml, h2⟩
  · rcases h3 with h3 | h3
    · exact absurd heq h3
    · exact h3.1
  · rcases h3 with h3 | h3
    · exact absurd heq h3
    · rcases h3.2 with h4 | h4
      · exact absurd hi h4
      · exact h4

/-- 一点检查过了 ⇒ 这一点满足选法的四条(相对证书的 r、m)。 -/
theorem ptOk_sound (I : Inst) (rank : List Nat) (r m : TRec) (T : Tree) (p : KeyX × Nat)
    (hm : m ∈ I.recs) (hml : I.legal m = true) (hpt : ptOk I rank r m T p = true)
    (hl : I.legal (I.recAt p.2 p.1 (I.value p.1)) = true) :
    let z := I.recAt p.2 p.1 (I.value p.1)
    r.value * mgDen ≤ z.value * (mgDen + mgNum) ∧
    (z.rd.bits < r.rd.bits → ∃ y ∈ I.recs, I.legal y = true ∧ y.value * (mgDen + mgNum) < z.value * mgDen) ∧
    (z.rd.bits = r.rd.bits → keyLt (keyR z) (keyR r) = false) ∧
    (z.rd.bits = r.rd.bits → z.idx < r.idx → keyLt (keyR r) (keyR z) = true) := by
  intro z
  have hl0 : I.legal (I.recAt p.2 p.1 0) = true := by rw [legal_recAt I p.2 p.2 p.1 0 (I.value p.1)]; exact hl
  unfold ptOk at hpt
  simp only at hpt
  split at hpt
  · cases hpt
  · rw [hl0] at hpt; simp at hpt
  · rename_i lb kk _
    rw [hl0] at hpt
    simp only [Bool.not_true, Bool.false_or, Bool.and_eq_true, decide_eq_true_eq] at hpt
    exact condLb_sound I.recs I.legal r m hm hml z lb (Nat.le_trans hpt.1 (I.lbPt_le rank kk p.1)) hpt.2
  · rename_i v _
    rw [hl0] at hpt
    simp only [Bool.not_true, Bool.false_or, Bool.and_eq_true, decide_eq_true_eq] at hpt
    obtain ⟨hv, hc⟩ := hpt
    have hz : z.value = v := hv
    exact condEx_sound I.recs I.legal r m hm hml z (by rw [hz]; exact hc)

/-- ★可靠性:检查器接受 ⇒ 证书里的选择(定义域第 ri 点,检查器自己算的记录)满足 `Opt`。 -/
theorem check_sound (I : Inst) (rank : List Nat) (T : Tree) (ri mi : Nat) (h : check I rank T ri mi = true) :
    ∃ rk, I.dom[ri]? = some rk ∧ Opt I.legal I.recs (I.recAt ri rk (I.value rk)) := by
  unfold check at h
  cases hrk : I.dom[ri]? with
  | none => simp [hrk] at h
  | some rk =>
    cases hmk : I.dom[mi]? with
    | none => simp [hrk, hmk] at h
    | some mk =>
      simp only [hrk, hmk, Bool.and_eq_true, List.all_eq_true] at h
      obtain ⟨⟨⟨_, hrl⟩, hml⟩, hall⟩ := h
      have hm := recAt_mem I mi mk hmk
      refine ⟨rk, rfl, recAt_mem I ri rk hrk, hrl, ?_, ?_, ?_, ?_⟩
      all_goals
        intro z hz hl
        obtain ⟨p, hp, rfl⟩ := mem_recs I z hz
        have := ptOk_sound I rank _ _ T p hm hml (hall p hp) hl
      · exact this.1
      · exact this.2.1
      · exact this.2.2.1
      · exact this.2.2.2

/-- ★根盒子装下整个定义域:检查器接受 ⇒ 定义域里每一点都在根盒子里。 -/
theorem check_root (I : Inst) (rank : List Nat) (T : Tree) (ri mi : Nat) (h : check I rank T ri mi = true) :
    ∀ k ∈ I.dom, inBox T.box (coords k) = true := by
  intro k hk
  unfold check at h
  cases hrk : I.dom[ri]? with
  | none => simp [hrk] at h
  | some rk =>
    cases hmk : I.dom[mi]? with
    | none => simp [hrk, hmk] at h
    | some mk =>
    simp only [hrk, hmk, Bool.and_eq_true, List.all_eq_true] at h
    obtain ⟨i, hi⟩ := withIdx_of_mem I.dom 0 k hk
    have hp := h.2 (k, i) hi
    unfold ptOk at hp
    simp only at hp
    cases T with
    | leaf b j =>
      simp only [Tree.box]
      cases hb : inBox b (coords k)
      · simp only [find, hb, Bool.false_eq_true, ↓reduceIte] at hp
      · rfl
    | node b ax c l r =>
      simp only [Tree.box]
      cases hb : inBox b (coords k)
      · simp only [find, hb, Bool.false_eq_true, ↓reduceIte] at hp
      · rfl

/-! ### 5.2 和穷举相同 -/

/-- ★★检查器接受 ⇒ 证书的选择**等于**在整个定义域上穷举做两段选择(`sel`,合法性 = `Inst.legal`)的结果。 -/
theorem bnb_eq_exhaustive (I : Inst) (rank : List Nat) (T : Tree) (ri mi : Nat) (h : check I rank T ri mi = true) :
    ∃ rk, I.dom[ri]? = some rk ∧ sel I.legal I.recs = some (I.recAt ri rk (I.value rk)) := by
  obtain ⟨rk, hrk, hopt⟩ := check_sound I rank T ri mi h
  refine ⟨rk, hrk, ?_⟩
  have hw : ∀ z ∈ I.recs, I.legal z = true → z.rd.bits ∈ platWidths := fun z _ hl => legal_widths I z hl
  have hne : I.recs.filter I.legal ≠ [] := List.ne_nil_of_mem (List.mem_filter.2 ⟨hopt.1, hopt.2.1⟩)
  have hs := pick_some mgNum mgDen platWidths (fun r : TRec => r.rd.bits) (fun r => r.value) (fun r => r.luteq4) _ hne
    (fun z hz => hw z (List.mem_filter.1 hz).1 (List.mem_filter.1 hz).2)
  cases hsel : sel I.legal I.recs with
  | none =>
    have : (sel I.legal I.recs).isSome := hs
    rw [hsel] at this; cases this
  | some r' =>
    have hopt' := sel_opt I.legal I.recs r' (recs_idxInc I) hw hsel
    rw [opt_unique I.legal I.recs r' _ (idxInc_inj _ (recs_idxInc I)) hopt' hopt]

/-- 没有用户规则、没有冲突割时,合法性就是 dsecert 的 `tLegal`。 -/
theorem legal_plain (I : Inst) (hr : I.rules = []) (hc : I.cuts = []) : I.legal = tLegal I.mi I.all := by
  funext z
  simp [Inst.legal, Inst.ruled, Inst.cutd, hr, hc]

/-- ★★没有规则 / 割:证书的选择 = `DseRd.tableSelect`(dsecert 在 Lean 自己的记录上做的那一次选择)在整个定义域上的结果。 -/
theorem bnb_eq_tableSelect (I : Inst) (hr : I.rules = []) (hc : I.cuts = []) (rank : List Nat) (T : Tree) (ri mi : Nat)
    (h : check I rank T ri mi = true) :
    ∃ rk, I.dom[ri]? = some rk ∧ tableSelect I.mi I.all I.recs = some (I.recAt ri rk (I.value rk)) := by
  obtain ⟨rk, hrk, hs⟩ := bnb_eq_exhaustive I rank T ri mi h
  rw [legal_plain I hr hc, sel_tLegal] at hs
  exact ⟨rk, hrk, hs⟩

/-- ★★空间版本:`DseRd.unified2_spec` 的空间 `InSpace` 里每一点、每个登记表允许的精度方案、这个方案在这一档上的每个 MX 档
    (读通路满足 MX 的要求),都在定义域里;检查器接受 ⇒ 只要它合法,证书的选择就在它的 (1 + δ) 倍以内。 -/
theorem bnb_space (I : Inst) (hb : BramRoomy I.board) (hr : Realizable I.prec I.dw) (legal0 : MInfo → Nat → Rd → Bool)
    (rank : List Nat) (T : Tree) (ri mi : Nat) (h : check I rank T ri mi = true)
    (x : Cand × Rd) (hx : InSpace I.board I.prec I.dw I.tun I.mi legal0 x) (c : Nat) (hc : c < I.cs.length)
    (hreg : regOk I.prec I.ls (I.cs.getD c default).wbs x.1.1 x.1.2.1 x.1.2.2 = true)
    (tr : Option Nat) (htr : tr ∈ tiersFor I.ws (I.kms.getD c default) x.1.1) (hrm : rdMx I.ws tr x.2 = true) :
    ∃ rk, I.dom[ri]? = some rk ∧ ∃ i,
      (((x.1.1, x.1.2.1, x.1.2.2, c, x.2), tr), i) ∈ withIdx I.dom 0 ∧
      (I.legal (I.recAt i ((x.1.1, x.1.2.1, x.1.2.2, c, x.2), tr) 0) = true →
        (I.recAt ri rk (I.value rk)).value * mgDen ≤
          (I.recAt i ((x.1.1, x.1.2.1, x.1.2.2, c, x.2), tr) (I.value ((x.1.1, x.1.2.1, x.1.2.2, c, x.2), tr))).value *
            (mgDen + mgNum)) := by
  obtain ⟨rk, hrk, hopt⟩ := check_sound I rank T ri mi h
  have hk : ((x.1.1, x.1.2.1, x.1.2.2, c, x.2), tr) ∈ I.dom := by
    unfold Inst.dom
    exact domainX_complete I.board hb I.prec I.dw I.tun I.withOver hr I.mi legal0 I.cs.length I.ls I.cs I.kms I.ws
      x hx c hc hreg tr htr hrm
  obtain ⟨i, hi⟩ := withIdx_of_mem I.dom 0 _ hk
  refine ⟨rk, hrk, i, hi, fun hl => ?_⟩
  have hz : I.recAt i ((x.1.1, x.1.2.1, x.1.2.2, c, x.2), tr) (I.value ((x.1.1, x.1.2.1, x.1.2.2, c, x.2), tr)) ∈ I.recs := by
    unfold Inst.recs
    exact List.mem_map_of_mem (f := fun p : KeyX × Nat => I.recAt p.2 p.1 (I.value p.1)) hi
  have hl' := (legal_recAt I i i ((x.1.1, x.1.2.1, x.1.2.2, c, x.2), tr)
    (I.value ((x.1.1, x.1.2.1, x.1.2.2, c, x.2), tr)) 0).trans hl
  exact hopt.2.2.1 _ hz hl'

/-! ### 5.3 子盒子正好分开父盒子 -/

theorem inBox_set_split : ∀ (b : Box) (xs : List Nat) (ax c : Nat), inBox b xs = true → ax < b.length →
    inBox (b.set ax ((b.getD ax (0, 0)).1, c)) xs = !inBox (b.set ax (c, (b.getD ax (0, 0)).2)) xs
  | [], _, _, _, _, hax => by simp at hax
  | iv :: b, [], _, _, h, _ => by simp [inBox] at h
  | iv :: b, x :: xs, 0, c, h, _ => by
    simp only [inBox, Bool.and_eq_true] at h
    simp only [List.set_cons_zero, List.getD_cons_zero, inBox, h.2, Bool.and_true, inIv]
    simp only [inIv, Bool.and_eq_true, decide_eq_true_eq] at h
    obtain ⟨⟨h1, h2⟩, _⟩ := h
    by_cases hc : x < c
    · simp [hc, h1, Nat.not_le.2 hc]
    · simp [hc, Nat.le_of_not_lt hc, h2]
  | iv :: b, x :: xs, ax + 1, c, h, hax => by
    simp only [inBox, Bool.and_eq_true] at h
    simp only [List.set_cons_succ, List.getD_cons_succ, inBox, h.1, Bool.true_and]
    exact inBox_set_split b xs ax c h.2 (by simpa using hax)

/-- ★`wf` 的内部结点:父盒子里的每一点恰好在一个子盒子里(在左边 ⇔ 不在右边)。 -/
theorem split_partition (b : Box) (ax c : Nat) (l r : Tree) (hwf : wf (.node b ax c l r) = true)
    (xs : List Nat) (hx : inBox b xs = true) : inBox l.box xs = !inBox r.box xs := by
  simp only [wf, Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at hwf
  obtain ⟨⟨⟨⟨⟨⟨⟨hlen, hax⟩, _⟩, _⟩, hl⟩, hr⟩, _⟩, _⟩ := hwf
  rw [hl, hr]
  exact inBox_set_split b xs ax c hx (by omega)

/-! ## 6. 复用(增量检查) -/

/-- 代价有关的输入相同:精度、层表、精度方案的提取、目标建没建模。预算、规则、割、信任项的表可以变。 -/
def SameCost (I J : Inst) : Prop :=
  I.prec = J.prec ∧ I.ls = J.ls ∧ I.cs = J.cs ∧ I.valueModeled = J.valueModeled

theorem value_same (I J : Inst) (h : SameCost I J) (k : KeyX) (ht : I.trusted k = false) : I.value k = J.value k := by
  obtain ⟨_, hls, hcs, hvm⟩ := h
  have ht' : J.trusted k = false := by rw [← ht]; simp [Inst.trusted, hvm]
  simp only [Inst.value, ht, ht', Bool.false_eq_true, ↓reduceIte, Inst.layersAt, hls, hcs]

/-- 旧定义域的成员(不重算登记表那一项:`SameCost` 时它在新、旧实例上相同)。 -/
def inDomLite (I : Inst) (k : KeyX) : Bool :=
  decide (k.1.1 ∈ toutsDom I.board I.prec I.dw I.withOver) && decide (k.1.2.1 ∈ tinsOf I.tun k.1.1) &&
  decide (k.1.2.2.1 ∈ bufsOf I.prec) && decide (k.1.2.2.2.1 < I.cs.length) &&
  decide (k.2 ∈ tiersFor I.ws (I.kms.getD k.1.2.2.2.1 default) k.1.1) &&
  decide (k.1.2.2.2.2 ∈ rdOptions I.mi k.1.1) && rdMx I.ws k.2 k.1.2.2.2.2

theorem inDomLite_mem (I J : Inst) (h : SameCost I J) (k : KeyX) (hj : k ∈ J.dom) (hi : inDomLite I k = true) :
    k ∈ I.dom := by
  obtain ⟨hp, hls, hcs, _⟩ := h
  have hJ := (mem_domainX J.board J.prec J.dw J.tun J.withOver J.mi J.cs.length J.ls J.cs J.kms J.ws k).1 hj
  simp only [inDomLite, Bool.and_eq_true, decide_eq_true_eq] at hi
  obtain ⟨⟨⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩, h6⟩, h7⟩ := hi
  apply (mem_domainX I.board I.prec I.dw I.tun I.withOver I.mi I.cs.length I.ls I.cs I.kms I.ws k).2
  refine ⟨h1, h2, h3, h4, ?_, h5, h6, h7⟩
  rw [hp, hls, hcs]
  exact hJ.2.2.2.2.1

/-- 旧证书里这一点的代价事实(`allow` = RTL 版本哈希相同且代价输入相同,由调用方定;false 就什么都不复用)。 -/
def reuseFact (allow : Bool) (I : Inst) (T0 : Tree) (k : KeyX) : Option Just :=
  if allow && inDomLite I k && I.legal (I.recAt 0 k 0) && !I.trusted k then find (coords k) T0 else none

/-- 增量检查的一点:和 `ptOk` 一样,只是 `bnd` / `exact` 叶子上的代价事实可以由旧证书给(不再算层延迟)。 -/
def ptOkW (allow : Bool) (I0 : Inst) (T0 : Tree) (I : Inst) (rank : List Nat) (r m : TRec) (T : Tree)
    (p : KeyX × Nat) : Bool :=
  let b := I.recAt p.2 p.1 0
  match find (coords p.1) T with
  | none => false
  | some (.infeas w) => !I.legal b && whyOk I b w
  | some (.bnd lb kk) =>
    !I.legal b ||
      ((match reuseFact allow I0 T0 p.1 with
        | some (.bnd lb0 _) => decide (lb ≤ lb0)
        | some (.exact v0) => decide (lb ≤ v0)
        | _ => false) || decide (lb ≤ I.lbPt rank kk p.1)) && condLb r m lb b.rd.bits
  | some (.exact v) =>
    !I.legal b ||
      ((match reuseFact allow I0 T0 p.1 with
        | some (.exact v0) => v0 == v
        | _ => false) || decide (I.value p.1 = v)) && condEx r m v b.luteq4 b.rd.bits p.2

def checkW (allow : Bool) (I0 : Inst) (T0 : Tree) (I : Inst) (rank : List Nat) (T : Tree) (ri mi : Nat) : Bool :=
  match I.dom[ri]?, I.dom[mi]? with
  | some rk, some mk =>
    let r := I.recAt ri rk (I.value rk)
    let m := I.recAt mi mk (I.value mk)
    wf T && I.legal r && I.legal m && (withIdx I.dom 0).all (ptOkW allow I0 T0 I rank r m T)
  | _, _ => false

/-- 旧证书检查过 ⇒ 旧定义域里每个合法点,它的叶子给的代价事实都成立。 -/
theorem check_fact (I : Inst) (rank : List Nat) (T : Tree) (ri mi : Nat) (h : check I rank T ri mi = true)
    (p : KeyX × Nat) (hp : p ∈ withIdx I.dom 0) (hl : I.legal (I.recAt p.2 p.1 0) = true) :
    (∀ lb kk, find (coords p.1) T = some (.bnd lb kk) → lb ≤ I.value p.1) ∧
    (∀ v, find (coords p.1) T = some (.exact v) → I.value p.1 = v) := by
  unfold check at h
  cases hrk : I.dom[ri]? with
  | none => simp [hrk] at h
  | some rk =>
    cases hmk : I.dom[mi]? with
    | none => simp [hrk, hmk] at h
    | some mk =>
    simp only [hrk, hmk, Bool.and_eq_true, List.all_eq_true] at h
    have hpt := h.2 p hp
    unfold ptOk at hpt
    simp only at hpt
    rw [hl] at hpt
    refine ⟨fun lb kk hf => ?_, fun v hf => ?_⟩
    · rw [hf] at hpt
      simp only [Bool.not_true, Bool.false_or, Bool.and_eq_true, decide_eq_true_eq] at hpt
      exact Nat.le_trans hpt.1 (I.lbPt_le rank kk p.1)
    · rw [hf] at hpt
      simp only [Bool.not_true, Bool.false_or, Bool.and_eq_true, decide_eq_true_eq] at hpt
      exact hpt.1

/-- 复用的事实成立:旧证书检查过、代价输入相同、点在新定义域里 ⇒ 复用给的 lb / v 是新实例下这一点目标值的下界 / 值。 -/
theorem reuseFact_sound (I0 : Inst) (rank0 : List Nat) (T0 : Tree) (ri0 mi0 : Nat)
    (h0 : check I0 rank0 T0 ri0 mi0 = true) (I : Inst) (hs : SameCost I0 I) (k : KeyX) (hk : k ∈ I.dom) :
    (∀ lb0 kk, reuseFact true I0 T0 k = some (.bnd lb0 kk) → lb0 ≤ I.value k) ∧
    (∀ v0, reuseFact true I0 T0 k = some (.exact v0) → I.value k = v0) := by
  unfold reuseFact
  by_cases hc : (true && inDomLite I0 k && I0.legal (I0.recAt 0 k 0) && !I0.trusted k) = true
  · simp only [Bool.and_eq_true, Bool.not_eq_true', Bool.true_and] at hc
    obtain ⟨⟨hd, hl⟩, ht⟩ := hc
    have hk0 := inDomLite_mem I0 I hs k hk hd
    obtain ⟨i, hi⟩ := withIdx_of_mem I0.dom 0 k hk0
    have hl' : I0.legal (I0.recAt (k, i).2 (k, i).1 0) = true := by rw [legal_recAt I0 _ 0]; exact hl
    have hf := check_fact I0 rank0 T0 ri0 mi0 h0 (k, i) hi hl'
    have hv := value_same I0 I hs k ht
    simp only [hd, hl, ht, Bool.not_false, Bool.and_self, ↓reduceIte]
    exact ⟨fun lb0 kk hf' => hv ▸ hf.1 lb0 kk hf', fun v0 hf' => hv ▸ hf.2 v0 hf'⟩
  · simp only [Bool.not_eq_true] at hc
    simp only [hc, Bool.false_eq_true, ↓reduceIte, reduceCtorEq]
    exact ⟨fun _ _ h => h.elim, fun _ h => h.elim⟩

theorem ptOkW_sound (I0 : Inst) (rank0 : List Nat) (T0 : Tree) (ri0 mi0 : Nat) (h0 : check I0 rank0 T0 ri0 mi0 = true)
    (I : Inst) (hs : SameCost I0 I) (rank : List Nat) (r m : TRec) (T : Tree) (p : KeyX × Nat)
    (hp : p ∈ withIdx I.dom 0) (hm : m ∈ I.recs) (hml : I.legal m = true)
    (hpt : ptOkW true I0 T0 I rank r m T p = true) (hl : I.legal (I.recAt p.2 p.1 (I.value p.1)) = true) :
    let z := I.recAt p.2 p.1 (I.value p.1)
    r.value * mgDen ≤ z.value * (mgDen + mgNum) ∧
    (z.rd.bits < r.rd.bits → ∃ y ∈ I.recs, I.legal y = true ∧ y.value * (mgDen + mgNum) < z.value * mgDen) ∧
    (z.rd.bits = r.rd.bits → keyLt (keyR z) (keyR r) = false) ∧
    (z.rd.bits = r.rd.bits → z.idx < r.idx → keyLt (keyR r) (keyR z) = true) := by
  intro z
  have hk : p.1 ∈ I.dom := withIdx_mem_fst I.dom 0 p hp
  have hrf := reuseFact_sound I0 rank0 T0 ri0 mi0 h0 I hs p.1 hk
  have hl0 : I.legal (I.recAt p.2 p.1 0) = true := by rw [legal_recAt I p.2 p.2 p.1 0 (I.value p.1)]; exact hl
  unfold ptOkW at hpt
  simp only at hpt
  split at hpt
  · cases hpt
  · rw [hl0] at hpt; simp at hpt
  · rename_i lb kk _
    rw [hl0] at hpt
    simp only [Bool.not_true, Bool.false_or, Bool.and_eq_true, Bool.or_eq_true, decide_eq_true_eq] at hpt
    obtain ⟨hlb, hc⟩ := hpt
    have hlb' : lb ≤ z.value := by
      show lb ≤ I.value p.1
      rcases hlb with hr | hd
      · split at hr
        · rename_i lb0 kk0 hf
          exact Nat.le_trans (of_decide_eq_true hr) (hrf.1 lb0 kk0 hf)
        · rename_i v0 hf
          rw [hrf.2 v0 hf]; exact of_decide_eq_true hr
        · cases hr
      · exact Nat.le_trans hd (I.lbPt_le rank kk p.1)
    exact condLb_sound I.recs I.legal r m hm hml z lb hlb' hc
  · rename_i v _
    rw [hl0] at hpt
    simp only [Bool.not_true, Bool.false_or, Bool.and_eq_true, Bool.or_eq_true, decide_eq_true_eq] at hpt
    obtain ⟨hv, hc⟩ := hpt
    have hz : z.value = v := by
      show I.value p.1 = v
      rcases hv with hr | hd
      · split at hr
        · rename_i v0 hf
          rw [hrf.2 v0 hf]; exact (beq_iff_eq.1 hr)
        · cases hr
      · exact hd
    exact condEx_sound I.recs I.legal r m hm hml z (by rw [hz]; exact hc)

/-- ★★增量检查可靠:旧证书被 `check` 接受过、新旧实例的代价输入相同(`SameCost`;预算、规则、割、信任项可以都变)、
    增量检查接受新证书 ⇒ 新证书的选择满足新实例上的 `Opt`(因而等于新实例上的穷举选择,`warm_eq_exhaustive`)。 -/
theorem warm_sound (I0 : Inst) (rank0 : List Nat) (T0 : Tree) (ri0 mi0 : Nat) (h0 : check I0 rank0 T0 ri0 mi0 = true)
    (I : Inst) (hs : SameCost I0 I) (rank : List Nat) (T : Tree) (ri mi : Nat)
    (h : checkW true I0 T0 I rank T ri mi = true) :
    ∃ rk, I.dom[ri]? = some rk ∧ Opt I.legal I.recs (I.recAt ri rk (I.value rk)) := by
  unfold checkW at h
  cases hrk : I.dom[ri]? with
  | none => simp [hrk] at h
  | some rk =>
    cases hmk : I.dom[mi]? with
    | none => simp [hrk, hmk] at h
    | some mk =>
      simp only [hrk, hmk, Bool.and_eq_true, List.all_eq_true] at h
      obtain ⟨⟨⟨_, hrl⟩, hml⟩, hall⟩ := h
      have hm := recAt_mem I mi mk hmk
      refine ⟨rk, rfl, recAt_mem I ri rk hrk, hrl, ?_, ?_, ?_, ?_⟩
      all_goals
        intro z hz hl
        obtain ⟨p, hp, rfl⟩ := mem_recs I z hz
        have := ptOkW_sound I0 rank0 T0 ri0 mi0 h0 I hs rank _ _ T p hp hm hml (hall p hp) hl
      · exact this.1
      · exact this.2.1
      · exact this.2.2.1
      · exact this.2.2.2

theorem warm_eq_exhaustive (I0 : Inst) (rank0 : List Nat) (T0 : Tree) (ri0 mi0 : Nat)
    (h0 : check I0 rank0 T0 ri0 mi0 = true) (I : Inst) (hs : SameCost I0 I) (rank : List Nat) (T : Tree) (ri mi : Nat)
    (h : checkW true I0 T0 I rank T ri mi = true) :
    ∃ rk, I.dom[ri]? = some rk ∧ sel I.legal I.recs = some (I.recAt ri rk (I.value rk)) := by
  obtain ⟨rk, hrk, hopt⟩ := warm_sound I0 rank0 T0 ri0 mi0 h0 I hs rank T ri mi h
  refine ⟨rk, hrk, ?_⟩
  have hw : ∀ z ∈ I.recs, I.legal z = true → z.rd.bits ∈ platWidths := fun z _ hl => legal_widths I z hl
  have hne : I.recs.filter I.legal ≠ [] := List.ne_nil_of_mem (List.mem_filter.2 ⟨hopt.1, hopt.2.1⟩)
  have hsome := pick_some mgNum mgDen platWidths (fun r : TRec => r.rd.bits) (fun r => r.value) (fun r => r.luteq4) _ hne
    (fun z hz => hw z (List.mem_filter.1 hz).1 (List.mem_filter.1 hz).2)
  cases hsel : sel I.legal I.recs with
  | none =>
    have : (sel I.legal I.recs).isSome := hsome
    rw [hsel] at this; cases this
  | some r' =>
    have hopt' := sel_opt I.legal I.recs r' (recs_idxInc I) hw hsel
    rw [opt_unique I.legal I.recs r' _ (idxInc_inj _ (recs_idxInc I)) hopt' hopt]

/-- ★RTL 版本哈希变了(`allow = false`):增量检查不复用任何旧事实,逐点和冷检查 `check` 相同 —— 全部重开。 -/
theorem warm_reset (I0 : Inst) (T0 : Tree) (I : Inst) (rank : List Nat) (T : Tree) (ri mi : Nat) :
    checkW false I0 T0 I rank T ri mi = check I rank T ri mi := by
  have hr : ∀ k, reuseFact false I0 T0 k = none := fun k => by simp [reuseFact]
  have hp : ∀ r m, ptOkW false I0 T0 I rank r m T = ptOk I rank r m T := by
    intro r m
    funext p
    unfold ptOkW ptOk
    simp only [hr]
    split <;> simp
  unfold checkW check
  simp only [hp]

/-! ### 6.1 不合法的理由在更新之后仍然成立 -/

def BoardLe (a b : Board) : Prop := a.lut ≤ b.lut ∧ a.dsp ≤ b.dsp ∧ a.bram ≤ b.bram

theorem fits_mono (a b : Board) (h : BoardLe a b) (p : Prec) (dw : Bool) (t ti : Nat) (buf : Option Nat)
    (hf : fits a p dw t ti buf = true) : fits b p dw t ti buf = true := by
  obtain ⟨hl, hd, hb⟩ := h
  simp only [fits, lutOk, dspOk, Bool.and_eq_true, decide_eq_true_eq] at hf ⊢
  refine ⟨⟨by omega, by omega⟩, ?_⟩
  have := hf.2
  revert this
  cases socBram4 p dw t ti buf <;> simp [bramOk] <;> omega

/-- ★预算加上读通路面积的检查随预算单调:小预算放得下,大预算也放得下。 -/
theorem fitsRd_mono (a b : Board) (h : BoardLe a b) (p : Prec) (dw : Bool) (c : Cand) (r : Rd)
    (hf : fitsRd a p dw c r = true) : fitsRd b p dw c r = true := by
  have h' := h
  obtain ⟨hl, hd, hb⟩ := h
  simp only [fitsRd, Bool.and_eq_true, Bool.or_eq_true, decide_eq_true_eq] at hf ⊢
  refine ⟨fits_mono a b h' p dw _ _ _ hf.1, ?_⟩
  rcases hf.2 with hz | ⟨⟨h1, h2⟩, h3⟩
  · exact Or.inl hz
  · refine Or.inr ⟨⟨by omega, by omega⟩, ?_⟩
    revert h3
    cases socBram4 p dw c.1 c.2.1 (bufArg p c.2.2) <;> simp <;> omega

/-- ★收紧预算(新预算 ≤ 旧预算,其余输入相同):不用 MX 的点,旧实例下「预算放不下」的理由在新实例下仍然成立。 -/
theorem why_budget_tighten (I J : Inst) (hle : BoardLe J.board I.board) (hp : I.prec = J.prec) (hd : I.dw = J.dw)
    (i : Nat) (k : KeyX) (hmx : k.2 = none) (h : whyOk I (I.recAt i k 0) .budget = true) :
    whyOk J (J.recAt i k 0) .budget = true := by
  simp only [whyOk, Inst.recAt, hmx, Option.isSome_none, Bool.false_eq_true, ↓reduceIte, Bool.not_eq_true'] at h ⊢
  cases hj : fitsRd J.board J.prec J.dw (k.1.1, k.1.2.1, k.1.2.2.1) k.1.2.2.2.2
  · rfl
  · rw [← hp, ← hd] at hj
    rw [fitsRd_mono J.board I.board hle I.prec I.dw _ _ hj] at h
    cases h

/-- ★加规则(旧规则是新规则的前缀之一 —— 只加不减):旧实例下「落在规则里」的理由在新实例下仍然成立。 -/
theorem why_rule_add (I J : Inst) (hsub : ∀ b ∈ I.rules, b ∈ J.rules) (r : TRec) (h : whyOk I r .rule = true) :
    whyOk J r .rule = true := by
  simp only [whyOk, Inst.ruled, List.any_eq_true] at h ⊢
  obtain ⟨b, hb, hin⟩ := h
  exact ⟨b, hsub b hb, hin⟩

/-- ★加冲突割(例:又一个配置时序不过):旧的「落在割里」的理由在新实例下仍然成立。 -/
theorem why_cut_add (I J : Inst) (hsub : ∀ b ∈ I.cuts, b ∈ J.cuts) (r : TRec) (h : whyOk I r .cut = true) :
    whyOk J r .cut = true := by
  simp only [whyOk, Inst.cutd, List.any_eq_true] at h ⊢
  obtain ⟨b, hb, hin⟩ := h
  exact ⟨b, hsub b hb, hin⟩

/-- 理由成立 ⇒ 点确实不合法(所以 `infeas` 叶子的理由不只是标签)。 -/
theorem why_illegal (I : Inst) (r : TRec) (w : Why) (h : whyOk I r w = true) : I.legal r = false := by
  cases w <;> simp only [whyOk, Bool.not_eq_true'] at h <;> simp [Inst.legal, tLegal_split, h]

end DseBnb
end Aivado
