import AivadoFormal.DseCert

/-! `lake exe dsecert <候选表>`:DSE 选择证书的独立检查(改进清单 §22 第 51 条;定理在 `AivadoFormal/DseCert.lean`)。

读 `models/selection_cert.py` 写的 `model/selection_table.txt`:

  R <登记表指纹>                          models/platform_rd.json 里 Lean 抄了的常数(和 dse_dump 的 R 行同一个函数)
  B <LUT> <DSP> <BRAM36>                  板子预算
  M <名字> <fp16> <有 depthwise> <Tin 可调> <层数>
  I <有 GEMM 权重流> <有 INT8 卷积>
  O <table|decode|request>                目标函数的种类(信任)
  L …                                     层表一行(dse_dump.layer_row,信任)
  K <方案号> <格式面积有数> <每层权重位宽 …>  精度方案(信任)
  KM <方案号> <用 MX> <平台总线够 MX 用> <MX 格式,… 或 ->   精度方案的 MX 部分(信任)
  W <序号> <Tout> <读口位宽> <标定过> <编进的格式,… 或 ->   MX 档表(信任;X 行的「档」是它的序号)
  X <序号> <Tout> <Tin> <缓存> <方案> <MX 档或 -1> <用 MX> <MX 读口> <平台> <GEMM> <卷积> <目标值> <C_LUTeq×4 或 -1>
    <预算够> <第一档放不下> <MX 档标定过> <格式面积有数> <selectable> <sel_all>      Python 的候选表(要检查的)
  A <selectable 选中的序号> <sel_all 选中的序号>                                  Python 声称的选择
  Q <Tout> <Tin 或 -1> <mx=False> <平台> <GEMM> <卷积>                             pick_rd 的一次调用和 Python 的答案
  U <Tout> <Tin> <缓存,FP16 写 0>                                               生成用的阵列和缓存(pick / pick_buffer)

印一份报告,最后一行 `VERDICT PASS|FAIL level=cost-checked|trusted-cost mismatches=N`;FAIL 退出码 1,表的格式错退出码 2。

两级(2026-12-10,改进清单第 67 条;名字在证书、合同、命令行输出、文档里一样):
  cost-checked  Lean 重算每一项代价(目标值、C_LUTeq、预算)、定义域、合法性、选择、生成的阵列 / 缓存;
  trusted-cost  定义域(含 MX 档,`DseCert.domainX`)、合法性、登记表、选择规则、pick_rd 由 Lean 查;Lean 没建模的代价项
                (MX 档记录的目标值 / 预算 / C_LUTeq、请求目标下的目标值)取表里的,`trusted-terms:` 一行给条数,
                合同逐项列出这些项和它们的 sha256。 -/

open Aivado Aivado.Dse Aivado.DseRd Aivado.DseCert

def parseInt (s : String) : Option Int :=
  if s.startsWith "-" then (s.drop 1).toNat?.map (fun n => -(n : Int)) else s.toNat?.map (fun n => (n : Int))

def optNat (i : Int) : Option Nat := if i < 0 then none else some i.toNat

def optS (o : Option Nat) : String := match o with | some x => toString x | none => "-1"

def rdS (r : Rd) : String := s!"{r.bits}/{r.gw}/{r.cw}"

def b01 (x : Bool) : String := if x then "1" else "0"

structure Claim where
  trec : TRec
  sel : Bool
  selAll : Bool

def main (args : List String) : IO UInt32 := do
  let [path] := args | do IO.eprintln "用法:lake exe dsecert <model/selection_table.txt>"; return 2
  let s ← IO.FS.readFile path
  let mut board : Board := zcu102
  let mut name := ""
  let mut prec : Prec := .int8
  let mut dw := false
  let mut tun := false
  let mut mi : MInfo := { prec := .int8, dw := false, gemm := false, conv := false }
  let mut objKind := ""
  let mut regOk := false
  let mut layers : Array (Option AnyLayer) := #[]
  let mut cands : Array CandInfo := #[]
  let mut kms : Array KMx := #[]
  let mut wtab : Array WTier := #[]
  let mut claims : Array Claim := #[]
  let mut aBest : Int := -1
  let mut aAll : Int := -1
  let mut qs : Array (Nat × Option Nat × Bool × Rd) := #[]
  let mut uClaim : Option (Nat × Nat × Nat) := none
  let mut errs : Array String := #[]
  for line in s.splitOn "\n" do
    let ws := (line.splitOn " ").filter (· ≠ "")
    let a : Array Int := (ws.drop 1).toArray.map (fun x => (parseInt x).getD (-999))
    let n : Nat → Nat := fun i => (a.getD i 0).toNat
    match ws.head? with
    | some "R" => regOk := line == registryLine
    | some "B" => board := ⟨n 0, n 1, n 2⟩
    | some "M" =>
      name := ws.getD 1 ""
      prec := if n 1 == 1 then .fp16 else .int8
      dw := n 2 == 1
      tun := n 3 == 1
      mi := { mi with prec := prec, dw := dw }
    | some "I" => mi := { mi with gemm := n 0 == 1, conv := n 1 == 1 }
    | some "O" => objKind := ws.getD 1 ""
    | some "L" => layers := layers.push (layerOfRow ws)
    | some "K" =>
      if n 0 != cands.size then errs := errs.push s!"K 行的方案号不连续:{line}"
      cands := cands.push { fmtOk := n 1 == 1, wbs := ((ws.drop 3).map (fun x => x.toNat?.getD 8)) }
    | some "KM" =>
      if n 0 != kms.size then errs := errs.push s!"KM 行的方案号不连续:{line}"
      let f := ws.getD 4 "-"
      kms := kms.push { uses := n 1 == 1, busOk := n 2 == 1, fmts := if f == "-" then [] else f.splitOn "," }
    | some "W" =>
      if n 0 != wtab.size then errs := errs.push s!"W 行的序号不连续:{line}"
      let f := ws.getD 5 "-"
      wtab := wtab.push { tout := n 1, rdDw := n 2, calibrated := n 3 == 1,
                          fmts := if f == "-" then none else some (f.splitOn ",") }
    | some "X" =>
      if a.size != 19 then errs := errs.push s!"X 行字段数不对:{line}"
      let r : TRec := { idx := n 0, tout := n 1, tin := n 2, buf := n 3, cand := n 4, tier := optNat (a.getD 5 0),
                        usesMx := n 6 == 1, mxRd := n 7, rd := ⟨n 8, n 9, n 10⟩, value := n 11,
                        luteq4 := optNat (a.getD 12 0), budgetOk := n 13 == 1, overTier := n 14 == 1,
                        calibrated := n 15 == 1, fmtOk := n 16 == 1 }
      claims := claims.push { trec := r, sel := n 17 == 1, selAll := n 18 == 1 }
    | some "A" => aBest := a.getD 0 (-1); aAll := a.getD 1 (-1)
    | some "Q" => qs := qs.push (n 0, optNat (a.getD 1 0), n 2 == 1, ⟨n 3, n 4, n 5⟩)
    | some "U" => uClaim := some (n 0, n 1, n 2)
    | some w => if !w.startsWith "#" then errs := errs.push s!"不认识的行 {w}"
    | none => pure ()
  if !errs.isEmpty then
    for e in errs do IO.eprintln e
    return 2
  let mut bad : Array String := #[]
  let mut out : Array String := #[]
  let note (xs : Array String) (m : String) : Array String := if xs.size < 40 then xs.push m else xs
  out := out.push s!"dsecert: 模型 {name},候选表 {claims.size} 条,精度方案 {cands.size} 个,目标 {objKind}"
  if !regOk then bad := note bad "registry: 证书里的登记表常数和 DseRd.lean 抄的不一样(models/platform_rd.json 改过?)"
  out := out.push s!"registry: {if regOk then "一致" else "不一致"}"
  -- 级别:层表全建模、目标 = 层表走一遍、没有 MX 档 → cost-checked;否则 trusted-cost
  let modeled := layers.all (·.isSome) && objKind == "table" && claims.all (fun c => c.trec.tier.isNone && !c.trec.usesMx)
    && !cands.isEmpty
  let ls := layers.toList.filterMap id
  let fit := (tiers (fun t => fits board prec dw t t none)).1
  let withOver := ls.any (fun l => match l with | .tf (.proj _ _ tok _) => decide (0 < tok) | _ => false)
  let tabRecs := claims.toList.map (·.trec)
  let mut recs : List TRec := tabRecs
  -- 登记表 layer:conv 各项(conv.acc32、conv.wt_group;Premise.registry)在表里每条记录上:定义域只收满足的(regOk),
  -- 违反的记录不该出现在表里(cost-checked 时它也会作为「表里多出」报出来;trusted-cost 时 domainX 同样按它筛)
  let regBad := tabRecs.filter (fun r => !(DseCert.regOk prec ls (cands.getD r.cand default).wbs r.tout r.tin r.buf))
  out := out.push s!"registry: 表里违反登记表 layer:conv 各项(conv.acc32、conv.wt_group)的记录 {regBad.length} 条"
  for r in regBad.take 5 do
    bad := note bad s!"registry: 序号 {r.idx}({r.tout}x{r.tin} 缓存 {r.buf} 方案 {r.cand})违反登记表 layer:conv(conv.wt_group / conv.acc32),不在候选域里"
  if modeled then
    let dom := domain board prec dw tun withOver mi cands.size ls cands.toList
    let der := derived board prec dw fit ls cands.toList dom
    let tkeys := tabRecs.map recKey
    let missing := dom.filter (fun k => !(tkeys.contains k))
    let extra := tkeys.filter (fun k => !(dom.contains k))
    let orderOk := tkeys == dom
    out := out.push s!"domain: Lean 枚举 {dom.length} 点,表里 {tkeys.length} 条;缺 {missing.length}、多 {extra.length}、逐条同序 {if orderOk then "是" else "否"}"
    for k in missing.take 5 do bad := note bad s!"domain: 表里缺 Tout {k.1} Tin {k.2.1} 缓存 {k.2.2.1} 方案 {k.2.2.2.1} 读通路 {rdS k.2.2.2.2}"
    for k in extra.take 5 do bad := note bad s!"domain: 表里多出 Tout {k.1} Tin {k.2.1} 缓存 {k.2.2.1} 方案 {k.2.2.2.1} 读通路 {rdS k.2.2.2.2}"
    if !orderOk && missing.isEmpty && extra.isEmpty then bad := note bad "domain: 键一样但次序 / 重数不同"
    -- 逐条比 Lean 算的和表里的(按键找)
    let mut nv := 0
    let mut nl := 0
    let mut nb := 0
    let mut no := 0
    let mut ns := 0
    let mut ni := 0
    for c in claims do
      let r := c.trec
      match der.find? (fun d => recKey d == recKey r) with
      | none => pure ()
      | some d =>
        if d.idx != r.idx then
          ni := ni + 1
          bad := note bad s!"idx: 表 {r.idx} 在定义域里是第 {d.idx} 点"
        if d.value != r.value then
          nv := nv + 1
          bad := note bad s!"value: 序号 {r.idx}({r.tout}x{r.tin} 缓存 {r.buf} 方案 {r.cand} 读通路 {rdS r.rd})表 {r.value},Lean {d.value}"
        if d.luteq4 != r.luteq4 then
          nl := nl + 1
          bad := note bad s!"luteq4: 序号 {r.idx} 表 {optS r.luteq4},Lean {optS d.luteq4}"
        if d.budgetOk != r.budgetOk then
          nb := nb + 1
          bad := note bad s!"budget: 序号 {r.idx} 表 {b01 r.budgetOk},Lean {b01 d.budgetOk}"
        if d.overTier != r.overTier || d.fmtOk != r.fmtOk || d.calibrated != r.calibrated then
          no := no + 1
          bad := note bad s!"flags: 序号 {r.idx} 第一档放不下 / 格式面积 / 标定 表 {b01 r.overTier}{b01 r.fmtOk}{b01 r.calibrated},Lean {b01 d.overTier}{b01 d.fmtOk}{b01 d.calibrated}"
        if tLegal mi false d != c.sel || tLegal mi true d != c.selAll then
          ns := ns + 1
          bad := note bad s!"legality: 序号 {r.idx}({rdS r.rd})表 selectable/sel_all {b01 c.sel}{b01 c.selAll},Lean {b01 (tLegal mi false d)}{b01 (tLegal mi true d)}"
    out := out.push s!"re-derived: 目标值不同 {nv}、C_LUTeq 不同 {nl}、预算不同 {nb}、档 / 格式 / 标定标记不同 {no}、合法性不同 {ns}、序号不同 {ni}(共 {claims.size} 条)"
    out := out.push s!"trusted-terms: value=0/{claims.size} area=0/{claims.size}(cost-checked:代价项全部由 Lean 重算)"
    recs := der
  else
    -- trusted-cost:定义域(含 MX 档)Lean 自己枚举(DseCert.domainX);每条记录 Lean 定键、序号、档的读口 / 标定、
    -- 用不用 MX、格式面积、第一档放不下,不用 MX 的记录再算预算和 C_LUTeq,目标 = 层表走一遍且层全建模时再算不用 MX 的
    -- 目标值(DseCert.ownRec);其余代价项取表里的(信任,合同逐项列出)。选择在 Lean 的记录上做。
    let kmsL := kms.toList
    let wsL := wtab.toList
    let domX := domainX board prec dw tun withOver mi cands.size ls cands.toList kmsL wsL
    let tkeys : List KeyX := tabRecs.map (fun r => (recKey r, r.tier))
    let missing := domX.filter (fun k => !(tkeys.contains k))
    let extra := tkeys.filter (fun k => !(domX.contains k))
    let orderOk := tkeys == domX
    let tierS : Option Nat → String := fun t => match t with | some i => s!"MX 档 {i}" | none => "不用 MX"
    out := out.push s!"domain: Lean 枚举 {domX.length} 点(含 MX 档 {wtab.size} 档的表),表里 {tkeys.length} 条;缺 {missing.length}、多 {extra.length}、逐条同序 {if orderOk then "是" else "否"}"
    for k in missing.take 5 do bad := note bad s!"domain: 表里缺 Tout {k.1.1} Tin {k.1.2.1} 缓存 {k.1.2.2.1} 方案 {k.1.2.2.2.1} 读通路 {rdS k.1.2.2.2.2} {tierS k.2}"
    for k in extra.take 5 do bad := note bad s!"domain: 表里多出 Tout {k.1.1} Tin {k.1.2.1} 缓存 {k.1.2.2.1} 方案 {k.1.2.2.2.1} 读通路 {rdS k.1.2.2.2.2} {tierS k.2}"
    if !orderOk && missing.isEmpty && extra.isEmpty then bad := note bad "domain: 键一样但次序 / 重数不同"
    let valueModeled := layers.all (·.isSome) && objKind == "table"
    let mut own : List TRec := []
    let mut nVal := 0
    let mut nArea := 0
    let mut nv := 0
    let mut nl := 0
    let mut nb := 0
    let mut no := 0
    let mut ns := 0
    let mut ni := 0
    for c in claims do
      let r := c.trec
      let d := ownRec board prec dw fit ls cands.toList kmsL wsL valueModeled domX r
      own := own ++ [d]
      let mx := r.tier.isSome
      if valueModeled && !mx then nVal := nVal + 1
      if !mx then nArea := nArea + 1
      if d.idx != r.idx then
        ni := ni + 1
        bad := note bad s!"idx: 表 {r.idx} 在定义域里是第 {d.idx} 点"
      if d.value != r.value then
        nv := nv + 1
        bad := note bad s!"value: 序号 {r.idx}({r.tout}x{r.tin} 缓存 {r.buf} 方案 {r.cand} 读通路 {rdS r.rd})表 {r.value},Lean {d.value}"
      if d.luteq4 != r.luteq4 then
        nl := nl + 1
        bad := note bad s!"luteq4: 序号 {r.idx} 表 {optS r.luteq4},Lean {optS d.luteq4}"
      if d.budgetOk != r.budgetOk then
        nb := nb + 1
        bad := note bad s!"budget: 序号 {r.idx} 表 {b01 r.budgetOk},Lean {b01 d.budgetOk}"
      if d.overTier != r.overTier || d.fmtOk != r.fmtOk || d.calibrated != r.calibrated || d.usesMx != r.usesMx || d.mxRd != r.mxRd then
        no := no + 1
        bad := note bad s!"flags: 序号 {r.idx} 第一档放不下 / 格式面积 / 标定 / 用 MX / MX 读口 表 {b01 r.overTier}{b01 r.fmtOk}{b01 r.calibrated}{b01 r.usesMx} {r.mxRd},Lean {b01 d.overTier}{b01 d.fmtOk}{b01 d.calibrated}{b01 d.usesMx} {d.mxRd}"
      if tLegal mi false d != c.sel || tLegal mi true d != c.selAll then
        ns := ns + 1
        bad := note bad s!"legality: 序号 {r.idx}({rdS r.rd})表 selectable/sel_all {b01 c.sel}{b01 c.selAll},Lean {b01 (tLegal mi false d)}{b01 (tLegal mi true d)}"
    out := out.push s!"re-derived: 目标值 {nVal}/{claims.size} 条、预算 + C_LUTeq {nArea}/{claims.size} 条;不同:目标值 {nv}、C_LUTeq {nl}、预算 {nb}、档 / 格式 / 标定 / MX 标记 {no}、合法性 {ns}、序号 {ni}"
    out := out.push s!"trusted-terms: value={claims.size - nVal}/{claims.size} area={claims.size - nArea}/{claims.size}({if valueModeled then "目标值只对 MX 档记录信任" else "目标不是层表走一遍 / 有没建模的层:目标值全部信任"};MX 档记录的预算和 C_LUTeq 按档表的面积,信任)"
    recs := own
  -- 选择
  let ub := tableSelect mi false recs
  let uba := tableSelect mi true recs
  let li : Int := match ub with | some r => r.idx | none => -1
  let la : Int := match uba with | some r => r.idx | none => -1
  out := out.push s!"selection: Lean 选 {li} / sel_all {la};证书声称 {aBest} / {aAll}"
  if li != aBest || la != aAll then bad := note bad s!"selection: Lean {li} / {la},证书 {aBest} / {aAll}"
  match ub with
  | some r => out := out.push s!"selection: {r.tout}x{r.tin} 缓存 {r.buf} 方案 {r.cand} 读通路 {rdS r.rd} 目标值 {r.value}"
  | none => pure ()
  -- pick_rd
  let mut nq := 0
  for (t, ti, mxf, rd) in qs do
    let lr := tablePickRd mi recs t ti mxf
    if lr != rd then
      nq := nq + 1
      bad := note bad s!"pick_rd: Tout {t} Tin {optS ti} mx=False {b01 mxf}:Lean {rdS lr},证书 {rdS rd}"
  out := out.push s!"pick_rd: {qs.size} 次,不同 {nq}"
  -- 生成用的阵列和缓存(层全建模时;不看目标种类和 MX:`dse_to_build.pick` 在 256 位、最大缓存上按层表走一遍取阵列)
  let buildChecked := layers.all (·.isSome) && !layers.isEmpty
  if buildChecked then
    match uClaim with
    | none => bad := note bad "build: 证书里没有 U 行"
    | some (ct, cti, cbuf) =>
      match pickArr board prec dw tun ls with
      | none => bad := note bad "build: Lean 在预算内找不到阵列"
      | some (t, ti) =>
        let buf := if prec = .int8 then pickBuf recs ub t ti (bigGroup ls t ti) else 0
        out := out.push s!"build: Lean 阵列 {t}x{ti} 缓存 {buf};证书 {ct}x{cti} 缓存 {cbuf}"
        if (t, ti, buf) != (ct, cti, cbuf) then bad := note bad s!"build: Lean {t}x{ti} 缓存 {buf},证书 {ct}x{cti} 缓存 {cbuf}"
  else
    out := out.push "build: 没有重算(层表有没建模的层:生成用的阵列 / 缓存取证书里的)"
  out := out.push (if modeled then
      "re-derived: 定义域(含登记表 layer:conv 各项)、目标值(层表走一遍)、C_LUTeq、预算(含读通路面积)、第一档放不下、读通路合法性、两段选择、pick_rd、生成的阵列 / 缓存;" ++
      "trusted: 层表(L 行)、精度方案(K 行:方案数、每层权重位宽、格式面积有数)、目标种类(O 行)、板子预算(B 行)"
    else
      "re-derived: 定义域(含 MX 档、登记表 layer:conv 各项)、读通路合法性、MX 档的读口 / 标定、两段选择、pick_rd、生成的阵列 / 缓存(层全建模时)、不用 MX 的记录的预算和 C_LUTeq(目标建了模时还有目标值);" ++
      "trusted: trusted-terms 那一行的代价项、MX 档表(W 行)、精度方案(K / KM 行)、层表(L 行)、目标种类(O 行)、板子预算(B 行)")
  for m in out do IO.println m
  for m in bad do IO.println s!"  ✗ {m}"
  let lvl := if modeled then "cost-checked" else "trusted-cost"
  IO.println s!"VERDICT {if bad.isEmpty then "PASS" else "FAIL"} level={lvl} mismatches={bad.size}"
  return (if bad.isEmpty then 0 else 1)
