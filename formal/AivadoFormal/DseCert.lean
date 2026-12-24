import AivadoFormal.DseRd
import AivadoFormal.Premises

/-!
# DseCert —— DSE 选择证书的独立检查(改进清单 §22 第 51 条:DSE → 证书 → 独立检查 → 生成)

`models/selection_cert.py` 在每次由 DSE 选硬件的生成里写一份选择证书(`selection_certificate.json` + 候选表
`model/selection_table.txt`)。这里是 Lean 这边:**不拿 Python 的候选表当真**,自己

1. 枚举形式化的定义域 `domain`:Tout 档(按板子预算,`Dse.tiers`;Transformer 一族再加第一档放不下的那一档,只记录)×
   该档允许的 Tin × 缓存档 × 精度方案(只留登记表 layer:conv 各项 —— `conv.acc32`、`conv.wt_group` —— 在每个卷积 / fc 层上
   都成立的,`regOk`;2026-12-10 起)× 这一档的读通路选项(`rdOptions`),次序同 Python 的循环;
   候选表的键必须**逐条等于**它(不缺、不多、不重、次序相同);
2. 对每一点自己算记录 `derive`:目标值(`netCostRd`,层表走一遍;INT4 权重档按层的权重位宽)、C_LUTeq(`luteqRd`)、
   预算(`fitsRd`,含读通路面积)、第一档放不下(`overTier`);合法性(`tLegal`:`rd_in_tree` / `rd_default_ok` /
   `array.read_half` / MX 搭配)也由 Lean 判。候选表里的这些字段必须和 Lean 算的逐项相等;
3. 在**自己算的**记录上重做两段选择(`tableSelect`)和 `dse_to_build.pick_rd`(`tablePickRd`),再算生成用的阵列
   (`pickArr` = `dse_to_build.pick`)和缓存(`pickBuf` = `dse_to_build.pick_buffer`),和证书里声称的比。

信任(不重算)的:层表本身(`net.json` → L 行,和 `dse-check` 同一个导出)、精度方案的提取(K 行:几个方案、每层的权重位宽、
格式面积有没有量过)、目标函数的种类(O 行)。没有建模的(MX 档、decode / 请求目标、没建模的层)只做「选择 + 读通路合法性」,
覆盖级别记 `selection-only`;严格模式(`aivado generate --strict-assurance`)只接受 `full`。

定理:`mem_domain`(定义域是什么)、`domain_complete`(`DseRd.unified2_spec` 那个空间 `InSpace` 里的每一点,
配上每个满足登记表 layer:conv 各项的精度方案,都在定义域里)、`domain_registry` / `domain_wtGroup`(定义域里每一点,
每个卷积 / fc 层上登记表 layer:conv 的谓词都为真 —— 谓词就是 `Premise.registry` 里的那几项,不另写式子)、`derived_keys`(Lean 自己的记录正好覆盖定义域)、`cert_within` / `cert_narrowest`
(在 Lean 自己的记录上选出来的,对定义域里每一个合法点满足 (1 + δ) 和「更窄的不在 δ 以内」)、`cert_space`(合起来:
对 `InSpace` 里每一点、每个精度方案)。
-/

namespace Aivado
namespace DseCert
open Dse DseRd

/-! ## 1. 层表的一行(L 行,`formal/dse/dse_dump.py` 的 `layer_row`;`dse-check` 和 `dsecert` 共用) -/

def rowKind : Nat → Option LKind
  | 0 => some .conv
  | 1 => some .convres
  | 2 => some .fc
  | 3 => some .pool
  | 4 => some .dw
  | _ => none

/-- 一条 L 行 → 层;`none` = 没建模的层。 -/
def layerOfRow (ws : List String) : Option AnyLayer :=
  let a : Array Nat := (ws.drop 1).toArray.map (fun x => x.toNat?.getD 0)
  let str (i : Nat) : String := let s := ws.getD i "-"; if s == "-" then "" else s
  match a[0]! with
  | 5 => some (.tf (.proj a[1]! a[2]! a[3]! a[4]!))
  | 6 => some (.tf (.mvm a[1]! a[2]! a[3]! (a[4]! == 1) a[5]! a[6]! a[7]! a[8]!))
  | 7 => some (.tf (.softmax a[1]! a[2]! a[3]!))
  | 8 => some (.tf (.ln a[1]! a[2]!))
  | 10 => some (.tf (.elem a[1]! a[2]! a[3]! (str 5) (str 6)))
  | 11 => some (.tf .skip)
  | k =>
    match rowKind k with
    | some kd => some (.cnn { kind := kd, cin := a[1]!, cout := a[2]!, h := a[3]!, w := a[4]!, ky := a[5]!, kx := a[6]!,
                              stride := a[7]!, im2col := a[8]! == 1, pack := a[9]!,
                              avoidLoneTail := a[10]! == 1 })
    | none => none

/-! ## 2. 定义域 -/

/-- 定义域的一点:(Tout, Tin, 缓存, 精度方案号, 读通路)。 -/
abbrev Key := Nat × Nat × Nat × Nat × Rd

/-- 精度方案的一项(K 行,Python 的精度方案提取,**信任**):每层的权重位宽(和层表同序;8 = INT8,4 = int4w)、
    这个方案用到的格式面积量过没有(`_formats_area_ok`)。 -/
structure CandInfo where
  wbs : List Nat
  fmtOk : Bool
  deriving Repr, Inhabited

/-- 按精度方案给卷积 / fc 层带上权重位宽(`_Evaluator._lc` 的 `wt_bits`)。 -/
def withWb (ls : List AnyLayer) (wbs : List Nat) : List AnyLayer :=
  (ls.zip (wbs ++ List.replicate (ls.length - wbs.length) 8)).map (fun (l, wb) =>
    match l with
    | .cnn c => .cnn { c with wtBits := wb }
    | .tf x => .tf x)

/-- 登记表 layer:conv 作用域的配置环境(`models/premise_check.py` 的 `layer_envs`):部署的形状(`Layer.dep`;fc 的核按 1,
    `kyE` / `kxE`)、候选的 Tout / Tin / 权重缓存(字节)、这一层在这个精度方案下的权重位宽(K 行)。 -/
def convEnv (l : Layer) (t ti buf : Nat) : Premise.Env := fun s =>
  if s = "cin" then l.dep.cin else if s = "ky" then l.dep.kyE else if s = "kx" then l.dep.kxE
  else if s = "tout" then t else if s = "tin" then ti else if s = "wt_buf" then buf
  else if s = "wt_bits" then l.wtBits else 0

/-- 这一层上,登记表里作用域是 layer:conv 的每一项(`Premise.registry`,和 models/premises.json 同一张表)的谓词都为真。 -/
def layerConvOk (l : Layer) (t ti buf : Nat) : Bool :=
  Premise.registry.all (fun e => e.scope != "layer:conv" ||
    match e.pred with
    | some q => q.eval (convEnv l t ti buf)
    | none => true)

/-- 有 layer:conv 环境的层(`layer_envs`:conv / convres / fc,depthwise 不算;只在 INT8 模型上建)。 -/
def isConvLayer (l : Layer) : Bool := l.kind == .conv || l.kind == .convres || l.kind == .fc

/-- 候选 (Tout, Tin, 缓存) 配精度方案的每层权重位宽 wbs:INT8 模型的每个卷积 / fc 层都过登记表 layer:conv 的各项
    (= Python `dse.unified_best` 里 `premise_check.dse_candidate_violations` 为空)。FP16 模型没有 layer:conv 环境。 -/
def regOk (p : Prec) (ls : List AnyLayer) (wbs : List Nat) (t ti buf : Nat) : Bool :=
  p != .int8 || (withWb ls wbs).all (fun l =>
    match l with
    | .cnn c => !isConvLayer c || layerConvOk c t ti buf
    | .tf _ => true)

/-- `unified_best` 走的 Tout:放得下的档(`tout_tiers`),Transformer 一族(层表有 token)再加第一档放不下的那一档(只记录)。 -/
def toutsDom (b : Board) (p : Prec) (dw withOver : Bool) : List Nat :=
  (tiers (fun t => fits b p dw t t none)).1 ++
    (if withOver then (tiers (fun t => fits b p dw t t none)).2.toList else [])

/-- 定义域:精度方案那一层只留 `regOk` 的(Python 在同一处 `continue`),其余同以前。`ls` / `cs` = L 行 / K 行。 -/
def domain (b : Board) (p : Prec) (dw tun withOver : Bool) (mi : MInfo) (nc : Nat) (ls : List AnyLayer)
    (cs : List CandInfo) : List Key :=
  (toutsDom b p dw withOver).flatMap (fun t =>
    (tinsOf tun t).flatMap (fun ti =>
      (bufsOf p).flatMap (fun buf =>
        ((List.range nc).filter (fun c => regOk p ls (cs.getD c default).wbs t ti buf)).flatMap (fun c =>
          (rdOptions mi t).map (fun r => (t, ti, buf, c, r))))))

theorem mem_domain (b : Board) (p : Prec) (dw tun wo : Bool) (mi : MInfo) (nc : Nat) (ls : List AnyLayer)
    (cs : List CandInfo) (k : Key) :
    k ∈ domain b p dw tun wo mi nc ls cs ↔
      k.1 ∈ toutsDom b p dw wo ∧ k.2.1 ∈ tinsOf tun k.1 ∧ k.2.2.1 ∈ bufsOf p ∧ k.2.2.2.1 < nc ∧
        regOk p ls (cs.getD k.2.2.2.1 default).wbs k.1 k.2.1 k.2.2.1 = true ∧ k.2.2.2.2 ∈ rdOptions mi k.1 := by
  rcases k with ⟨t, ti, buf, c, r⟩
  simp only [domain, List.mem_flatMap, List.mem_map, List.mem_filter, List.mem_range, Prod.mk.injEq]
  constructor
  · rintro ⟨t', ht, ti', hti, buf', hbuf, c', ⟨hc, hreg⟩, r', hr, rfl, rfl, rfl, rfl, rfl⟩
    exact ⟨ht, hti, hbuf, hc, hreg, hr⟩
  · rintro ⟨ht, hti, hbuf, hc, hreg, hr⟩
    exact ⟨t, ht, ti, hti, buf, hbuf, c, ⟨hc, hreg⟩, r, hr, rfl, rfl, rfl, rfl, rfl⟩

/-- ★定义域里的每一点:INT8 模型的每个卷积 / fc 层(按这个精度方案的权重位宽)上,登记表里作用域是 layer:conv 的
    每一项的谓词都为真。谓词就是 `Premise.registry` 里登记的那一个(models/premises.json 由同一张表印出来)。 -/
theorem domain_registry (b : Board) (p : Prec) (dw tun wo : Bool) (mi : MInfo) (nc : Nat) (ls : List AnyLayer)
    (cs : List CandInfo) (k : Key) (hk : k ∈ domain b p dw tun wo mi nc ls cs) (hp : p = .int8)
    (c : Layer) (hc : AnyLayer.cnn c ∈ withWb ls (cs.getD k.2.2.2.1 default).wbs) (hcv : isConvLayer c = true)
    (e : Premise.Entry) (he : e ∈ Premise.registry) (hs : e.scope = "layer:conv") (q : Premise.P) (hq : e.pred = some q) :
    q.eval (convEnv c k.1 k.2.1 k.2.2.1) = true := by
  have hreg := ((mem_domain b p dw tun wo mi nc ls cs k).1 hk).2.2.2.2.1
  simp only [regOk, hp, bne_self_eq_false, Bool.false_or, List.all_eq_true] at hreg
  have hl := hreg _ hc
  simp only [hcv, Bool.not_true, Bool.false_or, layerConvOk, List.all_eq_true] at hl
  have := hl e he
  simp only [hs, bne_self_eq_false, Bool.false_or, hq] at this
  exact this

/-- `conv.wt_group` 是登记表里作用域为 layer:conv 的一项,谓词是 `Premise.pConvWtGroup`。 -/
theorem wtGroup_entry : ∃ e ∈ Premise.registry, e.scope = "layer:conv" ∧ e.pred = some Premise.pConvWtGroup ∧
    e.id = "conv.wt_group" :=
  ⟨Premise.registry[3]'(by decide), List.getElem_mem _, rfl, rfl, rfl⟩

/-- ★定义域里的每一点,每个卷积 / fc 层上 `conv.wt_group` 成立:一组 Tout 个输出通道的权重(按 Tin 补齐、按这一层的权重位宽打包)
    严格小于候选的权重缓存。这是审稿人查出来的那一处(2026-12-10 之前它只在选完之后由生成路径查)。 -/
theorem domain_wtGroup (b : Board) (p : Prec) (dw tun wo : Bool) (mi : MInfo) (nc : Nat) (ls : List AnyLayer)
    (cs : List CandInfo) (k : Key) (hk : k ∈ domain b p dw tun wo mi nc ls cs) (hp : p = .int8)
    (c : Layer) (hc : AnyLayer.cnn c ∈ withWb ls (cs.getD k.2.2.2.1 default).wbs) (hcv : isConvLayer c = true) :
    Premise.pConvWtGroup.eval (convEnv c k.1 k.2.1 k.2.2.1) = true := by
  obtain ⟨e, he, hs, hq, _⟩ := wtGroup_entry
  exact domain_registry b p dw tun wo mi nc ls cs k hk hp c hc hcv e he hs _ hq

theorem cands_tout (b : Board) (p : Prec) (dw tun : Bool) (c : Cand) (h : c ∈ cands b p dw tun) :
    c.1 ∈ (tiers (fun t => fits b p dw t t none)).1 := by
  unfold cands at h
  simp only [List.mem_flatMap, List.mem_map, List.mem_filter] at h
  obtain ⟨t, ht, _, _, _, _, rfl⟩ := h
  exact ht

/-- ★定义域完备:`unified2_spec` 的空间 `InSpace`(二次幂档位 × Tin × 缓存 × 读通路,放得下、合法)里的每一点,
    配上每一个满足登记表 layer:conv 各项的精度方案(`regOk`),都在定义域里。所以候选表的键等于定义域时,
    表里不缺这个空间里任何一个登记表允许的点;不允许的(例:VGG-16 的 64 KB 缓存装不下 512 通道的一组)一个都不在。 -/
theorem domain_complete (b : Board) (hb : BramRoomy b) (p : Prec) (dw tun wo : Bool) (hr : Realizable p dw) (mi : MInfo)
    (legal : MInfo → Nat → Rd → Bool) (nc : Nat) (ls : List AnyLayer) (cs : List CandInfo) (x : Cand × Rd)
    (hx : InSpace b p dw tun mi legal x) (c : Nat) (hc : c < nc)
    (hreg : regOk p ls (cs.getD c default).wbs x.1.1 x.1.2.1 x.1.2.2 = true) :
    (x.1.1, x.1.2.1, x.1.2.2, c, x.2) ∈ domain b p dw tun wo mi nc ls cs := by
  have hrec := recs2_complete b hb p dw tun hr mi legal x hx
  obtain ⟨hcand, hro, _, _⟩ := (mem_recs2 b p dw tun mi legal x).1 hrec
  obtain ⟨_, _, hti, hbuf⟩ := cands_sound b p dw tun x.1 hcand
  refine (mem_domain b p dw tun wo mi nc ls cs _).2 ⟨?_, hti, hbuf, hc, hreg, hro⟩
  exact List.mem_append_left _ (cands_tout b p dw tun x.1 hcand)

/-! ## 3. Lean 自己算的记录 -/

/-- Lean 自己算的一条记录:目标值、C_LUTeq、预算、第一档放不下 —— 都不看 Python 的表。`idx` = 这一点在定义域里的位置。 -/
def derive (b : Board) (p : Prec) (dw : Bool) (fit : List Nat) (ls : List AnyLayer) (cs : List CandInfo)
    (dom : List Key) (k : Key) : TRec :=
  let (t, ti, buf, c, r) := k
  let ci := cs.getD c default
  { idx := dom.idxOf k, tout := t, tin := ti, buf := buf, cand := c, tier := none, usesMx := false, mxRd := 256, rd := r,
    value := netCostRd (withWb ls ci.wbs) ((t, ti, buf), r),
    luteq4 := luteqRd p dw (t, ti, buf) r, budgetOk := fitsRd b p dw (t, ti, buf) r,
    overTier := !(fit.contains t), calibrated := true, fmtOk := ci.fmtOk }

def derived (b : Board) (p : Prec) (dw : Bool) (fit : List Nat) (ls : List AnyLayer) (cs : List CandInfo)
    (dom : List Key) : List TRec :=
  dom.map (derive b p dw fit ls cs dom)

def recKey (r : TRec) : Key := (r.tout, r.tin, r.buf, r.cand, r.rd)

/-- Lean 自己的记录正好覆盖定义域(一点一条,次序相同)。 -/
theorem derived_keys (b : Board) (p : Prec) (dw : Bool) (fit : List Nat) (ls : List AnyLayer) (cs : List CandInfo)
    (dom : List Key) : (derived b p dw fit ls cs dom).map recKey = dom := by
  unfold derived
  rw [List.map_map]
  conv => rhs; rw [← List.map_id dom]
  apply List.map_congr_left
  intro k _
  rcases k with ⟨t, ti, buf, c, r⟩
  rfl

/-- ★在 Lean 自己的记录上选出来的,目标值 ≤ (1 + δ) × 定义域里每一个合法点。 -/
theorem cert_within (b : Board) (p : Prec) (dw : Bool) (fit : List Nat) (ls : List AnyLayer) (cs : List CandInfo)
    (dom : List Key) (mi : MInfo) (all : Bool) (r : TRec)
    (h : tableSelect mi all (derived b p dw fit ls cs dom) = some r) (k : Key) (hk : k ∈ dom)
    (hl : tLegal mi all (derive b p dw fit ls cs dom k) = true) :
    r.value * mgDen ≤ (derive b p dw fit ls cs dom k).value * (mgDen + mgNum) :=
  (tableSelect_spec mi all _ r h).2.2.2.1 _ (List.mem_map_of_mem hk) hl

/-- ★定义域里比它窄的合法点,没有一个在全体最好的 (1 + δ) 倍以内(有一条合法记录比它快过 δ)。 -/
theorem cert_narrowest (b : Board) (p : Prec) (dw : Bool) (fit : List Nat) (ls : List AnyLayer) (cs : List CandInfo)
    (dom : List Key) (mi : MInfo) (all : Bool) (r : TRec)
    (h : tableSelect mi all (derived b p dw fit ls cs dom) = some r) (k : Key) (hk : k ∈ dom)
    (hl : tLegal mi all (derive b p dw fit ls cs dom k) = true) (hn : k.2.2.2.2.bits < r.rd.bits) :
    ∃ y ∈ derived b p dw fit ls cs dom, tLegal mi all y = true ∧
      y.value * (mgDen + mgNum) < (derive b p dw fit ls cs dom k).value * mgDen := by
  have hz := List.mem_map_of_mem (f := derive b p dw fit ls cs dom) hk
  have hb : (derive b p dw fit ls cs dom k).rd.bits < r.rd.bits := by
    rcases k with ⟨t, ti, buf, c, rr⟩
    exact hn
  exact (tableSelect_spec mi all _ r h).2.2.2.2.1 _ hz hl hb

/-- ★★合起来:对 `InSpace` 里的每一点、每个登记表允许的精度方案,只要 Lean 判它合法,选出来的就在它的 (1 + δ) 倍以内。 -/
theorem cert_space (b : Board) (hb : BramRoomy b) (p : Prec) (dw tun wo : Bool) (hr : Realizable p dw) (mi : MInfo)
    (legal : MInfo → Nat → Rd → Bool) (nc : Nat) (fit : List Nat) (ls : List AnyLayer) (cs : List CandInfo)
    (all : Bool) (r : TRec)
    (h : tableSelect mi all (derived b p dw fit ls cs (domain b p dw tun wo mi nc ls cs)) = some r)
    (x : Cand × Rd) (hx : InSpace b p dw tun mi legal x) (c : Nat) (hc : c < nc)
    (hreg : regOk p ls (cs.getD c default).wbs x.1.1 x.1.2.1 x.1.2.2 = true)
    (hl : tLegal mi all (derive b p dw fit ls cs (domain b p dw tun wo mi nc ls cs) (x.1.1, x.1.2.1, x.1.2.2, c, x.2)) = true) :
    r.value * mgDen ≤
      (derive b p dw fit ls cs (domain b p dw tun wo mi nc ls cs) (x.1.1, x.1.2.1, x.1.2.2, c, x.2)).value * (mgDen + mgNum) :=
  cert_within b p dw fit ls cs _ mi all r h _ (domain_complete b hb p dw tun wo hr mi legal nc ls cs x hx c hc hreg) hl

/-! ## 4. 生成用的阵列和缓存(`dse_to_build.pick` / `pick_buffer`) -/

/-- `dse_to_build.pick`(不钉):放得下的档 × Tin(过 `fits_zcu102`),层表在最大缓存、256 位上走一遍的拍数最小,一样取先出现的。 -/
def pickArr (b : Board) (p : Prec) (dw tun : Bool) (ls : List AnyLayer) : Option (Nat × Nat) :=
  let fit := (tiers (fun t => fits b p dw t t none)).1
  let cs := fit.flatMap (fun t => ((tinsOf tun t).filter (fun ti => fits b p dw t ti none)).map (fun ti => (t, ti)))
  argminFirst (fun c => (netCost ls (c.1, c.2, 1048576), none)) cs

/-- `largest_group`:卷积 / fc(含 convres,不含 depthwise)一组 Tout 个输出通道的权重字节,取最大。 -/
def bigGroup (ls : List AnyLayer) (t ti : Nat) : Nat :=
  ls.foldl (fun acc l =>
    match l with
    | .cnn c =>
      if c.kind == .conv || c.kind == .convres || c.kind == .fc then
        let cin := if c.im2col then c.cin * c.ky * c.kx else c.cin
        let k2 := if c.kind == .fc || c.im2col then 1 else c.ky * c.kx
        max acc (k2 * (ceilDiv cin ti * ti) * t)
      else acc
    | .tf _ => acc) 0

/-- `pick_buffer`(不钉):DSE 选的阵列就是这个、缓存比最大一组大 → 用 DSE 选的;否则同阵列、同读通路、过预算、
    比最大一组大的记录里按 (目标值, C_LUTeq) 取第一个最小的;都没有 → 1 MB。 -/
def pickBuf (rs : List TRec) (ub : Option TRec) (t ti big : Nat) : Nat :=
  match ub with
  | none => 1048576
  | some u =>
    if u.tout = t ∧ u.tin = ti ∧ big < u.buf then u.buf
    else
      let cs := rs.filter (fun r => r.tout == t && r.tin == ti && decide (big < r.buf) && r.budgetOk && r.rd == u.rd)
      match argminFirst (fun r => (r.value, r.luteq4)) cs with
      | some r => r.buf
      | none => 1048576


/-! ## 5. 两级保证:MX 档表和带档的定义域(2026-12-10,改进清单第 67 条)

检查器给两种结论(名字在证书、合同、命令行输出、文档里都一样):

* **cost-checked**(A 级):Lean 重算每一项代价(目标值、C_LUTeq、预算)、定义域、合法性、选择 —— 上面第 2–4 节;
* **trusted-cost**(B 级):代价表里 Lean 没建模的那几项(MX 档记录的目标值 / 预算 / C_LUTeq,请求目标下的目标值)信任 Python,
  合同逐项列出并记 sha256;定义域完备(这一节的 `domainX`,含 MX 档)、合法性、选择规则仍由 Lean 查。

B 级的定义域要把 MX 档也枚举进去。MX 档表(W 行,`dse.mx_tiers` 按 Tout 列的每一档)和方案用到的 MX 格式(KM 行)是信任的
输入(和 K 行同一类:精度方案 / 档表的提取);在这张表上,定义域里有哪些点、次序如何,由 Lean 自己枚举(`domainX`)。 -/

/-- W 行(MX 档表的一档,信任):所在的 Tout、读口位宽(256 / 512)、面积标定过没有、编进的格式(`none` = 不限)。 -/
structure WTier where
  tout : Nat
  rdDw : Nat
  calibrated : Bool
  fmts : Option (List String)
  deriving Repr, Inhabited

/-- KM 行(精度方案的 MX 部分,信任):这个方案用不用 MX、平台总线是不是 MX 要的宽度、用到的 MX 格式。 -/
structure KMx where
  uses : Bool
  busOk : Bool
  fmts : List String
  deriving Repr, Inhabited

/-- 这一档编进了方案要的全部 MX 格式(档没写格式 = 不限)。 -/
def fmtsOk (km : KMx) (w : WTier) : Bool :=
  match w.fmts with
  | none => true
  | some fs => km.fmts.all (fun f => fs.contains f)

/-- 方案在 Tout t 上走的 MX 档(W 行序号,次序同 `mx_tiers`);不用 MX 的方案只有「没有档」这一项。 -/
def tiersFor (ws : List WTier) (km : KMx) (t : Nat) : List (Option Nat) :=
  if km.uses then
    if km.busOk then
      ((List.range ws.length).filter (fun i => (ws.getD i default).tout == t && fmtsOk km (ws.getD i default))).map some
    else []
  else [none]

/-- 用 MX 的点对读通路的要求(`unified_best` 里的三处 `continue`):MX 读口 512 要平台 512;GEMM 装载不加宽;平台至少 256。 -/
def rdMx (ws : List WTier) (tr : Option Nat) (r : Rd) : Bool :=
  match tr with
  | none => true
  | some i => ((ws.getD i default).rdDw != 512 || r.bits == 512) && r.gw == 0 && decide (256 ≤ r.bits)

/-- 定义域的一点加上 MX 档(W 行序号;`none` = 不用 MX)。 -/
abbrev KeyX := Key × Option Nat

/-- 带 MX 档的定义域:Tout × Tin × 缓存 × 登记表允许的精度方案 × 这个方案在这一档 Tout 上的 MX 档 × 合法的读通路,
    次序同 `unified_best` 的循环。 -/
def domainX (b : Board) (p : Prec) (dw tun withOver : Bool) (mi : MInfo) (nc : Nat) (ls : List AnyLayer)
    (cs : List CandInfo) (kms : List KMx) (ws : List WTier) : List KeyX :=
  (toutsDom b p dw withOver).flatMap (fun t =>
    (tinsOf tun t).flatMap (fun ti =>
      (bufsOf p).flatMap (fun buf =>
        ((List.range nc).filter (fun c => regOk p ls (cs.getD c default).wbs t ti buf)).flatMap (fun c =>
          (tiersFor ws (kms.getD c default) t).flatMap (fun tr =>
            ((rdOptions mi t).filter (rdMx ws tr)).map (fun r => ((t, ti, buf, c, r), tr)))))))

theorem mem_domainX (b : Board) (p : Prec) (dw tun wo : Bool) (mi : MInfo) (nc : Nat) (ls : List AnyLayer)
    (cs : List CandInfo) (kms : List KMx) (ws : List WTier) (x : KeyX) :
    x ∈ domainX b p dw tun wo mi nc ls cs kms ws ↔
      x.1.1 ∈ toutsDom b p dw wo ∧ x.1.2.1 ∈ tinsOf tun x.1.1 ∧ x.1.2.2.1 ∈ bufsOf p ∧ x.1.2.2.2.1 < nc ∧
        regOk p ls (cs.getD x.1.2.2.2.1 default).wbs x.1.1 x.1.2.1 x.1.2.2.1 = true ∧
        x.2 ∈ tiersFor ws (kms.getD x.1.2.2.2.1 default) x.1.1 ∧
        x.1.2.2.2.2 ∈ rdOptions mi x.1.1 ∧ rdMx ws x.2 x.1.2.2.2.2 = true := by
  rcases x with ⟨⟨t, ti, buf, c, r⟩, tr⟩
  simp only [domainX, List.mem_flatMap, List.mem_map, List.mem_filter, List.mem_range, Prod.mk.injEq]
  constructor
  · rintro ⟨t', ht, ti', hti, buf', hbuf, c', ⟨hc, hreg⟩, tr', htr, r', ⟨hr, hrm⟩, ⟨⟨rfl, rfl, rfl, rfl, rfl⟩, rfl⟩⟩
    exact ⟨ht, hti, hbuf, hc, hreg, htr, hr, hrm⟩
  · rintro ⟨ht, hti, hbuf, hc, hreg, htr, hr, hrm⟩
    exact ⟨t, ht, ti, hti, buf, hbuf, c, ⟨hc, hreg⟩, tr, htr, r, ⟨hr, hrm⟩, ⟨⟨rfl, rfl, rfl, rfl, rfl⟩, rfl⟩⟩

/-- 带档的定义域里每一点去掉档,都在第 2 节的定义域里(所以 `domain_registry` / `domain_wtGroup` 对它同样成立)。 -/
theorem domainX_sub (b : Board) (p : Prec) (dw tun wo : Bool) (mi : MInfo) (nc : Nat) (ls : List AnyLayer)
    (cs : List CandInfo) (kms : List KMx) (ws : List WTier) (x : KeyX)
    (hx : x ∈ domainX b p dw tun wo mi nc ls cs kms ws) : x.1 ∈ domain b p dw tun wo mi nc ls cs := by
  obtain ⟨ht, hti, hbuf, hc, hreg, _, hr, _⟩ := (mem_domainX b p dw tun wo mi nc ls cs kms ws x).1 hx
  exact (mem_domain b p dw tun wo mi nc ls cs x.1).2 ⟨ht, hti, hbuf, hc, hreg, hr⟩

/-- ★带档的定义域完备:`InSpace` 里的每一点、每个登记表允许的精度方案、这个方案在这一档 Tout 上的每一个 MX 档
    (读通路满足 MX 的要求),都在 `domainX` 里。候选表的键(含档)等于 `domainX` 时,表里不缺这些点中的任何一个。 -/
theorem domainX_complete (b : Board) (hb : BramRoomy b) (p : Prec) (dw tun wo : Bool) (hr : Realizable p dw) (mi : MInfo)
    (legal : MInfo → Nat → Rd → Bool) (nc : Nat) (ls : List AnyLayer) (cs : List CandInfo) (kms : List KMx)
    (ws : List WTier) (x : Cand × Rd) (hx : InSpace b p dw tun mi legal x) (c : Nat) (hc : c < nc)
    (hreg : regOk p ls (cs.getD c default).wbs x.1.1 x.1.2.1 x.1.2.2 = true)
    (tr : Option Nat) (htr : tr ∈ tiersFor ws (kms.getD c default) x.1.1) (hrm : rdMx ws tr x.2 = true) :
    ((x.1.1, x.1.2.1, x.1.2.2, c, x.2), tr) ∈ domainX b p dw tun wo mi nc ls cs kms ws := by
  have hk := domain_complete b hb p dw tun wo hr mi legal nc ls cs x hx c hc hreg
  obtain ⟨ht, hti, hbuf, _, _, hro⟩ := (mem_domain b p dw tun wo mi nc ls cs _).1 hk
  exact (mem_domainX b p dw tun wo mi nc ls cs kms ws _).2 ⟨ht, hti, hbuf, hc, hreg, htr, hro, hrm⟩

private theorem flatMap_congr_mem {α β : Type} {l : List α} {f g : α → List β} (h : ∀ a ∈ l, f a = g a) :
    l.flatMap f = l.flatMap g := by
  induction l with
  | nil => rfl
  | cons a t ih =>
    simp only [List.flatMap_cons, h a (List.mem_cons_self ..), ih (fun x hx => h x (List.mem_cons_of_mem _ hx))]

/-- ★没有方案用 MX 时,带档的定义域就是第 2 节的定义域(每点配「没有档」):cost-checked 那一级用的 `domain`、
    `cert_within` / `cert_space` 等定理和 trusted-cost 一级的 `domainX` 讲的是同一个定义域。 -/
theorem domainX_noMx (b : Board) (p : Prec) (dw tun wo : Bool) (mi : MInfo) (nc : Nat) (ls : List AnyLayer)
    (cs : List CandInfo) (kms : List KMx) (ws : List WTier) (h : ∀ c < nc, (kms.getD c default).uses = false) :
    domainX b p dw tun wo mi nc ls cs kms ws = (domain b p dw tun wo mi nc ls cs).map (fun k => (k, none)) := by
  unfold domainX domain
  simp only [List.map_flatMap]
  refine flatMap_congr_mem (fun t _ => flatMap_congr_mem (fun ti _ => flatMap_congr_mem (fun buf _ =>
    flatMap_congr_mem (fun c hc => ?_))))
  have hcn : c < nc := List.mem_range.1 (List.mem_filter.1 hc).1
  have hf : (rdOptions mi t).filter (rdMx ws none) = rdOptions mi t := List.filter_eq_self.2 (fun _ _ => rfl)
  simp only [tiersFor, h c hcn, Bool.false_eq_true, ↓reduceIte, List.flatMap_cons, List.flatMap_nil, List.append_nil,
    hf, List.map_map]
  rfl

/-- trusted-cost 一级 Lean 自己的记录。键、序号(在 `domainX` 里的位置)、MX 档的读口和标定、用不用 MX、格式面积、
    第一档放不下由 Lean 定;不用 MX 的记录预算和 C_LUTeq 由 Lean 算(`fitsRd` / `luteqRd`),目标值在「目标 = 层表走一遍
    且层全建模」(`valueModeled`)时也由 Lean 算(`netCostRd`)。其余 —— MX 记录的目标值、预算、C_LUTeq,请求目标下的目标值 ——
    取表里的:这就是合同里列出的信任项。 -/
def ownRec (b : Board) (p : Prec) (dw : Bool) (fit : List Nat) (ls : List AnyLayer) (cs : List CandInfo)
    (kms : List KMx) (ws : List WTier) (valueModeled : Bool) (domX : List KeyX) (r : TRec) : TRec :=
  let ci := cs.getD r.cand default
  let w := r.tier.map (fun i => ws.getD i default)
  let mx := r.tier.isSome
  { r with idx := domX.idxOf (recKey r, r.tier), usesMx := (kms.getD r.cand default).uses,
           mxRd := (w.map (·.rdDw)).getD 256, calibrated := (w.map (·.calibrated)).getD true,
           fmtOk := ci.fmtOk, overTier := !(fit.contains r.tout),
           budgetOk := if mx then r.budgetOk else fitsRd b p dw (r.tout, r.tin, r.buf) r.rd,
           luteq4 := if mx then r.luteq4 else luteqRd p dw (r.tout, r.tin, r.buf) r.rd,
           value := if valueModeled && !mx then netCostRd (withWb ls ci.wbs) ((r.tout, r.tin, r.buf), r.rd) else r.value }

/-- 不用 MX、目标建了模的记录,`ownRec` 和第 3 节的 `derive` 在每一项代价上相同(B 级重算的那部分就是 A 级的式子)。 -/
theorem ownRec_eq_derive (b : Board) (p : Prec) (dw : Bool) (fit : List Nat) (ls : List AnyLayer) (cs : List CandInfo)
    (kms : List KMx) (ws : List WTier) (domX : List KeyX) (dom : List Key) (r : TRec) (hmx : r.tier = none) :
    let o := ownRec b p dw fit ls cs kms ws true domX r
    let d := derive b p dw fit ls cs dom (recKey r)
    o.value = d.value ∧ o.luteq4 = d.luteq4 ∧ o.budgetOk = d.budgetOk ∧ o.overTier = d.overTier ∧ o.fmtOk = d.fmtOk := by
  simp [ownRec, derive, recKey, hmx]

end DseCert
end Aivado
