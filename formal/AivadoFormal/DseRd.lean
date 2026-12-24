import AivadoFormal.Dse

/-!
# DseRd —— DSE 的第二段:平台读通路宽度(`models/dse.py` 的 `_rd_pick`、`rd_options`、`rd_in_tree`、读通路的延迟 / 面积项)

`Dse.lean` 是 256 位平台上的 DSE(第一段:按 (目标拍数, C_LUTeq) 取字典序最小)。2026-12-08 ~ 09 起 DSE 多了一维:平台读通路
64 / 128 / 256 / 512 位,和 GEMM 一拍两行、INT8 卷积一拍 512 位两种加宽装载(`models/platform_rd.json`)。`unified_best`
把 (阵列, 缓存, 精度, MX 档, 读通路) 一起枚举,再用 `_rd_pick` 选:

  ① 每种平台位宽各取最好的一条(目标值最小,一样时 C_LUTeq 小,再一样取先出现的);
  ② 按位宽从窄到宽,取第一个目标值 T_b ≤ (1 + δ)·T_min 的(T_min = 全体最好的目标值,δ = `min_gain` = 3%)。

这里有三部分:

1. **选法**(§1,对任意记录类型):`pick`。定理 ——
   `pick_mem`(返回的在合法记录里)、`pick_within`(T_sel ≤ (1 + δ)·T,对每一条合法记录 T)、
   `pick_narrowest`(比它窄的合法位宽,没有一条在 T_min 的 δ 以内)、`pick_first`(在自己那个位宽里是第一个字典序最小的)、
   `pick_width`、`pick_some`(有合法记录就一定选得出来:Python 末尾那个 `return top` 走不到)、
   `pick_example` / `pick_example_far`(两条记录的例子,`decide`)。
2. **读通路的登记表、合法性和代价项**(§2、§3):`rdOptions`(`rd_options`)、`inTree`(`rd_in_tree` ∧ `rd_default_ok`:
   `not_with_depthwise`、加宽装载只在登记的 Tout / 平台上有 RTL、纯 INT8 模型没有通用 512 宏、窄平台只有 64 / 128)、
   `splitOk`(定理前提 `array.read_half` 的谓词 `pReadSplit`,DRAM_DW = min(平台, 256))、MX 档和读通路的搭配(`mxOk`);
   延迟项:`rd_wt_scale`(`wtScale`)、卷积两条权重流的带宽倍数、投影的读通路式子、窄平台(`rd_narrow_dw` 那一支,
   流式引擎按 `stream_alpha`、别的按字节比例)、平台等于口时的 `equal_port_penalty`;面积项 `rd_extra_area` 和
   它对预算 / C_LUTeq 的影响。
3. **两段合起来**(§4):`unified2` = 第一段的候选 × 读通路选项、过合法性和带读通路面积的预算,再 `pick`;
   定理 `unified2_spec` 对**整个**二次幂档位 × 读通路空间说上面那几条(不只是枚举到的),`unified2_premise` 说选出来的
   满足 `array.read_half`;`splitOk_small` / `splitOk_of_fits` 说 ZCU102 一类预算下这条前提从不排除候选
   (所以和 Python 的 `burst_split = true` 一致)。
4. **表驱动的选择**(§5,改进清单第 32 条):Python 导出每条候选的 (目标值, C_LUTeq, 预算, 档) 等数据,
   `tableSelect` 自己判读通路合法性、自己做两段选择(`lake exe dseselect`,`DseSelectMain.lean`)。
   定理 `tableSelect_spec` 是 §1 的定理套在这张表上。

数值:δ 是精确的有理数 3/100,比较写成整数 `v·100 ≤ top·103`。Python 用二进制浮点算 `v <= 1.03 * top`;
全部交付模型离这个边界最近的一档差 0.64 个百分点(ResNet-20 的 256 位慢 3.64%,`models/rd_delta_sweep.py`),浮点舍入碰不到。
Python 在窄平台 / 平台等于口那两支里用 `round(浮点)`,这里**不用浮点**:`fl` 用整数算术按 IEEE-754 binary64 的
「就近、平局取偶」把有理数舍到最近的 double(Python 的 1.18、0.06 两个常数、每一步乘 / 除 / 加都过一遍 `fl`),
`pyRound` 是 Python `round` 的平局取偶。其余照 `Dse.lean` 的写法用精确有理数取下整(对拍证明了和浮点一致)。

**证明了的**是选法(给定任意代价函数)和合法性;**对拍的**(不是定理)是代价式子和 Python 逐项相同
(`i8ref dse-check` 的 Z / V 行,`dseselect` 的整张表)。
-/

namespace Aivado
namespace DseRd
open Dse

/-! ## 1. 第二段的选法(`_rd_pick`),对任意记录类型 -/

section Pick
variable {α : Type}

/-- v 在 top 的 (1 + δ) 倍以内,δ = dn / dd:v·dd ≤ top·(dd + dn)(`_rd_pick` 的 `T_b <= (1 + mg) * T_min`)。 -/
def within (dn dd v top : Nat) : Bool := decide (v * dd ≤ top * (dd + dn))

theorem within_anti (dn dd : Nat) {v v' top : Nat} (hv : v ≤ v') (h : within dn dd v' top = true) :
    within dn dd v top = true := by
  simp only [within, decide_eq_true_eq] at *
  exact Nat.le_trans (Nat.mul_le_mul_right _ hv) h

theorem within_self (dn dd v : Nat) : within dn dd v v = true := by
  simp only [within, decide_eq_true_eq]
  exact Nat.mul_le_mul_left _ (Nat.le_add_right _ _)

/-- 目标值的最小值(T_min);空表 `none`。 -/
def minVal (val : α → Nat) : List α → Option Nat
  | [] => none
  | x :: xs => some (match minVal val xs with | none => val x | some m => min (val x) m)

theorem minVal_le (val : α → Nat) : ∀ (l : List α) m, minVal val l = some m → ∀ z ∈ l, m ≤ val z
  | [], _, h => by simp [minVal] at h
  | x :: xs, m, h => by
      intro z hz
      simp only [minVal] at h
      cases hxs : minVal val xs with
      | none =>
        rw [hxs] at h; simp at h; subst h
        rcases List.mem_cons.1 hz with rfl | hz
        · exact Nat.le_refl _
        · cases xs with
          | nil => simp at hz
          | cons y ys => simp [minVal] at hxs
      | some m' =>
        rw [hxs] at h; simp at h; subst h
        rcases List.mem_cons.1 hz with rfl | hz
        · exact Nat.min_le_left _ _
        · exact Nat.le_trans (Nat.min_le_right _ _) (minVal_le val xs m' hxs z hz)

theorem minVal_mem (val : α → Nat) : ∀ (l : List α) m, minVal val l = some m → ∃ z ∈ l, val z = m
  | [], _, h => by simp [minVal] at h
  | x :: xs, m, h => by
      simp only [minVal] at h
      cases hxs : minVal val xs with
      | none => rw [hxs] at h; simp at h; exact ⟨x, List.mem_cons_self, h⟩
      | some m' =>
        rw [hxs] at h; simp at h
        by_cases hle : val x ≤ m'
        · exact ⟨x, List.mem_cons_self, by rw [← h, Nat.min_eq_left hle]⟩
        · obtain ⟨z, hz, hv⟩ := minVal_mem val xs m' hxs
          exact ⟨z, List.mem_cons_of_mem _ hz, by rw [← h, Nat.min_eq_right (by omega), hv]⟩

theorem minVal_some (val : α → Nat) : ∀ (l : List α), l ≠ [] → ∃ m, minVal val l = some m
  | [], h => absurd rfl h
  | _ :: _, _ => ⟨_, rfl⟩

/-- 一种位宽里最好的一条:按 (目标值, C_LUTeq) 取第一个最小(`_rd_pick` 的 `best[b]`)。 -/
def bestIn (wid val : α → Nat) (tb : α → Option Nat) (rs : List α) (w : Nat) : Option α :=
  argminFirst (fun r => (val r, tb r)) (rs.filter (fun r => wid r == w))

theorem bestIn_mem (wid val : α → Nat) (tb : α → Option Nat) (rs : List α) (w : Nat) (r : α)
    (h : bestIn wid val tb rs w = some r) : r ∈ rs ∧ wid r = w := by
  have := argminFirst_mem _ _ r h
  simp only [List.mem_filter, beq_iff_eq] at this
  exact this

theorem bestIn_le (wid val : α → Nat) (tb : α → Option Nat) (rs : List α) (w : Nat) (r : α)
    (h : bestIn wid val tb rs w = some r) :
    ∀ z ∈ rs, wid z = w → keyLt (val z, tb z) (val r, tb r) = false := by
  intro z hz hw
  exact argminFirst_le _ _ r h z (by simp only [List.mem_filter, beq_iff_eq]; exact ⟨hz, hw⟩)

theorem bestIn_val_le (wid val : α → Nat) (tb : α → Option Nat) (rs : List α) (w : Nat) (r : α)
    (h : bestIn wid val tb rs w = some r) : ∀ z ∈ rs, wid z = w → val r ≤ val z := by
  intro z hz hw
  have := bestIn_le wid val tb rs w r h z hz hw
  simp only [keyLt, Bool.or_eq_false_iff, decide_eq_false_iff_not] at this
  omega

theorem bestIn_none (wid val : α → Nat) (tb : α → Option Nat) (rs : List α) (w : Nat)
    (h : bestIn wid val tb rs w = none) : ∀ z ∈ rs, wid z ≠ w := by
  intro z hz hw
  have hs := argminFirst_some (fun r => (val r, tb r)) (rs.filter (fun r => wid r == w))
    (List.ne_nil_of_mem (by simp only [List.mem_filter, beq_iff_eq]; exact ⟨hz, hw⟩))
  unfold bestIn at h
  rw [h] at hs
  simp at hs

/-- 按位宽从窄到宽,取第一个「这一档最好的那条在 T_min 的 (1 + δ) 倍以内」的。 -/
def scan (dn dd : Nat) (wid val : α → Nat) (tb : α → Option Nat) (rs : List α) (top : Nat) : List Nat → Option α
  | [] => none
  | w :: ws =>
    match bestIn wid val tb rs w with
    | some r => if within dn dd (val r) top then some r else scan dn dd wid val tb rs top ws
    | none => scan dn dd wid val tb rs top ws

/-- `_rd_pick`:`ws` = 登记表的平台位宽(从窄到宽),`wid` 记录的平台位宽,`val` 目标值,`tb` C_LUTeq(平局键)。 -/
def pick (dn dd : Nat) (ws : List Nat) (wid val : α → Nat) (tb : α → Option Nat) (rs : List α) : Option α :=
  match minVal val rs with
  | none => none
  | some top => scan dn dd wid val tb rs top ws

theorem scan_spec (dn dd : Nat) (wid val : α → Nat) (tb : α → Option Nat) (rs : List α) (top : Nat) :
    ∀ ws r, scan dn dd wid val tb rs top ws = some r →
      ∃ w ∈ ws, bestIn wid val tb rs w = some r ∧ within dn dd (val r) top = true
  | [], _, h => by simp [scan] at h
  | w :: ws, r, h => by
      simp only [scan] at h
      cases hb : bestIn wid val tb rs w with
      | none =>
        rw [hb] at h
        obtain ⟨w', hw', h1, h2⟩ := scan_spec dn dd wid val tb rs top ws r h
        exact ⟨w', List.mem_cons_of_mem _ hw', h1, h2⟩
      | some b =>
        rw [hb] at h
        by_cases hw : within dn dd (val b) top = true
        · simp only [hw, ↓reduceIte, Option.some.injEq] at h
          subst h
          exact ⟨w, List.mem_cons_self, hb, hw⟩
        · simp only [hw, Bool.false_eq_true, ↓reduceIte] at h
          obtain ⟨w', hw', h1, h2⟩ := scan_spec dn dd wid val tb rs top ws r h
          exact ⟨w', List.mem_cons_of_mem _ hw', h1, h2⟩

theorem scan_narrow (dn dd : Nat) (wid val : α → Nat) (tb : α → Option Nat) (rs : List α) (top : Nat) :
    ∀ ws r, ws.Pairwise (· < ·) → scan dn dd wid val tb rs top ws = some r →
      ∀ z ∈ rs, wid z ∈ ws → wid z < wid r → within dn dd (val z) top = false
  | [], _, _, h => by simp [scan] at h
  | w :: ws, r, hs, h => by
      intro z hz hzw hlt
      have hs' := List.pairwise_cons.1 hs
      simp only [scan] at h
      -- 结果的位宽在 w :: ws 里;w 之后的都比 w 大
      cases hb : bestIn wid val tb rs w with
      | none =>
        rw [hb] at h
        have hzne := bestIn_none wid val tb rs w hb z hz
        rcases List.mem_cons.1 hzw with he | hin
        · exact absurd he hzne
        · exact scan_narrow dn dd wid val tb rs top ws r hs'.2 h z hz hin hlt
      | some b =>
        rw [hb] at h
        have ⟨_, hbw⟩ := bestIn_mem wid val tb rs w b hb
        by_cases hw : within dn dd (val b) top = true
        · simp only [hw, ↓reduceIte, Option.some.injEq] at h
          subst h
          rcases List.mem_cons.1 hzw with he | hin
          · omega
          · have := hs'.1 _ hin; omega
        · simp only [hw, Bool.false_eq_true, ↓reduceIte] at h
          rcases List.mem_cons.1 hzw with he | hin
          · have hle := bestIn_val_le wid val tb rs w b hb z hz he
            cases hwz : within dn dd (val z) top with
            | false => rfl
            | true => exact absurd (within_anti dn dd hle hwz) hw
          · exact scan_narrow dn dd wid val tb rs top ws r hs'.2 h z hz hin hlt

theorem scan_some (dn dd : Nat) (wid val : α → Nat) (tb : α → Option Nat) (rs : List α) (top : Nat) :
    ∀ ws, (∃ z ∈ rs, wid z ∈ ws ∧ within dn dd (val z) top = true) →
      (scan dn dd wid val tb rs top ws).isSome
  | [], ⟨_, _, h, _⟩ => by simp at h
  | w :: ws, ⟨z, hz, hzw, hwz⟩ => by
      simp only [scan]
      cases hb : bestIn wid val tb rs w with
      | none =>
        have hzne := bestIn_none wid val tb rs w hb z hz
        rcases List.mem_cons.1 hzw with he | hin
        · exact absurd he hzne
        · exact scan_some dn dd wid val tb rs top ws ⟨z, hz, hin, hwz⟩
      | some b =>
        by_cases hw : within dn dd (val b) top = true
        · simp [hw]
        · simp only [hw, Bool.false_eq_true, ↓reduceIte]
          rcases List.mem_cons.1 hzw with he | hin
          · exact absurd (within_anti dn dd (bestIn_val_le wid val tb rs w b hb z hz he) hwz) hw
          · exact scan_some dn dd wid val tb rs top ws ⟨z, hz, hin, hwz⟩

/-- ★(a) 返回的就是一条合法记录。 -/
theorem pick_mem (dn dd : Nat) (ws : List Nat) (wid val : α → Nat) (tb : α → Option Nat) (rs : List α) (r : α)
    (h : pick dn dd ws wid val tb rs = some r) : r ∈ rs := by
  unfold pick at h
  cases hm : minVal val rs with
  | none => rw [hm] at h; cases h
  | some top =>
    rw [hm] at h
    obtain ⟨w, _, hb, _⟩ := scan_spec dn dd wid val tb rs top ws r h
    exact (bestIn_mem wid val tb rs w r hb).1

/-- ★(b) 返回的目标值在每一条合法记录(因而在全体最好)的 (1 + δ) 倍以内:T_sel·dd ≤ T·(dd + dn)。 -/
theorem pick_within (dn dd : Nat) (ws : List Nat) (wid val : α → Nat) (tb : α → Option Nat) (rs : List α) (r : α)
    (h : pick dn dd ws wid val tb rs = some r) : ∀ z ∈ rs, val r * dd ≤ val z * (dd + dn) := by
  intro z hz
  unfold pick at h
  cases hm : minVal val rs with
  | none => rw [hm] at h; cases h
  | some top =>
    rw [hm] at h
    obtain ⟨_, _, _, hw⟩ := scan_spec dn dd wid val tb rs top ws r h
    simp only [within, decide_eq_true_eq] at hw
    exact Nat.le_trans hw (Nat.mul_le_mul_right _ (minVal_le val rs top hm z hz))

/-- ★(c) 比返回的更窄的合法位宽里,没有一条在全体最好的 (1 + δ) 倍以内:存在一条合法记录 y,使 T_z·dd > T_y·(dd + dn)。
    要求登记表的位宽从窄到宽排好(`platWidths` 满足,`platWidths_sorted`)。 -/
theorem pick_narrowest (dn dd : Nat) (ws : List Nat) (wid val : α → Nat) (tb : α → Option Nat) (rs : List α) (r : α)
    (hs : ws.Pairwise (· < ·)) (h : pick dn dd ws wid val tb rs = some r) :
    ∀ z ∈ rs, wid z ∈ ws → wid z < wid r → ∃ y ∈ rs, (∀ x ∈ rs, val y ≤ val x) ∧ val y * (dd + dn) < val z * dd := by
  intro z hz hzw hlt
  unfold pick at h
  cases hm : minVal val rs with
  | none => rw [hm] at h; cases h
  | some top =>
    rw [hm] at h
    have hf := scan_narrow dn dd wid val tb rs top ws r hs h z hz hzw hlt
    obtain ⟨y, hy, hyv⟩ := minVal_mem val rs top hm
    refine ⟨y, hy, fun x hx => hyv ▸ minVal_le val rs top hm x hx, ?_⟩
    simp only [within, decide_eq_false_iff_not] at hf
    rw [hyv]
    omega

/-- ★第一段在自己那个位宽里:返回的是这个位宽里 (目标值, C_LUTeq) 字典序最小的(没有谁严格比它小)。 -/
theorem pick_first (dn dd : Nat) (ws : List Nat) (wid val : α → Nat) (tb : α → Option Nat) (rs : List α) (r : α)
    (h : pick dn dd ws wid val tb rs = some r) :
    ∀ z ∈ rs, wid z = wid r → keyLt (val z, tb z) (val r, tb r) = false := by
  unfold pick at h
  cases hm : minVal val rs with
  | none => rw [hm] at h; cases h
  | some top =>
    rw [hm] at h
    obtain ⟨w, _, hb, _⟩ := scan_spec dn dd wid val tb rs top ws r h
    have hw := (bestIn_mem wid val tb rs w r hb).2
    intro z hz hzw
    exact bestIn_le wid val tb rs w r hb z hz (hzw.trans hw)

theorem pick_width (dn dd : Nat) (ws : List Nat) (wid val : α → Nat) (tb : α → Option Nat) (rs : List α) (r : α)
    (h : pick dn dd ws wid val tb rs = some r) : wid r ∈ ws := by
  unfold pick at h
  cases hm : minVal val rs with
  | none => rw [hm] at h; cases h
  | some top =>
    rw [hm] at h
    obtain ⟨w, hw, hb, _⟩ := scan_spec dn dd wid val tb rs top ws r h
    rw [(bestIn_mem wid val tb rs w r hb).2]; exact hw

/-- ★有合法记录(位宽都在登记表里)就一定选得出来 —— Python `_rd_pick` 末尾那个 `return top` 走不到。 -/
theorem pick_some (dn dd : Nat) (ws : List Nat) (wid val : α → Nat) (tb : α → Option Nat) (rs : List α)
    (hne : rs ≠ []) (hw : ∀ z ∈ rs, wid z ∈ ws) : (pick dn dd ws wid val tb rs).isSome := by
  obtain ⟨top, hm⟩ := minVal_some val rs hne
  obtain ⟨y, hy, hyv⟩ := minVal_mem val rs top hm
  unfold pick
  rw [hm]
  exact scan_some dn dd wid val tb rs top ws ⟨y, hy, hw y hy, by rw [hyv]; exact within_self dn dd top⟩

end Pick

/-- δ = `min_gain` = 3/100(`models/platform_rd.json`)。 -/
def mgNum : Nat := 3
def mgDen : Nat := 100

/-- 登记表的平台位宽(`platform.choices`),从窄到宽。 -/
def platWidths : List Nat := [64, 128, 256, 512]

theorem platWidths_sorted : platWidths.Pairwise (· < ·) := by decide

/-- ★(d) 例:A = 100 拍 @ 512 位、B = 102 拍 @ 256 位 → 选 B(102 ≤ 1.03 · 100,256 比 512 窄)。 -/
theorem pick_example :
    pick mgNum mgDen platWidths (fun r : Nat × Nat => r.1) (fun r => r.2) (fun _ => none) [(512, 100), (256, 102)]
      = some (256, 102) := by decide

/-- 例:B = 104 拍时(慢 4% > 3%)选 A。 -/
theorem pick_example_far :
    pick mgNum mgDen platWidths (fun r : Nat × Nat => r.1) (fun r => r.2) (fun _ => none) [(512, 100), (256, 104)]
      = some (512, 100) := by decide

/-- 例:恰好在边界上(103 = 1.03 · 100)算在以内,选窄的。 -/
theorem pick_example_edge :
    pick mgNum mgDen platWidths (fun r : Nat × Nat => r.1) (fun r => r.2) (fun _ => none) [(512, 100), (256, 103)]
      = some (256, 103) := by decide

/-! ## 2. 读通路:选项、合法性、定理前提 -/

/-- 一套读通路(`rd_key(rd, tout)`):平台位宽、GEMM 权重装载位宽(0 = 原生 16·Tout)、卷积权重装载位宽。 -/
structure Rd where
  bits : Nat
  gw : Nat
  cw : Nat
  deriving DecidableEq, Repr, Inhabited

/-- 今天的 256 位平台、原生装载(`RD_DEFAULT`)。 -/
def rdDefault : Rd := ⟨256, 0, 256⟩

/-- 模型里和读通路有关的几件事:精度、有没有 depthwise 层、有没有 GEMM 的权重流(FP16 投影)、有没有 INT8 卷积 / 全连接
    (`rd_ops_present`)。 -/
structure MInfo where
  prec : Prec
  dw : Bool
  gemm : Bool
  conv : Bool
  deriving Repr, Inhabited

def gemmNative (t : Nat) : Nat := 16 * t

/-- `rd_options(model, tout)`(不钉):平台 64 / 128 / 256 / 512 × 模型用得上的装载宽度(GEMM 一拍 1 / 2 行,卷积 256 / 512 位);
    平台比 256 窄时装载不加宽。次序同 Python(平台外层)。 -/
def rdOptions (mi : MInfo) (t : Nat) : List Rd :=
  let gs : List Nat := if mi.gemm then [0, 2 * gemmNative t] else [0]
  let cs : List Nat := if mi.conv then [256, 512] else [256]
  let combos : List (Nat × Nat) := gs.flatMap (fun g => cs.map (fun c => (g, c)))
  platWidths.flatMap (fun b => if 256 ≤ b then combos.map (fun gc => ⟨b, gc.1, gc.2⟩) else [⟨b, 0, 256⟩])

/-- 登记表:GEMM 两行 / 卷积 512 位有 RTL 的 Tout(`in_tree_tout`)和平台(`in_tree_platform`)。 -/
def gemmAtTout : Nat := 16
def convAtTout : Nat := 32
def wideAtPlat : Nat := 512

/-- `rd_in_tree` ∧ `rd_default_ok`(登记表 2026-12-09 的值:窄平台 64 / 128 都有板级顶层;GEMM 两行只在 Tout 16 + 平台 512、
    卷积 512 只在 Tout 32 + 平台 512 有 RTL,且卷积 512 不和 depthwise 同在(融合顶层没接,`not_with_depthwise`);
    平台 512 而装载都原生时,纯 INT8 模型没有通用宏(`in_tree.generic = false`);两种加宽装载 `default_pick` 都是 true)。 -/
def inTree (mi : MInfo) (t : Nat) (r : Rd) : Bool :=
  if r.bits < 256 then (r.bits == 64 || r.bits == 128) && r.gw == 0 && decide (r.cw ≤ 256)   -- 窄平台不加宽装载(rd_options 也不出)
  else
    (r.gw == 0 || (t == gemmAtTout && r.bits == wideAtPlat)) &&
    (decide (r.cw ≤ 256) || (t == convAtTout && r.bits == wideAtPlat && !mi.dw)) &&
    (!(decide (256 < r.bits) && r.gw == 0 && decide (r.cw ≤ 256)) || mi.prec != .int8)

/-- SoC 的 DRAM_DW:平台比 256 窄时就是平台位宽,256 / 512 时是 256(512 = 两条 256 位链;`build_config` 的 `min(pw, 256)`)。 -/
def socDw (bits : Nat) : Nat := min bits 256

/-- 定理前提 `array.read_half` 的谓词(`Premises.pReadSplit`):DRAM_DW > 0 且算子口 2·pw·Tout 整除 256·DRAM_DW
    (pw·Tout = `minDramDw`;INT8 模型的算子口都是 8·Tout,FP16 的都是 16·Tout)。 -/
def splitOk (p : Prec) (t bits : Nat) : Bool :=
  decide (0 < socDw bits) && (256 * socDw bits) % (2 * minDramDw p t) == 0

/-- MX 档和读通路的搭配(`unified_best` 里的三个 continue):用 MX 的方案不走 GEMM 加宽装载、平台不窄于 256、
    MX 读口 512 时平台要 512。 -/
def mxOk (usesMx : Bool) (mxRd : Nat) (r : Rd) : Bool :=
  !usesMx || (r.gw == 0 && decide (256 ≤ r.bits) && (mxRd != 512 || r.bits == 512))

/-- 读通路这一维的合法性(缺省选型用的,`selectable` 里读通路那几条):位宽在登记表里、本树能建、满足 `array.read_half`。 -/
def rdLegal (mi : MInfo) (t : Nat) (r : Rd) : Bool :=
  decide (r.bits ∈ platWidths) && inTree mi t r && splitOk mi.prec t r.bits

/-- 不管本树建不建得出来(`sel_all`,报告「五」的那一条):只要位宽在登记表里、满足 `array.read_half`。 -/
def rdLegalAll (mi : MInfo) (t : Nat) (r : Rd) : Bool :=
  decide (r.bits ∈ platWidths) && splitOk mi.prec t r.bits

theorem rdLegal_all (mi : MInfo) (t : Nat) (r : Rd) (h : rdLegal mi t r = true) : rdLegalAll mi t r = true := by
  simp only [rdLegal, rdLegalAll, Bool.and_eq_true] at *
  exact ⟨h.1.1, h.2⟩

/-- ★`not_with_depthwise`:有 depthwise 层的模型,合法的读通路不用卷积 512 位装载。 -/
theorem legal_not_with_depthwise (mi : MInfo) (t : Nat) (r : Rd) (hdw : mi.dw = true) (h : rdLegal mi t r = true) :
    r.cw ≤ 256 := by
  simp only [rdLegal, inTree, Bool.and_eq_true] at h
  obtain ⟨⟨_, hi⟩, _⟩ := h
  split at hi
  · simp only [Bool.and_eq_true, decide_eq_true_eq] at hi
    exact hi.2
  · simp only [Bool.and_eq_true, Bool.or_eq_true, decide_eq_true_eq, beq_iff_eq, hdw, Bool.not_true,
      Bool.and_false] at hi
    simpa using hi.1.2

/-- ★加宽装载的 RTL 形状:GEMM 一拍两行只在 Tout 16、平台 512;卷积 512 位只在 Tout 32、平台 512、没有 depthwise。 -/
theorem legal_wide_shape (mi : MInfo) (t : Nat) (r : Rd) (h : rdLegal mi t r = true) :
    (r.gw ≠ 0 → t = 16 ∧ r.bits = 512) ∧ (256 < r.cw → t = 32 ∧ r.bits = 512 ∧ mi.dw = false) := by
  simp only [rdLegal, inTree, Bool.and_eq_true] at h
  obtain ⟨⟨hw, hi⟩, _⟩ := h
  split at hi
  · simp only [Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at hi
    exact ⟨fun hne => absurd hi.1.2 hne, fun hlt => absurd hi.2 (by omega)⟩
  · simp only [Bool.and_eq_true, Bool.or_eq_true, decide_eq_true_eq, beq_iff_eq, Bool.not_eq_true'] at hi
    obtain ⟨⟨hg, hc⟩, _⟩ := hi
    refine ⟨fun hne => ?_, fun hlt => ?_⟩
    · rcases hg with h0 | h1
      · exact absurd h0 hne
      · exact h1
    · rcases hc with h0 | h1
      · omega
      · exact ⟨h1.1.1, h1.1.2, h1.2⟩

/-- 窄平台的选项不带加宽装载。 -/
theorem rdOptions_narrow (mi : MInfo) (t : Nat) (r : Rd) (h : r ∈ rdOptions mi t) (hb : r.bits < 256) :
    r.gw = 0 ∧ r.cw = 256 := by
  simp only [rdOptions, platWidths, List.flatMap_cons, List.flatMap_nil, List.mem_append, List.append_nil] at h
  rcases h with h | h | h | h <;>
    (simp only [show ¬ (256 ≤ 64) by decide, show ¬ (256 ≤ 128) by decide, show (256 ≤ 256) by decide,
      show (256 ≤ 512) by decide, ↓reduceIte, List.mem_singleton, List.mem_map] at h) <;>
    first
    | (subst h; exact ⟨rfl, rfl⟩)
    | (obtain ⟨_, _, rfl⟩ := h; simp at hb)

/-- ★Tout ≤ 1024(二次幂档 8·2^i,i < 8)时,登记表的每个平台位宽都满足 `array.read_half`。 -/
theorem splitOk_small : ∀ i, i < 8 → ∀ p : Prec, ∀ b ∈ platWidths, splitOk p (8 * 2 ^ i) b = true := by
  intro i hi p b hb
  have : ∀ j, j < 8 → ∀ b ∈ platWidths, splitOk .int8 (8 * 2 ^ j) b = true ∧ splitOk .fp16 (8 * 2 ^ j) b = true := by
    decide
  cases p
  · exact (this i hi b hb).1
  · exact (this i hi b hb).2

/-- ★ZCU102 一类预算(LUT ≤ 274,080、DSP ≤ 2,520)下放得下的 (Tout, Tin) 对登记表的每个平台位宽都满足 `array.read_half`:
    这条前提不排除任何候选,和 Python(`narrow.burst_split = true` 时 `rd_narrow_legal` 恒真)一致。 -/
theorem splitOk_of_fits (b : Board) (hl : b.lut ≤ 274080) (hd : b.dsp ≤ 2520) (p : Prec) (dw : Bool) (i tin : Nat)
    (buf : Option Nat) (hti : 8 * 2 ^ i ≤ tin) (h : fits b p dw (8 * 2 ^ i) tin buf = true) :
    ∀ w ∈ platWidths, splitOk p (8 * 2 ^ i) w = true := by
  have hm := bus_ok b hl hd p dw (8 * 2 ^ i) tin buf hti h
  have hi : i < 8 := by
    apply Nat.lt_of_not_le
    intro hge
    have h8 : 2 ^ 8 ≤ 2 ^ i := Nat.pow_le_pow_right (by decide) hge
    have h256 : 256 ≤ 2 ^ i := by simpa using h8
    cases p <;> simp only [minDramDw] at hm <;> omega
  exact splitOk_small i hi p

/-! ## 3. 读通路的代价项 -/

/-! ### 3.1 面积(`rd_extra_area`)、预算、C_LUTeq -/

/-- 四类资源,单位 = 1/256(装载的面积按多出来的位数 / 256 线性缩放,这样都是整数)。 -/
structure Area where
  lut : Int
  ff : Int
  dsp : Int
  bram : Int
  deriving Repr, Inhabited

def Area.isZero (a : Area) : Bool := a.lut == 0 && a.ff == 0 && a.dsp == 0 && a.bram == 0

def Area.scale (k : Int) (a : Area) : Area := ⟨k * a.lut, k * a.ff, k * a.dsp, k * a.bram⟩
def Area.add (a b : Area) : Area := ⟨a.lut + b.lut, a.ff + b.ff, a.dsp + b.dsp, a.bram + b.bram⟩

/-- 登记表的面积(OOC 实测 / 估计):平台 512(两条 HP 链,`area_512`)、GEMM 加宽每 256 位、卷积加宽每 256 位、
    窄平台 128 / 64 省下来的(负数,`narrow.area_delta`)。 -/
def area512 : Area := ⟨3700, 4000, 0, 16⟩
def areaGemm256 : Area := ⟨1706, 315, 0, 0⟩
def areaConv256 : Area := ⟨320, 340, 0, 0⟩
def areaNarrow : Nat → Area
  | 128 => ⟨-1247, -980, 0, 0⟩
  | 64 => ⟨-1148, -516, 0, 0⟩
  | _ => ⟨0, 0, 0, 0⟩

/-- `rd_extra_area`(× 256)。`mx512` = 选的 MX 档读口 512(它的面积已含两条 HP 链,平台那一项不另加)。 -/
def rdArea256 (r : Rd) (t : Nat) (mx512 : Bool) : Area :=
  if r.bits < 256 then (areaNarrow r.bits).scale 256
  else
    let a0 : Area := if 256 < r.bits && !mx512 then area512.scale 256 else ⟨0, 0, 0, 0⟩
    let ag : Area := if r.gw = 0 then ⟨0, 0, 0, 0⟩ else areaGemm256.scale ((r.gw : Int) - (gemmNative t : Int))
    let ac : Area := areaConv256.scale ((r.cw : Int) - 256)
    (a0.add ag).add ac

/-- 预算加上读通路的面积(`_ub_record` 里那段):面积有一项不为 0 时 LUT / DSP / BRAM 再查一遍(只会由过变不过)。 -/
def fitsRd (b : Board) (p : Prec) (dw : Bool) (c : Cand) (r : Rd) : Bool :=
  let a := rdArea256 r c.1 false
  fits b p dw c.1 c.2.1 (bufArg p c.2.2) &&
  (a.isZero ||
    (decide (100 * (256 * (socLut p dw c.1 c.2.1 : Int) + a.lut) ≤ 85 * 256 * (b.lut : Int)) &&
     decide (256 * (socDsp p c.1 c.2.1 : Int) + a.dsp ≤ 256 * (b.dsp : Int)) &&
     (match socBram4 p dw c.1 c.2.1 (bufArg p c.2.2) with
      | none => true
      | some q => decide (64 * (q : Int) + a.bram ≤ 256 * (b.bram : Int)))))

/-- C_LUTeq × 4 加上读通路的面积:4·LUT + 2·FF + 2086·DSP + 2344·BRAM36(`luteq` 是线性的)。 -/
def luteqDelta4 (a : Area) : Int := (4 * a.lut + 2 * a.ff + 2086 * a.dsp + 2344 * a.bram) / 256

def luteqRd (p : Prec) (dw : Bool) (c : Cand) (r : Rd) : Option Nat :=
  (luteq4 p dw c.1 c.2.1 (bufArg p c.2.2)).map (fun q => ((q : Int) + luteqDelta4 (rdArea256 r c.1 false)).toNat)

/-! ### 3.2 IEEE-754 binary64 的舍入,用整数算(Python 的 `round(浮点)` 那几步) -/

/-- 2 的整数次幂,写成有理数。 -/
def pow2Q (e : Int) : Q := if 0 ≤ e then Q.nat (2 ^ e.toNat) else Q.frac 1 (2 ^ (-e).toNat)

/-- ⌊log₂(n / d)⌋(n, d > 0)。 -/
def flog2 (n d : Nat) : Int :=
  let e0 : Int := (Nat.log2 n : Int) - (Nat.log2 d : Int)
  -- 2^e0 · d ≤ n 吗?不是就减一
  let lhs : Nat := if 0 ≤ e0 then d * 2 ^ e0.toNat else d
  let rhs : Nat := if 0 ≤ e0 then n else n * 2 ^ (-e0).toNat
  if lhs ≤ rhs then e0 else e0 - 1

/-- 正有理数舍到最近的 double(53 位有效数字,就近、平局取偶;不考虑溢出 / 次正规数,这里的数都在 1e-6 … 1e15 之间)。 -/
def fl (x : Q) : Q :=
  if x.num ≤ 0 then x
  else
    let n := x.num.toNat
    let d := x.den
    let e := flog2 n d
    let s : Int := 52 - e
    -- m = round_half_even(n/d · 2^s) ∈ [2^52, 2^53]
    let m := if 0 ≤ s then roundHE (n * 2 ^ s.toNat) d else roundHE n (d * 2 ^ (-s).toNat)
    Q.norm (Q.nat m * pow2Q (-s))

/-- Python `round(x)` 对一个(已经舍成 double 的)非负数:平局取偶。 -/
def pyRound (x : Q) : Nat := if x.num ≤ 0 then 0 else roundHE x.num.toNat x.den

/-- Python 的两个常数:1.18(`stream_alpha`)和 0.06(`equal_port_penalty`),都是 double。 -/
def alphaC : Nat × Nat := (118, 100)
def penC : Nat × Nat := (6, 100)
def fAlpha : Q := fl (Q.frac alphaC.1 alphaC.2)
def fPen : Q := fl (Q.frac penC.1 penC.2)

/-- `platform_only_gain.gemm_wt` = 13 / 1000(卷积那一格是 0)。 -/
def pogGemm : Nat × Nat := (13, 1000)

/-! ### 3.3 延迟 -/

/-- 一层(`Dse.AnyLayer`)在 256 位平台、读通路不加宽时的延迟(`_layer_cost(..., rd=None)["latency"]`),DRAM_DW 任意。 -/
def anyLat (l : AnyLayer) (t tin buf ddw : Nat) (dr : Bool) : Nat :=
  match l with
  | .cnn c => layerLat c t tin buf ddw dr
  | .tf x => tLat x t tin ddw

/-- 一层的 `dma_total`(权重 + 激活 + 输出 + 残差的拍数,`_layer_cost` 的 DMA 那一段),DRAM_DW = ddw。 -/
def cnnDma (l0 : Layer) (t tin buf ddw : Nat) (dr : Bool) : Nat :=
  let l := l0.dep
  let pool := l.kind == .pool
  let h := l.hE
  let w := l.wE
  let ky := l.kyE
  let kx := l.kxE
  let cout := if pool then l.cin else l.cout
  let hout := if pool then ceilDiv h 2 else ceilDiv h l.stride
  let wout := ceilDiv w l.stride
  let cinPad := ceilDiv l.cin tin * tin
  let coutPad := ceilDiv cout t * t
  let convFc := l.kind == .conv || l.kind == .convres || l.kind == .fc
  let wb := if convFc then l.wtBits else 8
  let B := nWtBatch convFc l.avoidLoneTail ky kx cinPad coutPad t buf wb
  let bpb := ddw / 8
  let wt := ceilDiv (ky * kx * coutPad * cinPad * wb) 8
  let act := cinPad * h * w
  let out := coutPad * hout * wout
  ceilDiv wt bpb + ceilDiv act bpb * (if dr then 1 else B) + ceilDiv out bpb +
    (if l.kind == .convres then ceilDiv out bpb else 0)

/-- transformer 一族的 `dma_total`(`_layer_dims` 映射到 cin / cout / h / w;逐元素的激活按 FP16 两字节、没有权重)。 -/
def tfDma (x : TLayer) (t tin buf ddw : Nat) (dr : Bool) : Nat :=
  let bpb := ddw / 8
  -- (cin, cout, h, w, 激活每元素字节, 有权重)
  let g : Nat × Nat × Nat × Nat × Nat × Bool := match x with
    | .proj cin cout tok _ => (cin, cout, tok, 1, 1, true)
    | .mvm _ wi wo _ _ _ _ _ => (wi, wo, 1, 1, 1, true)
    | .softmax tok _ _ => (tok, tok, tok, 1, 1, true)
    | .ln tok ch => (ch, ch, tok, 1, 1, true)
    | .elem cin h w _ _ => (cin, cin, h, w, 2, false)
    | .skip => (0, 0, 0, 0, 0, false)
  match x with
  | .skip => 0
  | _ =>
    let (cin, cout, h, w, ab, hasWt) := g
    let cinPad := ceilDiv cin tin * tin
    let coutPad := ceilDiv cout t * t
    let wt := if hasWt then coutPad * cinPad else 0
    let B := nWtBatch false false 1 1 cinPad (if hasWt then coutPad else 0) t buf
    ceilDiv wt bpb + ceilDiv (cinPad * h * w * ab) bpb * (if dr then 1 else B) + ceilDiv (coutPad * h * w) bpb

def dmaTot (l : AnyLayer) (t tin buf ddw : Nat) (dr : Bool) : Nat :=
  match l with
  | .cnn c => cnnDma c t tin buf ddw dr
  | .tf x => tfDma x t tin buf ddw dr

/-- 这一层的算子口一拍几位(`layer_port_bits`):INT8 一族 8·Tout,FP16 一族 16·Tout。 -/
def portBits (l : AnyLayer) (t : Nat) : Nat :=
  match l with
  | .cnn _ => 8 * t
  | .tf _ => 16 * t

/-- 流式引擎(`_STREAM_TYPES`:逐元素 / LN / softmax)。 -/
def isStream : AnyLayer → Bool
  | .tf (.softmax ..) => true
  | .tf (.ln ..) => true
  | .tf (.elem ..) => true
  | _ => false

/-- `rd_wt_scale`(精确有理数):有效位宽 eff = min(平台, 装载);eff > 256 时按「每字节 = 传输 + 每笔延迟」只缩传输那一半
    (cal = 这条流标定的有效带宽 B/拍);平台 512 而有效位宽 ≤ 256 时 × (1 + platform_only_gain)(GEMM 0.013、卷积 0)。 -/
def wtScale (r : Rd) (gemmOp : Bool) (t : Nat) (cal : Q) : Q :=
  let intake := if gemmOp then (if r.gw = 0 then gemmNative t else r.gw) else r.cw
  let eff := min r.bits intake
  let s : Q :=
    if 256 < eff then
      let k := Q.frac eff 256
      let t0 := 1 / cal
      let lat := Q.max 0 (t0 - Q.frac 1 32)
      t0 / (1 / (32 * k) + lat)
    else 1
  if 256 < r.bits ∧ eff ≤ 256 then (if gemmOp then s * Q.frac (pogGemm.2 + pogGemm.1) pogGemm.2 else s) else s

/-- 卷积两条权重流(第一次装 21.5 B/拍、复用时 34 / 26 B/拍)的带宽倍数。 -/
def wsConv (r : Rd) (t tin : Nat) : Q × Q :=
  (wtScale r false t (Q.frac 43 2), wtScale r false t (if 64 ≤ tin then 26 else 34))

/-- 投影在加宽读通路上(`_compute_proj` 的 rd 分支,DRAM_DW 256):只有权重那份字节的带宽 × wtScale;
    有效装载 < 256 位时还有升宽转换器那一项。 -/
def projRd (cin cout tok t tin : Nat) (r : Rd) : Nat :=
  let cp := ceilDiv cin tin * tin
  let op := ceilDiv cout t * t
  let mac := tok * cp * op
  let byt := 2 * (cp * op + tok * (cp + op))
  let wb := 2 * cp * op
  let ws := wtScale r true t (Q.frac 51 2)
  let eff := min r.bits (if r.gw = 0 then gemmNative t else r.gw)
  let bwc : Q := Q.nat wb / (Q.frac 51 2 * ws) + Q.nat (byt - wb) / Q.frac 51 2
  let up := if eff < 256 then upsize byt (eff / 16) 256 else 0
  (Q.max (Q.max (Q.frac (mac * 100) (t * tin * 87)) bwc) (Q.nat up)).floor.toNat

/-- 平台 ≥ 256 位时一层的延迟:读通路是今天那套就和 `Dse.lean` 一样;否则卷积 / fc 的两条权重流带宽 × wsConv,投影换 projRd,
    别的层和读通路无关。 -/
def latWide (l : AnyLayer) (t tin buf : Nat) (r : Rd) (dr : Bool) : Nat :=
  if r = rdDefault then anyLat l t tin buf 256 dr
  else
    match l with
    | .cnn c => layerLat c t tin buf 256 dr (some (wsConv r t tin))
    | .tf (.proj cin cout tok rm) => max (projRd cin cout tok t tin r) (Nat.log2 tin + 9) + splitAdd (.proj cin cout tok rm) t
    | .tf x => tLat x t tin 256

/-- `layer_cost(layer, …, dram_dw = 256, reuse, rd)["latency"]`,激活驻留 = dr。
    · 平台比这一层的算子口窄:按 DRAM_DW = 平台位宽重算(c),再保证不比「256 位时的拍数 + 多搬的拍数」快;
      流式引擎再取 round(c0·(1 + α·(口 / 平台 − 1))),别的取 round(c0·dn / d0)(d0 > c0 时)或 dn;
    · 平台不窄于口、但比 256 窄,且不到口的两倍:× (1 + 0.06·min(1, dma / 拍数)) 取 round;
    · 平台 ≥ 256:`latWide`。浮点那几步都过 `fl`(和 Python 的 double 逐位相同)。 -/
def latRd (l : AnyLayer) (t tin buf : Nat) (r : Rd) (dr : Bool) : Nat :=
  if r.bits < 256 then
    let port := portBits l t
    if r.bits < port then
      let c0 := anyLat l t tin buf 256 dr
      let cn := anyLat l t tin buf r.bits dr
      let d0 := dmaTot l t tin buf 256 dr
      let dn := dmaTot l t tin buf r.bits dr
      if 0 < d0 ∧ 0 < dn then
        if isStream l then
          let rr := fl (Q.frac port r.bits)
          let f := fl (1 + fl (fAlpha * (rr - 1)))
          max cn (max (c0 + dn - d0) (pyRound (fl (Q.nat c0 * f))))
        else
          max cn (if d0 ≤ c0 then dn else pyRound (fl (fl (Q.nat c0 * Q.nat dn) / Q.nat d0)))
      else cn
    else
      let c := anyLat l t tin buf 256 dr
      if r.bits < 2 * port ∧ 0 < c then
        let d := dmaTot l t tin buf 256 dr
        let fr := Q.min 1 (fl (Q.frac d c))
        if 0 < d then pyRound (fl (Q.nat c * fl (1 + fl (fPen * fr)))) else c
      else c
  else latWide l t tin buf r dr

/-- `_Evaluator._lc`:四种复用里取最快(只有激活驻留影响延迟)。 -/
def layerBestRd (l : AnyLayer) (t tin buf : Nat) (r : Rd) : Nat :=
  min (latRd l t tin buf r false) (latRd l t tin buf r true)

/-- 目标 = 层表走一遍,在 (候选, 读通路) 上。 -/
def netCostRd (ls : List AnyLayer) (x : Cand × Rd) : Nat :=
  ls.foldl (fun acc l => acc + layerBestRd l x.1.1 x.1.2.1 x.1.2.2 x.2) 0

/-! ## 4. 两段合起来(`unified_best` + `_rd_pick`,目标 = 层表走一遍、精度方案只有一个、没有 MX 的模型) -/

/-- 候选:第一段的 (Tout, Tin, 缓存)(`Dse.cands`,次序同 Python)× 这一档的读通路选项,过读通路合法性和带读通路面积的预算。 -/
def recs2 (b : Board) (p : Prec) (dw tun : Bool) (mi : MInfo) (legal : MInfo → Nat → Rd → Bool) : List (Cand × Rd) :=
  (cands b p dw tun).flatMap (fun c =>
    ((rdOptions mi c.1).filter (fun r => legal mi c.1 r && fitsRd b p dw c r)).map (fun r => (c, r)))

/-- 两段选择:`legal` = `rdLegal`(缺省选型)或 `rdLegalAll`(报告里「不管本树建不建得出来」那一条)。 -/
def unified2 (b : Board) (p : Prec) (dw tun : Bool) (mi : MInfo) (legal : MInfo → Nat → Rd → Bool)
    (value : Cand × Rd → Nat) : Option (Cand × Rd) :=
  pick mgNum mgDen platWidths (fun x => x.2.bits) value (fun x => luteqRd p dw x.1 x.2) (recs2 b p dw tun mi legal)

theorem mem_recs2 (b : Board) (p : Prec) (dw tun : Bool) (mi : MInfo) (legal : MInfo → Nat → Rd → Bool)
    (x : Cand × Rd) : x ∈ recs2 b p dw tun mi legal ↔
      x.1 ∈ cands b p dw tun ∧ x.2 ∈ rdOptions mi x.1.1 ∧ legal mi x.1.1 x.2 = true ∧ fitsRd b p dw x.1 x.2 = true := by
  rcases x with ⟨c, r⟩
  simp only [recs2, List.mem_flatMap, List.mem_map, List.mem_filter, Bool.and_eq_true, Prod.mk.injEq]
  constructor
  · rintro ⟨c', hc', r', ⟨hr', hl, hf⟩, rfl, rfl⟩
    exact ⟨hc', hr', hl, hf⟩
  · rintro ⟨hc, hr, hl, hf⟩
    exact ⟨c, hc, r, ⟨hr, hl, hf⟩, rfl, rfl⟩

/-- 整个空间:二次幂档位 8·2^i(i < 10)× 该档允许的 Tin × 缓存档 × 这一档的读通路选项,放得下(含读通路面积)、读通路合法。 -/
def InSpace (b : Board) (p : Prec) (dw tun : Bool) (mi : MInfo) (legal : MInfo → Nat → Rd → Bool) (x : Cand × Rd) : Prop :=
  ∃ i, i < 10 ∧ x.1.1 = 8 * 2 ^ i ∧ x.1.2.1 ∈ tinsOf tun x.1.1 ∧ x.1.2.2 ∈ bufsOf p ∧
    fits b p dw x.1.1 x.1.2.1 (bufArg p x.1.2.2) = true ∧ x.2 ∈ rdOptions mi x.1.1 ∧
    legal mi x.1.1 x.2 = true ∧ fitsRd b p dw x.1 x.2 = true

/-- ★完备:整个空间里的每一点都在候选里(不只是枚举到的档)。 -/
theorem recs2_complete (b : Board) (hb : BramRoomy b) (p : Prec) (dw tun : Bool) (hr : Realizable p dw) (mi : MInfo)
    (legal : MInfo → Nat → Rd → Bool) (x : Cand × Rd) (h : InSpace b p dw tun mi legal x) :
    x ∈ recs2 b p dw tun mi legal := by
  obtain ⟨i, hi, ht, hti, hbuf, hf, hro, hl, hfr⟩ := h
  rcases x with ⟨⟨t, ti, buf⟩, r⟩
  simp only at ht hti hbuf hf hro hl hfr
  subst ht
  exact (mem_recs2 b p dw tun mi legal _).2
    ⟨cands_complete b hb p dw tun hr i ti buf hi hti hbuf hf, hro, hl, hfr⟩

theorem recs2_sound (b : Board) (p : Prec) (dw tun : Bool) (mi : MInfo) (legal : MInfo → Nat → Rd → Bool)
    (x : Cand × Rd) (h : x ∈ recs2 b p dw tun mi legal) : InSpace b p dw tun mi legal x := by
  obtain ⟨hc, hro, hl, hfr⟩ := (mem_recs2 b p dw tun mi legal x).1 h
  obtain ⟨hf, ⟨i, hi, ht⟩, hti, hbuf⟩ := cands_sound b p dw tun x.1 hc
  exact ⟨i, hi, ht, hti, hbuf, hf, hro, hl, hfr⟩

theorem recs2_width (b : Board) (p : Prec) (dw tun : Bool) (mi : MInfo) (x : Cand × Rd)
    (legal : MInfo → Nat → Rd → Bool) (hleg : ∀ t r, legal mi t r = true → r.bits ∈ platWidths)
    (h : x ∈ recs2 b p dw tun mi legal) : x.2.bits ∈ platWidths := by
  exact hleg _ _ ((mem_recs2 b p dw tun mi legal x).1 h).2.2.1

/-- ★★两段选择正确(对任意代价函数 `value`;`legal` 是 `rdLegal` 或 `rdLegalAll`):
    (a) 选出来的在空间里:放得下(含读通路面积)、档位 / Tin / 缓存合法、读通路是这一档的选项且合法;
    (b) 它的目标值 ≤ (1 + δ) × 空间里任何一点的目标值;
    (c) 空间里比它窄的平台位宽,没有一点在全体最好的 (1 + δ) 倍以内;
    (s1) 在它自己那个平台位宽里,空间中没有一点按 (目标值, C_LUTeq) 严格比它好。 -/
theorem unified2_spec (b : Board) (hb : BramRoomy b) (p : Prec) (dw tun : Bool) (hr : Realizable p dw) (mi : MInfo)
    (legal : MInfo → Nat → Rd → Bool) (hleg : ∀ t r, legal mi t r = true → r.bits ∈ platWidths)
    (value : Cand × Rd → Nat) (x : Cand × Rd) (h : unified2 b p dw tun mi legal value = some x) :
    InSpace b p dw tun mi legal x ∧
    (∀ y, InSpace b p dw tun mi legal y → value x * mgDen ≤ value y * (mgDen + mgNum)) ∧
    (∀ z, InSpace b p dw tun mi legal z → z.2.bits < x.2.bits →
      ∃ y, InSpace b p dw tun mi legal y ∧ (∀ w, InSpace b p dw tun mi legal w → value y ≤ value w) ∧
        value y * (mgDen + mgNum) < value z * mgDen) ∧
    (∀ z, InSpace b p dw tun mi legal z → z.2.bits = x.2.bits →
      keyLt (value z, luteqRd p dw z.1 z.2) (value x, luteqRd p dw x.1 x.2) = false) := by
  have hmem := pick_mem _ _ _ _ _ _ _ x h
  refine ⟨recs2_sound b p dw tun mi legal x hmem, ?_, ?_, ?_⟩
  · intro y hy
    exact pick_within _ _ _ _ _ _ _ x h y (recs2_complete b hb p dw tun hr mi legal y hy)
  · intro z hz hlt
    have hzm := recs2_complete b hb p dw tun hr mi legal z hz
    obtain ⟨y, hy, hmin, hv⟩ := pick_narrowest _ _ _ _ _ _ _ x platWidths_sorted h z hzm
      (recs2_width b p dw tun mi z legal hleg hzm) hlt
    exact ⟨y, recs2_sound b p dw tun mi legal y hy,
      fun w hw => hmin w (recs2_complete b hb p dw tun hr mi legal w hw), hv⟩
  · intro z hz heq
    exact pick_first _ _ _ _ _ _ _ x h z (recs2_complete b hb p dw tun hr mi legal z hz) heq

/-- 有一点在空间里就一定选得出来。 -/
theorem unified2_some (b : Board) (hb : BramRoomy b) (p : Prec) (dw tun : Bool) (hr : Realizable p dw) (mi : MInfo)
    (legal : MInfo → Nat → Rd → Bool) (hleg : ∀ t r, legal mi t r = true → r.bits ∈ platWidths)
    (value : Cand × Rd → Nat) (y : Cand × Rd) (hy : InSpace b p dw tun mi legal y) :
    (unified2 b p dw tun mi legal value).isSome := by
  apply pick_some
  · exact List.ne_nil_of_mem (recs2_complete b hb p dw tun hr mi legal y hy)
  · intro z hz; exact recs2_width b p dw tun mi z legal hleg hz

theorem rdLegal_widths (mi : MInfo) : ∀ t r, rdLegal mi t r = true → r.bits ∈ platWidths := by
  intro t r h
  simp only [rdLegal, Bool.and_eq_true] at h
  exact of_decide_eq_true h.1.1

theorem rdLegalAll_widths (mi : MInfo) : ∀ t r, rdLegalAll mi t r = true → r.bits ∈ platWidths := by
  intro t r h
  simp only [rdLegalAll, Bool.and_eq_true] at h
  exact of_decide_eq_true h.1

/-- ★选出来的满足定理前提 `array.read_half`(`splitOk`;Premises.lean 的 `splitOk_pReadSplit` 把它接到登记表的谓词上),
    且读通路的排除规则都成立(`not_with_depthwise`、加宽装载的形状)。 -/
theorem unified2_premise (b : Board) (p : Prec) (dw tun : Bool) (mi : MInfo) (value : Cand × Rd → Nat) (x : Cand × Rd)
    (h : unified2 b p dw tun mi rdLegal value = some x) :
    splitOk mi.prec x.1.1 x.2.bits = true ∧ (mi.dw = true → x.2.cw ≤ 256) ∧
    (x.2.gw ≠ 0 → x.1.1 = 16 ∧ x.2.bits = 512) ∧ (256 < x.2.cw → x.1.1 = 32 ∧ x.2.bits = 512 ∧ mi.dw = false) := by
  have hl := ((mem_recs2 b p dw tun mi rdLegal x).1 (pick_mem _ _ _ _ _ _ _ x h)).2.2.1
  refine ⟨?_, fun hd => legal_not_with_depthwise mi _ _ hd hl, legal_wide_shape mi _ _ hl⟩
  simp only [rdLegal, Bool.and_eq_true] at hl
  exact hl.2

/-- 编出来的检查程序先把每条候选的目标值算好再选(`pick` 里会反复取同一条的目标值);这和 `unified2` 是同一个结果。 -/
theorem argminFirst_map {α β : Type} (f : α → β) (key : α → Key) (key' : β → Key) (hk : ∀ x, key' (f x) = key x) :
    ∀ l : List α, argminFirst key' (l.map f) = (argminFirst key l).map f
  | [] => rfl
  | x :: xs => by
      simp only [List.map_cons, argminFirst, argminFirst_map f key key' hk xs]
      cases argminFirst key xs with
      | none => rfl
      | some y => simp only [Option.map_some, hk]; split <;> rfl

theorem minVal_map {α β : Type} (f : α → β) (val : α → Nat) (val' : β → Nat) (hv : ∀ x, val' (f x) = val x) :
    ∀ l : List α, minVal val' (l.map f) = minVal val l
  | [] => rfl
  | x :: xs => by simp only [List.map_cons, minVal, minVal_map f val val' hv xs, hv]

theorem pick_map {α β : Type} (dn dd : Nat) (ws : List Nat) (f : α → β) (wid val : α → Nat) (tb : α → Option Nat)
    (wid' val' : β → Nat) (tb' : β → Option Nat) (hw : ∀ x, wid' (f x) = wid x) (hv : ∀ x, val' (f x) = val x)
    (ht : ∀ x, tb' (f x) = tb x) (l : List α) :
    pick dn dd ws wid' val' tb' (l.map f) = (pick dn dd ws wid val tb l).map f := by
  have hb : ∀ w, bestIn wid' val' tb' (l.map f) w = (bestIn wid val tb l w).map f := by
    intro w
    unfold bestIn
    rw [List.filter_map]
    have : (fun r => wid' r == w) ∘ f = (fun r => wid r == w) := by funext x; simp [hw]
    rw [this]
    exact argminFirst_map f _ _ (fun x => by simp [hv, ht])  _
  have hs : ∀ top ws', scan dn dd wid' val' tb' (l.map f) top ws' = (scan dn dd wid val tb l top ws').map f := by
    intro top ws'
    induction ws' with
    | nil => rfl
    | cons w ws ih =>
      simp only [scan, hb w]
      cases bestIn wid val tb l w with
      | none => exact ih
      | some r => simp only [Option.map_some, hv]; split <;> simp [ih]
  unfold pick
  rw [minVal_map f val val' hv l]
  cases minVal val l with
  | none => rfl
  | some top => exact hs top ws

/-- ★`i8ref dse-check` 的 V / W 行跑的就是 `unified2`:先把 (候选, 目标值) 配好对再 `pick`,结果去掉目标值 = `unified2`。 -/
theorem unified2_eval (b : Board) (p : Prec) (dw tun : Bool) (mi : MInfo) (legal : MInfo → Nat → Rd → Bool)
    (value : Cand × Rd → Nat) :
    (pick mgNum mgDen platWidths (fun y : (Cand × Rd) × Nat => y.1.2.bits) (fun y => y.2)
      (fun y => luteqRd p dw y.1.1 y.1.2) ((recs2 b p dw tun mi legal).map (fun x => (x, value x)))).map Prod.fst
    = unified2 b p dw tun mi legal value := by
  rw [pick_map mgNum mgDen platWidths (fun x => (x, value x)) (fun x : Cand × Rd => x.2.bits) value
    (fun x => luteqRd p dw x.1 x.2) _ _ _ (fun _ => rfl) (fun _ => rfl) (fun _ => rfl)]
  unfold unified2
  cases pick mgNum mgDen platWidths (fun x : Cand × Rd => x.2.bits) value (fun x => luteqRd p dw x.1 x.2)
    (recs2 b p dw tun mi legal) <;> rfl

/-- `models/platform_rd.json` 里这里抄了的值(`formal/dse/dse_dump.py` 的 R 行);改了登记表,`dse-check` 就报这一行对不上。 -/
def decStr (n d : Nat) : String :=
  let digits := (toString d).length - 1
  let fr := toString (n % d)
  let fr := String.ofList (List.replicate (digits - fr.length) '0') ++ fr
  let fr := (fr.toList.reverse.dropWhile (· == '0')).reverse
  toString (n / d) ++ "." ++ (if fr.isEmpty then "0" else String.ofList fr)

def areaStr (a : Area) : String := s!"{a.lut},{a.ff},{a.dsp},{a.bram}"

def registryLine : String :=
  " ".intercalate [
    "R", "mg=" ++ decStr mgNum mgDen, "plat=" ++ ",".intercalate (platWidths.map toString),
    "a512=" ++ areaStr area512, "gemm=" ++ areaStr areaGemm256, "conv=" ++ areaStr areaConv256,
    "n128=" ++ areaStr (areaNarrow 128), "n64=" ++ areaStr (areaNarrow 64),
    "pog=" ++ decStr pogGemm.1 pogGemm.2 ++ ",0.0", "alpha=" ++ decStr alphaC.1 alphaC.2, "pen=" ++ decStr penC.1 penC.2,
    "gemm_rows=1,2", "conv_ch=256,512",
    s!"gemm_at={gemmAtTout}/{wideAtPlat}", s!"conv_at={convAtTout}/{wideAtPlat}",
    "conv_nodw=1", "generic=0", "intree=1,1", "pick=1,1", "narrow=1,1", "split=1", "ports=1,1,1,2"]

/-! ## 5. 表驱动的选择(改进清单第 32 条:Python 只出代价表,选择由 Lean 编出来的程序做) -/

/-- 表里的一条候选(`unified_best` 的一条记录):`idx` = 在 Python 记录表里的序号;value / luteq4 / budgetOk 是 Python 算的
    目标值、C_LUTeq × 4(含读通路面积)、预算(含读通路面积);overTier = 第一档放不下的那一档(只记录);
    calibrated / fmtOk = MX 档标定过、精度方案的格式面积有数。读通路的合法性由 Lean 自己判(`rdLegal` / `mxOk`)。 -/
structure TRec where
  idx : Nat
  tout : Nat
  tin : Nat
  buf : Nat
  cand : Nat
  tier : Option Nat
  usesMx : Bool
  mxRd : Nat
  rd : Rd
  value : Nat
  luteq4 : Option Nat
  budgetOk : Bool
  overTier : Bool
  calibrated : Bool
  fmtOk : Bool
  deriving Repr, Inhabited

/-- `selectable`(all = false)/ `sel_all`(all = true)。 -/
def tLegal (mi : MInfo) (all : Bool) (r : TRec) : Bool :=
  r.budgetOk && !r.overTier && r.calibrated && r.fmtOk && mxOk r.usesMx r.mxRd r.rd &&
    (if all then rdLegalAll mi r.tout r.rd else rdLegal mi r.tout r.rd)

def tableSelect (mi : MInfo) (all : Bool) (rs : List TRec) : Option TRec :=
  pick mgNum mgDen platWidths (fun r => r.rd.bits) (fun r => r.value) (fun r => r.luteq4) (rs.filter (tLegal mi all))

/-- `dse_to_build.pick_rd(model, tout, mx, tin)`:DSE 的最好方案阵列不是 tout → 今天的 256;阵列 / MX 和要建的不一样时,
    在 (tout, tin)(mx = False 时只看不用 MX 的)那一档的合法记录里按同一条规矩重选。 -/
def tablePickRd (mi : MInfo) (rs : List TRec) (tout : Nat) (tin : Option Nat) (mxFalse : Bool) : Rd :=
  match tableSelect mi false rs with
  | none => rdDefault
  | some ub =>
    if ub.tout ≠ tout then rdDefault
    else
      let ti := tin.getD ub.tin
      if (mxFalse && ub.tier.isSome) || ti != ub.tin then
        let sub := rs.filter (fun r => r.tout == tout && r.tin == ti && (!mxFalse || r.tier.isNone))
        match tableSelect mi false sub with
        | some r => r.rd
        | none => rdDefault
      else ub.rd

/-- ★表驱动的选择满足 §1 的全部性质:返回的是一条合法记录;它的目标值 ≤ (1 + δ) × 每条合法记录;
    更窄的合法位宽没有一条在全体最好的 (1 + δ) 倍以内;在自己的位宽里字典序最小;读通路满足 `array.read_half`。 -/
theorem tableSelect_spec (mi : MInfo) (all : Bool) (rs : List TRec) (r : TRec) (h : tableSelect mi all rs = some r) :
    r ∈ rs ∧ tLegal mi all r = true ∧ splitOk mi.prec r.tout r.rd.bits = true ∧
    (∀ z ∈ rs, tLegal mi all z = true → r.value * mgDen ≤ z.value * (mgDen + mgNum)) ∧
    (∀ z ∈ rs, tLegal mi all z = true → z.rd.bits < r.rd.bits →
      ∃ y ∈ rs, tLegal mi all y = true ∧ y.value * (mgDen + mgNum) < z.value * mgDen) ∧
    (∀ z ∈ rs, tLegal mi all z = true → z.rd.bits = r.rd.bits →
      keyLt (z.value, z.luteq4) (r.value, r.luteq4) = false) := by
  unfold tableSelect at h
  have hm := pick_mem _ _ _ _ _ _ _ r h
  rw [List.mem_filter] at hm
  have hsplit : splitOk mi.prec r.tout r.rd.bits = true := by
    have := hm.2
    simp only [tLegal, Bool.and_eq_true] at this
    cases all <;> simp only [Bool.false_eq_true, ↓reduceIte, rdLegal, rdLegalAll, Bool.and_eq_true] at this
    · exact this.2.2
    · exact this.2.2
  refine ⟨hm.1, hm.2, hsplit, ?_, ?_, ?_⟩
  · intro z hz hl
    exact pick_within _ _ _ _ _ _ _ r h z (List.mem_filter.2 ⟨hz, hl⟩)
  · intro z hz hl hlt
    have hw : z.rd.bits ∈ platWidths := by
      have := hl
      simp only [tLegal, Bool.and_eq_true] at this
      cases all <;> simp only [Bool.false_eq_true, ↓reduceIte, rdLegal, rdLegalAll, Bool.and_eq_true] at this
      · exact of_decide_eq_true this.2.1.1
      · exact of_decide_eq_true this.2.1
    obtain ⟨y, hy, _, hv⟩ := pick_narrowest _ _ _ _ _ _ _ r platWidths_sorted h z (List.mem_filter.2 ⟨hz, hl⟩) hw hlt
    exact ⟨y, (List.mem_filter.1 hy).1, (List.mem_filter.1 hy).2, hv⟩
  · intro z hz hl heq
    exact pick_first _ _ _ _ _ _ _ r h z (List.mem_filter.2 ⟨hz, hl⟩) heq

end DseRd
end Aivado
