import Lean
import AivadoFormal.PremiseCover

/-
  前提登记表的语义:可靠性、相对完备性、生成时可采纳性、剩余假设(改进清单 §22 第 50 条;第三份审稿意见)。

  `PremiseCover.lean` 的 `#check_premise_cover` 是语法层的检查:每条被保护定理的每条 Prop 假设都在分类表里有一行、
  连接引理的合取项和假设 isDefEq。它本身不说明「这些分类合起来推出了什么」。这个文件把它变成**内核检查的定理**:

  ## 定义

  * 环境 `env : Env`(配置变量名 → 值),作用域集合 `S`(`op:conv`、`layer:mx` ……,登记项的 `scope`)。
  * **(a) 登记表成立** `RegistryOK S env`:作用域在 `S` 里、带谓词的每一项,谓词在 `env` 上求值为真
    (= 「谓词常量」逐项的合取,按 `allEntries` 的次序;没有谓词的项不进来)。
  * **被保护定理集 Θ**:登记项 `theorems` 一栏的全部定理,加上分类表里 `thm` 类引用的定理(闭包;现在 41 条)。
  * 对 T ∈ Θ,分类表(`hypTable`,连同用到的连接引理的 `lemmaTable` 行)把 T 的每条 Prop 假设分成
      - 消掉的:`lemma`(连接引理结论的一个合取项)、`theorem`(另一条定理的结论),递归下去最后落到某项谓词(`pred`),
        即 `RegistryOK` 的一个合取项;
      - **剩余的** Residual_T:`scope` / `quant` / `struct` / `env` / `trust` / `entry`(没有静态谓词的登记项)/
        `bind`(连接引理里「定理参数 = 配置变量」的等式,即 Python 取参数的那一步)。
  * **(b) 相对完备性(相对 Θ)**:对每条 T ∈ Θ,下面这条定理由元程序**生成**(陈述和证明都是生成的,不手写)并经内核检查:

        Admissible.T : ∀ env, RegistryOK S_T env → ∀ x̄, Residual_T(env, x̄) → Concl_T(env, x̄)

    其中 S_T 是 T 的证明里用到的谓词所在的作用域,x̄ 是没有被钉成配置变量的那些参数,Residual_T 恰好是上面「剩余的」那些假设
    (按生成的次序;钉住的参数 —— `pinTable` —— 已经替换成 `env "<变量>"`)。证明 = 把 T 作用到:每条 lemma 类假设用对应
    连接引理的那个合取项(引理的 `pred` 假设从 `RegistryOK` 取 —— `regGet`),每条 theorem 类假设用那条定理(它的假设同样递归处理),
    结论里有 ∃ 的引理用 `Exists.elim` 打开(T 的结论用到见证时,结论写成 ∃ 见证, 引理的那几条 ∧ T 的结论)。
    所有 `Admissible.T` 合在一起是 `registry_sound`(一条定理,41 个合取项)。
    「相对」的意思:只对 Θ 里的定理、只对它们**写出来了的**假设成立。**不覆盖**:从来没有写成 Lean 定理的硬件性质
    (那不是「漏了一条假设」,而是没有定理);Lean 模型 ≡ RTL(没有证明,`trust:lean_rtl`);Θ 以外的定理。
  * DSE 一侧:对每条 dseProof 定理和它的桥引理(`bridgeTable`),生成 `DseAdmissible.<项>.<定理>`:
    DSE 的输出(dseProof 定理的 scope 假设)+ 绑定 ⇒ 这一项的谓词求值为真。
  * **(c) 生成时可采纳**:`Admissible envs`(下面的定义):生成路径对每个作用域 s 造的每个环境 e,都有 `RegistryOK [s] e`。
    `models/premise_check.py` 求值的就是这个:`hw_envs` / `layer_envs` 按作用域造环境(op:array / op:conv / hw:mx / layer:*),
    每个环境上求值该作用域全部带谓词的项(`_run`),有一项为假就拒绝生成。**Python 这一步没有证明**:谓词求值器
    (`eval_pred`)和 Lean 的 `P.eval` 逐条同义是测试的(check_all 的 premises 一项;反例配置每条生成路径都拒绝),
    环境是从导出参数 / 层表取出来的(`effective_hw`、`_deployed`),也只测过 —— 都是信任边界 `trust:py_params`,写在每份合同里。
    多作用域的定理(如 `convSplit_sound` 同时用 op:conv 和 layer:conv 的谓词)要的是**同一个**环境上的 `RegistryOK [s₁, s₂]`;
    `RegistryOK_append` + `RegistryOK_congr` 说明:layer:conv 的环境和 op:conv 的环境在 op:conv 谓词的变量上取值相同时
    (premise_check 的 layer_envs 就是把 op 的 tout / tin 抄进去),两边分别成立就推出合起来成立。
  * **(d) 剩余假设**:每条 `Admissible.T` 的 Residual_T(带类别,`models/premise_sound.json` 逐条列出)+ 四条信任边界
    (`trustBoundary`)。合同里 proven_static 一类写的是「在参数提取(测试过,不是证明)成立的前提下证明了」,并给出对应的
    `Admissible.*` 定理名。

  负对照(改了再编,都编不过 —— 由内核拒绝,不是元程序报错):`genCtlDropScope`(从 `RegistryOK` 的作用域里去掉一个,
  即去掉一组合取项)、`genCtlRow`(把一条剩余假设错标成 lemma 类)、`genCtlDropResidual`(从 Residual_T 里去掉一条)、
  `genCtlNoThm`(不用某条证出来的定理消假设,例 `GemmSched.wt_run_rank`:2026-12-10 剩余假设证明那一轮加的)。
  生成器遇到对不上的地方不报错,照样把(类型不对的)证明交给内核,所以「编得过」= 内核接受了生成的陈述和证明。
-/

namespace Aivado
namespace Premise

/-! ## 1. 定义和基本引理 -/

/-- (a) 作用域 `S` 上的登记表在 `env` 上成立:作用域在 `S` 里、带谓词的每一项,谓词求值为真。 -/
def RegistryOK (S : List String) (env : Env) : Prop :=
  ∀ e ∈ allEntries, e.scope ∈ S → ∀ p, e.pred = some p → P.eval env p = true

/-- 从 `RegistryOK` 取出第 i 项的谓词(生成的证明用它;i、作用域的位置、谓词都由生成器给出,内核核对)。 -/
theorem regGet {S : List String} {env : Env} (h : RegistryOK S env) (i : Nat) (hi : i < allEntries.length)
    (hs : allEntries[i].scope ∈ S) (p : P) (hp : allEntries[i].pred = some p) : P.eval env p = true :=
  h _ (List.getElem_mem hi) hs p hp

theorem RegistryOK_nil (env : Env) : RegistryOK [] env := fun _ _ hs => absurd hs (List.not_mem_nil)

/-- 两组作用域分别成立 ⇒ 合起来成立。 -/
theorem RegistryOK_append {S₁ S₂ : List String} {env : Env} (h₁ : RegistryOK S₁ env) (h₂ : RegistryOK S₂ env) :
    RegistryOK (S₁ ++ S₂) env := by
  intro e he hs p hp
  rcases List.mem_append.1 hs with hs | hs
  · exact h₁ e he hs p hp
  · exact h₂ e he hs p hp

theorem RegistryOK_mono {S₁ S₂ : List String} {env : Env} (h : RegistryOK S₂ env) (hsub : ∀ s ∈ S₁, s ∈ S₂) :
    RegistryOK S₁ env := fun e he hs p hp => h e he (hsub _ hs) p hp

/-- 式子用到的变量。 -/
def E.vars : E → List String
  | .lit _ => []
  | .var s => [s]
  | .add a b | .mul a b | .cdiv a b | .mod a b | .sub a b => a.vars ++ b.vars
  | .pow2 a => a.vars

def P.vars : P → List String
  | .tt => []
  | .le a b | .lt a b | .eq a b => a.vars ++ b.vars
  | .mem a _ => a.vars
  | .and p q | .or p q | .imp p q => p.vars ++ q.vars

theorem E.eval_congr : ∀ (a : E) {env env' : Env}, (∀ x ∈ a.vars, env x = env' x) → a.eval env = a.eval env'
  | .lit _, _, _, _ => rfl
  | .var s, _, _, h => h s (by simp [E.vars])
  | .add a b, _, _, h => by
      simp only [E.eval]
      rw [E.eval_congr a (fun x hx => h x (by simp [E.vars, hx])), E.eval_congr b (fun x hx => h x (by simp [E.vars, hx]))]
  | .mul a b, _, _, h => by
      simp only [E.eval]
      rw [E.eval_congr a (fun x hx => h x (by simp [E.vars, hx])), E.eval_congr b (fun x hx => h x (by simp [E.vars, hx]))]
  | .cdiv a b, _, _, h => by
      simp only [E.eval]
      rw [E.eval_congr a (fun x hx => h x (by simp [E.vars, hx])), E.eval_congr b (fun x hx => h x (by simp [E.vars, hx]))]
  | .mod a b, _, _, h => by
      simp only [E.eval]
      rw [E.eval_congr a (fun x hx => h x (by simp [E.vars, hx])), E.eval_congr b (fun x hx => h x (by simp [E.vars, hx]))]
  | .sub a b, _, _, h => by
      simp only [E.eval]
      rw [E.eval_congr a (fun x hx => h x (by simp [E.vars, hx])), E.eval_congr b (fun x hx => h x (by simp [E.vars, hx]))]
  | .pow2 a, _, _, h => by
      simp only [E.eval]
      rw [E.eval_congr a (fun x hx => h x (by simp [E.vars, hx]))]

/-- 谓词的值只取决于它用到的变量。 -/
theorem P.eval_congr : ∀ (p : P) {env env' : Env}, (∀ x ∈ p.vars, env x = env' x) → p.eval env = p.eval env'
  | .tt, _, _, _ => rfl
  | .le a b, _, _, h => by
      simp only [P.eval]
      rw [E.eval_congr a (fun x hx => h x (by simp [P.vars, hx])), E.eval_congr b (fun x hx => h x (by simp [P.vars, hx]))]
  | .lt a b, _, _, h => by
      simp only [P.eval]
      rw [E.eval_congr a (fun x hx => h x (by simp [P.vars, hx])), E.eval_congr b (fun x hx => h x (by simp [P.vars, hx]))]
  | .eq a b, _, _, h => by
      simp only [P.eval]
      rw [E.eval_congr a (fun x hx => h x (by simp [P.vars, hx])), E.eval_congr b (fun x hx => h x (by simp [P.vars, hx]))]
  | .mem a xs, _, _, h => by
      simp only [P.eval]
      rw [E.eval_congr a (fun x hx => h x (by simp [P.vars, hx]))]
  | .and p q, _, _, h => by
      simp only [P.eval]
      rw [P.eval_congr p (fun x hx => h x (by simp [P.vars, hx])), P.eval_congr q (fun x hx => h x (by simp [P.vars, hx]))]
  | .or p q, _, _, h => by
      simp only [P.eval]
      rw [P.eval_congr p (fun x hx => h x (by simp [P.vars, hx])), P.eval_congr q (fun x hx => h x (by simp [P.vars, hx]))]
  | .imp p q, _, _, h => by
      simp only [P.eval]
      rw [P.eval_congr p (fun x hx => h x (by simp [P.vars, hx])), P.eval_congr q (fun x hx => h x (by simp [P.vars, hx]))]

/-- 两个环境在 `S` 里各项谓词的变量上取值相同,则 `RegistryOK S` 在两边同真同假(这里写一个方向)。 -/
theorem RegistryOK_congr {S : List String} {env env' : Env} (h : RegistryOK S env')
    (hag : ∀ e ∈ allEntries, e.scope ∈ S → ∀ p, e.pred = some p → ∀ x ∈ p.vars, env x = env' x) :
    RegistryOK S env := by
  intro e he hs p hp
  rw [P.eval_congr p (hag e he hs p hp)]
  exact h e he hs p hp

/-- (c) 生成时可采纳:生成路径造的每个(作用域, 环境)上,这个作用域的登记表成立。 -/
def Admissible (envs : List (String × Env)) : Prop := ∀ se ∈ envs, RegistryOK [se.1] se.2

/-- 可计算的版本(Lean 自己的 `P.eval`):对给定的(作用域, 环境)表逐项求值。 -/
def admissibleB (envs : List (String × Env)) : Bool :=
  envs.all fun se => allEntries.all fun e =>
    !(e.scope == se.1) || match e.pred with | some p => P.eval se.2 p | none => true

theorem admissibleB_sound (envs : List (String × Env)) (h : admissibleB envs = true) : Admissible envs := by
  intro se hse e he hs p hp
  simp only [admissibleB, List.all_eq_true] at h
  have := h se hse e he
  have hsc : e.scope = se.1 := by simpa using hs
  simp [hsc, hp] at this
  exact this

/-! ## 2. 生成器:每条 T ∈ Θ 一条 `Admissible.T`,每条桥一条 `DseAdmissible.*`,合起来 `registry_sound` -/

open Lean Meta Elab Command

/-- 负对照用(正常都是 none):去掉 `RegistryOK` 的一个作用域;替换某条定理的分类行;从某条定理的 Residual 里去掉第 k 条。 -/
def genCtlDropScope : Option String := none
def genCtlRow : Option (Name × List H) := none
def genCtlDropResidual : Option (Name × Nat) := none
/-- 负对照用(2026-12-10,剩余假设证明):不用某条 lemma / thm 消假设 —— 那条假设用 True.intro 顶上(既不由引理给,也不进 Residual),
    内核会拒绝。说明证出来的那几条(如 `GemmSched.wt_run_rank`)在生成的证明里真的被用到,不是摆设。 -/
def genCtlNoThm : Option Name := none

structure GenSt where
  envM : Expr
  made : Array Expr := #[]
  exs : Array (Expr × Expr × Expr × Expr) := #[]      -- (见证, 引理结论体的证明元变量, ∃ 的证明, 体(带见证))
  preds : Array (Expr × String) := #[]               -- (假设元变量, 登记项 id)
  residuals : Array (Expr × String × String) := #[]  -- (假设元变量, 类, 理由)
  bad : Array String := #[]

abbrev GenM := StateRefT GenSt MetaM

/-- 生成器的输入:一张登记表(`CoverSpec`)+ 它的 `RegistryOK` / `regGet` / 表常量 + 生成的定理叫什么。
    Aivado 的是 `aivadoGen`(名字、输出和参数化之前逐字节相同);第二个生成器(`SecondGen/`)另给一份(改进清单第 57 条)。 -/
structure GenSpec where
  cover : CoverSpec
  okConst : Name                       -- `RegistryOK` 形状的定义:(S : List String) (env : Env) : Prop
  getConst : Name                      -- `regGet` 形状的定理(参数次序相同)
  entriesConst : Name                  -- 登记项表的常量(`List Entry`),`regGet` 的下标界用它
  admName : Name → Name
  dseName : String → Name → Name → Name   -- (登记项 id, dseProof 定理, 桥引理) ↦ 生成的定理名
  soundName : Name
  generator : String
  dropScope : Option String := none
  ctlRow : Option (Name × List H) := none
  dropResidual : Option (Name × Nat) := none

def binderNamesOf : Expr → List Name
  | .forallE nm _ b _ => nm :: binderNamesOf b
  | .mdata _ b => binderNamesOf b
  | _ => []

/-- 把一条证明按 ∧ 拆开、∃ 用新的见证元变量打开(和检查器的 `conjuncts` 次序相同)。 -/
partial def openConcl (pf ty : Expr) : GenM (Array (Expr × Expr)) := do
  let ty ← instantiateMVars ty
  match ty.getAppFnArgs with
  | (``Exists, #[α, f]) =>
    let w ← mkFreshExprMVar α (userName := `w)
    let body := f.beta #[w]
    let hb ← mkFreshExprMVar body
    modify fun s => { s with exs := s.exs.push (w, hb, pf, body) }
    openConcl hb body
  | (``And, #[a, b]) =>
    let l ← openConcl (mkApp3 (mkConst ``And.left) a b pf) a
    let r ← openConcl (mkApp3 (mkConst ``And.right) a b pf) b
    return l ++ r
  | _ => return #[(pf, ty)]

def thmRowOf (sp : GenSpec) (t : Name) : Option (List H) :=
  ((sp.cover.hypTable ++ sp.cover.dseHypTable).find? (·.1 == t)).map (·.2)

def lemmaRowOf (sp : GenSpec) (l : Name) : Option (List H) := (sp.cover.lemmaTable.find? (·.1 == l)).map (·.2)

mutual
/-- 实例化常量 `c`,按分类行处理它的每条 Prop 假设;返回 (证明, 结论)。 -/
partial def useConst (sp : GenSpec) (c : Name) (row : List H) (pins : List (String × String)) (depth : Nat) :
    GenM (Expr × Expr) := do
  if depth > 8 then throwError "前提生成:{c} 嵌套太深"
  let k ← mkConstWithFreshMVarLevels c
  let (ys, bis, body) ← forallMetaTelescope (← inferType k)
  let names := binderNamesOf (← getConstInfo c).type
  for i in [:ys.size] do
    ys[i]!.mvarId!.setUserName ((names.getD i `x).eraseMacroScopes)
  modify fun s => { s with made := s.made ++ ys }
  let envM := (← get).envM
  for i in [:ys.size] do
    let y := ys[i]!
    if (← inferType y).isConstOf ``Aivado.Premise.Env then y.mvarId!.assign envM
    else if bis[i]!.isInstImplicit then
      if let some inst ← synthInstance? (← inferType y) then y.mvarId!.assign inst
  -- 钉住的参数:先替换成 env "<变量>"
  for (bn, var) in pins do
    match names.findIdx? (fun nm => nm.eraseMacroScopes.toString == bn) with
    | some i => ys[i]!.mvarId!.assign (mkApp envM (mkStrLit var))
    | none => throwError "前提生成:{c} 没有参数 {bn}"
  let mut props := #[]
  for y in ys do
    if ← isProp (← inferType y) then props := props.push y
  if props.size != row.length then
    modify fun s => { s with bad := s.bad.push s!"{c}: {props.size} 条假设,行里 {row.length} 条" }
  let mut cache : Std.HashMap Name (Array (Expr × Expr)) := {}
  for (y, hh) in props.toList.zip row do
    cache ← handleHyp sp y hh cache depth
  return (mkAppN k ys, body)

partial def handleHyp (sp : GenSpec) (y : Expr) (hh : H) (cache : Std.HashMap Name (Array (Expr × Expr))) (depth : Nat) :
    GenM (Std.HashMap Name (Array (Expr × Expr))) := do
  match hh with
  | .lemma l j | .thm l j _ =>
    if genCtlNoThm == some l then
      y.mvarId!.assign (mkConst ``True.intro)
      return cache
    let (cache, cs) ← match cache.get? l with
      | some cs => pure (cache, cs)
      | none => do
        let row? := match hh with | .lemma .. => lemmaRowOf sp l | _ => thmRowOf sp l
        let some row := row? | throwError "前提生成:{l} 没有分类行"
        let (pf, ty) ← useConst sp l row [] (depth + 1)
        let cs ← openConcl pf ty
        pure (cache.insert l cs, cs)
    if h : j < cs.size then
      let (p, t) := cs[j]
      unless ← isDefEq (← inferType y) t do
        modify fun s => { s with bad := s.bad.push s!"{l}#{j} 对不上(交给内核)" }
      y.mvarId!.assign p
    else
      modify fun s => { s with bad := s.bad.push s!"{l} 没有第 {j} 个合取项" }
    return cache
  | .pred id =>
    modify fun s => { s with preds := s.preds.push (y, id) }
    return cache
  | other =>
    modify fun s => { s with residuals := s.residuals.push (y, other.cls, other.why) }
    return cache
end

/-- 作用域表里第 k 个的成员证明(List.Mem 的构造子,内核核对字面量)。 -/
def memProof (S : List String) (k : Nat) : Expr :=
  let str := mkConst ``String
  let a := mkStrLit (S.getD k "")
  let rec go : List String → Nat → Expr
    | [], _ => mkConst ``True.intro
    | s :: rest, 0 => mkApp3 (mkConst ``List.Mem.head [Level.zero]) str (mkStrLit s) (toExpr rest)
    | s :: rest, k + 1 => mkApp5 (mkConst ``List.Mem.tail [Level.zero]) str a (mkStrLit s) (toExpr rest) (go rest k)
  go S k

structure GenOut where
  name : Name
  stmt : Expr
  scopes : List String
  residuals : Array (String × String × String)   -- (类, 类型, 理由)
  nvars : Nat
  bad : Array String

/-- 生成一条:`owner` 按 `row` 处理,陈述 = ∀ env, RegistryOK S env → ∀ x̄, Residual → 结论。 -/
def genOne (sp : GenSpec) (owner : Name) (row : List H) (pins : List (String × String)) (declName : Name)
    (dropScope : Option String) (dropRes : Option Nat) : MetaM GenOut := do
  let envM ← mkFreshExprMVar (mkConst ``Aivado.Premise.Env) (userName := `env)
  let ((pf, concl), st) ← (useConst sp owner row pins 0).run { envM }
  let mut st := st
  -- 同一条剩余假设出现两次(同一个引理在两处用到,各带一份绑定):合成一条
  let mut kept : Array (Expr × String × String) := #[]
  for (r, c, w) in st.residuals do
    let t ← instantiateMVars (← inferType r)
    match ← kept.findM? (fun (r', _, _) => do return (← instantiateMVars (← inferType r')) == t) with
    | some (r', _, _) => r.mvarId!.assign r'
    | none => kept := kept.push (r, c, w)
  st := { st with residuals := kept }
  -- 谓词 → RegistryOK 的合取项
  let ids := (st.preds.map (·.2)).toList.eraseDups
  let mut scopes : List String := []
  for id in ids do
    match sp.cover.entries.find? (·.id == id) with
    | some e => unless scopes.contains e.scope do scopes := scopes ++ [e.scope]
    | none => st := { st with bad := st.bad.push s!"没有登记项 {id}" }
  let stmtScopes := match dropScope with | some s => scopes.erase s | none => scopes
  let hregTy := mkApp2 (mkConst sp.okConst) (toExpr stmtScopes) envM
  let hreg ← mkFreshExprMVar hregTy (userName := `hreg)
  let lenE := mkApp2 (mkConst ``List.length [Level.zero]) (mkConst ``Aivado.Premise.Entry) (mkConst sp.entriesConst)
  for (y, id) in st.preds do
    let some i := sp.cover.entries.findIdx? (·.id == id) | continue
    let some e := sp.cover.entries[i]? | continue
    let k := scopes.idxOf e.scope
    let hi ← mkDecideProof (mkApp4 (mkConst ``LT.lt [Level.zero]) (mkConst ``Nat) (mkConst ``instLTNat) (mkNatLit i) lenE)
    -- 谓词常量:从假设的类型里读(`P.eval env pc = true`)
    let yt ← instantiateMVars (← inferType y)
    let pcE := if yt.isAppOfArity ``Eq 3 && (yt.getArg! 1).isAppOfArity ``Aivado.Premise.P.eval 2 then (yt.getArg! 1).appArg!
      else mkConst ``Aivado.Premise.P.tt
    let hp := mkApp2 (mkConst ``Eq.refl [Level.one]) (mkApp (mkConst ``Option [Level.zero]) (mkConst ``Aivado.Premise.P))
      (mkApp2 (mkConst ``Option.some [Level.zero]) (mkConst ``Aivado.Premise.P) pcE)
    let pfp := mkAppN (mkConst sp.getConst) #[toExpr stmtScopes, envM, hreg, mkNatLit i, hi, memProof scopes k, pcE, hp]
    y.mvarId!.assign pfp
  -- ∃ 消去(由内向外)
  let mut goal ← instantiateMVars concl
  let mut core := pf
  for (w, hb, epf, body) in st.exs.reverse do
    if (← w.mvarId!.isAssigned) then
      st := { st with bad := st.bad.push "∃ 的见证被特化了" }
      continue
    let body ← instantiateMVars body
    let α ← inferType w
    let u ← getLevel α
    if (← instantiateMVars goal).hasAnyMVar (· == w.mvarId!) then
      let pAbs ← mkLambdaFVars #[w] (mkAnd body goal) (binderInfoForMVars := .default)
      core := mkApp4 (mkConst ``Exists.intro [u]) α pAbs w (mkApp4 (mkConst ``And.intro) body goal hb core)
      goal := mkApp2 (mkConst ``Exists [u]) α pAbs
    let bodyAbs ← mkLambdaFVars #[w] body (binderInfoForMVars := .default)
    let lam ← mkLambdaFVars #[w, hb] core (binderInfoForMVars := .default)
    core := mkApp5 (mkConst ``Exists.elim [u]) α bodyAbs goal epf lam
  -- 负对照:从 Residual 里去掉第 k 条(用 True.intro 顶上,内核会拒绝)
  let mut resid := st.residuals
  if let some k := dropRes then
    if h : k < resid.size then
      resid[k].1.mvarId!.assign (mkConst ``True.intro)
      resid := resid.eraseIdx k
  -- 抽象:env、hreg、出现过的非 Prop 参数、剩余假设
  let coreI ← instantiateMVars core
  let goalI ← instantiateMVars goal
  let mut occ : Array MVarId := #[]
  for e in [coreI, goalI] do
    for m in (← getMVars e) do unless occ.contains m do occ := occ.push m
  for (r, _, _) in resid do
    for m in (← getMVars (← instantiateMVars (← inferType r))) do unless occ.contains m do occ := occ.push m
  let mut xs : Array Expr := #[]
  if occ.contains envM.mvarId! then xs := xs.push envM
  if !stmtScopes.isEmpty || occ.contains hreg.mvarId! then xs := xs.push hreg
  for y in st.made do
    if !(← y.mvarId!.isAssigned) && occ.contains y.mvarId! && !(← isProp (← inferType y)) then xs := xs.push y
  for (r, _, _) in resid do
    unless (← r.mvarId!.isAssigned) do xs := xs.push r
  let ty ← instantiateMVars (← mkForallFVars xs goalI (binderInfoForMVars := .default))
  let val ← instantiateMVars (← mkLambdaFVars xs coreI (binderInfoForMVars := .default))
  let mut residOut := #[]
  for (r, c, w) in resid do
    residOut := residOut.push (c, toString (← ppExpr (← instantiateMVars (← inferType r))), w)
  if ty.hasMVar || val.hasMVar then
    st := { st with bad := st.bad.push "生成的陈述 / 证明里还有元变量" }
  -- 交给内核
  addDecl (.thmDecl { name := declName, levelParams := [], type := ty, value := val })
  return { name := declName, stmt := ty, scopes, residuals := residOut,
           nvars := xs.size - resid.size - (if xs.contains envM then 1 else 0) - (if xs.contains hreg then 1 else 0),
           bad := st.bad }

def admName (t : Name) : Name := `Aivado.Premise.Admissible ++ t.replacePrefix `Aivado .anonymous

/-- 生成全部;返回 JSON(Aivado 的是 `models/premise_sound.json`)。 -/
def genAllWith (sp : GenSpec) : MetaM String := do
  -- Θ:和检查器同一个闭包
  let mut prot : Array Name := #[]
  for e in sp.cover.entries do
    for t in e.theorems do unless prot.contains t do prot := prot.push t
  let mut i := 0
  while i < prot.size do
    if let some row := (sp.cover.hypTable.find? (·.1 == prot[i]!)).map (·.2) then
      for hh in row do
        if let .thm t' _ _ := hh then unless prot.contains t' do prot := prot.push t'
    i := i + 1
  let mut outs : Array (Name × GenOut) := #[]
  for t in prot do
    let row := match sp.ctlRow with
      | some (t', r) => if t' == t then r else ((sp.cover.hypTable.find? (·.1 == t)).map (·.2)).getD []
      | none => ((sp.cover.hypTable.find? (·.1 == t)).map (·.2)).getD []
    let pins := ((sp.cover.pinTable.find? (·.1 == t)).map (·.2)).getD []
    let dropRes := match sp.dropResidual with | some (t', k) => if t' == t then some k else none | none => none
    let o ← genOne sp t row pins (sp.admName t) sp.dropScope dropRes
    outs := outs.push (t, o)
  -- DSE 一侧
  let mut douts : Array (String × Name × GenOut) := #[]
  for e in sp.cover.entries do
    for t in e.dseProof do
      for (l, t', row) in sp.cover.bridgeTable do
        if t' == t then
          let nm := sp.dseName e.id t l
          let o ← genOne sp l row [] nm none none
          douts := douts.push (e.id, t, o)
  -- 合起来
  let stmts := outs.map (·.2.stmt)
  let names := outs.map (·.2.name)
  let rec andAll : List (Expr × Name) → Expr × Expr
    | [] => (mkConst ``True, mkConst ``True.intro)
    | [(s, n)] => (s, mkConst n)
    | (s, n) :: rest =>
      let (ts, ps) := andAll rest
      (mkAnd s ts, mkApp4 (mkConst ``And.intro) s ts (mkConst n) ps)
  let (sty, spf) := andAll (stmts.toList.zip names.toList)
  addDecl (.thmDecl { name := sp.soundName, levelParams := [], type := sty, value := spf })
  -- JSON
  let mut cnt : Std.HashMap String Nat := {}
  let mut tj : Array String := #[]
  for (t, o) in outs do
    for (c, _, _) in o.residuals do cnt := cnt.insert c (cnt.getD c 0 + 1)
    let rs := o.residuals.toList.map fun (c, ty, w) => jobj [("class", jstr c), ("type", jstr (oneLine ty)), ("why", jstr w)]
    tj := tj.push ("    " ++ jobj [("theorem", jstr t.toString), ("admissible", jstr o.name.toString),
      ("scopes", jlist (o.scopes.map jstr)), ("vars", toString o.nvars), ("residuals", jlist rs),
      ("statement", jstr (oneLine (toString (← ppExpr o.stmt))))])
  let mut dj : Array String := #[]
  for (id, t, o) in douts do
    let rs := o.residuals.toList.map fun (c, ty, w) => jobj [("class", jstr c), ("type", jstr (oneLine ty)), ("why", jstr w)]
    dj := dj.push ("    " ++ jobj [("entry", jstr id), ("dse_proof", jstr t.toString), ("admissible", jstr o.name.toString),
      ("residuals", jlist rs), ("statement", jstr (oneLine (toString (← ppExpr o.stmt))))])
  let bad := (outs.map (·.2.bad)).foldl (· ++ ·) #[] ++ (douts.map (·.2.2.bad)).foldl (· ++ ·) #[]
  unless bad.isEmpty do
    throwError m!"前提生成:分类和定理对不上({bad.size} 处):
" ++ "
".intercalate bad.toList
  let order := ["scope", "quant", "struct", "env", "trust", "entry", "bind"]
  let total := cnt.fold (fun a _ c => a + c) 0
  return "{\n" ++
    "  \"generator\": \"" ++ sp.generator ++ "\",\n" ++
    "  \"summary\": " ++ jobj [("admissible_theorems", toString outs.size), ("dse_admissible_theorems", toString douts.size),
        ("aggregate", jstr sp.soundName.toString), ("residual_hypotheses", toString total),
        ("residual_by_class", jobj (order.filterMap fun k => (cnt.get? k).map fun c => (k, toString c))),
        ("unmatched", toString bad.size)] ++ ",\n" ++
    "  \"theorems\": [\n" ++ ",\n".intercalate tj.toList ++ "\n  ],\n" ++
    "  \"dse\": [\n" ++ ",\n".intercalate dj.toList ++ "\n  ]\n}"

def aivadoGen : GenSpec where
  cover := aivadoSpec
  okConst := ``RegistryOK
  getConst := ``regGet
  entriesConst := ``allEntries
  admName := admName
  dseName := fun id t l => (`Aivado.Premise.DseAdmissible).str (id.replace "." "_") |>.str (t.getString! ++ "_" ++ l.getString!)
  soundName := `Aivado.Premise.registry_sound
  generator := "formal/AivadoFormal/PremiseSound.lean (lake exe premises --sound); every statement below is a kernel-checked theorem; do not edit"
  dropScope := genCtlDropScope
  ctlRow := genCtlRow
  dropResidual := genCtlDropResidual

def genAll : MetaM String := genAllWith aivadoGen

/-- 生成并定义 `soundJson`。内核拒绝任何一条,`lake build` 就失败。 -/
elab "#gen_premise_admissible" : command => do
  let json ← liftTermElabM genAll
  elabCommand (← `(def $(mkIdent `soundJson) : String := $(Syntax.mkStrLit json)))

#gen_premise_admissible

end Premise
end Aivado
