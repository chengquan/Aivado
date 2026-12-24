/-
i8ref —— 把 AivadoFormal 里证明用的那套定义直接拿来算数,和 RTL 仿真对拍。

  i8ref conv <dump 文件>              读 tb_convint8_pc 带 +lean_dump=<文件> 写出的数据:
                                      用 convAt + requant*Spec(规格)和 runGroup + requant*Rtl(硬件模型)各算一遍,
                                      再和文件里 RTL 实际写回的输出逐个比。
  i8ref requant-vectors <文件> <N>    生成重量化的测试向量(边角值全排列 + N 组随机数),每行带 RTL 模型算出的期望值,
                                      给 formal/cosim/tb_requant_lean.v 喂真正的 common_core_requant(pc_mode 0 / 1;原件 convi8_requantize 在 B2 删了)。

  i8ref fp-vectors <目录> <N>         浮点库(common/fp)五个子库、各档路数的测试向量:每个配置一个文件,
                                      每行带模型(FpLib.lean 的 *Hw)算出的期望输出和两个标志,
                                      给 formal/cosim/tb_fp_lean.v 喂真正的 common_fp_fp16fp16_mac_top 等模块。

  i8ref fp2-vectors <目录> <N>        浮点库剩下的部分:两输入乘法器 / 加法器、格式转换、比较器、e^x 近似、FPCINT_mac。
                                      单输入的三个模块(FP16→FP20、FP20→FP16、e^x)把全部输入都列出来;其余每个配置 N 行。
                                      给 formal/cosim/tb_fp2_lean.v 用。

  i8ref mvm-vectors <目录>            矩阵乘算子(ops/gemm)的整算子对拍:几次 op 的寄存器值、DRAM 里的激活和权重、
                                      期望的输出(Mvm.lean 的 mvmOut),写成 mvm_ops.txt,给 formal/cosim/tb_mvm_lean.v 用。
  i8ref mvm-case <目录> <Tout> <种子> mode,k,n,m[,dmode] …   同上,但 op 由命令行给(反例搜索 formal/cosim/cex_search.py 用);
                                      每个 op 另打一行起跑检查前提 wt_fit(⌈n/Tout⌉ × k 取整 ≤ WT BUF 行数)。

  i8ref softmax-vectors <目录>        Softmax 算子的整算子对拍(Softmax.lean 的 smOut),写成 softmax_ops.txt,格式同 mvm_ops.txt,
                                      用同一个台 formal/cosim/tb_mvm_lean.v 跑(formal/cosim/run_softmax.sh)。
  i8ref ln-vectors <目录> [集合] [Tout]     LayerNorm 算子的整算子对拍(LayerNorm.lean 的 lnOut),写成 ln_ops.txt,格式同 mvm_ops.txt。
  i8ref pool-vectors <目录> <集合> <TOUT> <floor>   池化算子(ops/pool)的整算子对拍(Pool.lean 的 plPix),写成 pool_ops.txt,
                                      给 formal/cosim/tb_pool_lean.v 用(formal/cosim/run_pool.sh)。
  i8ref dw-vectors <目录> <集合> <每拍通道数>   深度可分卷积(ops/dw)的整算子对拍(Depthwise.lean 的 dwOut),写成 dw_ops.txt,
                                      格式同 pool_ops.txt,用同一个台(编译宏 LEAN_DUT_DW;formal/cosim/run_dw.sh)。
  i8ref dw-case <目录> <每拍通道数> <行尾空字节> <种子> NG,Hin,Win,Sy,Sx,Py,Px,relu,inOff,outOff …   同上,op 由命令行给(反例搜索用)。
  i8ref convfp-vectors <目录> [集合]  浮点卷积(ops/conv)的整算子对拍(ConvFp.lean 的 cfPix),写成 convfp_ops.txt,格式同 mvm_ops.txt(每个 op 32 个寄存器);
                                      用 formal/cosim/tb_mvm_lean.v 跑(formal/cosim/run_convfp.sh)。
  i8ref mx-check <用例目录>          MX 算子(GEMM 的 MX 档):读 tb_mx_acc 的用例目录(models/mx/mx_tb_gen.py 生成的 cfg.hex / mem.hex),
                                      用 Mx.lean 的 mxRowOut 算每个输出,与 RTL 写回的 out.hex、Python 参考的 expect.hex 逐位比(formal/cosim/run_mx.sh)。
  i8ref ln-sweep                      只跑模型:一个像素里各通道挤在一起时(标准差相对均值很小),LayerNorm 的输出离浮点真值多远。
  i8ref dse-check <导出文件>          设计空间探索(models/dse.py):读 formal/dse/dse_dump.py 导出的成本(LUT / DSP / BRAM / C_LUTeq)、
                                      预算、档位、层延迟(卷积一族 + transformer 一族)、整网选型,用 Dse.lean 的函数逐项重算、逐项比;
                                      再查选出来的配置满足 INT8 卷积定理的前提和位宽规则(formal/dse/run_dse_check.sh)。
                                      第二段(读通路宽度,DseRd.lean):登记表指纹(R)、每层在每套读通路下的延迟(Z)、
                                      不钉读通路时的两段选择(V / W,`DseRd.unified2` 用自己的代价式子重选)。

这里没有另写一套参考实现:算数用的就是定理里出现的那几个函数。

寄存器的编号:*_ops.txt 里每个 op 的寄存器值仍按 B4(2026-12)之前的编号写(矩阵部件 reg2 … reg17、
浮点卷积 reg2 … reg33、池化 / 深度可分卷积是「编号 值」对)——这些是生成器和定理里一直用的配置量。
B4 起每个算子一个窗口、一份生成的寄存器文件,run_*.sh 在喂给测试台之前用 formal/cosim/csr_legacy.py
按规格里每个字段的旧位置(scripts/csr/specs/<名>.json 的 legacy,docs/csr/<名>_csr.md 末尾那张表)
翻成「窗口 + 字节偏移 + CTRL 起跑字」。生成器本身不碰地址。
-/
import AivadoFormal

open Aivado

def parseInts (ws : List String) : Array Int := (ws.filterMap String.toInt?).toArray

structure Dump where
  cfg : Array Int := #[]
  act : Array Int := #[]
  wt  : Array Int := #[]
  pc  : Array Int := #[]
  out : Array Int := #[]

def readDump (path : String) : IO Dump := do
  let s ← IO.FS.readFile path
  let mut d : Dump := {}
  for line in s.splitOn "\n" do
    let ws := (line.splitOn " ").filter (· ≠ "")
    match ws with
    | "cfg" :: r => d := { d with cfg := parseInts r }
    | "act" :: r => d := { d with act := parseInts r }
    | "wt"  :: r => d := { d with wt  := parseInts r }
    | "pc"  :: r => d := { d with pc  := parseInts r }
    | "out" :: r => d := { d with out := parseInts r }
    | _ => pure ()
  return d

def checkConv (path : String) : IO UInt32 := do
  let d ← readDump path
  if d.cfg.size < 16 then
    IO.eprintln s!"i8ref: {path}: cfg 行不完整"; return 2
  let g (i : Nat) : Nat := (d.cfg.getD i 0).toNat
  let (CHIN, CHOUT, HIN, WIN, KY, KX) := (g 0, g 1, g 2, g 3, g 4, g 5)
  let (SY, SX, PY, PX, TIN, TOUT) := (g 6, g 7, g 8, g 9, g 10, g 11)
  let pcMode := g 12 != 0
  let relu := g 13 != 0
  let reqShift := g 14
  if g 15 != 0 then
    IO.eprintln "i8ref: RES_MODE=1(带残差)这一版模型还没有"; return 2
  let HOUT := (HIN + 2 * PY - KY) / SY + 1
  let WOUT := (WIN + 2 * PX - KX) / SX + 1
  let c : ConvCfg := { CHin := CHIN, Hin := HIN, Win := WIN, Wout := WOUT, Ky := KY, Kx := KX,
                       Sy := SY, Sx := SX, Py := PY, Px := PX, TIN := TIN, TOUT := TOUT,
                       G := (CHIN + TIN - 1) / TIN }
  -- 输入特征图;通道号 ≥ CHIN 的位置(补齐出来的)在硬件里是 SRAM 里的任意内容,这里故意给一个非零的数,
  -- 靠权重补 0 让它不起作用 —— 与 tb 的 load_wt 做法一致,也就是定理里的 hpad。
  let x : Nat → Nat → Nat → Int := fun ci h w =>
    if ci < CHIN then d.act.getD ((ci * HIN + h) * WIN + w) 0 else 77
  let w : Nat → Nat → Nat → Nat → Int := fun co ci ky kx =>
    if co < CHOUT ∧ ci < CHIN then d.wt.getD (((co * CHIN + ci) * KY + ky) * KX + kx) 0 else 0
  let total := CHOUT * HOUT * WOUT
  if d.out.size != total then
    IO.eprintln s!"i8ref: out 有 {d.out.size} 个数,应为 {total}"; return 2
  let mut badSpec := 0     -- 规格 ≠ RTL
  let mut badModel := 0    -- 硬件模型 ≠ RTL
  let mut shown := 0
  -- 累加存储的初值故意不是 0:定理说结果与它无关
  let m0 : AccMem := fun p j => 1000003 * (p : Int) + 12345 * (j : Int) + 7
  for co in [0:CHOUT] do
    let cg := co / TOUT
    let j := co % TOUT
    let (mult, bias, shiftN) :=
      if pcMode then (d.pc.getD (3 * co) 0, d.pc.getD (3 * co + 1) 0, (d.pc.getD (3 * co + 2) 0).toNat)
      else (0, 0, reqShift)
    for ho in [0:HOUT] do
      for wo in [0:WOUT] do
        let P := ho * WOUT + wo
        let st := P / TOUT
        let p := P % TOUT
        let N := min TOUT (HOUT * WOUT - st * TOUT)
        let rtl := d.out.getD ((co * HOUT + ho) * WOUT + wo) 0
        -- 规格
        let accSpec := convAt c x w co ho wo
        let qSpec := if pcMode then requantPcSpec accSpec mult bias shiftN relu
                     else requantSpec accSpec shiftN relu
        -- 硬件模型:循环次序 + 32 位累加器 + 重量化的位向量模型
        let accHw := runGroup c x w st cg N m0 p j
        let acc32 := BitVec.ofInt 32 accHw
        let sh := BitVec.ofNat 5 shiftN
        let qModel := if pcMode then
            (requantPcRtl acc32 sh relu true (BitVec.ofInt 18 mult) (BitVec.ofInt 16 bias)).toInt
          else (requantRtl acc32 sh relu).toInt
        if qSpec != rtl then badSpec := badSpec + 1
        if qModel != rtl then badModel := badModel + 1
        if (qSpec != rtl || qModel != rtl) && shown < 10 then
          shown := shown + 1
          IO.println s!"  不一致 co={co} ho={ho} wo={wo}: RTL={rtl} 规格={qSpec} 硬件模型={qModel} (累加和 规格={accSpec} 模型={accHw})"
  IO.println s!"conv: CHin={CHIN} CHout={CHOUT} {HIN}x{WIN} K={KY}x{KX} Tin={TIN} Tout={TOUT} pc_mode={pcMode} relu={relu}"
  IO.println s!"  输出 {total} 个;规格 ≠ RTL: {badSpec};硬件模型 ≠ RTL: {badModel}"
  if badSpec == 0 && badModel == 0 then
    IO.println "LEAN-COSIM conv: PASS"; return 0
  else
    IO.println "LEAN-COSIM conv: FAIL"; return 1

/-- 简单的线性同余随机数(只为了可重复,不讲究质量)。 -/
def lcg (s : Nat) : Nat := (s * 6364136223846793005 + 1442695040888963407) % 18446744073709551616

def toSigned (bits : Nat) (v : Nat) : Int :=
  let m := v % (2 ^ bits)
  if m ≥ 2 ^ (bits - 1) then (m : Int) - (2 ^ bits : Nat) else m

def genRequant (path : String) (n : Nat) : IO UInt32 := do
  let h ← IO.FS.Handle.mk path .write
  let mut lines := 0
  let mut specChecked := 0
  let mut specBad := 0
  let emit (acc : Int) (shift : Nat) (relu : Bool) (mult bias : Int) : IO (Bool × Bool) := do
    let a := BitVec.ofInt 32 acc
    let s := BitVec.ofNat 5 shift
    let m := BitVec.ofInt 18 mult
    let b := BitVec.ofInt 16 bias
    let q0 := (requantRtl a s relu).toInt
    let qp0 := (requantPcRtl a s relu false m b).toInt
    let qp1 := (requantPcRtl a s relu true m b).toInt
    h.putStrLn s!"{acc} {shift} {if relu then 1 else 0} {mult} {bias} {q0} {qp0} {qp1}"
    -- 顺手再验一遍定理说的事(定理已经证了,这里只是防打字错误)
    let pre := acc + roundBias shift ≤ 2147483647
    let ok0 := !pre || q0 == requantSpec acc shift relu
    let ok1 := qp1 == requantPcSpec acc mult bias shift relu
    return (pre, ok0 && ok1)
  let accs : List Int := [0, 1, -1, 2, -2, 127, 128, -128, -129, 255, 256, -256, 32767, -32768,
    65535, 1073741823, 1073741824, -1073741824, 2147483646, 2147483647, -2147483647, -2147483648]
  let mults : List Int := [0, 1, -1, 181, 131071, -131072]
  let biases : List Int := [0, 3, -3, 32767, -32768]
  for acc in accs do
    for shift in [0:32] do
      for relu in [false, true] do
        for mult in mults do
          for bias in biases do
            let (pre, ok) ← emit acc shift relu mult bias
            lines := lines + 1
            if pre then specChecked := specChecked + 1
            if !ok then specBad := specBad + 1
  let mut seed := 20261120
  for _ in [0:n] do
    seed := lcg seed; let acc := toSigned 32 (seed / 4294967296)
    seed := lcg seed; let shift := (seed / 4294967296) % 32
    seed := lcg seed; let relu := (seed / 4294967296) % 2 == 1
    seed := lcg seed; let mult := toSigned 18 (seed / 4294967296)
    seed := lcg seed; let bias := toSigned 16 (seed / 4294967296)
    let (pre, ok) ← emit acc shift relu mult bias
    lines := lines + 1
    if pre then specChecked := specChecked + 1
    if !ok then specBad := specBad + 1
  h.flush
  IO.println s!"requant-vectors: 写了 {lines} 行到 {path};其中 {specChecked} 行满足整层版的前提;模型与规格不一致 {specBad} 行"
  return (if specBad == 0 then 0 else 1)

/-! ## 浮点库的向量 -/

def hexStr (n : Nat) : String := String.ofList (Nat.toDigits 16 n)

/-- 造一个浮点位型。eb / mb = 指数、尾数位宽;mode 选花样;base 是这一行的指数基准。 -/
def genWord (eb mb mode base r1 r2 : Nat) : Nat :=
  let emax := 2 ^ eb - 1
  let mk (s e m : Nat) : Nat := (s % 2) * 2 ^ (eb + mb) + (min e emax) * 2 ^ mb + m % 2 ^ mb
  match mode with
  | 0 => r1 % 2 ^ (1 + eb + mb)                                      -- 整个位型均匀随机
  | 1 => mk (r1 / 2 ^ mb) (base + r2 % 4) r1                         -- 指数挤在 base 附近(对阶只移几位)
  | 2 => mk (r1 / 2 ^ mb) (base + r2 % 12) r1                        -- 指数散开一些(有的路被移掉一部分)
  | 3 => if r2 % 4 != 0 then (r2 / 4 % 2) * 2 ^ (eb + mb)            -- 多数路是 ±0
         else if r2 / 8 % 2 == 0 then mk (r1 / 2 ^ mb) 0 r1           -- 次正规数
         else mk (r1 / 2 ^ mb) (base + r2 / 16 % 8) r1
  | _ =>                                                             -- 边角值
    let tbl : List Nat := [0, 1, 2 ^ mb - 1, 2 ^ mb, 2 ^ mb + 1, (emax - 1) * 2 ^ mb + (2 ^ mb - 1),
      emax * 2 ^ mb, emax * 2 ^ mb + (2 ^ mb - 1), (2 ^ (eb - 1) - 1) * 2 ^ mb, 2 * 2 ^ mb]
    tbl.getD (r1 % tbl.length) 0 + (r2 % 2) * 2 ^ (eb + mb)

inductive FpKind where
  | ffm | ta | tsa | fta
  deriving BEq

def genFp (dir : String) (count : Nat) : IO UInt32 := do
  let cfgs : List (String × FpKind × Nat × Nat) :=
    [("ffm_4", .ffm, 2, 4), ("ffm_8", .ffm, 3, 8), ("ffm_16", .ffm, 4, 16), ("ffm_32", .ffm, 5, 32),
     ("ffm21", .ffm, 5, 21),
     ("ta_4", .ta, 2, 4), ("ta_8", .ta, 3, 8), ("ta_16", .ta, 4, 16), ("ta_32", .ta, 5, 32),
     ("tsa_4", .tsa, 2, 4), ("tsa_8", .tsa, 3, 8), ("tsa_16", .tsa, 4, 16), ("tsa_32", .tsa, 5, 32),
     ("fta_4", .fta, 2, 4), ("fta_8", .fta, 3, 8), ("fta_16", .fta, 4, 16), ("fta_32", .fta, 5, 32),
     -- 64 路:现有的构建都走不到这一档(头文件只给 4 / 8 / 16 / 32),RTL 里有这个分支;行数取四分之一
     ("ffm_64", .ffm, 6, 64), ("ta_64", .ta, 6, 64), ("tsa_64", .tsa, 6, 64), ("fta_64", .fta, 6, 64)]
  let mut seed := 20261121
  let mut treeBad := 0     -- 「照 RTL 结构写的比较树」与「最大值、减法」算出来不一样的行数(定理说是 0)
  let mut errBad := 0      -- 正常情况下误差界不成立的行数(定理说是 0)
  let mut total := 0
  for (name, kind, L, n) in cfgs do
    let h ← IO.FS.Handle.mk s!"{dir}/{name}.txt" .write
    let (eb, mb) := if kind == .fta then (6, 13) else (5, 10)
    let signBit := 2 ^ (eb + mb)
    -- 每行返回:(比较树两种写法一致, 误差界成立, 这一行属于哪一类)
    --   类别:0 = vld 为 0;1 = 和恰为 0;2 = 下溢;3 = 饱和;4 = 正常且对阶一位没丢;5 = 正常且对阶丢了位
    --   第 4 个分量:正常情况下和不到 14 位(规格化是往左补 0,不截断)
    let emit (vld : Bool) (a b : Array Nat) : IO (Bool × Bool × Nat × Bool) := do
      let fa : Nat → Nat := fun i => a.getD i 0
      let fb : Nat → Nat := fun i => b.getD i 0
      let (hw, md, sk, lanes) : FpOut × FpOut × Sk × (Nat → Lane) := match kind with
        | .ffm => (ffmHw L n vld fa fb, ffmRun L n vld fa fb, skFFM L, ffmLanes vld fa fb)
        | .ta  => (taHw L n vld fa, taRun L n vld fa, skTA L, taLanes vld fa)
        | .tsa => (tsaHw L n vld fa, tsaRun L n vld fa, skTSA L, tsaLanes vld fa)
        | .fta => (ftaHw L n vld fa, ftaRun L n vld fa, skFTA L, ftaLanes vld fa)
      let ws := (List.range n).map (fun i => hexStr (fa i)) ++
        (if kind == .ffm then (List.range n).map (fun i => hexStr (fb i)) else [])
      h.putStrLn (String.intercalate " " ([if vld then "1" else "0"] ++ ws ++
        [hexStr hw.out, if hw.ovf then "1" else "0", if hw.unf then "1" else "0"]))
      -- 顺手把定理说的事再算一遍(定理已经证了,这里只是防打字错误)
      let S := sk.sum n lanes
      let X := maxTo n (exs lanes)
      let V := exact n lanes
      let i := msbIdx sk.OW S.natAbs
      let lost := ((2 ^ sk.G : Nat) : Int) * V != ((2 ^ X : Nat) : Int) * S
      let normal := S != 0 && !hw.ovf && !hw.unf
      let E := ((2 ^ (sk.G + 12) : Nat) : Int) * V - ((2 ^ sk.D : Nat) : Int) * fp20Val md.out
      let bound : Int := ((2 ^ (X + 12) * (n + 2 ^ (i - 13)) : Nat) : Int)
      let errOk := !normal || (decide (-bound < E) && decide (E < bound))
      let cat := if !vld then 0 else if S == 0 then 1 else if hw.unf then 2 else if hw.ovf then 3
                 else if lost then 5 else 4
      return (decide (hw = md), errOk, cat, normal && i < 13)
    let mut lines := 0
    let mut cats : Array Nat := Array.replicate 6 0
    let mut short := 0
    -- 固定的几行:全 0、全是最大的数(饱和)、全是最小的次正规数、FpLib.lean 里两条例子用的输入
    let big := (2 ^ eb - 2) * 2 ^ mb + (2 ^ mb - 1)
    let fixed : List (Bool × List Nat × List Nat) :=
      [(true, [], []), (false, List.replicate n big, List.replicate n big),
       (true, List.replicate n big, List.replicate n big),
       (true, List.replicate n (big + signBit), List.replicate n big),
       (true, List.replicate n 1, List.replicate n 1),
       (true, [0x0000, 0x0800], [0x7800, 0x0800]), (true, [0x0000, 0x0800], [0x0000, 0x0800]),
       (true, [0x3000, 0x3000], [0x3000, 0xB000]), (true, [big, big + signBit], [big, big])]
    for (vld, la, lb) in fixed do
      let (t, e, c, sh) ← emit vld la.toArray lb.toArray
      if !t then treeBad := treeBad + 1
      if !e then errBad := errBad + 1
      cats := cats.modify c (· + 1)
      if sh then short := short + 1
      lines := lines + 1
    for _ in [0:(if n == 64 then count / 4 else count)] do
      seed := lcg seed
      let r := seed / 4294967296
      let mode := r % 8
      let wm := if mode == 5 then 1 else if mode ≥ 6 then mode - 6 else mode   -- 5 = 相消(见下);6、7 再各来一份 0、1
      let base := (r / 8) % (2 ^ eb - 2)
      let vld := (r / 65536) % 16 != 0
      let mut a : Array Nat := #[]
      let mut b : Array Nat := #[]
      for _ in [0:n] do
        seed := lcg seed; let r1 := seed / 4294967296
        seed := lcg seed; let r2 := seed / 4294967296
        seed := lcg seed; let r3 := seed / 4294967296
        seed := lcg seed; let r4 := seed / 4294967296
        a := a.push (genWord eb mb wm base r1 r2)
        b := b.push (genWord eb mb wm (2 ^ eb - 3 - base) r3 r4)
      if mode == 5 then
        -- 相消:后一半 = 前一半取负。和恰好为 0;再以 3/4 的概率动一路的尾数,让残差很小但不为 0
        let half := n / 2
        for i in [0:half] do
          if kind == .ffm then
            a := a.set! (half + i) (a.getD i 0)
            b := b.set! (half + i) (b.getD i 0 ^^^ signBit)
          else
            a := a.set! (half + i) (a.getD i 0 ^^^ signBit)
        if (r / 1048576) % 4 != 0 then
          let j := (r / 4194304) % n
          a := a.set! j (a.getD j 0 ^^^ (2 ^ ((r / 67108864) % mb)))
      let (t, e, c, sh) ← emit vld a b
      if !t then treeBad := treeBad + 1
      if !e then errBad := errBad + 1
      cats := cats.modify c (· + 1)
      if sh then short := short + 1
      lines := lines + 1
    h.flush
    total := total + lines
    IO.println s!"fp-vectors: {name}: {lines} 行 | vld=0 {cats[0]!} | 和为0 {cats[1]!} | 下溢 {cats[2]!} | 饱和 {cats[3]!} | 正常 {cats[4]! + cats[5]!}(其中对阶丢了位 {cats[5]!},和不到14位 {short})"
  IO.println s!"fp-vectors: 共 {total} 行写到 {dir};比较树模型与「最大值、减法」不一致 {treeBad} 行;误差界不成立 {errBad} 行"
  return (if treeBad == 0 && errBad == 0 then 0 else 1)

/-! ## 浮点库第二批的向量:两输入模块、格式转换、比较器、e^x 近似、FPCINT_mac -/

def b2s (b : Bool) : String := if b then "1" else "0"

/-- 位型按这个库的读法转成浮点数(只用来量 e^x 近似离真值多远,不进任何证明)。 -/
def fp16ToFloat (x : Nat) : Float :=
  let m := Float.ofNat (fp16Man x) * Float.ofNat (2 ^ (fp16Exp x - 1)) / Float.ofNat (2 ^ 24)
  if fp16Neg x then -m else m

def fp20ToFloat (x : Nat) : Float := Float.ofInt (fp20Val x) / Float.ofNat (2 ^ 43)

def pct (x : Float) : String := s!"{(x * 100000).round / 1000}%"

def genFp2 (dir : String) (count : Nat) : IO UInt32 := do
  let mut seed := 20261122
  let mut bad := 0          -- 定理说的事在某一行上不成立(应当是 0)
  let mut total := 0
  -- ① 两输入模块:每行  a b out f1 f2
  let two : List (String × Nat) :=
    [("mul16", 0), ("add16", 1), ("mul20", 2), ("add20", 3), ("mul20x", 4), ("cmp16", 5)]
  for (name, kind) in two do
    let h ← IO.FS.Handle.mk s!"{dir}/{name}.txt" .write
    let (eb, mb) := if kind == 2 || kind == 3 || kind == 4 then (6, 13) else (5, 10)
    let signBit := 2 ^ (eb + mb)
    let bias := 2 ^ (eb - 1) - 1
    let emax := 2 ^ eb - 1
    let mk (s e m : Nat) : Nat := (s % 2) * signBit + (min e emax) * 2 ^ mb + m % 2 ^ mb
    -- 类别:0 = 有操作数的指数域为 0;1 = 下溢(加法器:含和为 0);2 = 饱和;3 = 正常;比较器:0 = 数值相等,3 = 其余
    let mut cats : Array Nat := Array.replicate 4 0
    let mut lines := 0
    let big := (emax - 1) * 2 ^ mb + (2 ^ mb - 1)
    let fixed : List (Nat × Nat) :=
      [(0, 0), (signBit, 0), (0, signBit), (signBit, signBit), (big, big), (big, big + signBit),
       (big + signBit, big + signBit), (1, 1), (2 ^ mb, 2 ^ mb), (bias * 2 ^ mb, bias * 2 ^ mb),
       (emax * 2 ^ mb, bias * 2 ^ mb), (emax * 2 ^ mb + 2 ^ mb - 1, emax * 2 ^ mb + 2 ^ mb - 1)]
    for it in [0:count + fixed.length] do
      seed := lcg seed; let r := seed / 4294967296
      seed := lcg seed; let r1 := seed / 4294967296
      seed := lcg seed; let r2 := seed / 4294967296
      seed := lcg seed; let r3 := seed / 4294967296
      seed := lcg seed; let r4 := seed / 4294967296
      let mode := r % 8
      let base := (r / 8) % (emax - 1)
      let (a, b) : Nat × Nat :=
        if it < fixed.length then fixed.getD it (0, 0)
        else match mode with
        | 0 => (genWord eb mb 0 base r1 r2, genWord eb mb 0 base r3 r4)
        | 1 => (genWord eb mb 0 base r1 r2, genWord eb mb 0 base r3 r4)
        | 2 => (genWord eb mb 1 base r1 r2, genWord eb mb 1 base r3 r4)       -- 指数挨着
        | 3 =>                                                                -- 几乎相等 / 相消
          let a := genWord eb mb 1 base r1 r2
          let b0 := (if r4 % 8 == 1 then a else a ^^^ signBit) ^^^ (if r3 % 4 == 0 then 0 else r3 / 4 % 16)
          (a, if r4 / 8 % 4 == 0 && b0 / 2 ^ mb % 2 ^ eb < emax then b0 + 2 ^ mb else b0)
        | 4 => (genWord eb mb 4 base r1 r2, genWord eb mb 4 base r3 r4)       -- 边角值
        | 5 =>                                                                -- 乘积的指数在 0 附近
          let ea := 1 + base % bias
          (mk (r1 / 2 ^ mb) ea r1, mk (r3 / 2 ^ mb) (bias + r4 % 6 - 2 - ea) r3)
        | 6 =>                                                                -- 乘积 / 和的指数在饱和线附近
          let ea := bias + base % (bias + 1)
          (mk (r1 / 2 ^ mb) ea r1, mk (r3 / 2 ^ mb) (3 * bias + r4 % 6 - 3 - ea) r3)
        | _ => (genWord eb mb 3 base r1 r2, genWord eb mb 0 base r3 r4)       -- 一边多半是 0 / 次正规数
      let ea := a / 2 ^ mb % 2 ^ eb
      let ebb := b / 2 ^ mb % 2 ^ eb
      let (o, ok, cat) : FpOut × Bool × Nat := match kind with
        | 0 =>
          let o := mul16 a b
          let E := mulE 1024 15 (dec16 a) (dec16 b)
          let normal := ea != 0 && ebb != 0 && decide (0 < E) && decide (E ≤ 30)
          let ok := !normal || (fp16Neg o.out == (fp16Neg a != fp16Neg b) &&
            decide (fp16Mag o.out * 16777216 ≤ fp16Mag a * fp16Mag b) &&
            decide (fp16Mag a * fp16Mag b < (fp16Mag o.out + 2 ^ (fp16Exp o.out - 1)) * 16777216))
          (o, ok, if ea == 0 || ebb == 0 then 0 else if o.unf then 1 else if o.ovf then 2 else 3)
        | 1 =>
          let o := add16 a b
          let R := addR 1024 (dec16 a) (dec16 b)
          let E := addE 1024 13 (dec16 a) (dec16 b)
          let normal := R != 0 && decide (0 < E) && decide (E ≤ 30)
          let d : Int := 4 * (fp16ValN a + fp16ValN b) - 4 * fp16Val o.out
          let bd : Int := ((2 ^ max ea ebb + 4 * 2 ^ (fp16Exp o.out - 1) : Nat) : Int)
          let ok := (!normal || (decide (-bd < d) && decide (d < bd))) && decide (o.out / 1024 % 32 ≤ 30)
          (o, ok, if R == 0 || o.unf then 1 else if o.ovf then 2 else 3)
        | 2 =>
          let o := mul20 a b
          let E := mulE 8192 31 (dec20 a) (dec20 b)
          let normal := ea != 0 && ebb != 0 && decide (0 < E) && decide (E ≤ 62)
          let ok := !normal || (fp20Neg o.out == (fp20Neg a != fp20Neg b) &&
            decide (fp20Mag o.out * 8796093022208 ≤ fp20Mag a * fp20Mag b) &&
            decide (fp20Mag a * fp20Mag b < (fp20Mag o.out + 2 ^ (fp20Exp o.out - 1)) * 8796093022208))
          (o, ok, if ea == 0 || ebb == 0 then 0 else if o.unf then 1 else if o.ovf then 2 else 3)
        | 3 =>
          let o := add20 a b
          let R := addR 8192 (dec20 a) (dec20 b)
          let E := addE 8192 16 (dec20 a) (dec20 b)
          let normal := R != 0 && decide (0 < E) && decide (E ≤ 62)
          let d : Int := 4 * (fp20ValN a + fp20ValN b) - 4 * fp20Val o.out
          let bd : Int := ((2 ^ max ea ebb + 4 * 2 ^ (fp20Exp o.out - 1) : Nat) : Int)
          let ok := !normal || (decide (-bd < d) && decide (d < bd))
          (o, ok, if R == 0 || o.unf then 1 else if o.ovf then 2 else 3)
        | 4 =>
          let o := mul20x a b
          let E := mulE 8192 31 (dec20 a) (dec20 b)
          let normal := ea != 0 && ebb != 0 && decide (0 < E) && decide (E ≤ 62)
          -- 两个操作数都是正规数、结果指数 ≤ 0 时:输出应当是「精确乘积按 2^-43 向下取整」(次正规数;这一条没有定理,只在这里逐行核)
          let subres := ea != 0 && ebb != 0 && decide (E ≤ 0)
          let ok := (!normal || o.out == (mul20 a b).out) &&
            (!subres || (fp20Mag o.out == fp20Mag a * fp20Mag b / 8796093022208 &&
              (fp20Mag o.out == 0 || fp20Neg o.out == (fp20Neg a != fp20Neg b))))
          -- 这里的类别:0 = 有次正规的操作数;1 = 结果是次正规数或 0;2 = 饱和;3 = 正常
          (o, ok, if ea == 0 || ebb == 0 then 0 else if o.ovf then 2 else if normal then 3 else 1)
        | _ =>
          -- f1 = 选中的索引(A 给 0、B 给 1)。两个输入逐位相同时 RTL 选索引小的 A(2026-12-01 起,SmArgmax.lean 的 cmpIdx);
          --   原来这里用 cmpSel(并列时选 B),那次 RTL 修改之后这个台在并列的 104 行上一直报 f1 不一致。
          let o : FpOut := ⟨cmpOut a b, (cmpIdx (a, 0) (b, 1)).2 == 1, false⟩
          let ok := decide (fp16Val o.out = max (fp16Val a) (fp16Val b))
          (o, ok, if fp16Val a == fp16Val b then 0 else 3)
      h.putStrLn s!"{hexStr a} {hexStr b} {hexStr o.out} {b2s o.ovf} {b2s o.unf}"
      if !ok then bad := bad + 1
      cats := cats.modify cat (· + 1)
      lines := lines + 1
    h.flush
    total := total + lines
    IO.println s!"fp2-vectors: {name}: {lines} 行 | 类别 0/1/2/3 = {cats[0]!} / {cats[1]!} / {cats[2]!} / {cats[3]!}"
  -- ② FP16 → FP20:全部 65536 个输入
  let h ← IO.FS.Handle.mk s!"{dir}/f16to20.txt" .write
  for x in [0:65536] do
    let o := f16to20 x
    h.putStrLn s!"{hexStr x} 0 {hexStr o} 0 0"
    if fp20Val o != 524288 * fp16Val x then bad := bad + 1
  h.flush
  total := total + 65536
  IO.println "fp2-vectors: f16to20: 65536 行(全部输入)"
  -- ③ FP20 → FP16:全部 2^20 个输入
  let h ← IO.FS.Handle.mk s!"{dir}/f20to16.txt" .write
  let mut nsat := 0
  let mut ninf := 0
  for x in [0:1048576] do
    let o := f20to16 x
    h.putStrLn s!"{hexStr x} 0 {hexStr o} 0 0"
    if x / 8192 % 64 ≤ 46 then
      let d : Int := 524288 * fp16Val o - fp20Val x
      let bd : Int := ((262144 * 2 ^ (fp16Exp o - 1) : Nat) : Int)
      if !(decide (-bd ≤ d) && decide (d ≤ bd)) then bad := bad + 1
      if o / 1024 % 32 == 31 then ninf := ninf + 1
    else nsat := nsat + 1
  h.flush
  total := total + 1048576
  IO.println s!"fp2-vectors: f20to16: 1048576 行(全部输入)| 走饱和 {nsat} | 输出指数域为 31(Inf 位型){ninf}"
  -- ④ e^x 近似:全部 65536 个输入;顺手量一下离真值多远(浮点数算的,不是证明)
  let h ← IO.FS.Handle.mk s!"{dir}/expneg.txt" .write
  let mut maxLin : Float := 0
  let mut maxLinFix : Float := 0
  let mut maxMain : Float := 0
  let mut nSub := 0          -- 主分支输出的指数域为 0(读成次正规数,不到 2^-30)的输入个数
  let mut maxZero : Float := 0
  let mut monoBad := 0
  let mut prev := 0
  for x in [0:65536] do
    let (o, u) := expNeg x
    h.putStrLn s!"{hexStr x} 0 {hexStr o} 0 {b2s u}"
    if 32768 ≤ x && x < 64512 then
      let ref := Float.exp (fp16ToFloat x)
      let hw := fp20ToFloat o
      if x < 43622 then
        maxLin := max maxLin ((hw - ref).abs / ref)
        -- 「意图里的」取法:尾数取 b[12:0],即 1 − |x|
        let q := fp16Man x * 16 / 2 ^ (15 - fp16Exp x)
        maxLinFix := max maxLinFix ((Float.ofNat (16384 - q) / 16384 - ref).abs / ref)
      else if o / 8192 % 64 != 0 then maxMain := max maxMain ((hw - ref).abs / ref)
      else if o != 0 then nSub := nSub + 1
      else maxZero := max maxZero ref
      -- 单调:负数里位型越大(|x| 越大)输出不该变大;两支的交界也算上
      if x > 32768 && o > prev then monoBad := monoBad + 1
      prev := o
  h.flush
  total := total + 65536
  IO.println s!"fp2-vectors: expneg: 65536 行(全部输入)| 负数输入里输出不单调的位置 {monoBad} 处"
  IO.println s!"fp2-vectors: expneg 离 e^x 的最大相对误差(浮点数量的):线性分支 {pct maxLin}(尾数若取 b[12:0] 则 {pct maxLinFix});主分支(输出的指数域 ≥ 1){pct maxMain};输出的指数域为 0 而不为 0 的输入 {nSub} 个;输出 0 时真值最大 2^{(maxZero.log2 * 100).round / 100}"
  -- ④' 平方根倒数 ln_fp20_recip_sqrt(Softmax、LayerNorm 用):全部 2^20 个输入;顺手量离 1/sqrt(x) 多远
  let h ← IO.FS.Handle.mk s!"{dir}/rsqrt.txt" .write
  let mut rsMax : Float := 0
  let mut rsAt := 0
  let mut rsZero := 0
  let mut rsByExp : Array Float := Array.replicate 64 0     -- 按输入的指数域分开记最大相对误差
  for x in [0:1048576] do
    let o := recipSqrt x
    h.putStrLn s!"{hexStr x} 0 {hexStr o} 0 0"
    if x < 524288 && x / 8192 % 64 != 0 then
      let v := fp20ToFloat x
      let ref := 1 / v.sqrt
      let hw := fp20ToFloat o
      if o % 524288 == 0 then rsZero := rsZero + 1
      else
        let e := (hw - ref).abs / ref
        if e > rsMax then rsMax := e; rsAt := x
        rsByExp := rsByExp.modify (x / 8192 % 64) (fun m => max m e)
  h.flush
  total := total + 1048576
  IO.println s!"fp2-vectors: rsqrt: 1048576 行(全部输入)| 正规的正数输入里:离 1/sqrt(x) 的最大相对误差 {pct rsMax}(输入 0x{hexStr rsAt}),输出为 0 的 {rsZero} 个"
  IO.println s!"fp2-vectors: rsqrt 按输入的指数域(1..62)分开的最大相对误差(%):{(List.range 62).map (fun i => (rsByExp.getD (i + 1) 0 * 10000).round / 100)}"
  -- ⑤ FPCINT_mac:每行  vld scale a[0..n-1] b[0..n-1] out ovf unf
  let mut treeBad := 0
  for (name, L, n) in [("fim_8", 3, 8), ("fim_16", 4, 16), ("fim_32", 5, 32), ("fim_64", 6, 64)] do
    let h ← IO.FS.Handle.mk s!"{dir}/{name}.txt" .write
    -- 类别:0 = vld 为 0;1 = 和为 0;2 = scale 的指数域为 0;3 = 下溢;4 = 饱和;5 = 正常且对阶没丢位;6 = 正常且对阶丢了位
    let emit (vld : Bool) (ws : Nat) (a b : Array Nat) : IO (Bool × Bool × Nat) := do
      let fa : Nat → Nat := fun i => a.getD i 0
      let fb : Nat → Nat := fun i => b.getD i 0
      let hw := fimHw L n vld fa fb ws
      let md := fimRun L n vld fa fb ws
      h.putStrLn (String.intercalate " " ([b2s vld, hexStr ws] ++ (List.range n).map (fun i => hexStr (fa i)) ++
        (List.range n).map (fun i => hexStr (fb i)) ++ [hexStr hw.out, b2s hw.ovf, b2s hw.unf]))
      let ls := fimLanes vld fa fb
      let S := fimSum n ls
      let X := maxTo n (fimExs ls)
      let se := ws / 1024 % 32
      let sf := 1024 + ws % 1024
      let j := msbIdx (32 + L) (S.natAbs * sf)
      let normal := vld && S != 0 && se != 0 && !hw.ovf && !hw.unf
      let E := 128 * (dotI n fa fb * scaleVal ws) - 4096 * fp20Val md.out
      let bound : Int := ((2 ^ (X + se) * (n * sf + 2 ^ (j - 13)) : Nat) : Int)
      let errOk := (!normal || (decide (-bound < E) && decide (E < bound))) && decide (fimZc L S.natAbs ≠ 0)
      let lost := 32 * fimExact n ls != ((2 ^ X : Nat) : Int) * S
      let cat := if !vld then 0 else if S == 0 then 1 else if se == 0 then 2 else if hw.unf then 3
                 else if hw.ovf then 4 else if lost then 6 else 5
      return (decide (hw = md), errOk, cat)
    let mut lines := 0
    let mut cats : Array Nat := Array.replicate 7 0
    let fixed : List (Bool × Nat × List Nat × List Nat) :=
      [(true, 0x3c00, [], []), (false, 0x3c00, List.replicate n 0x7bff, List.replicate n 7),
       (true, 0x3c00, List.replicate n 0x7bff, List.replicate n 8),
       (true, 0x7bff, List.replicate n 0x7bff, List.replicate n 8),
       (true, 0xfbff, List.replicate n 0x7bff, List.replicate n 7),
       (true, 0x3c00, List.replicate n 1, List.replicate n 1),
       (true, 0x0400, List.replicate n 0x0400, List.replicate n 1),
       (true, 0x0000, List.replicate n 0x3c00, List.replicate n 1),
       (true, 0x3c00, [0x3c00, 0x3c00], [1, 15]), (true, 0x3c00, [0x7800, 0x0400], [1, 15])]
    for (vld, ws, la, lb) in fixed do
      let (t, e, c) ← emit vld ws la.toArray lb.toArray
      if !t then treeBad := treeBad + 1
      if !e then bad := bad + 1
      cats := cats.modify c (· + 1)
      lines := lines + 1
    for _ in [0:(if n == 64 then count / 4 else count)] do
      seed := lcg seed
      let r := seed / 4294967296
      let mode := r % 8
      let wm := if mode == 5 then 1 else if mode ≥ 6 then mode - 6 else mode
      let base := (r / 8) % 30
      let vld := (r / 65536) % 16 != 0
      seed := lcg seed
      let rs := seed / 4294967296
      -- scale:一半是 1.0(设计里就是这么接的);其余大多在 2^-4..2^4 之间,少数整个位型随机
      -- tiny:专门凑下溢 —— a 全是尾数很小的次正规数,scale 的指数域取 1 或 2
      let tiny := mode == 3 && (r / 512) % 2 == 0
      let ws := if tiny then (rs / 2048 % 2) * 32768 + (1 + rs / 4096 % 2) * 1024 + rs % 1024
                else if (r / 256) % 2 == 0 then 0x3c00
                else if (r / 512) % 8 == 0 then rs % 65536
                else (rs / 2048 % 2) * 32768 + (11 + rs / 4096 % 9) * 1024 + rs % 1024
      let mut a : Array Nat := #[]
      let mut b : Array Nat := #[]
      for _ in [0:n] do
        seed := lcg seed; let r1 := seed / 4294967296
        seed := lcg seed; let r2 := seed / 4294967296
        a := a.push (if tiny then (r1 % 2) * 32768 + r1 / 2 % 8 else genWord 5 10 wm base r1 r2)
        let bv := if mode == 4 then [8, 7, 1, 15, 0].getD (r2 / 256 % 5) 0 else r2 / 256 % 16
        b := b.push (if mode == 5 && bv == 8 then 7 else bv)
      if mode == 5 then
        -- 相消:后一半的 a 照抄前一半,b 取负
        let half := n / 2
        for i in [0:half] do
          a := a.set! (half + i) (a.getD i 0)
          b := b.set! (half + i) ((16 - b.getD i 0) % 16)
        if (r / 1048576) % 4 != 0 then
          let j := (r / 4194304) % n
          a := a.set! j (a.getD j 0 ^^^ (2 ^ ((r / 67108864) % 10)))
      let (t, e, c) ← emit vld ws a b
      if !t then treeBad := treeBad + 1
      if !e then bad := bad + 1
      cats := cats.modify c (· + 1)
      lines := lines + 1
    h.flush
    total := total + lines
    IO.println s!"fp2-vectors: {name}: {lines} 行 | vld=0 {cats[0]!} | 和为0 {cats[1]!} | scale 指数域 0 {cats[2]!} | 下溢 {cats[3]!} | 饱和 {cats[4]!} | 正常 {cats[5]! + cats[6]!}(其中对阶丢了位 {cats[6]!})"
  IO.println s!"fp2-vectors: 共 {total} 行写到 {dir};比较树模型与「最大值、减法」不一致 {treeBad} 行;定理在某一行上不成立 {bad} 行"
  return (if treeBad == 0 && bad == 0 then 0 else 1)

/-! ## 矩阵乘算子(ops/gemm)的整算子对拍向量 -/

/-- 一次 op 的描述:mode 1 = F2W(权重一行 = 一个输入通道),2 = TRP(权重一行 = 一个 key token);
    cin = 输入通道数;cout = 输出通道数(TRP 下是 key token 数);win = token 数;dmode 选数据花样;rsqrt = FP20 系数。 -/
structure MvmOp where
  mode : Nat
  cin : Nat
  cout : Nat
  win : Nat
  dmode : Nat
  rsqrt : Nat

def genMvm (dir : String) (which : Nat) (T : Nat := 16) (custom : List MvmOp := []) (seed0 : Nat := 20261123) : IO UInt32 := do
  -- custom 不空(i8ref mvm-case,反例搜索 formal/cosim/cex_search.py 用):只生成这几个 op,which 当 0(单 head、不开 GELU / bias / INT4)
  -- which = 1:诊断用的小集合,每次只动一个维度
  let diag : List MvmOp :=
    [⟨1, 16, 8, 16, 0, 0x3e000⟩, ⟨1, 32, 16, 16, 0, 0x3e000⟩, ⟨1, 16, 32, 16, 0, 0x3e000⟩,
     ⟨1, 16, 16, 40, 0, 0x3e000⟩, ⟨2, 16, 16, 16, 0, 0x3e000⟩, ⟨2, 32, 16, 16, 0, 0x3e000⟩,
     ⟨2, 16, 32, 16, 0, 0x3e000⟩, ⟨2, 16, 16, 40, 0, 0x3e000⟩]
  -- 默认集合:F2W 每次只有 1 个输出通道组(多于 1 个时有两个问题,见 formal/README.md 第 4 节,单独放在 which = 20 / 21 / 22)
  let full : List MvmOp :=
    [⟨1, 16, 8, 16, 0, 0x3e000⟩,      -- 现有回归台 tb_soc_mvm 的尺寸:1 个输入通道组、1 个 stripe
     ⟨1, 128, 16, 40, 0, 0x3e000⟩,    -- F2W:8 个输入通道组、3 个 stripe(最后一个不满)
     ⟨2, 32, 48, 40, 0, 0x3a000⟩,     -- TRP:2 个输入通道组、3 个输出通道组(48 个 key token),系数 0.25
     ⟨1, 40, 12, 37, 1, 0x3e000⟩,     -- F2W:通道数、token 数都不是 16 的倍数;数据是整个位型随机(含饱和、指数域 31)
     ⟨2, 24, 20, 21, 2, 0x3c000⟩,     -- TRP,不是 16 的倍数;多数是 0 和次正规数;系数 0.5
     ⟨1, 256, 16, 20, 0, 0x3e000⟩,    -- F2W:16 个输入通道组(权重读两个 burst)
     ⟨2, 64, 16, 50, 1, 0x3e000⟩,     -- TRP,4 个输入通道组、4 个 stripe
     ⟨2, 32, 128, 20, 0, 0x3e000⟩,    -- TRP,128 个 key token(8 个输出通道组)
     ⟨1, 128, 16, 40, 0, 0x3e000⟩,    -- F2W 接在 TRP 后面
     ⟨2, 48, 40, 33, 0, 0x3e000⟩]     -- TRP 接在 F2W 后面
  -- which = 20:F2W、2 个输出通道组、输入通道数 16 —— 第二个输出通道组读到的是补零的行,输出全 0
  let viol : List MvmOp := [⟨1, 16, 32, 16, 0, 0x3e000⟩]
  -- which = 21:F2W、2 个输出通道组、输入通道数正好 128 —— 每组行数被算成 2048,挂死
  let hang : List MvmOp := [⟨1, 128, 32, 16, 0, 0x3e000⟩]
  -- which = 22:F2W、2 个输出通道组、输入通道数 48 / 40 / 112 / 144 —— 这几个尺寸下结果是对的(第一组算得慢,第二组的权重来得及写)
  let lucky : List MvmOp :=
    [⟨1, 48, 32, 40, 0, 0x3e000⟩, ⟨1, 40, 24, 37, 0, 0x3e000⟩, ⟨1, 112, 32, 16, 0, 0x3e000⟩, ⟨1, 144, 32, 16, 0, 0x3e000⟩]
  -- which = 23(修复分支加的):F2W、输入通道数是 128 的整数倍、2~3 个输出通道组 —— 改之前这几个都会挂死
  let whole : List MvmOp := [⟨1, 128, 48, 16, 0, 0x3e000⟩, ⟨1, 256, 32, 20, 0, 0x3e000⟩, ⟨1, 128, 32, 40, 1, 0x3c000⟩]
  let ops := if which == 1 then diag
    else if which ≥ 2 && which ≤ 9 then [diag.getD (which - 1) ⟨1, 16, 8, 16, 0, 0x3e000⟩]
    else if which == 10 then [⟨1, 16, 16, 16, 0, 0x3e000⟩, ⟨1, 16, 16, 16, 0, 0x3e000⟩]
    else if which == 11 then [⟨2, 16, 16, 16, 0, 0x3e000⟩, ⟨2, 16, 16, 16, 0, 0x3e000⟩]
    else if which == 12 then [⟨1, 128, 16, 16, 0, 0x3e000⟩, ⟨1, 128, 16, 16, 0, 0x3e000⟩]
    else if which == 13 then [⟨2, 16, 128, 16, 0, 0x3e000⟩, ⟨2, 16, 128, 16, 0, 0x3e000⟩]
    else if which == 14 then [⟨1, 128, 32, 16, 0, 0x3e000⟩]
    else if which == 15 then [⟨2, 16, 16, 16, 0, 0x3e000⟩, ⟨1, 128, 16, 16, 0, 0x3e000⟩, ⟨2, 16, 128, 16, 0, 0x3e000⟩, ⟨1, 128, 16, 16, 0, 0x3e000⟩]
    else if which == 16 then [⟨1, 112, 32, 16, 0, 0x3e000⟩]
    else if which == 17 then [⟨1, 128, 16, 40, 0, 0x3e000⟩]
    else if which == 18 then [⟨1, 128, 32, 16, 0, 0x3e000⟩]
    else if which == 19 then [⟨1, 144, 32, 16, 0, 0x3e000⟩]
    else if which == 20 then viol
    else if which == 21 then hang
    else if which == 22 then lucky
    else if which == 24 then [⟨1, 48, 48, 40, 0, 0x3e000⟩, ⟨1, 40, 64, 37, 0, 0x3e000⟩, ⟨1, 16, 64, 16, 0, 0x3e000⟩, ⟨1, 112, 48, 16, 0, 0x3e000⟩]
         -- 第二十四轮:F2W、3 / 4 个输出通道组(48 / 64 个输出通道),输入通道数 48 / 40 / 16 / 112
    else if which == 35 then [⟨1, 128, 16, 16, 0, 0x3e000⟩, ⟨1, 256, 16, 20, 0, 0x3e000⟩]
    else if which == 34 then [⟨1, 128, 16, 16, 0, 0x3e000⟩, ⟨1, 256, 16, 20, 0, 0x3e000⟩, ⟨1, 128, 16, 1, 0, 0x3e000⟩,
                              ⟨1, 384, 16, 5, 0, 0x3e000⟩, ⟨1, 256, 16, 1, 0, 0x3e000⟩, ⟨1, 128, 16, 40, 0, 0x3e000⟩]
    else if which == 33 then [⟨1, 256, 16, 1, 0, 0x3e000⟩, ⟨1, 256, 16, 20, 0, 0x3e000⟩, ⟨1, 256, 16, 64, 0, 0x3e000⟩, ⟨1, 256, 16, 1, 0, 0x3e000⟩]
         -- 第二十八轮:acc_tinystories.c 的 FFN1(-DFFN1_HW_BIAS)那种调用:256 个输入通道、一个输出通道组,token 数 1 / 20 / 64 / 1;GELU 和 bias 都开
    else if which == 36 then [⟨1, 16, 32, 16, 0, 0x3e000⟩, ⟨1, 64, 48, 20, 0, 0x3e000⟩, ⟨1, 40, 64, 37, 1, 0x3e000⟩,
                              ⟨1, 128, 32, 16, 0, 0x3e000⟩, ⟨1, 256, 80, 1, 0, 0x3e000⟩, ⟨1, 16, 32, 16, 0, 0x3e000⟩]
    else if which == 37 || which == 40 then
                             [⟨1, 512, 768, 20, 0, 0x3e000⟩, ⟨1, 257, 768, 20, 0, 0x3e000⟩, ⟨1, 512, 768, 1, 0, 0x3e000⟩, ⟨1, 257, 768, 1, 0, 0x3e000⟩]
    else if which == 38 then [⟨1, 512, 3072, 8, 0, 0x3e000⟩, ⟨1, 257, 3072, 8, 0, 0x3e000⟩, ⟨1, 512, 768, 64, 0, 0x3e000⟩]
    else if which == 39 then [⟨1, 256, 64, 20, 0, 0x3e000⟩, ⟨1, 64, 48, 1, 0, 0x3e000⟩, ⟨1, 128, 32, 40, 0, 0x3e000⟩]
    else if which == 42 then [⟨1, 16, 16, 16, 0, 0x3e000⟩]
    else if which == 43 then [⟨1, 128, 48, 16, 0, 0x3e000⟩, ⟨1, 256, 32, 20, 0, 0x3e000⟩, ⟨1, 128, 64, 1, 0, 0x3e000⟩, ⟨1, 384, 32, 5, 0, 0x3e000⟩]
    else if which == 41 then [⟨1, 20, 64, 20, 0, 0x3e000⟩, ⟨1, 37, 64, 37, 1, 0x3e000⟩, ⟨1, 1, 64, 1, 0, 0x3e000⟩,
                              ⟨1, 64, 64, 64, 0, 0x3e000⟩, ⟨1, 33, 64, 1, 0, 0x3e000⟩, ⟨1, 17, 64, 17, 0, 0x3e000⟩]
    else if which == 23 then whole
    else if which == 44 then [⟨1, 16, 32, 16, 0, 0x3e000⟩, ⟨1, 64, 48, 20, 0, 0x3e000⟩, ⟨1, 128, 32, 1, 0, 0x3e000⟩]
         -- 2026-12-08(CSR v2):多批(每批一个输出通道组)+ 硬件偏置,第 b 批加第 b 拍偏置。CSR v1 每批都读同一拍(改进清单 §22 的 3f)
    else if which == 46 then [⟨1, 16, 528, 16, 0, 0x3e000⟩, ⟨1, 16, 1024, 16, 0, 0x3e000⟩, ⟨1, 528, 16, 4, 0, 0x3e000⟩,
                              ⟨2, 1024, 16, 16, 0, 0x3e000⟩, ⟨2, 16, 528, 8, 0, 0x3e000⟩, ⟨1, 16, 4112, 16, 0, 0x3e000⟩, ⟨2, 4112, 16, 4, 0, 0x3e000⟩]
         -- 2026-12-08(改进清单 §23):一批的 B 装不进 WT BUF(⌈n/16⌉ × k_pad > 512 行,Tout 16、s_WT_BUF_LOG2BITS = 17)——
         --   aw 33 / 64 个输出组(k = 16)、aw k = 528、abt k = 1024 n = 16、abt 33 个 key 组;最后两个是 3a 的 n、k = 4112(257 组)。
         --   WT BUF 不是环,以前行号绕回去盖掉前面的权重(aw 第 33 组起错、abt 全 0);现在起跑检查拒绝。run_mvm.sh 自动带 +refuse=1
    else if which == 47 then [⟨2, 128, 16, 16, 0, 0x3e000⟩, ⟨2, 256, 16, 20, 1, 0x3e000⟩, ⟨2, 512, 16, 8, 0, 0x3a000⟩, ⟨2, 64, 64, 20, 0, 0x3e000⟩,
                              ⟨2, 32, 256, 16, 0, 0x3e000⟩, ⟨2, 128, 40, 5, 2, 0x3e000⟩, ⟨1, 16, 512, 16, 0, 0x3e000⟩, ⟨1, 512, 16, 4, 0, 0x3e000⟩]
         -- 2026-12-08(§23):正好装得下的形状。abt 最后一个 burst 以前多读的整组 token 也写进 WT BUF(占 128/16 × k_pad 行),
         --   k > 64、n ≤ 128 就绕回去把真权重盖成 0;现在只写 ⌈n/16⌉ 组。aw 32 组 × 16 行、k = 512 正好 512 行
    else if which == 49 then [⟨1, 37, 64, 37, 1, 0x3e000⟩, ⟨1, 20, 64, 20, 0, 0x3e000⟩, ⟨1, 33, 48, 8, 0, 0x3e000⟩, ⟨1, 17, 64, 1, 0, 0x3e000⟩]
         -- 2026-12-09(GEMM 宽装载的对齐检查):多 head,相邻 head 的权重不取整(wgrp = cin,同 41),批步长 32·cin 对 37 / 33 / 17 不是 64 的倍数;
         --   组步长(reg10,每个 head 只有一个输出组,不参与寻址)写成 64 字节对齐的值 —— 只有批步长不对齐,宽装载必须退回一拍一行。
    else if which == 48 then [⟨1, 384, 192, 128, 0, 0x3e000⟩, ⟨1, 512, 128, 64, 0, 0x3e000⟩, ⟨1, 192, 192, 197, 0, 0x3e000⟩,
                              ⟨1, 512, 256, 32, 0, 0x3e000⟩, ⟨1, 64, 64, 64, 0, 0x3e000⟩, ⟨1, 512, 256, 16, 0, 0x3e000⟩,
                              ⟨1, 512, 256, 1, 0, 0x3e000⟩]
         -- 2026-12-09(GEMM 宽装载,256 对 512 的形状表):算力受限的真实层形状,多 head 的调法(每个 head 一个输出组,同 36..40)。
         --   DeiT-S 的 qkv(k = 384,取 192 个输出、128 个 token)、DeiT-S MLP 的 fc2 切片(k = 512、128 个输出、64 个 token)、
         --   DeiT-Ti / ViT-Ti(k = 192、192 个输出、197 个 token)、GPT-2 prefill(k = 512、256 个输出、32 个 token)、
         --   注意力 A·V(k = 64 个 token、64 = head dim、64 个 query)、16 个 token 的 prefill、1 个 token 的 decode。
         --   Q·Kᵀ 是 TRP,不走宽装载(两种位宽电路相同),不放进来。token 数受 DAT BUF 限制(一批的 A:⌈k/16⌉ × token 数 ≤ DAT BUF 行数)。
    else full
  -- which = 36..40(第三十轮):F2W 的「多 head」调用,照 acc_gpt2.c 的 mvm_tile_multi(-DMULTITILE,交付的 GPT-2 / Qwen 固件都开着):
  --   一次 op 里 Weight_Head = Feature_Head = 输出通道组数,每个 head 只算一个输出通道组(reg11 = 16);各 head 用同一份激活
  --   (reg4 = 0,硬件只读一次、之后复用),权重基址每个 head 加 reg9 = 32 × wgrp,输出基址每个 head 加 reg7 = 32 × token 数。
  --   wgrp = 相邻两个 head 的权重在 DRAM 里隔多少行:36 / 39 是输入通道数向上取到 16 的倍数;37 / 38 / 40 照 GPT-2 的线性层
  --   (769 行向上取到 784,按 RED_MAX = 512 切成 512 行和 257 行两次调用)固定是 784,多出来的行里是别的数(硬件不应当读)。
  --   39 另开 GELU;40 = 37 的四次 op 换一组随机数(备用)。
  --   41 = 注意力里 A·V 那一步的调法(acc_gpt2.c 第 702 行、acc_qwen.c 第 921 / 1092 行):4 个 head(HD / 16),输入通道数 = token 数,
  --   wgrp 也是 token 数 —— **不取整到 16**,下一个 head 的权重紧挨着上一个的最后一行;第 5 次 op 是 Qwen 的 decode(1 个 token、33 行、wgrp = 64)。
  --   42 = Weight_Head 写成 0(一次 op;硬件不检查,按 HeadLoop.lean 的 hl_wh0_never_done 永远不会完成 —— 期望超时)。
  --   43 = 多 head 再加 INT4 权重(acc_qwen.c 的 mvm_tile_multi_int4,要 -DINT4W):每个 head 的权重是 (输入通道数 / 128) × 33 拍,一个挨一个。
  -- CSR v2(2026-12-08)起一批里有多个输出通道组时硬件拒绝开偏置(每个输出组要自己的那一拍,硬件只在批之间换拍),
  --   所以 31 / 32 只留一个输出通道组的 op;多组的偏置看 44(每批一组)
  let ops := if custom.isEmpty then ops else custom
  let ops := if (which == 31 || which == 32) then ops.filter (fun op => (op.cout + T - 1) / T == 1) else ops
  let multi := (which ≥ 36 && which ≤ 43) || which == 44 || which == 48 || which == 49
  let wgrpOf : MvmOp → Nat := fun op =>
    if which == 37 || which == 38 || which == 40 then (if T == 16 then 784 else (769 + T - 1) / T * T)
    else if which == 41 then (if op.cin == 33 then 64 else op.cin)
    else if which == 49 then op.cin
    else if which == 43 then op.cin
    else (op.cin + T - 1) / T * T
  let h ← IO.FS.Handle.mk s!"{dir}/mvm_ops.txt" .write
  h.putStrLn (hexStr ops.length)
  let mut seed := if which == 40 then 20261130 else if custom.isEmpty then 20261123 else seed0
  -- 起跑检查的前提(gemm_shell.v 的 start_ok;GemmSched.wt_addr_lt_depth 的 N·K·T ≤ D):一批的 B 装得进 WT BUF。
  --   mvm-case 每个 op 打一行「mvm-case: op i … premise wt_fit=…」,cex_search.py 据此定期望:成立 = 数值对得上,不成立 = 拒绝、不写输出
  let wtDepth : Nat := 131072 / (16 * T)
  let mut total := 0
  let base : Nat := 0x80000000
  let datIn : Nat := 0x80100000
  let wtIn : Nat := if multi then 0x80800000 else 0x80300000
  let datOut : Nat := 0x80500000
  -- which = 30 / 31 / 32(第二十八轮):默认那组 op,输出侧打开 GELU(reg15 的第 24 位)/ 每通道 bias(第 25 位,reg16 = bias 那一拍的地址)/ 两个都开。
  --   bias 只有一拍(16 个 FP16),一次 op 里每个输出通道组、每个 token 加的都是它。别的集合不抽 bias,向量和以前逐字相同。
  let geluOn := which == 30 || which == 32 || which == 33 || which == 39
  let biasOn := which == 31 || which == 32 || which == 33 || which == 35 || which == 44
  let biasAddr : Nat := 0x80700000
  -- which = 34(第二十九轮):F2W、INT4 权重(reg15 第 26 位)。输入通道数是 128 的倍数、一个输出通道组;
  --   DRAM 里每 128 个输入通道一段:1 拍 scale(16 个 FP16)+ 32 拍 INT4(每拍 4 个输入通道 × 16 路)。
  let int4On := which == 34 || which == 35 || which == 43     -- 35 = INT4 和硬件 bias 同开(固件不这样用;看 RTL 注释里的那条推断)
  if T != 16 && int4On then
    IO.eprintln s!"mvm-vectors: INT4 的 DRAM 格式是按 16 路定的(1 拍 scale + 32 拍),Tout {T} 不支持这个集合"
    return 1
  let mut opNo := 0
  for op in ops do
    let gi := (op.cin + T - 1) / T
    let go := (op.cout + T - 1) / T
    if !custom.isEmpty then
      let need := go * (gi * T)
      IO.println s!"mvm-case: op {opNo} mode {op.mode} k {op.cin} n {op.cout} m {op.win} premise wt_fit={if need ≤ wtDepth then 1 else 0} need={need} depth={wtDepth}"
    opNo := opNo + 1
    let wm := if op.dmode == 0 then 1 else if op.dmode == 1 then 0 else 3
    -- 激活:feat[g][t][lane]
    let mut feat : Array Nat := #[]
    for _ in [0:gi * op.win * T] do
      seed := lcg seed; let r1 := seed / 4294967296
      seed := lcg seed; let r2 := seed / 4294967296
      feat := feat.push (genWord 5 10 wm 13 r1 r2)
    -- 权重在 DRAM 里的行数:F2W 每个输出通道组 cin 行;TRP 每个输入通道组 cout 行
    let wgrp := wgrpOf op
    let rows := if multi then go * wgrp else if op.mode == 1 then go * op.cin else gi * op.cout
    let mut wts : Array Nat := #[]
    let mut raw : Array Nat := #[]          -- INT4 时 DRAM 里的内容(16 位一个字,每拍 16 个字)
    if int4On then
      for _ in [0:(if multi then go else 1) * (op.cin / 128)] do
        let mut sc : Array Nat := #[]
        for _ in [0:16] do
          seed := lcg seed; let r1 := seed / 4294967296
          seed := lcg seed; let r2 := seed / 4294967296
          sc := sc.push (genWord 5 10 1 9 r1 r2)
        raw := raw ++ sc
        for _ in [0:32] do
          let mut nib : Array Nat := #[]
          for _ in [0:64] do
            seed := lcg seed
            nib := nib.push (seed / 4294967296 % 16)
          for w in [0:16] do
            raw := raw.push (nib.getD (4 * w) 0 + 16 * nib.getD (4 * w + 1) 0 + 256 * nib.getD (4 * w + 2) 0 + 4096 * nib.getD (4 * w + 3) 0)
          for k in [0:4] do
            for l in [0:16] do
              wts := wts.push (i4Expand (fun n => nib.getD n 0) (fun i => sc.getD i 0) k l)
    for _ in [0:(if int4On then 0 else rows * T)] do
      seed := lcg seed; let r1 := seed / 4294967296
      seed := lcg seed; let r2 := seed / 4294967296
      wts := wts.push (genWord 5 10 wm 13 r1 r2)
    let mut bias : Array Nat := #[]
    if biasOn then
      for _ in [0:(if multi then go * T else T)] do
        seed := lcg seed; let r1 := seed / 4294967296
        seed := lcg seed; let r2 := seed / 4294967296
        bias := bias.push (genWord 5 10 1 13 r1 r2)
    let featAt : Nat → Nat → Nat → Nat := fun g t lane => feat.getD ((g * op.win + t) * T + lane) 0
    -- 阵列里第 cg 个输出通道组、第 g 个输入通道组的那块 16×16 权重:co = 输出通道(组内),ci = 输入通道(组内)。
    -- 超出 Weight_Win 的行硬件写 0。
    let wtile : Nat → Nat → Nat → Nat → Nat := fun cg g co ci =>
      if op.mode == 1 then
        (if T * g + ci < op.cin then wts.getD ((cg * (if multi then wgrp else op.cin) + (T * g + ci)) * T + co) 0 else 0)
      else
        (if T * cg + co < op.cout then wts.getD ((g * op.cout + (T * cg + co)) * T + ci) 0 else 0)
    -- 寄存器 reg2 .. reg17
    let wtRows := if op.mode == 1 then op.cin else op.cout
    let wtStride := if int4On then 32 * (op.cin / 128) * 33 else 2 * T * wtRows      -- INT4:每个输出通道组占 (cin / 128) × 33 拍
    let flags := (if geluOn then 16777216 else 0) + (if biasOn then 33554432 else 0) + (if int4On then 67108864 else 0)
    let regs : List Nat :=
      if multi then
        [wtIn, datIn, 0, 2 * T * op.win, datOut, 2 * T * op.win, 2 * T * op.win,
         (if int4On then wtStride else 2 * T * wgrp), (if int4On then wtStride else 2 * T * (if which == 49 then (wgrp + 1) / 2 * 2 else wgrp)),
         T, op.cin, op.win, op.rsqrt, (if which == 42 then 0 else 257 * go) + flags, (if biasOn then biasAddr else 0), 1]
      else
      [wtIn, datIn, 2 * T * op.win * gi, 2 * T * op.win, datOut, 2 * T * op.win * go, 2 * T * op.win,
       wtStride * (if op.mode == 1 then go else gi), wtStride,
       (if op.mode == 1 then op.cout else op.cin), wtRows, op.win, op.rsqrt,
       0x101 + flags, (if biasOn then biasAddr else 0), op.mode]
    h.putStrLn (String.intercalate " " ([hexStr op.mode] ++ regs.map hexStr))
    -- 写进 DRAM 的内容:每项(16 位字的序号, 值)
    let wtMem := if int4On then raw else wts
    h.putStrLn (hexStr (feat.size + wtMem.size + bias.size))
    for i in [0:feat.size] do
      h.putStrLn s!"{hexStr ((datIn - base) / 2 + i)} {hexStr (feat.getD i 0)}"
    for i in [0:wtMem.size] do
      h.putStrLn s!"{hexStr ((wtIn - base) / 2 + i)} {hexStr (wtMem.getD i 0)}"
    for i in [0:bias.size] do
      h.putStrLn s!"{hexStr ((biasAddr - base) / 2 + i)} {hexStr (bias.getD i 0)}"
    -- 期望的输出:每个输出通道组、每个 token、组内 16 个通道
    h.putStrLn (hexStr (go * op.win * T))
    let mut nz := 0
    for cg in [0:go] do
      for t in [0:op.win] do
        for co in [0:T] do
          let o := geluOut geluOn biasOn (bias.getD ((if multi then cg * T else 0) + co) 0) (mvmOutT T gi (fun g i => featAt g t i) (fun g i => wtile cg g co i) op.rsqrt)
          if o % 32768 != 0 then nz := nz + 1
          h.putStrLn s!"{hexStr ((datOut - base) / 2 + (cg * op.win + t) * T + co)} {hexStr o}"
    total := total + go * op.win * T
  h.flush
  IO.println s!"mvm-vectors: 一拍 {T} 路,{ops.length} 次 op,共 {total} 个期望输出,写到 {dir}/mvm_ops.txt"
  return 0

/-! ## Softmax 算子(ops/softmax)的整算子对拍向量 -/

/-- 一次 op:groups = 通道组数;rows = 行数;tokenIn = 不掩码时的有效通道数;mask = 因果掩码;last = last_token;dmode 选数据花样。 -/
structure SmOp where
  groups : Nat
  rows : Nat
  tokenIn : Nat
  mask : Nat
  last : Nat
  dmode : Nat

def genSoftmax (dir : String) (which : Nat) (T : Nat := 16) : IO UInt32 := do
  let full : List SmOp :=
    [⟨4, 63, 63, 1, 0, 0⟩,       -- 现有回归台的形状(63 行、63 个通道、因果掩码),这里是 Tout16
     ⟨2, 20, 27, 0, 0, 1⟩,       -- 不掩码,有效通道 27(不是 16 的倍数);数值都小于 1
     ⟨8, 128, 128, 0, 0, 0⟩,     -- 一段的上限 128 行、8 个通道组
     ⟨3, 40, 48, 1, 5, 3⟩,       -- 掩码,last_token = 5;各通道几乎相等(差不到 0.06,走 e^x 的线性分支)
     ⟨1, 16, 16, 0, 0, 2⟩,       -- 整个位型随机(含指数域 31)
     ⟨4, 63, 63, 1, 0, 3⟩]       -- 再来一遍第一个形状,换成几乎相等的数据
  let ops := if which == 1 then [⟨2, 150, 32, 0, 0, 0⟩]         -- 150 行:切成 128 + 22 两段
    else if which == 2 then [⟨5, 1, 80, 0, 0, 0⟩]              -- 只有 1 行:KV_cache_mode
    else if which == 3 then [⟨2, 300, 32, 1, 0, 1⟩]            -- 300 行、带掩码:三段
    else if which == 4 then [⟨2, 20, 20, 1, 0, 0⟩, ⟨4, 64, 64, 1, 0, 0⟩, ⟨3, 1, 33, 0, 0, 0⟩, ⟨1, 1, 1, 0, 0, 0⟩,
                             ⟨3166, 1, 50656, 0, 0, 0⟩, ⟨3166, 1, 50656, 0, 0, 6⟩]
         -- 第三十一轮:固件实际的形状。注意力:token 数 × token 数、因果掩码(20 / 64);decode:1 行、33 个通道;
         --   hw_argmax_logits(acc_qwen.c,-DHW_ARGMAX):1 行、50656 个通道 = 3166 个通道组(lm_head 的 logits 分三段,每段这么大)
    else if which == 5 then [⟨4, 1, 64, 0, 0, 4⟩, ⟨4, 1, 64, 0, 0, 5⟩, ⟨8, 1, 128, 0, 0, 4⟩, ⟨8, 1, 128, 0, 0, 5⟩, ⟨2, 1, 32, 0, 0, 4⟩,
                             ⟨1, 1, 16, 0, 0, 5⟩, ⟨6, 1, 96, 0, 0, 2⟩, ⟨3, 7, 48, 0, 0, 4⟩, ⟨3, 7, 48, 1, 0, 4⟩, ⟨5, 1, 70, 0, 0, 4⟩,
                             ⟨40, 1, 640, 0, 0, 4⟩, ⟨40, 1, 640, 0, 0, 5⟩, ⟨8, 1, 128, 0, 0, 7⟩, ⟨40, 1, 640, 0, 0, 7⟩, ⟨3, 5, 40, 0, 0, 7⟩]
         -- 第三十一轮:读槽 22(argmax)专用 —— 数据只有几种取值,并列的最大值很多(花样 4 = 正负混着,5 = 全是负数),还有整个位型随机的和「全是负数、大小各不相同」的(花样 7)
    else if which == 6 then [⟨4096, 1, 65535, 0, 0, 6⟩]
         -- 2026-12-08(CSR v2):一行 65535 个 = 4096 个通道组。CSR v1 的组数只有 12 位,4096 截成 0(改进清单 §22 的 3b)
    else full
  let h ← IO.FS.Handle.mk s!"{dir}/softmax_ops.txt" .write
  let ha ← IO.FS.Handle.mk s!"{dir}/softmax_amx.txt" .write     -- 每次 op 一行:op 结束后读槽 22 该读到的字(最后一行的 {行最大值, 通道号})
  let mut tieDiff := 0     -- 硬件给的通道号和「CPU 从头扫、严格大于才换」不一样的 op 数(只会出在通道组里面的并列上)
  h.putStrLn (hexStr ops.length)
  let mut seed := 20261124
  let mut total := 0
  let base : Nat := 0x80000000
  let datIn : Nat := 0x80100000
  let datOut : Nat := 0x80400000
  let mut maxAbs : Float := 0      -- 与真正的 softmax(浮点数算的)相比,最大的绝对误差
  let mut maxRel : Float := 0      -- 概率 ≥ 0.01 的那些输出里最大的相对误差
  let mut maxSumErr : Float := 0   -- 一行的输出加起来离 1 最远是多少
  for op in ops do
    -- 一拍 T 路:通道组数 = ⌈有效通道数 / T⌉(CSR v2 起硬件按 n 自己算组数,2026-12-08;T = 16 时就是 op.groups,
    --   T = 8 / 32 时和以前「按 16 路时的组数折算」差在有效通道数不满一组的那几个 op 上)
    let G := (op.tokenIn + T - 1) / T
    let mut xs : Array Nat := #[]
    for _ in [0:G * op.rows * T] do
      seed := lcg seed; let r1 := seed / 4294967296
      seed := lcg seed; let r2 := seed / 4294967296
      let v := match op.dmode with
        | 0 => genWord 5 10 1 16 r1 r2                                 -- |x| 在 2..32
        | 1 => genWord 5 10 1 11 r1 r2                                 -- |x| 在 1/16..1
        | 2 => r1 % 65536                                              -- 整个位型随机
        | 4 => [0x4000, 0x4000, 0xC000, 0x3C00, 0, 0x8000, 0xBC00, 0x4000].getD (r1 / 256 % 8) 0   -- 只有几种取值,正负混着
        | 5 => [0xC000, 0xBC00, 0xC400, 0xBC00].getD (r1 / 256 % 4) 0  -- 只有几种取值,全是负数
        | 6 => (r1 / 256 % 2) * 32768 + genWord 5 10 1 16 r1 r2 % 32768   -- |x| 在 2..32,符号随机(像 logits)
        | 7 => 32768 + genWord 5 10 1 16 r1 r2 % 32768                     -- 全是负数,|x| 在 2..32(各通道组的最大值不一样)
        | _ => 0x4000 + r1 % 60                                        -- 2.0 上下,相邻差 2^-9
      xs := xs.push v
    let xAt : Nat → Nat → Nat → Nat := fun row g lane => xs.getD ((g * op.rows + row) * T + lane) 0
    let regs : List Nat :=
      [op.mask, datIn, 2 * T * op.rows * G, 2 * T * op.rows, datOut, 2 * T * op.rows * G, 2 * T * op.rows, G, 1,
       op.tokenIn, op.rows, op.tokenIn - op.last, op.last, 0, 0, 8]
    h.putStrLn (String.intercalate " " ([hexStr 8] ++ regs.map hexStr))
    h.putStrLn (hexStr xs.size)
    for i in [0:xs.size] do
      h.putStrLn s!"{hexStr ((datIn - base) / 2 + i)} {hexStr (xs.getD i 0)}"
    h.putStrLn (hexStr (G * op.rows * T))
    -- 期望值按「通道组在外、行在内」的地址次序写;先按行算好
    let mut exp : Array Nat := Array.replicate (G * op.rows * T) 0
    for row in [0:op.rows] do
      let ulen := if op.mask == 1 then op.last + row + 1 else op.tokenIn
      let xm := smMaskT T ulen (fun g i => xAt row g i)
      let mx := smRowMaxT T G xm
      let fac := smFactor (smRowSumT T G xm mx)
      -- 真值:浮点数算的 softmax(掩码后的输入)
      let fmax := fp16ToFloat mx
      let mut fsum : Float := 0
      for g in [0:G] do
        for i in [0:T] do
          fsum := fsum + Float.exp (fp16ToFloat (xm g i) - fmax)
      let mut hsum : Float := 0
      for g in [0:G] do
        for i in [0:T] do
          let o := f20to16 (mul20 fac (smExp mx (xm g i))).out
          exp := exp.set! ((g * op.rows + row) * T + i) o
          if op.dmode != 2 then
            let p := Float.exp (fp16ToFloat (xm g i) - fmax) / fsum
            let ho := fp16ToFloat o
            hsum := hsum + ho
            maxAbs := max maxAbs (ho - p).abs
            if p ≥ 0.01 then maxRel := max maxRel ((ho - p).abs / p)
      if op.dmode != 2 then maxSumErr := max maxSumErr (hsum - 1).abs
    for i in [0:exp.size] do
      h.putStrLn s!"{hexStr ((datOut - base) / 2 + i)} {hexStr (exp.getD i 0)}"
    total := total + exp.size
    -- 读槽 22:最后一行(掩码之后的输入)的 {行最大值, 通道号}
    let lastRow := op.rows - 1
    let ulenL := if op.mask == 1 then op.last + lastRow + 1 else op.tokenIn
    let xmL := smMaskT T ulenL (fun g i => xAt lastRow g i)
    let pack := smAmxPackT T G xmL
    ha.putStrLn (hexStr pack)
    -- CPU 版(acc_qwen.c 的 argmax_logits):从第 0 个通道扫到最后,键严格大于才换
    let mut bestK := 0
    let mut bestI := 0
    for c in [0:G * T] do
      let k := fpKey (xmL (c / T) (c % T))
      if c == 0 || k > bestK then
        bestK := k
        bestI := c
    if bestI != pack % 65536 then tieDiff := tieDiff + 1
    IO.println s!"softmax-vectors: 一拍 {T} 路,{G} 个通道组 × {op.rows} 行,有效通道 {op.tokenIn},掩码 {op.mask}(last_token {op.last}),数据花样 {op.dmode}:期望输出 {exp.size} 个"
  h.flush
  ha.flush
  IO.println s!"softmax-vectors: 读槽 22 的期望值写到 {dir}/softmax_amx.txt;通道号与「CPU 从头扫」不同的 op:{tieDiff} 次(共 {ops.length} 次)"
  IO.println s!"softmax-vectors: {ops.length} 次 op,共 {total} 个期望输出,写到 {dir}/softmax_ops.txt"
  IO.println s!"softmax-vectors: 模型离真正的 softmax(浮点数算的,不是证明;不含整个位型随机的那次 op):最大绝对误差 {pct maxAbs},概率 ≥ 1% 的输出里最大相对误差 {pct maxRel},一行的输出之和离 1 最远 {pct maxSumErr}"
  return 0

/-! ## LayerNorm 算子(ops/ln)的整算子对拍向量 -/

/-- 一次 op:groups = 通道组数;rows = 像素数;ch = 有效通道数(1/CH 按它算,多出来的路填 0);
    mode = Reg15(1 = LayerNorm,3 = RMSNorm,0 = 不减均值);pixIn = 有效像素数(Reg12);dmode 选数据花样。 -/
structure LnOp where
  groups : Nat
  rows : Nat
  ch : Nat
  mode : Nat
  pixIn : Nat
  dmode : Nat

/-- 1/ch 的 FP20 编码(就近舍入)。 -/
def recipFp20 (ch : Nat) : Nat :=
  let p := Nat.log2 ch
  if ch = 2 ^ p then (31 - p) * 8192
  else (31 - (p + 1)) * 8192 + (8192 * (2 ^ (p + 1) - ch) * 2 + ch) / (2 * ch)

def genLn (dir : String) (which : Nat) (T : Nat := 16) : IO UInt32 := do
  let full : List LnOp :=
    [⟨2, 32, 32, 1, 32, 5⟩,       -- 现有自检固件的形状(32 个像素、32 个通道、数据都是正的)
     ⟨3, 40, 48, 1, 40, 0⟩,       -- 48 个通道:1/CH 不能精确表示
     ⟨8, 128, 128, 1, 128, 1⟩,    -- 一段的上限 128 个像素、8 个通道组;指数散开
     ⟨2, 20, 27, 1, 20, 0⟩,       -- 有效通道 27(不是 16 的倍数),多出来的路 x、γ、β 都是 0
     ⟨4, 50, 64, 3, 50, 0⟩,       -- RMSNorm(Reg15 = 3)
     ⟨2, 30, 32, 3, 30, 0⟩,       -- RMSNorm、30 个像素(原来这里是 Reg15 = 0「不减均值、除的仍是标准差」:CSR v2 只剩 LN / RMS 两种,2026-12-08 换掉)
     ⟨3, 24, 48, 1, 24, 3⟩,       -- 一个像素里各通道几乎相等(方差很小)
     ⟨1, 16, 16, 1, 16, 2⟩]       -- 整个位型随机
  let ops := if which == 1 then [⟨2, 150, 32, 1, 150, 0⟩]        -- 150 个像素:切成 128 + 22 两段
    else if which == 2 then [⟨5, 1, 80, 1, 1, 0⟩]               -- 只有 1 个像素:KV_cache_mode
    else if which == 3 then [⟨2, 300, 32, 3, 300, 1⟩]           -- 300 个像素、RMSNorm:三段
    else if which == 4 then [⟨2, 12, 32, 1, 5, 0⟩]              -- 有效像素数 5 < 像素数 12:看「超出部分清 0」
    else if which == 5 then [⟨3, 24, 48, 1, 24, 4⟩]             -- 一个像素里各通道完全相等(方差为 0)
    else if which == 6 then [⟨2, 150, 32, 1, 100, 0⟩]           -- 两段,有效像素数 100 落在第一段里:看分段之后清 0 还管不管用
    else if which == 7 then [⟨48, 20, 768, 1, 20, 0⟩, ⟨48, 1, 768, 1, 1, 0⟩, ⟨48, 64, 768, 1, 64, 1⟩,
                             ⟨56, 20, 896, 3, 20, 0⟩, ⟨56, 1, 896, 3, 1, 0⟩, ⟨56, 64, 896, 3, 64, 1⟩]
         -- 第三十一轮:固件实际的形状。GPT-2(acc_gpt2.c 的 run_ln):768 个通道 = 48 个通道组,Reg15 = 1,token 数 20 / 1 / 64;
         --   Qwen(acc_qwen.c 的 hw_rmsnorm,-DHW_RMS):896 个通道 = 56 个通道组,Reg15 = 3(RMSNorm),token 数 20 / 1 / 64
    else full
  -- 8 = 只有 1 个像素、通道组之间不连续(组步长 64 字节 = 每组后面空一拍)。CSR v1 看的是 in_line_stride(这里 32)来判断
  --   「通道组连续、成串读」,读错地址(改进清单 §22 的 3c);v2 看组步长(64),按组分开读。2026-12-08
  let gpad : Nat := if which == 8 then 2 else 1
  -- 9 = 一个像素 65535 个通道 = 4096 个通道组:CSR v1 的组数只有 12 位,4096 截成 0(改进清单 §22 的 3b)
  let ops := if which == 8 then [⟨5, 1, 80, 1, 1, 0⟩, ⟨56, 1, 896, 3, 1, 0⟩]
    else if which == 9 then [⟨4096, 1, 65535, 1, 1, 0⟩] else ops
  let h ← IO.FS.Handle.mk s!"{dir}/ln_ops.txt" .write
  h.putStrLn (hexStr ops.length)
  let mut seed := 20261125
  let mut total := 0
  let base : Nat := 0x80000000
  let datIn : Nat := 0x80100000
  let wtIn : Nat := 0x80300000
  let datOut : Nat := 0x80500000
  let mut opIdx := 0
  for op in ops do
    -- 一拍 T 路:通道组数按 16 路时的通道数折算(有效通道数 op.ch 不变;T = 16 时就是 op.groups)
    let G := (op.groups * 16 + T - 1) / T
    let mut xs : Array Nat := #[]
    let mut rowBase : Nat := 0
    for i in [0:G * op.rows * T] do
      seed := lcg seed; let r1 := seed / 4294967296
      seed := lcg seed; let r2 := seed / 4294967296
      let lane := i % T
      let g := i / T / op.rows
      if g == 0 && lane == 0 then rowBase := genWord 5 10 1 13 r2 r1     -- 花样 4 用:每个像素一个值(第 0 个通道组先生成)
      let v := match op.dmode with
        | 0 => genWord 5 10 1 13 r1 r2                                 -- |x| 在 1/4..4,正负都有
        | 1 => genWord 5 10 2 8 r1 r2                                  -- 指数散开:2^-7..2^4
        | 2 => r1 % 65536                                              -- 整个位型随机
        | 3 => 0x4000 + r1 % 60                                        -- 2.0 上下,相邻差 2^-9
        | 4 => 0                                                       -- 后面按像素填
        | _ => genWord 5 10 1 11 r1 r2 % 32768                         -- 1/16..1,都是正的
      xs := xs.push (if T * g + lane < op.ch then v else 0)
    if op.dmode == 4 then
      -- 每个像素取一个值,所有有效通道都填它
      let mut vals : Array Nat := #[]
      for _ in [0:op.rows] do
        seed := lcg seed; let r1 := seed / 4294967296
        seed := lcg seed; let r2 := seed / 4294967296
        vals := vals.push (genWord 5 10 1 13 r1 r2)
      let mut ys : Array Nat := #[]
      for i in [0:G * op.rows * T] do
        let lane := i % T
        let g := i / T / op.rows
        let row := i / T % op.rows
        ys := ys.push (if T * g + lane < op.ch then vals.getD row 0 else 0)
      xs := ys
    let mut gam : Array Nat := #[]
    let mut bet : Array Nat := #[]
    for i in [0:G * T] do
      seed := lcg seed; let r1 := seed / 4294967296
      seed := lcg seed; let r2 := seed / 4294967296
      seed := lcg seed; let r3 := seed / 4294967296
      let gv := if op.dmode == 2 then r1 % 65536 else genWord 5 10 1 14 r1 r2      -- |γ| 在 1/2..8
      let bv := if op.dmode == 2 then r3 % 65536 else genWord 5 10 1 11 r3 r2      -- |β| 在 1/16..1
      gam := gam.push (if i < op.ch then gv else 0)
      bet := bet.push (if i < op.ch then bv else 0)
    let xAt : Nat → Nat → Nat → Nat := fun row g lane => xs.getD ((g * op.rows + row) * T + lane) 0
    let gamAt : Nat → Nat → Nat := fun g i => gam.getD (g * T + i) 0
    let betAt : Nat → Nat → Nat := fun g i => bet.getD (g * T + i) 0
    let rc := recipFp20 op.ch
    let regs : List Nat :=
      [wtIn, datIn, 2 * T * op.rows * gpad, 2 * T * op.rows, datOut, 2 * T * op.rows, 2 * T * op.rows, G, 1,
       op.rows, op.pixIn, rc, 0, op.mode, 0, 0x20]
    h.putStrLn (String.intercalate " " ([hexStr 0x20] ++ regs.map hexStr))
    h.putStrLn (hexStr (xs.size + gam.size + bet.size))
    for i in [0:xs.size] do
      -- 第 g 组从 g × gpad × 像素数 拍开始(gpad = 1 时就是紧排)
      let addr := (i / (T * op.rows)) * gpad * T * op.rows + i % (T * op.rows)
      h.putStrLn s!"{hexStr ((datIn - base) / 2 + addr)} {hexStr (xs.getD i 0)}"
    for i in [0:gam.size] do
      h.putStrLn s!"{hexStr ((wtIn - base) / 2 + i)} {hexStr (gam.getD i 0)}"
    for i in [0:bet.size] do
      h.putStrLn s!"{hexStr ((wtIn - base) / 2 + gam.size + i)} {hexStr (bet.getD i 0)}"
    h.putStrLn (hexStr (G * op.rows * T))
    let lnMode := op.mode % 2 == 1
    let rms := op.mode / 2 % 2 == 1
    let mut exp : Array Nat := Array.replicate (G * op.rows * T) 0
    let mut maxAbs : Float := 0      -- 与浮点数算的 LayerNorm 相比,最大的绝对误差
    let mut maxRel : Float := 0      -- |真值| ≥ 0.1 的那些输出里最大的相对误差
    let mut negVar := 0              -- 模型算出的 variance 符号位为 1 的像素数
    let mut zeroVar := 0             -- variance 为 0 的像素数
    let mut minVarE := 63            -- variance 的指数域最小 / 最大是多少
    let mut maxVarE := 0
    let mut maxOutAbs : Float := 0   -- 输出的绝对值最大是多少
    for row in [0:op.rows] do
      let x := fun g i => xAt row g i
      let mean := lnMeanT T rms rc G x
      let var := lnVarT T rms rc G x
      let rs := recipSqrt var
      if var / 524288 % 2 == 1 then negVar := negVar + 1
      if var % 524288 == 0 then zeroVar := zeroVar + 1
      minVarE := min minVarE (var / 8192 % 64)
      maxVarE := max maxVarE (var / 8192 % 64)
      -- 真值:浮点数算的(没有 eps)
      let mut fs : Float := 0
      let mut fq : Float := 0
      for g in [0:G] do
        for i in [0:T] do
          let v := fp16ToFloat (x g i)
          fs := fs + v
          fq := fq + v * v
      let fmean := fs / Float.ofNat op.ch
      let fex2 := fq / Float.ofNat op.ch
      let fvar := if rms then fex2 else fex2 - fmean * fmean
      let fsub := if lnMode then (if rms then 0 else fmean) else 0
      for g in [0:G] do
        for i in [0:T] do
          let o := if row < op.pixIn then lnElem lnMode mean rs (x g i) (gamAt g i) (betAt g i) else 0
          exp := exp.set! ((g * op.rows + row) * T + i) o
          if op.dmode != 2 && T * g + i < op.ch && row < op.pixIn then
            let ho := fp16ToFloat o
            maxOutAbs := max maxOutAbs ho.abs
            if fvar > 0 then
              let p := (fp16ToFloat (x g i) - fsub) / Float.sqrt fvar * fp16ToFloat (gamAt g i) + fp16ToFloat (betAt g i)
              maxAbs := max maxAbs (ho - p).abs
              if p.abs ≥ 0.1 then maxRel := max maxRel ((ho - p).abs / p.abs)
    for i in [0:exp.size] do
      h.putStrLn s!"{hexStr ((datOut - base) / 2 + i)} {hexStr (exp.getD i 0)}"
    total := total + exp.size
    IO.println s!"ln-vectors: op {opIdx}: 一拍 {T} 路,{G} 个通道组 × {op.rows} 个像素,有效通道 {op.ch},Reg15 = {op.mode},有效像素 {op.pixIn},数据花样 {op.dmode}:期望输出 {exp.size} 个;variance 的指数域 {minVarE}..{maxVarE},为负的像素 {negVar} 个,为 0 的 {zeroVar} 个;输出绝对值最大 {(maxOutAbs * 1000).round / 1000};离浮点真值:最大绝对误差 {(maxAbs * 100000).round / 100000},|真值| ≥ 0.1 时最大相对误差 {pct maxRel}"
    opIdx := opIdx + 1
  h.flush
  IO.println s!"ln-vectors: {ops.length} 次 op,共 {total} 个期望输出,写到 {dir}/ln_ops.txt(离真值的数是浮点数量的,不是证明)"
  return 0

/-- 只跑模型(与 RTL 逐位一致这件事由 ln-vectors 的对拍守着):一个像素里各通道挤在某个值附近时,LayerNorm 的输出离浮点真值多远。
    每个像素 48 个通道,x = 2 × (1 + r/1024),r 在 0..K−1 里均匀取;K 越小,标准差相对均值越小。γ = 1,β = 0,所以真值就是 (x − mean)/σ。
    另外一行是各通道完全相等(K = 1)。 -/
def lnSweep : IO UInt32 := do
  let G := 3
  let ch := 48
  let rc := recipFp20 ch
  let mut seed := 20261126
  IO.println "ln-sweep: 48 个通道,x = 2 × (1 + r/1024),r 均匀取自 0..K−1;γ = 1,β = 0;每个 K 跑 400 个像素(浮点数量的,不是证明)"
  for K in [1, 2, 4, 8, 15, 30, 60, 120, 250, 500, 1000] do
    let mut maxAbs : Float := 0
    let mut sumAbs : Float := 0
    let mut cnt : Nat := 0
    let mut negVar := 0
    let mut zeroVar := 0
    let mut maxOut : Float := 0
    let mut ratio : Float := 0
    for _ in [0:400] do
      let mut xs : Array Nat := #[]
      for _ in [0:ch] do
        seed := lcg seed
        xs := xs.push (0x4000 + seed / 4294967296 % K)
      let x := fun g i => xs.getD (g * 16 + i) 0
      let var := lnVar false rc G x
      let mean := lnMean false rc G x
      let rs := recipSqrt var
      if var % 524288 == 0 then zeroVar := zeroVar + 1
      else if var / 524288 % 2 == 1 then negVar := negVar + 1
      let mut fs : Float := 0
      let mut fq : Float := 0
      for i in [0:ch] do
        let v := fp16ToFloat (xs.getD i 0)
        fs := fs + v
        fq := fq + v * v
      let fmean := fs / 48
      let fvar := fq / 48 - fmean * fmean
      if fvar > 0 then ratio := max ratio (Float.sqrt fvar / fmean)
      for i in [0:ch] do
        let o := fp16ToFloat (lnElem true mean rs (xs.getD i 0) 0x3c00 0)
        maxOut := max maxOut o.abs
        if fvar > 0 then
          let p := (fp16ToFloat (xs.getD i 0) - fmean) / Float.sqrt fvar
          maxAbs := max maxAbs (o - p).abs
          sumAbs := sumAbs + (o - p).abs
          cnt := cnt + 1
    let avg := if cnt == 0 then 0 else sumAbs / Float.ofNat cnt
    IO.println s!"ln-sweep: K = {K}: 标准差/均值 最大 {(ratio * 100000).round / 1000}% | variance 为负的像素 {negVar},为 0 的 {zeroVar}(共 400)| 输出绝对值最大 {(maxOut * 1000).round / 1000} | 离真值:平均 {(avg * 10000).round / 10000},最大 {(maxAbs * 1000).round / 1000}(真值的量级是 1)"
  return 0

/-! ## Filter 算子(ops/filter)的整算子对拍向量 -/

/-- 一次完整的运算(S0 → S1 若干片 → S2)。G = 权重组数(tap 数 = 21·G);Px = 左边沿填充;step = 每片输出点数(16 的倍数);
    fsel:0 = 门限系数用 factor,1 = 找一个让命中数是 16 的非零整数倍的系数,2 = 让命中数为 0;dmode 选数据花样;
    midModes = 中间片依次用的 mode 值(RTL 里只有 1 和 4 有特殊含义,其它值都该按中间片处理)。 -/
structure FltFlow where
  G : Nat
  Px : Nat
  step : Nat
  fsel : Nat
  factor : Nat
  dmode : Nat
  midModes : List Nat
  cut : Nat := 0        -- 整条信号比输出点数短几个样本(右边沿提前这么多;末片的样本数就不是 16 的整数倍了)

/-- which:0 = 默认两次运算(固件的形状 + 另一种形状);1 = 第一次的命中数是 16 的整数倍,期望值按「FIFO 里剩一拍」算;
    2 = 同 1 的输入,期望值按「没有残留」算;3 = 第一次命中数为 0,接着再跑一次(期望值按模型的残留算,实际上第二次的 S2 不会结束);
    4 = 另外三种形状;5 = 同 3 的输入,期望值按「没有残留」算;6 = 只跑 S0 和一片 S1,这一片的输出点数是 100(不是 16 的整数倍)。 -/
def genFilter (dir : String) (which : Nat) (T : Nat := 16) (partialLast : Bool := false) : IO UInt32 := do
  -- partialLast:末片的输出点数可以不是 T 的整数倍(Tout 32 时 10000 个输出点只能这样切;看 RTL 怎么处理最后半拍)
  let fDrv : Nat := 27 * 8192 + 3604            -- 0.09 = 1.8 / 20,固件用的门限系数
  let flows : List FltFlow :=
    if which == 1 || which == 2 then [⟨8, 83, 96, 1, 0, 0, [2], 0⟩, ⟨8, 83, 96, 0, fDrv, 1, [2], 0⟩]
    else if which == 3 || which == 5 then [⟨8, 83, 96, 2, 0, 0, [2], 0⟩, ⟨8, 83, 96, 0, fDrv, 1, [2], 0⟩]
    else if which == 4 then
      [⟨1, 0, 256, 0, fDrv, 1, [2, 0, 3, 5, 6, 7], 5⟩,   -- 1 组权重、不填充、不对齐(start = 0);中间片的 mode 轮着用 6 个值;信号短 5 个样本
       ⟨5, 40, 112, 0, 26 * 8192, 0, [2], 0⟩,
       ⟨2, 20, 208, 0, fDrv, 2, [0], 9⟩]
    else if which == 6 then [⟨8, 83, 96, 0, fDrv, 0, [2], 0⟩]
    else [⟨8, 83, 96, 0, fDrv, 0, [2], 0⟩,                -- 固件的形状:167 个 tap(8 组)、Px = 83、每片 96 个输出点、104 片
          ⟨3, 31, 160, 0, 27 * 8192, 1, [2, 6], 7⟩]       -- 3 组、Px = 31、每片 160 个输出点;信号短 7 个样本(末片 265 个样本)
  let M : Nat := 10000                           -- 输出点数(平方累加写死要 10000 个)
  let LEN : Nat := if T == 8 then 264 else 288   -- 行缓冲长度(ELEM_defines.vh 的 CONV1D_LINE_BUF_LEN:Tout 8 是 264,16 / 32 是 288)
  let WB : Nat := (21 + T - 1) / T                -- 一组权重占几拍(RTL 的 CONV1D_TIN_DIV_TOUT:T = 8 / 16 / 32 时 3 / 2 / 1)
  let WG : Nat := WB * T                          -- 一组权重在 DRAM 里占几个 FP16(21 个 tap,后面补 0)
  let base : Nat := 0x80000000
  let datIn : Nat := 0x80100000
  let wtIn : Nat := 0x80300000
  let datOut : Nat := 0x80500000
  let idxOut : Nat := 0x80700000
  let mut lines : Array String := #[]
  let mut nops := 0
  let mut seed := 20261127 + (if which == 2 then 1 else if which == 5 then 3 else which)     -- 2 与 1、5 与 3 用同样的输入
  let mut lbArr : Array Nat := Array.replicate LEN 0
  let mut lbXl : Nat := 0
  let mut left : List (Nat → Nat) := []
  let mut total := 0
  let mut flowIdx := 0
  for fl in flows do
    let G := fl.G
    let s := (T - fl.Px % T) % T
    let fsp := fl.Px + s
    -- 这一片的输出点数能不能用:和下面「切片参数不合适」的检查是同一组条件
    let fits : Nat → Bool := fun st =>
      let iF := ((max (st + 21 * G - 1 - fl.Px) 1) + T - 1) / T * T
      let iM := (st + 21 * G - 1 + s + T - 1) / T * T
      let k := (M + fsp - LEN + st - 1) / st
      let oL := M - st * k
      st % T == 0 && fsp + iF ≤ LEN && iM ≤ LEN && oL + fsp - fl.cut ≤ LEN && oL != 0 && (oL % T == 0 || partialLast)
        && oL + fl.Px + 1 ≥ 21 * G + fl.cut && k ≥ 2 && fl.cut < T
    -- Tout ≠ 16:集合里的输出点数是按 16 路、288 的行缓冲定的;换成这一档放得下的最大的 Tout 整数倍(固件换档时也是这么改的:
    --   Tout 8 的行缓冲 264 正好是「88 个输出点 + 两倍的 (Px + 对齐)」)。一个都放不下就跳过这次运算
    let cands : List Nat := (List.range (fl.step / T)).map (fun j => (fl.step / T - j) * T)
    let step := if T == 16 then fl.step else (cands.find? fits).getD 0
    if step == 0 then
      IO.println s!"filter-vectors: 第 {flowIdx} 次运算在 Tout {T} 上放不下(每片 / 末片的输出点数凑不成 {T} 的倍数,或行缓冲 {LEN} 不够),跳过"
      flowIdx := flowIdx + 1
      continue
    if step != fl.step then
      IO.println s!"filter-vectors: 第 {flowIdx} 次运算:Tout {T} 上每片输出点数从 {fl.step} 改成 {step}(行缓冲 {LEN})"
    let inFirst := ((max (step + 21 * G - 1 - fl.Px) 1) + T - 1) / T * T
    let inMid := (step + 21 * G - 1 + s + T - 1) / T * T
    let K := (M + fsp - LEN + step - 1) / step
    let outLast := M - step * K
    let Mx := M - fl.cut                         -- 整条信号的样本数
    let dLast := outLast + fsp - fl.cut
    if step % T != 0 || fsp + inFirst > LEN || inMid > LEN || dLast > LEN || outLast == 0 || (outLast % T != 0 && !partialLast)
       || outLast + fl.Px + 1 < 21 * G + fl.cut || G > 8 || K < 2 || fl.cut ≥ T then
      IO.eprintln s!"filter-vectors: 第 {flowIdx} 次运算的切片参数不合适"
      return 1
    -- 数据和权重
    let mut xs : Array Nat := #[]
    for k in [0:M + 640] do
      seed := lcg seed; let r1 := seed / 4294967296
      seed := lcg seed; let r2 := seed / 4294967296
      let v := match fl.dmode with
        | 0 => genWord 5 10 1 (if k / 50 % 7 == 3 then 15 else 13) r1 r2      -- |x| 在 1/4..4,每 350 个样本里有 50 个放大 4 倍
        | 1 => genWord 5 10 2 (if k / 75 % 5 == 1 then 7 else 4) r1 r2        -- 指数散开,每 375 个里有 75 个放大 8 倍
        | _ => genWord 5 10 1 13 r1 r2                                        -- 没有起伏
      xs := xs.push v
    let mut ws : Array Nat := #[]
    for _ in [0:21 * G] do
      seed := lcg seed; let r1 := seed / 4294967296
      seed := lcg seed; let r2 := seed / 4294967296
      ws := ws.push (genWord 5 10 1 11 r1 r2)
    let X : Nat → Nat := fun k => xs.getD k 0
    let wt : Nat → Nat → Nat := fun g k => ws.getD (21 * g + k) 0
    -- S0:装权重(数据也在这个 op 里一起写进 DRAM)
    let regsS0 : List Nat := [wtIn, 0, 0, 0, 0, 0, 0, 0, 0, WB * G, G, 0, 0, 0, 0, 2]
    lines := lines.push (String.intercalate " " ([hexStr 2] ++ regsS0.map hexStr))
    lines := lines.push (hexStr (xs.size + G * WG))
    for k in [0:xs.size] do
      lines := lines.push s!"{hexStr ((datIn - base) / 2 + k)} {hexStr (xs.getD k 0)}"
    for g in [0:G] do
      for w in [0:WG] do
        lines := lines.push s!"{hexStr ((wtIn - base) / 2 + g * WG + w)} {hexStr (if w < 21 then wt g w else 0)}"
    lines := lines.push "0"
    nops := nops + 1
    -- S1:一片一个 op
    let mut sq : Array Nat := #[]
    let mut tileBad := 0
    let mut maxRel : Float := 0
    let mut maxAbs : Float := 0
    for i in [0:(if which == 6 then 1 else K + 1)] do
      let first := i == 0
      let last := i == K
      let mode := if first then 1 else if last then 4 else fl.midModes.getD ((i - 1) % fl.midModes.length) 2
      let D := if first then inFirst else if last then dLast else inMid
      let N := if last then outLast else step
      let ib := if first then 0 else step * i - fsp
      let ob := step * i
      let pxReg := if first || last then fl.Px else 0      -- 固件的写法:首片、末片写 Px,中间片写 0(RTL 只在首片用它)
      let x : Nat → Nat := fun k => X (ib + k)
      let arr0 := lbArr
      let xl0 := lbXl
      let loaded := lbLoad T mode fl.Px s D x ⟨fun j => arr0.getD j 0, xl0⟩
      let loadedArr : Array Nat := (Array.range LEN).map loaded.buf
      let xl1 := loaded.xl
      let alignedArr : Array Nat := (Array.range LEN).map (fun j => lbAt LEN ⟨fun q => loadedArr.getD q 0, xl1⟩ s j)
      let al : LB := ⟨fun j => alignedArr.getD j 0, xl1⟩
      let mut outs : Array Nat := #[]
      for n in [0:N] do
        let dat : Nat → Nat → Nat := fun g k => lbAt LEN al n (21 * g + k)
        let acc := fltAcc G wt dat
        let o := fltOut acc
        outs := outs.push o
        sq := sq.push (fltSq acc)
        let mut fsum : Float := 0
        for t in [0:21 * G] do
          if lbAt LEN al n t != convSample X Mx fl.Px (ob + n) t then tileBad := tileBad + 1
          fsum := fsum + fp16ToFloat (ws.getD t 0) * fp16ToFloat (convSample X Mx fl.Px (ob + n) t)
        let ho := fp16ToFloat o
        maxAbs := max maxAbs (ho - fsum).abs
        if fsum.abs ≥ 1 then maxRel := max maxRel ((ho - fsum).abs / fsum.abs)
      lbArr := (Array.range LEN).map (fun j => lbAt LEN al N j)
      lbXl := xl1
      let regs : List Nat :=
        [wtIn, datIn + 2 * ib, fl.factor, D, datOut + 2 * ob, 21 * G - 1, 1, pxReg, idxOut, WB * G, G,
         -- reg13(B4 之前没有用到):CSR v2 的 slice 寄存器 = 片的位置(0 中间、1 首片、2 末片)| 有效起点 << 2。
         --   v1 的 RTL 不读 reg13,读的是 reg15 里按 Tout 拼起来的 mode / vld_index(下一个数)
         (if mode == 1 then 1 else if mode == 4 then 2 else 0) + 4 * s, (if which == 6 then N + 4 else N),
         (s * T + 2 % T) * 8 + mode, 0, 4]
      lines := lines.push (String.intercalate " " ([hexStr 4] ++ regs.map hexStr))
      lines := lines.push "0"
      lines := lines.push (hexStr N)
      for n in [0:N] do
        lines := lines.push s!"{hexStr ((datOut - base) / 2 + ob + n)} {hexStr (outs.getD n 0)}"
      total := total + N
      nops := nops + 1
    -- S2
    if which == 6 then
      IO.println "filter-vectors: 集合 6:只有 S0 和一片 S1,reg14 = 100(模型的期望值只列前 96 个输出点)"
      break
    let sqA := sq
    let eArr : Array Nat := (Array.range 400).map (acc25 (fun j => sqA.getD j 0))
    let e : Nat → Nat := fun q => eArr.getD q 0
    let aArr : Array Nat := (Array.range 10).map (s2A e)
    let bArr : Array Nat := (Array.range 390).map (fun q => s2B e (q / 39) (q % 39))
    let hitsFor : Nat → Nat := fun f =>
      (List.range 390).foldl (fun c q => if (mul20 (aArr.getD (q / 39) 0) f).out < bArr.getD q 0 then c + 1 else c) 0
    let mut factor := fl.factor
    if fl.fsel == 2 then factor := 32 * 8192                 -- 2.0:门限是总和的两倍,不会有命中
    if fl.fsel == 1 then
      let mut found := false
      for ef in [22:31] do
        for mi in [0:64] do
          if !found then
            let f := ef * 8192 + mi * 128
            let hh := hitsFor f
            if hh > 0 && hh % T == 0 then
              factor := f
              found := true
      if !found then
        IO.eprintln s!"filter-vectors: 没找到让命中数是 {T} 的整数倍的门限系数"
        return 1
    let wins : List (Bool × Nat) := (List.range 390).map (fun q => (s2Hit e factor (q / 39) (q % 39), s2Index (q / 39) (q % 39)))
    let pushed := pkPushedFixed T wins                       -- 本分支的 RTL:尾拍只在有尾巴时推(pk_pushed_fixed)
    let H := (wins.foldl (pkStep T) pk0).hits
    let nb := (H + T - 1) / T
    let leftBefore := left.length
    let fifo := left ++ pushed                               -- left 现在恒为空(留着是为了和润色分支的生成器对得上)
    let written := fifo.take nb
    left := fifo.drop nb
    let regsS2 : List Nat := [0, 0, factor, 0, 0, 0, 0, 0, idxOut, 0, 0, 0, 0, 0, 0, 8]
    lines := lines.push (String.intercalate " " ([hexStr 8] ++ regsS2.map hexStr))
    lines := lines.push "0"
    lines := lines.push (hexStr ((nb + 1) * T))
    let mut bi := 0
    for bt in written do
      for j in [0:T] do
        lines := lines.push s!"{hexStr ((idxOut - base) / 2 + T * bi + j)} {hexStr (bt j)}"
      bi := bi + 1
    for j in [0:T] do
      lines := lines.push s!"{hexStr ((idxOut - base) / 2 + T * nb + j)} dead"       -- 再往后一拍不该被写(台子先把它填成 dead)
    total := total + (nb + 1) * T
    nops := nops + 1
    IO.println s!"filter-vectors: 第 {flowIdx} 次运算: {G} 组权重({21 * G} 个 tap),Px = {fl.Px},对齐移 {s},每片 {step} 个输出点,共 {K + 1} 片(末片 {outLast} 个);切片读到的样本与整条卷积不同的有 {tileBad} 个;输出离浮点卷积:最大绝对误差 {(maxAbs * 10000).round / 10000},|真值| ≥ 1 时最大相对误差 {pct maxRel};门限系数 {hexStr factor}:命中 {H} 个(除以 {T} 余 {H % T}),推进 FIFO {pushed.length} 拍,写回 {nb} 拍;开始时 FIFO 里已有 {leftBefore} 拍,结束时剩 {left.length} 拍"
    flowIdx := flowIdx + 1
  let h ← IO.FS.Handle.mk s!"{dir}/filter_ops.txt" .write
  h.putStrLn (hexStr nops)
  for l in lines do
    h.putStrLn l
  h.flush
  IO.println s!"filter-vectors: {flows.length} 次运算,{nops} 个 op,共 {total} 个期望输出,写到 {dir}/filter_ops.txt(离真值的数是浮点数量的,不是证明)"
  return 0

/-! ## 逐元素运算(ops/elem)的整算子对拍向量 -/

/-- 一次 op:mode = reg2(0 加、1 减、2 乘 …);chdiv = 通道片数;hin / win = 行数 / 每行像素数;dmode 选数据花样。 -/
structure EwOp where
  mode : Nat
  chdiv : Nat
  hin : Nat
  win : Nat
  dmode : Nat

/- T = Tout(2026-12-01 加;缺省 16,这时生成的文件和原来逐字节相同):一个像素 T 个 FP16、2·T 字节。每一路的数值(ewOutX)和 T 无关。 -/
def genElem (dir : String) (which : Nat) (lutPath : String := "") (T : Nat := 16) : IO UInt32 := do
  let full : List EwOp :=
    [⟨0, 1, 1, 64, 0⟩,        -- 加;现有回归台的形状(一行 64 个像素)
     ⟨1, 2, 3, 40, 0⟩,        -- 减;2 个通道片 × 3 行
     ⟨2, 1, 1, 300, 1⟩,       -- 乘;一行 300 个像素:三个突发(128 + 128 + 44),指数散开
     ⟨1, 1, 2, 130, 3⟩,       -- 减;B 和 A 只差尾数的低几位(相消)
     ⟨0, 3, 1, 128, 2⟩,       -- 加;正好一个满突发;整个位型随机
     ⟨2, 2, 2, 129, 2⟩,       -- 乘;一个满突发再多 1 拍;整个位型随机
     ⟨1, 1, 1, 77, 2⟩,        -- 减;整个位型随机
     ⟨5, 1, 1, 20, 0⟩,        -- mode 5:不开 ELEM_VLA 时该是加(不是减)
     ⟨6, 1, 1, 20, 0⟩,        -- mode 6:不开 ELEM_VLA 时该是乘
     ⟨1, 1, 1, 1, 0⟩]         -- 只有 1 拍
  let ops := if which == 1 then [⟨1, 4, 4, 200, 0⟩, ⟨0, 1, 1, 1000, 1⟩]      -- 大一些:16 行 × 200,一行 1000(8 个突发)
    else if which == 2 then [⟨0, 9496, 1, 1, 0⟩]
         -- 第三十二轮:固件注释里记的那个没查根因的硬件问题(acc_qwen.c 的 hw_elem_add_big:151936 个通道 = 9496 个通道片、1 个 token,
         --   「从第 1304 组起 A / B 两路配对错乱」;固件按 1024 个通道片一段分块绕开)
    else if which == 3 then [⟨0, 1024, 1, 1, 0⟩, ⟨0, 1303, 1, 1, 0⟩, ⟨0, 1304, 1, 1, 0⟩, ⟨0, 1305, 1, 1, 0⟩, ⟨0, 1400, 1, 1, 0⟩, ⟨0, 2048, 1, 1, 0⟩, ⟨2, 3000, 1, 3, 0⟩]
    else if which == 8 then [⟨3, 304, 1, 17, 0⟩, ⟨3, 304, 1, 1, 0⟩, ⟨3, 2, 3, 40, 2⟩, ⟨3, 1, 1, 300, 1⟩, ⟨2, 4, 1, 20, 0⟩, ⟨3, 3, 2, 129, 2⟩, ⟨0, 2, 1, 33, 0⟩]
         -- 第三十二轮:mode 3(A 路查 SiLU 表再乘 B;acc_qwen.c 的 hw_elem_silu_mul):FFN 的 304 个通道片 × 17 / 1 个 token、整个位型随机、
         --   多个突发;中间夹一次 mode 2 和一次 mode 0(垫片要回到直通)。要给第三个参数:表的 hex 文件(fpga/zcu102_psddr/silu_lut.hex)
    else if which == 5 then [⟨0, 4095, 1, 1, 0⟩, ⟨2, 4095, 1, 2, 1⟩]      -- 通道片数字段(12 位)的上限:应当全对
    else if which == 6 then [⟨0, 4097, 1, 1, 0⟩]                          -- 4097 被截成 1:只算第 0 片
    else if which == 7 then [⟨0, 4096, 1, 1, 0⟩]                          -- 4096 被截成 0:op 不结束,一直往后写
    else if which == 9 then [⟨4, 1, 1, 64, 0⟩, ⟨5, 1, 1, 64, 0⟩, ⟨6, 1, 1, 64, 0⟩, ⟨7, 1, 1, 64, 0⟩, ⟨5, 2, 3, 40, 1⟩, ⟨4, 1, 1, 300, 2⟩,
                             ⟨7, 2, 2, 129, 2⟩, ⟨6, 3, 1, 128, 2⟩, ⟨0, 1, 1, 20, 0⟩, ⟨5, 1, 1, 1, 0⟩, ⟨2, 1, 2, 33, 0⟩, ⟨7, 1, 1, 77, 0⟩, ⟨1, 1, 1, 50, 0⟩, ⟨4, 4, 1, 17, 1⟩]
         -- 第三十八轮:ELEM_VLA 的 mode 4 / 5 / 6 / 7(要带 -DELEM_VLA 编译),中间夹 mode 0 / 1 / 2(应当不变);s、t 每个 op 各取一对
    else if which == 10 then [⟨3, 2, 3, 40, 2⟩, ⟨3, 1, 1, 300, 1⟩, ⟨0, 1, 1, 20, 0⟩, ⟨3, 4, 1, 17, 0⟩, ⟨2, 1, 1, 33, 0⟩]
         -- 第三十八轮:ELEM_GELU 的 mode 3(查 GELU 表,不乘 B;要带 -DELEM_GELU 编译,表的 hex 文件是 gelu_lut.hex)
    else if which == 11 then [⟨3, 96, 1, 50, 0⟩, ⟨3, 24, 1, 197, 2⟩, ⟨3, 96, 1, 1, 0⟩]
         -- 第三十八轮:DeiT / ViT 固件的 hw_elem_gelu 的调用形状(acc_deit.c):mode 3、原地运算(输出 = A 的地址,B 也指着 A)、1 行、
         --   通道片数 = 1536 / 16 = 96、每行 197 个 token(这里拆成 96 × 50 和 24 × 197 两个 op,免得一次的输出太多)。台要带 +inplace=1
    else if which == 4 then [⟨0, 304, 1, 17, 0⟩, ⟨2, 304, 1, 17, 0⟩, ⟨0, 56, 1, 20, 0⟩, ⟨0, 48, 1, 64, 1⟩, ⟨2, 56, 1, 1, 0⟩, ⟨0, 1024, 1, 1, 0⟩, ⟨0, 304, 1, 1, 0⟩]
         -- 固件实际的形状:FFN 4864 个通道 = 304 个通道片(17 个 token / 1 个 token),残差 896 / 768 个通道,分块后的 1024 个通道片
    else full
  -- mode 3 用的表:每行一个 16 位十六进制数,一共 65536 行
  let mut lutArr : Array Nat := #[]
  if lutPath != "" then
    let ls ← IO.FS.lines lutPath
    for l in ls do
      let mut v := 0
      let mut nd := 0
      for c in l.toList do
        let n := c.toNat
        if n ≥ 48 && n ≤ 57 then
          v := v * 16 + (n - 48); nd := nd + 1
        else if n ≥ 97 && n ≤ 102 then
          v := v * 16 + (n - 87); nd := nd + 1
        else if n ≥ 65 && n ≤ 70 then
          v := v * 16 + (n - 55); nd := nd + 1
      if nd > 0 then lutArr := lutArr.push v
  if ops.any (fun o => o.mode == 3) && lutArr.size != 65536 then
    IO.println s!"elem-vectors: 这一组有 mode 3 的 op,要给表的 hex 文件(65536 行),现在读到 {lutArr.size} 行"
    return 1
  let lutFn : Nat → Nat := fun a => lutArr.getD a 0
  let h ← IO.FS.Handle.mk s!"{dir}/elem_ops.txt" .write
  h.putStrLn (hexStr ops.length)
  let mut seed := 20261128 + which
  let mut total := 0
  let base : Nat := 0x80000000
  let inPlace := which == 11
  let aIn : Nat := 0x80100000
  let bIn : Nat := if inPlace then aIn else 0x80300000
  let datOut : Nat := if inPlace then aIn else 0x80500000
  let mut opIdx := 0
  for op in ops do
    let n := op.chdiv * op.hin * op.win * T
    let mut xa : Array Nat := #[]
    let mut xb : Array Nat := #[]
    for _ in [0:n] do
      seed := lcg seed; let r1 := seed / 4294967296
      seed := lcg seed; let r2 := seed / 4294967296
      seed := lcg seed; let r3 := seed / 4294967296
      let a := match op.dmode with
        | 0 => genWord 5 10 1 13 r1 r2
        | 1 => genWord 5 10 2 8 r1 r2
        | 2 => r1 % 65536
        | _ => genWord 5 10 1 13 r1 r2
      let b := match op.dmode with
        | 0 => genWord 5 10 1 13 r3 r1
        | 1 => genWord 5 10 2 8 r3 r1
        | 2 => r3 % 65536
        | _ => a / 16 * 16 + r3 % 16            -- 和 a 同号、同指数,尾数只差低 4 位
      xa := xa.push a
      xb := xb.push b
    let stride := 2 * T * op.win
    -- ELEM_VLA 的两个标量(reg15 的低 / 高 16 位):普通大小的 FP16,每个 op 一对
    seed := lcg seed; let sS := if which == 9 then genWord 5 10 2 6 (seed / 4294967296) (seed / 65536) else 0
    seed := lcg seed; let sT := if which == 9 then genWord 5 10 2 6 (seed / 4294967296) (seed / 65536) else 0
    let regs : List Nat :=
      [op.mode, aIn, stride * op.hin, stride, datOut, stride * op.hin, stride, op.chdiv, op.hin, op.win, bIn, 0, 0, sS + 65536 * sT, 0, 1]
    h.putStrLn (String.intercalate " " ([hexStr 1] ++ regs.map hexStr))
    h.putStrLn (hexStr (if inPlace then n else 2 * n))
    for i in [0:n] do
      h.putStrLn s!"{hexStr ((aIn - base) / 2 + i)} {hexStr (xa.getD i 0)}"
    if !inPlace then
      for i in [0:n] do
        h.putStrLn s!"{hexStr ((bIn - base) / 2 + i)} {hexStr (xb.getD i 0)}"
    h.putStrLn (hexStr n)
    let mut maxRel : Float := 0
    let mut zeros := 0
    for i in [0:n] do
      let a := xa.getD i 0
      let b := xb.getD i 0
      let o := ewOutX lutFn (which == 9) (which == 10 || which == 11) op.mode a b sS sT
      h.putStrLn s!"{hexStr ((datOut - base) / 2 + i)} {hexStr o}"
      if o % 32768 == 0 then zeros := zeros + 1
      if op.dmode != 2 && which < 9 then
        let fa := fp16ToFloat a
        let fb := fp16ToFloat b
        let p := if op.mode == 3 then fa / (1 + Float.exp (0 - fa)) * fb else if op.mode / 2 % 2 == 1 then fa * fb else if op.mode == 1 then fa - fb else fa + fb
        let ho := fp16ToFloat o
        if p.abs ≥ 0.001 then maxRel := max maxRel ((ho - p).abs / p.abs)
    total := total + n
    IO.println s!"elem-vectors: op {opIdx}: mode {op.mode},{op.chdiv} 个通道片 × {op.hin} 行 × {op.win} 个像素,数据花样 {op.dmode}:期望输出 {n} 个(其中 ±0 有 {zeros} 个);离浮点运算:|真值| ≥ 0.001 时最大相对误差 {pct maxRel}"
    opIdx := opIdx + 1
  h.flush
  IO.println s!"elem-vectors: {ops.length} 次 op,共 {total} 个期望输出,写到 {dir}/elem_ops.txt(离真值的数是浮点数量的,不是证明)"
  return 0

/-! ## 通道池化(ops/chpool)的整算子对拍向量 -/

/-- 一次 op:groups = 通道组数;win = 空间位置数;dmode 选数据花样。 -/
structure CpOp where
  groups : Nat
  win : Nat
  dmode : Nat

/- T = Tout(2026-12-01 加;缺省 16,这时生成的文件和原来逐字节相同)。 -/
def genChpool (dir : String) (which : Nat) (T : Nat := 16) : IO UInt32 := do
  let full : List CpOp :=
    [⟨2, 16, 0⟩,       -- 32 个通道(这时写死的 1/32 正好是均值)、一段 16 个位置
     ⟨2, 40, 0⟩,       -- 三段:16 + 16 + 8
     ⟨4, 5, 1⟩,        -- 64 个通道、不满一段;指数散开
     ⟨1, 16, 2⟩,       -- 只有 1 个通道组;整个位型随机
     ⟨2, 1, 0⟩,        -- 只有 1 个位置
     ⟨8, 33, 0⟩,       -- 128 个通道、三段(最后一段只有 1 个位置)
     ⟨3, 100, 1⟩]      -- 48 个通道、七段
  -- 1 = 大一些:500 个位置(32 段);256 个通道。2 = 4096 个通道组(65536 个通道,CSR v2 的 n 写 65535、组数一样):
  --   CSR v1 的组数只有 12 位,4096 截成 0(改进清单 §22 的 3b,2026-12-08)
  let ops := if which == 1 then [⟨2, 500, 0⟩, ⟨16, 64, 1⟩] else if which == 2 then [⟨4096, 3, 0⟩] else full
  let h ← IO.FS.Handle.mk s!"{dir}/chpool_ops.txt" .write
  h.putStrLn (hexStr ops.length)
  let mut seed := 20261129 + which
  let mut total := 0
  let base : Nat := 0x80000000
  let datIn : Nat := 0x80100000
  let datOut : Nat := 0x80500000
  let mut opIdx := 0
  for op in ops do
    let G := op.groups
    let n := G * op.win * T
    let mut xs : Array Nat := #[]
    for _ in [0:n] do
      seed := lcg seed; let r1 := seed / 4294967296
      seed := lcg seed; let r2 := seed / 4294967296
      xs := xs.push (match op.dmode with
        | 0 => genWord 5 10 1 13 r1 r2
        | 1 => genWord 5 10 2 8 r1 r2
        | _ => r1 % 65536)
    let xsA := xs
    -- 排布:通道组 g 的 win 个位置连续存放;位置 p、组 g、第 i 路 = 第 (g·win + p)·16 + i 个
    let x : Nat → Nat → Nat → Nat := fun p g i => xsA.getD ((g * op.win + p) * T + i) 0
    let stride := 2 * T * op.win
    -- reg13 = 1/通道数(FP20):CSR v2 的 inv_n(v1 的 RTL 不读它,乘写死的 1/32)
    let rc := recipFp20 (T * G)
    let regs : List Nat := [0, datIn, stride, stride, datOut, 2 * T, 2 * T, op.win, G, 1, 0, rc, 0, 0, 0, 0x40]
    h.putStrLn (String.intercalate " " ([hexStr 0x40] ++ regs.map hexStr))
    h.putStrLn (hexStr n)
    for i in [0:n] do
      h.putStrLn s!"{hexStr ((datIn - base) / 2 + i)} {hexStr (xs.getD i 0)}"
    let beats := (op.win + T - 1) / T
    h.putStrLn (hexStr (beats * T))
    let mut maxRel : Float := 0
    for k in [0:beats] do
      for i in [0:T] do
        let o := cpBeatR T G rc op.win x k i
        h.putStrLn s!"{hexStr ((datOut - base) / 2 + T * k + i)} {hexStr o}"
        if op.dmode != 2 && T * k + i < op.win then
          let mut fs : Float := 0
          for g in [0:G] do
            for l in [0:T] do
              fs := fs + fp16ToFloat (x (T * k + i) g l)
          let p := fs / (T * G).toFloat
          if p.abs ≥ 0.01 then maxRel := max maxRel ((fp16ToFloat o - p).abs / p.abs)
    total := total + beats * T
    IO.println s!"chpool-vectors: op {opIdx}: {G} 个通道组({T * G} 个通道)× {op.win} 个位置({beats} 段),数据花样 {op.dmode}:期望输出 {beats * T} 个;离浮点数算的均值:|真值| ≥ 0.01 时最大相对误差 {pct maxRel}"
    opIdx := opIdx + 1
  h.flush
  IO.println s!"chpool-vectors: {ops.length} 次 op,共 {total} 个期望输出,写到 {dir}/chpool_ops.txt(离真值的数是浮点数量的,不是证明)"
  return 0

/-! ## 池化(ops/pool)的整算子对拍向量 -/

/-- 一次 op:groups = 通道组数;H × W 的输入,窗口 Kx × Ky、步长 Sx × Sy、padding 左右各 Pl、上下各 Pu;
    method 0 min / 1 max / 2 avg;dmode 选数据花样;fw = true 时读次数寄存器和 P_down 照固件的公式写(否则写实际该写的值)。 -/
structure PlOp where
  groups : Nat
  H : Nat
  W : Nat
  Kx : Nat
  Ky : Nat
  Sx : Nat
  Sy : Nat
  Pl : Nat
  Pu : Nat
  method : Nat
  dmode : Nat
  fw : Bool := false

/-- 固件的切块算法(sdk/baremetal/examples/acc_mnist_int8.c 的 run_pool,几份驱动都是这一套)。返回 (寄存器, Wout, Hout)。
    fw = false 时改两处:读次数寄存器写成各输出列窗口长度的实际之和;最后一个高度 tile 行数不足 Ky 时写 P_down。 -/
def plDrv (op : PlOp) : PlCfg × Nat × Nat :=
  let W := op.W; let H := op.H; let Kx := op.Kx; let Ky := op.Ky; let Sx := op.Sx; let Sy := op.Sy
  let Pl := op.Pl; let Pu := op.Pu
  let WOUT := (W + 2 * Pl - Kx) / Sx + 1
  let HOUT := (H + 2 * Pu - Ky) / Sy + 1
  let ovx := Kx - Sx
  let ovy := Ky - Sy
  let maxOw := (16 - Kx) / Sx + 1
  let split0 := (WOUT + maxOw - 1) / maxOw
  let fwo := if split0 = 1 then WOUT else maxOw
  let fwi := if split0 = 1 then W else (fwo - 1) * Sx + Kx - Pl
  let mwo := maxOw
  let mwi := maxOw * Sx + ovx
  let nW := if (WOUT - fwo) % mwo = 0 then (WOUT - fwo) / mwo + 1 else (WOUT - fwo) / mwo + 2
  let lwo := if nW = 1 then fwo else if (WOUT - fwo) % mwo = 0 then mwo else (WOUT - fwo) % mwo
  let lwi := if nW = 1 then fwi else W - fwi + ovx - (nW - 2) * (mwi - ovx)
  let need := Kx + (lwo - 1) * Sx
  let Pr := if lwi ≥ need then 0 else need - lwi - (if nW = 1 then Pl else 0)
  let nH := HOUT
  let fhi := Ky - Pu
  let mhi := Ky
  let lhiI : Int := (H : Int) - fhi + Ky - Sy - ((nH : Int) - 2) * Sy
  let lhi := if lhiI > mhi then mhi else lhiI.toNat
  let c0 : PlCfg := { Kx := Kx, Sx := Sx, Pl := Pl, Pr := Pr, nW := nW, fwi := fwi, mwi := mwi, lwi := lwi,
                      fwo := fwo, mwo := mwo, lwo := lwo, ovx := ovx,
                      r1f := fwo * Kx - Pl, r1m := mwo * Kx, r1l := if lwi ≥ need then lwo * Kx else lwo * Kx - Pr,
                      nH := nH, fhi := fhi, mhi := mhi, lhi := lhi, ovy := ovy, Pu := Pu, Pd := 0 }
  let c := if op.fw then c0 else
    { c0 with r1f := c0.rdSum 0, r1m := c0.rdSum 1, r1l := c0.rdSum (nW - 1),
              Pd := if nH > 1 && lhi < Ky then Ky - lhi else 0 }
  (c, WOUT, HOUT)

def genPool (dir : String) (which T : Nat) (fl : Bool) : IO UInt32 := do
  let dflt : List PlOp :=
    [⟨1, 8, 8, 2, 2, 2, 2, 0, 0, 1, 0, false⟩,        -- 2×2 步长 2 max,8×8,一个宽度 tile
     ⟨2, 28, 28, 2, 2, 2, 2, 0, 0, 1, 1, false⟩,      -- 28×28(MNIST / VGG 的第 4 个池化):两个宽度 tile,16 列 + 12 列
     ⟨1, 14, 14, 2, 2, 2, 2, 0, 0, 1, 0, false⟩,      -- 14×14(VGG 的第 5 个):一个 14 列的 tile
     ⟨1, 6, 32, 2, 2, 2, 2, 0, 0, 1, 0, false⟩,       -- 32 列:两个 16 列的 tile
     ⟨2, 8, 8, 8, 8, 8, 8, 0, 0, 2, 0, false⟩,        -- 8×8 → 1×1 的全局平均(ResNet-20 放到 pool 上的 GAP)
     ⟨1, 6, 6, 2, 2, 2, 2, 0, 0, 0, 0, false⟩,        -- min
     ⟨1, 12, 12, 2, 2, 2, 2, 0, 0, 2, 0, false⟩,      -- avg 2×2
     ⟨1, 9, 9, 3, 3, 3, 3, 0, 0, 2, 0, false⟩,        -- avg 3×3(乘数 28,不整除 256)
     ⟨1, 16, 16, 4, 4, 4, 4, 0, 0, 2, 2, false⟩,      -- avg 4×4,全 −128
     ⟨1, 16, 16, 4, 4, 4, 4, 0, 0, 2, 3, false⟩,      -- avg 4×4,全 127
     ⟨1, 5, 40, 2, 2, 2, 2, 0, 0, 1, 0, false⟩]       -- 40 列:16 + 16 + 8 三个 tile
  let padded : List PlOp :=
    [⟨1, 16, 16, 3, 3, 2, 2, 1, 1, 1, 0, false⟩,      -- 3×3 步长 2 padding 1,max,数据有正有负(padding 的 0 看得出来)
     ⟨1, 16, 16, 3, 3, 2, 2, 1, 1, 0, 0, false⟩,      -- 同上 min
     ⟨1, 16, 16, 3, 3, 2, 2, 1, 1, 2, 0, false⟩,      -- 同上 avg
     ⟨1, 8, 8, 3, 3, 1, 1, 1, 1, 1, 0, false⟩,        -- 3×3 步长 1 padding 1(左右上下都有 padding,一个 tile)
     ⟨1, 8, 8, 3, 3, 1, 1, 1, 1, 0, 0, false⟩,
     ⟨2, 15, 15, 3, 3, 2, 2, 1, 1, 1, 1, false⟩,      -- 15×15:右边和下边也要 padding
     ⟨1, 15, 15, 3, 3, 2, 2, 1, 1, 0, 0, false⟩,
     ⟨1, 9, 20, 5, 3, 3, 2, 2, 1, 2, 0, false⟩]       -- 5×3 窗口、步长 3×2、padding 2 / 1,avg
  let ops : List PlOp :=
    if which == 1 then padded
    else if which == 10 then [⟨2, 32, 32, 2, 2, 2, 2, 0, 0, 1, 0, true⟩, ⟨4, 16, 16, 2, 2, 2, 2, 0, 0, 1, 0, true⟩, ⟨8, 8, 8, 2, 2, 2, 2, 0, 0, 1, 0, true⟩,
                              ⟨16, 4, 4, 2, 2, 2, 2, 0, 0, 1, 0, true⟩, ⟨16, 2, 2, 2, 2, 2, 2, 0, 0, 1, 0, true⟩, ⟨40, 7, 7, 7, 7, 7, 7, 0, 0, 2, 0, true⟩]
         -- 第三十三轮:固件实际的形状。VGG16(CIFAR)的五个 2×2 最大池化:64 / 128 / 256 / 512 / 512 个通道 = 2 / 4 / 8 / 16 / 16 个通道组(T = 32),
         --   32×32 到 2×2;MobileNetV2 的 7×7 全局平均(1280 个通道 = 40 个通道组)。寄存器照固件的切块算法填(fw = true)
    else if which == 2 then [⟨2, 64, 64, 2, 2, 2, 2, 0, 0, 1, 0, false⟩, ⟨1, 56, 56, 2, 2, 2, 2, 0, 0, 1, 1, false⟩,
                             ⟨4, 8, 8, 8, 8, 8, 8, 0, 0, 2, 0, false⟩]
    else if which == 3 then [⟨2, 12, 14, 2, 2, 2, 2, 0, 0, 1, 0, false⟩, ⟨2, 12, 12, 2, 2, 2, 2, 0, 0, 1, 0, false⟩,
                             ⟨2, 12, 8, 2, 2, 2, 2, 0, 0, 1, 0, false⟩, ⟨2, 12, 28, 2, 2, 2, 2, 0, 0, 1, 0, false⟩,
                             ⟨1, 12, 14, 3, 3, 2, 2, 1, 1, 1, 0, false⟩]      -- 握手用:列数不是 16 的几种行宽
    else if which == 7 then [⟨1, 8, 12, 1, 2, 1, 2, 0, 0, 1, 0, false⟩, ⟨2, 16, 16, 1, 2, 1, 2, 0, 0, 2, 0, false⟩]   -- 窗口宽 1:1D 级每拍都出结果
    else if which == 8 then [⟨1, 4, 4, 2, 2, 2, 2, 0, 0, 1, 0, false⟩, ⟨2, 8, 4, 2, 2, 2, 2, 0, 0, 1, 0, false⟩,
                             ⟨1, 6, 6, 2, 2, 2, 2, 0, 0, 1, 0, false⟩, ⟨2, 7, 7, 7, 7, 7, 7, 0, 0, 2, 0, false⟩,
                             ⟨1, 8, 2, 2, 2, 2, 2, 0, 0, 1, 0, false⟩]      -- 握手用:很窄的行(4 / 4 / 6 / 7 / 2 列)
    else if which == 9 then [⟨12, 8, 8, 8, 8, 8, 8, 0, 0, 2, 0, false⟩, ⟨40, 7, 7, 7, 7, 7, 7, 0, 0, 2, 0, false⟩,
                             ⟨2, 16, 2, 2, 2, 2, 2, 0, 0, 1, 0, false⟩, ⟨3, 12, 34, 2, 2, 2, 2, 0, 0, 1, 0, false⟩]
                             -- 单拍的写突发很多:全局平均 12 组 / 40 组(MobileNetV2 最后那个 7×7 → 1×1、1280 个通道)、2 列的图、34 列(每行 16 + 1 拍)
    else if which == 5 then [⟨1, 8, 8, 3, 3, 1, 1, 1, 1, 1, 0, true⟩]         -- 固件的公式:一个 tile 又有右 padding 时 reg37 多 1
    else if which == 6 then [⟨1, 14, 14, 3, 3, 1, 1, 1, 1, 1, 0, true⟩]       -- 固件的公式:3×3 步长 1,14 列(读次数、2D 缓冲都超)
    else dflt
  let base : Nat := 0x80000000
  let inBase : Nat := 0x80100000
  let outBase : Nat := 0x80500000
  let h ← IO.FS.Handle.mk s!"{dir}/pool_ops.txt" .write
  h.putStrLn (hexStr ops.length)
  let mut seed := 20261130 + which
  let mut total := 0
  let mut opIdx := 0
  for op in ops do
    let (c, WOUT, HOUT) := plDrv op
    let G := op.groups
    let m : PlM := if op.method == 0 then .min else if op.method == 1 then .max else .sum
    let recip : Nat := 256 / (op.Kx * op.Ky)
    let n := G * op.H * op.W * T
    let mut xs : Array Int := #[]
    for _ in [0:n] do
      seed := lcg seed
      let r := seed / 4294967296
      xs := xs.push (match op.dmode with
        | 0 => toSigned 8 r
        | 1 => ((r % 128 : Nat) : Int)
        | 2 => -128
        | _ => 127)
    let xsA := xs
    let lineIn := T * op.W
    let surfIn := lineIn * op.H
    let lineOut := T * WOUT
    let surfOut := lineOut * HOUT
    let regs : List (Nat × Nat) :=
      [(2, op.method), (3, inBase), (4, surfIn), (5, lineIn), (6, outBase), (7, surfOut), (8, lineOut), (9, G),
       (10, op.H), (11, HOUT), (28, op.W), (29, WOUT), (19, op.Kx), (20, op.Ky), (21, op.Sx), (22, op.Sy),
       (26, c.Pl), (27, c.Pu), (30, c.Pd), (24, c.Pr), (12, c.nW), (13, c.fwi), (14, c.mwi), (15, c.lwi),
       (16, c.fwo), (17, c.mwo), (18, c.lwo), (37, c.r1f), (38, c.r1m), (39, c.r1l), (31, c.nH), (32, c.fhi),
       (33, c.mhi), (34, c.lhi), (35, c.ovx), (36, c.ovy), (40, op.Ky - c.Pu), (41, op.Ky), (42, op.Ky - c.Pd),
       (43, 1), (23, recip)]
    h.putStrLn (hexStr regs.length)
    h.putStrLn (String.intercalate " " (regs.map (fun (i, v) => s!"{hexStr i} {hexStr v}")))
    h.putStrLn (hexStr n)
    for i in [0:n] do
      h.putStrLn s!"{hexStr (inBase - base + i)} {hexStr ((xs.getD i 0) % 256).toNat}"
    let nOut := G * HOUT * WOUT * T
    let mut outLines : Array String := #[]
    let mut specBad := 0
    let mut maxErr : Float := 0
    let mut nexp := 0
    for g in [0:G] do
      for th in [0:c.nH] do
        for tw in [0:c.nW] do
          for o in [0:c.wOut tw] do
            let oc := c.oBias tw + o
            for i in [0:T] do
              let img : Nat → Nat → Int := fun r col => if r < op.H && col < op.W then xsA.getD (((g * op.H + r) * op.W + col) * T + i) 0 else 0
              let v := plPix c m fl recip img th tw o
              outLines := outLines.push s!"{hexStr (outBase - base + g * surfOut + th * lineOut + oc * T + i)} {hexStr (v % 256).toNat}"
              nexp := nexp + 1
              -- 整幅图的标准池化(padding 当 0;avg 除以 Kx·Ky,用同一个乘数和取位)
              let mut acc : Int := 0
              let mut first := true
              let mut fsum : Float := 0
              for ky in [0:op.Ky] do
                for kx in [0:op.Kx] do
                  let rr : Int := ((th * op.Sy + ky : Nat) : Int) - (op.Pu : Int)
                  let cc : Int := ((oc * op.Sx + kx : Nat) : Int) - (op.Pl : Int)
                  let e : Int := if rr ≥ 0 && cc ≥ 0 && rr < (op.H : Int) && cc < (op.W : Int) then img rr.toNat cc.toNat else 0
                  fsum := fsum + Float.ofInt e
                  if first then acc := e else acc := (match m with
                    | .min => if e < acc then e else acc
                    | .max => if e > acc then e else acc
                    | .sum => acc + e)
                  first := false
              let sp := plOut m fl recip acc
              if sp != v then specBad := specBad + 1
              if op.method ≥ 2 then
                let tru := fsum / Float.ofNat (op.Kx * op.Ky)
                maxErr := max maxErr (Float.ofInt v - tru).abs
    h.putStrLn (hexStr outLines.size)
    for l in outLines do
      h.putStrLn l
    total := total + nexp
    let mname := if op.method == 0 then "min" else if op.method == 1 then "max" else "avg"
    IO.println s!"pool-vectors: op {opIdx}: {G} 组 × {op.H}×{op.W},{mname} {op.Kx}×{op.Ky} 步长 {op.Sx}×{op.Sy} padding 左 {c.Pl} 右 {c.Pr} 上 {c.Pu} 下 {c.Pd} → {HOUT}×{WOUT};宽度 tile {c.nW} 个(输入列数 {c.fwi}/{c.mwi}/{c.lwi},输出列数 {c.fwo}/{c.mwo}/{c.lwo},读次数 {c.r1f}/{c.r1m}/{c.r1l}),高度 tile {c.nH} 个(行数 {c.fhi}/{c.mhi}/{c.lhi});前提检查 {if c.ok then "通过" else "不通过"};期望输出 {nexp} 个(应为 {nOut}),与整幅图的标准池化不同的有 {specBad} 个{if op.method ≥ 2 then s!";avg 离真值最大 {(maxErr * 1000).round / 1000} 个最低位(乘数 {recip}/256,{if fl then "floor" else "四舍五入"})" else ""}"
    opIdx := opIdx + 1
  h.flush
  IO.println s!"pool-vectors: {ops.length} 次 op,共 {total} 个期望输出字节,TOUT = {T},写到 {dir}/pool_ops.txt"
  return 0

/-! ## 深度可分卷积(ops/dw)的整算子对拍向量 -/

/-- 一次 op:NG 个通道组,输入 Hin × Win,3×3 核,步长 Sy × Sx,padding 上下各 Py、左右各 Px;
    inOff / outOff = 输入 / 输出基址在 4 KB 页里的偏移(每拍字节数的整数倍),用来让读写突发碰到页边界。 -/
structure DwOp where
  NG : Nat
  Hin : Nat
  Win : Nat
  Sy : Nat
  Sx : Nat
  Py : Nat
  Px : Nat
  relu : Bool
  inOff : Nat := 0
  outOff : Nat := 0

def genDw (dir : String) (which L : Nat) (custom : List DwOp := []) (pad0 : Nat := 0) (seed0 : Nat := 0) : IO UInt32 := do
  -- custom 不空(i8ref dw-case,反例搜索用):只生成这几个 op,每行输入后面空 pad0 字节(IN_LINE_STRIDE = Win·L + pad0)
  let dflt : List DwOp :=
    [⟨1, 8, 8, 1, 1, 1, 1, true, 0, 0⟩,            -- 8×8,步长 1,padding 1
     ⟨2, 14, 14, 1, 1, 1, 1, true, 0, 0⟩,          -- 两个通道组
     ⟨1, 28, 28, 2, 2, 1, 1, true, 0, 0⟩,          -- 步长 2
     ⟨3, 7, 7, 1, 1, 1, 1, false, 0, 0⟩,           -- 7×7 三组,不过 ReLU
     ⟨1, 9, 12, 2, 2, 0, 0, true, 0, 0⟩,           -- 没有 padding
     ⟨1, 6, 112, 1, 1, 1, 1, true, 96, 64⟩,        -- 112 列(MobileNetV2 最宽的一层):一行 3584 字节,读写都要跨页
     ⟨2, 16, 16, 1, 1, 1, 1, true, 3968, 4032⟩,    -- 基址离页尾只有几拍
     ⟨1, 5, 5, 1, 1, 2, 2, false, 0, 0⟩,           -- padding 2(比核的一半大)
     ⟨1, 10, 3, 1, 2, 1, 0, true, 0, 0⟩]           -- 很窄(3 列)、横向步长 2、只有纵向 padding
  let ops : List DwOp :=
    if which == 1 then [⟨2, 56, 56, 1, 1, 1, 1, true, 0, 0⟩, ⟨1, 112, 112, 2, 2, 1, 1, true, 32, 32⟩, ⟨4, 14, 14, 1, 1, 1, 1, true, 0, 0⟩]
    else if which == 3 then [⟨1, 112, 112, 1, 1, 1, 1, true, 0, 0⟩, ⟨1, 56, 56, 1, 1, 1, 1, true, 0, 0⟩,
                             ⟨1, 28, 28, 1, 1, 1, 1, true, 0, 0⟩, ⟨1, 14, 14, 1, 1, 1, 1, true, 0, 0⟩]   -- MobileNetV2 里步长 1 的几种尺寸(各一组)
    else if which == 4 then [⟨1, 112, 112, 1, 1, 1, 1, true, 0, 0⟩, ⟨3, 112, 112, 2, 2, 1, 1, true, 0, 0⟩, ⟨5, 56, 56, 1, 1, 1, 1, true, 0, 0⟩,
                             ⟨5, 56, 56, 2, 2, 1, 1, true, 0, 0⟩, ⟨6, 28, 28, 1, 1, 1, 1, true, 0, 0⟩, ⟨6, 28, 28, 2, 2, 1, 1, true, 0, 0⟩,
                             ⟨12, 14, 14, 1, 1, 1, 1, true, 0, 0⟩, ⟨18, 14, 14, 1, 1, 1, 1, true, 0, 0⟩, ⟨18, 14, 14, 2, 2, 1, 1, true, 0, 0⟩,
                             ⟨30, 7, 7, 1, 1, 1, 1, true, 0, 0⟩]
         -- MobileNetV2 的 17 层 depthwise 实际的形状(去掉重复的 10 种):通道数 32 / 96 / 144 / 192 / 384 / 576 / 960 = 1 / 3 / 5 / 6 / 12 / 18 / 30 个通道组,
         --   一层一次调用(固件不带 -DDW_ONE_GROUP),步长 1 和 2,纵向 padding 由算子做(-DDW_VPAD)
    else if which == 5 then [⟨1, 8, 8, 1, 1, 1, 1, true, 0, 0⟩, ⟨2, 14, 14, 1, 1, 1, 1, true, 0, 0⟩]
         -- 第五十四轮(DwFetch.lean):形状同集合 0 的前两次,但输入每行后面空 32 字节(IN_LINE_STRIDE = Win·L + 32,空位填 0x7F)。
         --   起跑检查不拒这个值;一笔合并多行的读按 Win·L 连续读,第二行起读进空位 —— 预期 FAIL(merged_read_wrong)
    else if which == 6 then [⟨1, 6, 128, 1, 1, 1, 2, true, 0, 0⟩, ⟨2, 9, 100, 1, 1, 1, 1, true, 0, 512⟩, ⟨1, 12, 64, 1, 1, 1, 1, false, 2048, 3072⟩]
         -- 2026-12-10(冻结回归 D1):长突发。Tout 16 / 8 一页 256 / 512 拍,比包里 7 位长度字段的 128 拍长:
         --   ① 128 列、左右 padding 2 → 一行输出 130 拍(写一笔超过 128 拍);② 100 列两组、输出页内偏移 512 B → 合并读 2 行 = 200 拍(读一笔超过 128 拍),
         --   后面的行封顶 + 跨页两种切法都碰到;③ 64 列不过 ReLU、偏移 2 KB / 3 KB。Tout 32 一页就是 128 拍,封顶不起作用
    else if which == 2 then [⟨8, 7, 7, 1, 1, 1, 1, true, 0, 0⟩, ⟨6, 4, 4, 1, 1, 1, 1, true, 4064, 4064⟩, ⟨5, 3, 3, 1, 1, 1, 1, false, 0, 0⟩,
                             ⟨1, 20, 40, 2, 1, 1, 1, true, 2048, 1024⟩]      -- 握手用:很多小组、很小的图
    else dflt
  let ops := if custom.isEmpty then ops else custom
  let base : Nat := 0x80000000
  let inBase0 : Nat := 0x80100000
  let wtBase : Nat := 0x80300000
  let parBase : Nat := 0x80380000
  let outBase0 : Nat := 0x80500000
  let h ← IO.FS.Handle.mk s!"{dir}/dw_ops.txt" .write
  h.putStrLn (hexStr ops.length)
  let mut seed := 20261201 + which + seed0
  let mut total := 0
  let mut opIdx := 0
  for op in ops do
    let Hout := (op.Hin + 2 * op.Py - 3) / op.Sy + 1
    let Wout := (op.Win + 2 * op.Px - 3) / op.Sx + 1
    let inBase := inBase0 + op.inOff
    let outBase := outBase0 + op.outOff
    let inPad : Nat := if !custom.isEmpty then pad0 else if which == 5 then 32 else 0   -- 每行输入后面空几字节(集合 5 和 dw-case 才不为 0)
    let ils := op.Win * L + inPad
    let igS := op.Hin * ils
    let ogS := Hout * Wout * L
    let wgS := 9 * L
    let pgS := 5 * L
    -- 输入、权重、参数
    let mut xs : Array Int := #[]
    for _ in [0:op.NG * op.Hin * op.Win * L] do
      seed := lcg seed
      xs := xs.push (toSigned 8 (seed / 4294967296))
    let mut ws : Array Int := #[]
    for _ in [0:op.NG * 9 * L] do
      seed := lcg seed
      ws := ws.push (toSigned 8 (seed / 4294967296))
    let mut shs : Array Nat := #[]
    let mut bis : Array Int := #[]
    let mut mus : Array Int := #[]
    for _ in [0:op.NG * L] do
      seed := lcg seed; let r1 := seed / 4294967296
      seed := lcg seed; let r2 := seed / 4294967296
      seed := lcg seed; let r3 := seed / 4294967296
      -- 五分之四的通路用「结果散在 INT8 里」的参数,五分之一用大乘数(结果大多饱和)
      if r1 / 64 % 5 == 0 then
        shs := shs.push (r1 % 14)
        bis := bis.push (toSigned 16 (r2 % 4096) - (if r2 % 7 == 0 then 30000 else 0))
        mus := mus.push (if r3 % 9 == 0 then -((r3 / 16 % 3000 : Nat) : Int) else ((r3 / 16 % 40000 : Nat) : Int))
      else
        shs := shs.push (10 + r1 % 7)
        bis := bis.push (((r2 % 129 : Nat) : Int) - 64)
        mus := mus.push (if r3 % 9 == 0 then -(1 + (r3 / 16 % 48 : Nat) : Int) else (1 + (r3 / 16 % 64 : Nat) : Int))
    let xsA := xs; let wsA := ws; let shA := shs; let biA := bis; let muA := mus
    let regs : List (Nat × Nat) :=
      [(2, inBase), (3, outBase), (4, wtBase), (5, parBase), (6, op.Win), (7, Wout), (8, Hout),
       (9, op.Sy + op.Sx * 256 + op.Px * 65536 + op.Py * 1048576), (10, if op.relu then 1 else 0),
       (11, ils), (12, Wout * L), (13, op.NG), (14, igS), (15, ogS), (16, wgS), (17, pgS), (18, op.Hin)]
    h.putStrLn (hexStr regs.length)
    h.putStrLn (String.intercalate " " (regs.map (fun (i, v) => s!"{hexStr i} {hexStr v}")))
    -- 写 DRAM:输入、权重、参数(每组 5 拍:各通路的 shift 5 位、bias 16 位、mult 18 位,依次从低位排)
    let nIn := xs.size
    let nWt := ws.size
    h.putStrLn (hexStr (nIn + nWt + op.NG * 5 * L + op.NG * op.Hin * inPad))
    for i in [0:nIn] do
      let a := i / (L * op.Win * op.Hin) * igS + i / (L * op.Win) % op.Hin * ils + i % (L * op.Win)
      h.putStrLn s!"{hexStr (inBase - base + a)} {hexStr ((xs.getD i 0) % 256).toNat}"
    for g in [0:op.NG] do
      for r in [0:op.Hin] do
        for b in [0:inPad] do
          h.putStrLn s!"{hexStr (inBase - base + g * igS + r * ils + op.Win * L + b)} {hexStr 0x7F}"
    for i in [0:nWt] do
      h.putStrLn s!"{hexStr (wtBase - base + i)} {hexStr ((ws.getD i 0) % 256).toNat}"
    for g in [0:op.NG] do
      let mut prow : Nat := 0
      for c in [0:L] do
        prow := prow + (shA.getD (g * L + c) 0) * 2 ^ (5 * c)
        prow := prow + ((biA.getD (g * L + c) 0) % 65536).toNat * 2 ^ (5 * L + 16 * c)
        prow := prow + ((muA.getD (g * L + c) 0) % 262144).toNat * 2 ^ (21 * L + 18 * c)
      for b in [0:5 * L] do
        h.putStrLn s!"{hexStr (parBase - base + g * pgS + b)} {hexStr (prow / 2 ^ (8 * b) % 256)}"
    -- 期望输出
    let nOut := op.NG * Hout * Wout * L
    h.putStrLn (hexStr nOut)
    let mut specBad := 0
    let mut sat := 0
    for g in [0:op.NG] do
      for oy in [0:Hout] do
        for ox in [0:Wout] do
          for c in [0:L] do
            let img : Nat → Nat → Int := fun r col => xsA.getD (((g * op.Hin + r) * op.Win + col) * L + c) 0
            let win : Nat → Int := fun k => dwPx op.Hin op.Win op.Sy op.Sx op.Py op.Px img oy ox (k / 3) (k % 3)
            let wt : Nat → Int := fun k => wsA.getD ((g * 9 + k) * L + c) 0
            let sh := shA.getD (g * L + c) 0
            let mu := muA.getD (g * L + c) 0
            let bi := biA.getD (g * L + c) 0
            let v := dwOut 3 win wt sh op.relu mu bi
            if v != requantPcSpec (dwAcc 3 win wt) mu bi sh op.relu then specBad := specBad + 1
            if v == 127 || v == -128 then sat := sat + 1
            h.putStrLn s!"{hexStr (outBase - base + g * ogS + (oy * Wout + ox) * L + c)} {hexStr (v % 256).toNat}"
    total := total + nOut
    IO.println s!"dw-vectors: op {opIdx}: {op.NG} 组 × {op.Hin}×{op.Win},步长 {op.Sy}×{op.Sx},padding 上下 {op.Py} 左右 {op.Px},{if op.relu then "ReLU" else "不过 ReLU"} → {Hout}×{Wout};期望输出 {nOut} 个(饱和到 ±边界的 {sat} 个),与规格不同的 {specBad} 个"
    opIdx := opIdx + 1
  h.flush
  IO.println s!"dw-vectors: {ops.length} 次 op,共 {total} 个期望输出字节,每拍 {L} 个通道,写到 {dir}/dw_ops.txt"
  return 0

/-- GELU(gemm_gelu.v)的向量:
    gelu_all.txt  全部 65536 个输入(en = 1、不加 bias),每行  x y;
    gelu_mix.txt  随机的拍:每拍一行开关  en bias_en,后面 16 行  x bias y(16 路)。
    顺手在全部输入上数几条性质(不是定理,是编译后的函数算出来的)。 -/
def genGelu (dir : String) (count : Nat) : IO UInt32 := do
  let h ← IO.FS.Handle.mk s!"{dir}/gelu_all.txt" .write
  let mut nNeg := 0
  let mut nPos := 0
  let mut badNeg := 0
  let mut badPos := 0
  let mut badMag := 0
  let mut badSign := 0
  let mut badZero := 0
  for x in [0:65536] do
    let y := geluLane x
    h.putStrLn s!"{hexStr x} {hexStr y}"
    let z := geluZ x
    let hit := z % 32768 > gNBeta
    if hit && z / 32768 % 2 == 1 then
      nNeg := nNeg + 1
      if y != 0 then badNeg := badNeg + 1
    if hit && z / 32768 % 2 == 0 && x / 1024 % 32 != 31 then
      nPos := nPos + 1
      if y != x then badPos := badPos + 1
    if y % 32768 > x % 32768 then badMag := badMag + 1
    if y % 32768 != 0 && y / 32768 != x / 32768 then badSign := badSign + 1
    if x / 1024 % 32 == 0 && y % 32768 != 0 then badZero := badZero + 1
  h.flush
  let h2 ← IO.FS.Handle.mk s!"{dir}/gelu_mix.txt" .write
  let mut seed := 20261128
  let mut nEn := 0
  let mut nBias := 0
  for _ in [0:count] do
    seed := lcg seed
    let r := seed / 4294967296
    let en := r % 4 != 0
    let be := r / 4 % 4 != 0
    let mode := r / 16 % 5
    let base := 8 + (r / 128) % 12        -- 指数域 8..19 附近:GELU 有内容的那一段(|x| 从 2^-7 到 2^4)
    if en then nEn := nEn + 1
    if be then nBias := nBias + 1
    h2.putStrLn s!"{if en then 1 else 0} {if be then 1 else 0}"
    for _ in [0:16] do
      seed := lcg seed
      let r1 := seed / 4294967296
      seed := lcg seed
      let r2 := seed / 4294967296
      seed := lcg seed
      let r3 := seed / 4294967296
      seed := lcg seed
      let r4 := seed / 4294967296
      let x := genWord 5 10 mode base r1 r2
      let b := genWord 5 10 (if r4 % 8 == 0 then 4 else 1) base r3 r4
      h2.putStrLn s!"{hexStr x} {hexStr b} {hexStr (geluOut en be b x)}"
  h2.flush
  IO.println s!"gelu-vectors: 全部 65536 个输入写到 {dir}/gelu_all.txt;随机 {count} 拍(开 GELU 的 {nEn} 拍,加 bias 的 {nBias} 拍)写到 {dir}/gelu_mix.txt"
  IO.println s!"gelu-vectors: 截断区 z 为负 {nNeg} 个输入,输出不是 +0 的 {badNeg} 个;z 为正(指数域不是 31){nPos} 个,输出不等于输入的 {badPos} 个"
  IO.println s!"gelu-vectors: 全部输入里 |输出| > |输入| 的 {badMag} 个;输出非零而符号和输入不同的 {badSign} 个;输入指数域为 0 而输出非零的 {badZero} 个"
  let ok := badNeg + badPos + badMag + badSign + badZero == 0
  IO.println (if ok then "LEAN-COSIM gelu-props: PASS" else "LEAN-COSIM gelu-props: FAIL")
  return (if ok then 0 else 1)

/-! ## MX 算子(第三十五轮):读 tb_mx_acc 的用例目录(cfg.hex / mem.hex),用 Mx.lean 的函数算每个输出,
    与 RTL 写回的 out.hex 逐位比;目录里有 Python 参考的 expect.hex 时也比一遍(模型 = 参考)。 -/

def mxHexVal (s : String) : Nat := Id.run do
  let mut v := 0
  for c in s.toList do
    let n := c.toNat
    if n ≥ 48 && n ≤ 57 then v := v * 16 + (n - 48)
    else if n ≥ 97 && n ≤ 102 then v := v * 16 + (n - 87)
    else if n ≥ 65 && n ≤ 70 then v := v * 16 + (n - 55)
  return v

def mxHexLines (path : String) : IO (Array String) := do
  let ls ← IO.FS.lines path
  return ls.filter (fun l => l.toList.any (fun c => c.isAlphanum || c == '@'))

def mxCheck (dir : String) : IO UInt32 := do
  let cfg := (← mxHexLines s!"{dir}/cfg.hex").map mxHexVal
  if cfg.size < 14 then
    IO.eprintln s!"i8ref mx-check: {dir}/cfg.hex 不完整"; return 2
  let actBase := cfg[0]!; let wtBase := cfg[1]!; let outBase := cfg[2]!
  let K := cfg[3]!; let N := cfg[4]!; let int8 := cfg[5]! == 1; let NT := max cfg[6]! 1
  let ag := cfg[7]!; let at' := cfg[8]!; let og := cfg[9]!; let ot := cfg[10]!
  let outLo := cfg[11]!; let outWords := cfg[12]!
  if K == 0 || K % 64 != 0 || N % 16 != 0 then
    IO.eprintln s!"i8ref mx-check: K = {K} / N = {N} 不是合法的配置(这种用例看的是 err 标志,不比数)"; return 2
  -- 内存镜像:32 位字,$readmemh 的写法(@字地址)
  let mut mem : Array Nat := Array.replicate (1 <<< 20) 0
  let mut a := 0
  for l in (← mxHexLines s!"{dir}/mem.hex") do
    if l.toList.head? == some '@' then a := mxHexVal l
    else
      if a < mem.size then mem := mem.set! a (mxHexVal l)
      a := a + 1
  let memF := mem
  let byteAt := fun (addr : Nat) => (memF.getD (addr / 4) 0 >>> (8 * (addr % 4))) % 256
  let u16At := fun (addr : Nat) => byteAt addr + 256 * byteAt (addr + 1)
  -- 权重流:每行 SB 个缩放拍 + DB 个数据拍,一拍 32 字节
  let SB := (K + 1023) / 1024
  let DB := if int8 then K / 32 else K / 64
  let nb := K / 32
  -- 期望的输出区(16 位一个),先填 0
  let mut exp : Array Nat := Array.replicate (outWords * 2) 0
  let mut maxAbsP := 0
  let mut maxAbsAcc := 0
  let mut nSat := 0          -- 量化时被夹掉的激活个数(正数 128 → 127)
  let mut nTrunc := 0        -- 右移时真的丢了低位的块数
  for t in [0:NT] do
    let xs : List Nat := (List.range K).map (fun k => u16At (actBase + t * at' + (k / 16) * ag + 2 * (k % 16)))
    let aq := mxActQuant xs
    for blk in mxChunks xs.length xs do
      let M := mxBlkM blk
      for x in blk do
        if !mxSign x && mxMag M x == 128 then nSat := nSat + 1
    for r in [0:N] do
      let rowBase := wtBase + r * (SB + DB) * 32
      let scales : List Nat := (List.range nb).map (fun b => byteAt (rowBase + b))
      let dataBase := rowBase + SB * 32
      let codes : List Nat := (List.range K).map (fun i =>
        if int8 then byteAt (dataBase + i) else (byteAt (dataBase + i / 2) >>> (4 * (i % 2))) % 16)
      let o := mxRowOut int8 aq codes scales
      -- 统计(同样的函数再走一遍)
      let wblks := (mxChunks codes.length codes).map (fun blk => blk.map (mxQw int8))
      let ps := List.zipWith (fun w a => mxDot w a.2) wblks aq
      let ts := List.zipWith (fun a sw => a.1 + sw) aq scales
      let tmax := mxTmax ts
      for p in ps do
        if p.natAbs > maxAbsP then maxAbsP := p.natAbs
      for (p, tt) in ps.zip ts do
        let d := min (tmax - tt) 63
        if (p * 65536) % (2 ^ d : Int) != 0 then nTrunc := nTrunc + 1
      let acc := mxAcc tmax ps ts
      if acc.natAbs > maxAbsAcc then maxAbsAcc := acc.natAbs
      let off := (outBase + t * ot + (r / 16) * og + 2 * (r % 16) - outLo) / 2
      if off < exp.size then exp := exp.set! off o
  -- 比
  let outW := (← mxHexLines s!"{dir}/out.hex").map mxHexVal
  let mut bad := 0
  let mut shown := 0
  for i in [0:exp.size] do
    let w := outW.getD (i / 2) 0
    let got := (w >>> (16 * (i % 2))) % 65536
    if got != exp.getD i 0 then
      bad := bad + 1
      if shown < 8 then
        shown := shown + 1
        IO.println s!"MISMATCH rtl [{i}] got {got} model {exp.getD i 0}"
  let mut badRef := 0
  let mut haveRef := false
  if ← System.FilePath.pathExists s!"{dir}/expect.hex" then
    haveRef := true
    let refW := (← mxHexLines s!"{dir}/expect.hex").map mxHexVal
    for i in [0:exp.size] do
      let w := refW.getD (i / 2) 0
      if (w >>> (16 * (i % 2))) % 65536 != exp.getD i 0 then badRef := badRef + 1
  let fmtS := if int8 then "mxint8" else "mxfp4"
  IO.println s!"lean_mx: K={K} N={N} {fmtS} NT={NT}: {exp.size} 个输出, 与 RTL 不同 {bad}, 与 Python 参考不同 {if haveRef then toString badRef else "(没有 expect.hex)"}; max|P|={maxAbsP} max|ACC|={maxAbsAcc} 被夹的激活 {nSat} 丢了低位的块 {nTrunc}"
  if outW.size * 2 < exp.size then
    IO.println s!"MISMATCH out.hex 只有 {outW.size} 个字,应有 {outWords}"; return 1
  if bad == 0 && badRef == 0 && maxAbsP ≤ 524288 && maxAbsAcc < 2 ^ 47 then
    IO.println "LEAN-COSIM mx: PASS"; return 0
  else
    IO.println "LEAN-COSIM mx: FAIL"; return 1

/-! ## 浮点卷积 ops/conv(第三十七轮):生成整算子对拍的 op(寄存器、DRAM 里的特征图和权重、期望的输出 = ConvFp.lean 的 cfPix),
    写成 convfp_ops.txt,格式同 mvm_ops.txt(每个 op 32 个寄存器:reg2 … reg33),给 formal/cosim/tb_mvm_lean.v 用(+nreg=32 +win=0 +regbase=0)。
    配置是 Tout = 16、Tin = 16、DRAM 256 位:一个像素 16 个通道正好一拍。 -/

structure CfOp where
  chin : Nat      -- 16 的倍数
  chout : Nat     -- 16 的倍数
  hin : Nat
  win : Nat
  ky : Nat
  kx : Nat
  sy : Nat
  sx : Nat
  py : Nat
  px : Nat
  relu : Bool
  kind : Nat      -- 0 = 普通大小的数(偶尔是 0);1 = 整个 16 位位型随机(含指数域 31、次正规数);2 = 大数(容易饱和)
  bn : Bool := false        -- 第三十九轮:走 BN(x·w + b)
  bnRelu : Bool := false
  res : Nat := 0            -- 0 = 不走残差;1 = 相加;2 = 相乘
  resRelu : Bool := false

/- 第四十轮:T = Tout、tin = Tin 两个档位参数(缺省 16 / 16,这时生成的文件和第三十九轮的逐字节相同)。
   op 表里的通道数按 16 的倍数写,CHin 向上取到 Tin 的倍数、CHout 向上取到 Tout 的倍数。DRAM 的排布用 ConvFp.lean 的
   cfFeatOff / cfWtRow / cfWtBit(那边证了不重叠)。集合 5 … 8 是 reuse(reg25):每个 op 带 (reuse 位, 启动字不带 buf_init)。 -/
def genConvFp (dir : String) (which : Nat) (T : Nat := 16) (tin : Nat := 16) : IO UInt32 := do
  let full : List CfOp :=
    [⟨16, 16, 4, 4, 2, 2, 1, 1, 0, 0, false, 0, false, false, 0, false⟩,     -- 仓库的 tb_soc_conv 那个形状(那边 Tout = 8)
     ⟨32, 16, 6, 5, 3, 3, 1, 1, 1, 1, true, 0, false, false, 0, false⟩,      -- 2 个输入通道组、3×3、padding 1、ReLU
     ⟨16, 32, 9, 9, 3, 3, 2, 2, 1, 1, false, 0, false, false, 0, false⟩,     -- 2 个输出通道组、stride 2
     ⟨48, 16, 5, 5, 1, 1, 1, 1, 0, 0, true, 0, false, false, 0, false⟩,      -- 3 个输入通道组、1×1
     ⟨16, 16, 3, 20, 3, 3, 1, 1, 1, 1, false, 0, false, false, 0, false⟩,    -- 60 个输出像素:4 条 stripe,最后一条不满
     ⟨32, 32, 7, 7, 2, 2, 1, 1, 0, 0, false, 1, false, false, 0, false⟩,     -- 整个位型随机
     ⟨16, 16, 6, 6, 3, 3, 1, 1, 2, 2, true, 2, false, false, 0, false⟩,      -- padding 2、大数
     ⟨16, 16, 4, 4, 2, 2, 1, 1, 0, 0, false, 0, false, false, 0, false⟩]     -- 再来一遍第一个形状(接在别的 op 后面)
  let small : List CfOp := [⟨16, 16, 4, 4, 2, 2, 1, 1, 0, 0, false, 0, false, false, 0, false⟩]
  let more : List CfOp :=
    [⟨64, 16, 5, 6, 3, 2, 1, 1, 1, 0, false, 0, false, false, 0, false⟩,     -- 4 个输入通道组、3×2 的核
     ⟨16, 48, 8, 8, 2, 2, 2, 2, 0, 0, true, 0, false, false, 0, false⟩,      -- 3 个输出通道组
     ⟨32, 16, 10, 10, 5, 5, 1, 1, 2, 2, false, 0, false, false, 0, false⟩,   -- 5×5、padding 2:50 个 tap
     ⟨16, 16, 2, 40, 1, 3, 1, 2, 0, 1, true, 1, false, false, 0, false⟩,     -- 细长的图、只有 x 方向的核和 stride
     ⟨32, 32, 12, 12, 3, 3, 3, 3, 0, 0, false, 0, false, false, 0, false⟩]   -- stride 3
  -- 第三十九轮:BN 和残差(which = 3);which = 4:原有回归台 tb_soc_convres 的形状(只开残差相加)
  let b0 : CfOp := ⟨16, 16, 4, 4, 2, 2, 1, 1, 0, 0, false, 0, false, false, 0, false⟩
  let b1 : CfOp := ⟨32, 32, 6, 6, 3, 3, 1, 1, 1, 1, false, 0, false, false, 0, false⟩
  let b2 : CfOp := ⟨16, 48, 9, 7, 3, 3, 2, 1, 1, 1, true, 0, false, false, 0, false⟩
  let post : List CfOp :=
    [{ b0 with res := 1 },                                        -- 残差相加(tb_soc_convres 的那一种)
     { b0 with res := 2 },                                        -- 残差相乘
     { b0 with bn := true },                                      -- 只开 BN
     { b1 with bn := true, bnRelu := true },                      -- BN + ReLU,2 个输出通道组(换一次 BN 参数)
     { b1 with res := 1, resRelu := true },
     { b2 with bn := true, res := 1 },                            -- 卷积 ReLU → BN → 残差相加,3 个输出通道组
     { b2 with bn := true, bnRelu := true, res := 2, resRelu := true },
     { b1 with bn := true, res := 1, kind := 1 },                 -- 整个位型随机
     { b0 with bn := false, res := 0 },                           -- 接在后处理的 op 后面:什么都不开(mode 要被清掉)
     { b2 with bn := true }]
  let ops0 := if which == 1 then small else if which == 2 then more else if which == 3 then post
    else if which == 4 then [{ b0 with res := 1 }] else full
  -- reuse 的集合:(op, reg25 = bit1 特征图 | bit0 权重, 启动字不带 buf_init)
  let r1 : CfOp := ⟨32, 32, 6, 6, 3, 3, 1, 1, 1, 1, false, 0, false, false, 0, false⟩
  let reuseSeq : List (CfOp × Nat × Bool) :=
    [(r1, 0, false),                                   -- 正常装载
     (r1, 2, false),                                   -- 沿用特征图,权重是新的
     (r1, 1, false),                                   -- 沿用权重(上一个 op 的),特征图是新的
     (r1, 3, false),                                   -- 两个都沿用:特征图是上一个 op 的,权重是上上个的
     ({ r1 with ky := 2, kx := 2, py := 0, px := 0, relu := true }, 2, false),   -- 沿用特征图,换一个核
     (r1, 0, false),                                   -- 回到正常装载
     ({ r1 with sy := 2, sx := 2 }, 1, false),         -- 沿用权重,换 stride
     ({ r1 with relu := true, res := 1 }, 3, false),   -- 两个都沿用 + 残差
     (b0, 0, false),                                   -- 换一个形状重新装
     (b0, 2, false)]
  let xops : List (CfOp × Nat × Bool) :=
    if which == 5 then reuseSeq
    else if which == 6 then [(b0, 2, false)]                      -- 复位之后第一个 op 就沿用特征图:不结束
    else if which == 7 then [(b0, 0, false), (b0, 0, true)]       -- 第二个 op 不 reuse、启动字不带 buf_init
    else if which == 8 then [(b0, 0, false), ({ b0 with hin := 6 }, 2, false)]   -- 沿用的 op 的 Hin 比装载的大:不结束
    else if which == 9 then [(b0, 0, false), (b0, 1, false), (b0, 1, false), (b0, 2, false), (b0, 3, false)]
    else if which == 10 || which == 11 then [(b0, 0, false), (b0, 0, false)]   -- 第二个 op 的权重长度 / Kx 写成 0(见下,寄存器那里改)
    else if which >= 100 then [({ r1 with chin := which - 100 }, 0, false)]   -- CHin = which - 100,不补齐到 Tin 的整数倍(见下)
    else ops0.map (fun o => (o, 0, false))
  let roundUp (x m : Nat) : Nat := (x + m - 1) / m * m
  let ops := xops.map (fun (o, _, _) => o)
  let mut prevAct : Nat → Nat → Nat → Nat := fun _ _ _ => 0
  let mut prevWt : Nat → Nat → Nat → Nat → Nat := fun _ _ _ _ => 0
  let bnBase := 0x80600000
  let resBase := 0x80400000
  let inBase := 0x80100000
  let wtBase := 0x80300000
  let outBase := 0x80500000
  let h ← IO.FS.Handle.mk s!"{dir}/convfp_ops.txt" .write
  h.putStrLn (hexStr ops.length)
  let mut seed := 20261201 + which
  let mut totalOut := 0
  let mut nRelu0 := 0
  let mut nInf := 0
  let mut opi := 0
  for (op0, reuse, noInit) in xops do
    let op : CfOp := { op0 with chin := roundUp op0.chin tin, chout := roundUp op0.chout T }
    let hout := (op.hin + 2 * op.py - op.ky) / op.sy + 1
    let wout := (op.win + 2 * op.px - op.kx) / op.sx + 1
    let G := op.chin / tin
    -- 特征图
    let nAct := op.chin * op.hin * op.win
    let mut actArr : Array Nat := Array.replicate nAct 0
    for i in [0:nAct] do
      seed := lcg seed
      let r := seed / 65536
      let v :=
        if op.kind == 1 then r % 65536
        else if op.kind == 2 then (r % 2) * 32768 + (24 + r / 2 % 6) * 1024 + (r / 64 % 1024)
        else if r % 16 == 0 then 0
        else (r / 16 % 2) * 32768 + (10 + r / 32 % 9) * 1024 + (r / 512 % 1024)
      actArr := actArr.set! i v
    let actF := actArr
    let actNew : Nat → Nat → Nat → Nat := fun c hh ww => actF.getD ((c * op.hin + hh) * op.win + ww) 0
    -- 集合 ≥ 100:寄存器里的 CHin 是真实的通道数 chinReal(不是 Tin 的整数倍)。硬件该搬的是 ceil(chinReal / Tout) 个切片,
    -- 最后一个 Tin 组里没有搬的切片填 0;权重在 chinReal 以上的通道上是 0。DRAM 里照样每个切片都放了数。
    let chinReal := if which >= 100 then which - 100 else op.chin
    let actM : Nat → Nat → Nat → Nat := fun c hh ww => if c < roundUp chinReal T then actNew c hh ww else 0
    let act := if reuse / 2 % 2 == 1 then prevAct else actM
    -- 权重(4 位码)
    let nWt := op.chout * op.chin * op.ky * op.kx
    let mut wtArr : Array Nat := Array.replicate nWt 0
    for i in [0:nWt] do
      seed := lcg seed
      wtArr := wtArr.set! i (seed / 65536 % 16)
    let wtF := wtArr
    let wtNew : Nat → Nat → Nat → Nat → Nat := fun co c ky kx =>
      if c < chinReal then wtF.getD (((co * op.chin + c) * op.ky + ky) * op.kx + kx) 0 else 0
    let wt := if reuse % 2 == 1 then prevWt else wtNew
    prevAct := act
    prevWt := wt
    let shape : CfShape := ⟨G, op.hin, op.win, op.ky, op.kx, op.sy, op.sx, op.py, op.px, tin⟩
    -- 寄存器 reg2 … reg33
    let pixel := 2 * T
    let regs : List Nat :=
      [chinReal, op.win, op.hin, wout, hout, op.chout, 0, wout * hout, inBase, wtBase, op.kx * op.ky * op.chout * op.chin * 4, outBase,
       0, 0, (if op.relu then 1 else 0) + (if op.res == 2 then 2 else 0), 0, 0, op.py, op.px, op.sx, op.sy, op.kx, op.ky, reuse,
       (if op.bn then bnBase else 0), (if op.res != 0 then resBase else 0), (if op.bnRelu then 2 else 0) + (if op.resRelu then 1 else 0),
       pixel * op.win * op.hin, pixel * op.win, pixel * wout * hout, pixel * wout,
       (if noInit then 0x11B else 0x11F) + (if op.bn then 0x200 else 0) + (if op.res != 0 then 0x400 else 0)]
    -- 集合 10 / 11:第二个 op 故意写错一个寄存器(权重的位数 = 0 / Kx = 0),看配置错误寄存器报不报;这个 op 的期望输出没有意义
    let regs := if which == 10 && opi == 1 then regs.set 10 0 else if which == 11 && opi == 1 then regs.set 21 0 else regs
    h.putStrLn (String.intercalate " " (["0"] ++ regs.map hexStr))
    -- DRAM:特征图(通道组 → 行 → 列,一个像素 16 个 FP16)和权重(输出通道组 → 输入通道组 → ky → kx → 组内输出通道,一行 16 个 4 位码 = 64 位)
    let mut items : Array String := #[]
    for c in [0:op.chin] do
      for hh in [0:op.hin] do
        for ww in [0:op.win] do
          let addr := inBase + cfFeatOff T op.hin op.win c hh ww
          items := items.push s!"{hexStr ((addr - 0x80000000) / 2)} {hexStr (actNew c hh ww)}"
    for cog in [0:op.chout / T] do
      for cig in [0:G] do
        for ky in [0:op.ky] do
          for kx in [0:op.kx] do
            for tout in [0:T] do
              for q in [0:tin / 4] do      -- 一行 4·Tin 位 = Tin / 4 个 16 位字,每个字 4 条 lane
                let v := (List.range 4).foldl (fun a l => a + wtNew (cog * T + tout) (cig * tin + q * 4 + l) ky kx * 16 ^ l) 0
                let addr := wtBase + cfWtBit tin (cfWtRow T G op.ky op.kx cog cig ky kx tout) (q * 4) / 8
                items := items.push s!"{hexStr ((addr - 0x80000000) / 2)} {hexStr v}"
    -- BN 参数:每个输出通道一个 32 位字 {w[31:16], b[15:0]};残差:和输出同一种排法
    let mut bnW : Array Nat := Array.replicate op.chout 0
    let mut bnB : Array Nat := Array.replicate op.chout 0
    if op.bn then
      for c in [0:op.chout] do
        seed := lcg seed
        let r := seed / 65536
        let w := if op.kind == 1 then r % 65536 else (r % 2) * 32768 + (13 + r / 2 % 4) * 1024 + (r / 8 % 1024)
        let b := if op.kind == 1 then r / 65536 % 65536 else (r / 8192 % 2) * 32768 + (10 + r / 16384 % 8) * 1024 + (r / 131072 % 1024)
        bnW := bnW.set! c w
        bnB := bnB.set! c b
        items := items.push s!"{hexStr ((bnBase + c * 4 - 0x80000000) / 2)} {hexStr b}"
        items := items.push s!"{hexStr ((bnBase + c * 4 + 2 - 0x80000000) / 2)} {hexStr w}"
    let nRes := op.chout * hout * wout
    let mut resArr : Array Nat := Array.replicate nRes 0
    if op.res != 0 then
      for i in [0:nRes] do
        seed := lcg seed
        let r := seed / 65536
        resArr := resArr.set! i (if op.kind == 1 then r % 65536 else (r % 2) * 32768 + (10 + r / 2 % 9) * 1024 + (r / 32 % 1024))
      for co in [0:op.chout] do
        for ho in [0:hout] do
          for wo in [0:wout] do
            let addr := resBase + cfFeatOff T hout wout co ho wo
            items := items.push s!"{hexStr ((addr - 0x80000000) / 2)} {hexStr (resArr.getD ((co * hout + ho) * wout + wo) 0)}"
    let bnWF := bnW; let bnBF := bnB; let resF := resArr
    h.putStrLn (hexStr items.size)
    for it in items do h.putStrLn it
    -- 期望的输出
    let mut outs : Array String := #[]
    for co in [0:op.chout] do
      for ho in [0:hout] do
        for wo in [0:wout] do
          let o0 := cfPix op.relu shape act wt co ho wo
          let o := cfPost (if op.bn then some (op.bnRelu, bnWF.getD co 0, bnBF.getD co 0) else none)
                          (if op.res != 0 then some (op.res == 2, op.resRelu, resF.getD ((co * hout + ho) * wout + wo) 0) else none) o0
          if op.relu && o == 0 then nRelu0 := nRelu0 + 1
          if o / 1024 % 32 == 31 then nInf := nInf + 1
          let addr := outBase + cfFeatOff T hout wout co ho wo
          outs := outs.push s!"{hexStr ((addr - 0x80000000) / 2)} {hexStr o}"
    h.putStrLn (hexStr outs.size)
    for it in outs do h.putStrLn it
    totalOut := totalOut + outs.size
    IO.println s!"convfp-vectors: op {opi}: CHin {op.chin} CHout {op.chout} {op.hin}x{op.win} K {op.ky}x{op.kx} S {op.sy},{op.sx} P {op.py},{op.px} relu {b2s op.relu} 数据类 {op.kind} BN {b2s op.bn}/{b2s op.bnRelu} 残差 {op.res}/{b2s op.resRelu}{if chinReal != op.chin then s!" 寄存器里的 CHin {chinReal}" else ""}{if reuse != 0 then s!" reuse {reuse}" else ""}{if noInit then " 不带 buf_init" else ""} -> {hout}x{wout}, {shape.taps} 个 tap, {outs.size} 个输出"
    opi := opi + 1
  h.flush
  IO.println s!"convfp-vectors: {ops.length} 个 op, {totalOut} 个输出 | ReLU 截成 0 的 {nRelu0} 个, 指数域 31 的 {nInf} 个"
  return 0

/-! ## dse-check:DSE(models/dse.py)和 Dse.lean 逐项对拍 -/

/-- 一条 L 行 → 层(格式见 formal/dse/dse_dump.py);`none` = 没建模的层。解析在 `DseCert.layerOfRow`(`dsecert` 共用)。 -/
def dseLayer (ws : List String) : Option Dse.AnyLayer := DseCert.layerOfRow ws

/-- Python 那边的 -1 = None。 -/
def dseOpt (s : String) : Option Nat := if s == "-1" then none else s.toNat?

def dseOptStr : Option Nat → String
  | none => "-1"
  | some v => toString v

/-- 读 `formal/dse/dse_dump.py` 导出的文本,用 Dse.lean 里定理用的那几个函数逐项重算、逐项比。
    另外对每个 CNN 模型选出来的配置,查层表每一层是否满足 `premOk`(INT8 卷积端到端定理的配置前提),
    以及选出来的 Tout 是否满足平台 DRAM 位宽 256 的位宽规则(`minDramDw`)。 -/
def dseCheck (path : String) : IO UInt32 := do
  let s ← IO.FS.readFile path
  let mut board : Dse.Board := Dse.zcu102
  let mut prec : Dse.Prec := .int8
  let mut dw := false
  let mut tun := false
  let mut name := ""
  let mut layers : Array (Option Dse.AnyLayer) := #[]
  let mut nC := 0
  let mut nF := 0
  let mut nT := 0
  let mut nY := 0
  let mut nYskip := 0
  let mut nU := 0
  let mut nPrem := 0
  let mut nPremBad := 0
  let mut nBus := 0
  let mut nBusBad := 0
  let mut mi : DseRd.MInfo := { prec := .int8, dw := false, gemm := false, conv := false }
  let mut nR := 0
  let mut nZ := 0
  let mut nV := 0
  let mut nVrec := 0
  let mut nSplit := 0
  let mut bad := 0
  let mut msgs : Array String := #[]
  for line in s.splitOn "\n" do
    let ws := (line.splitOn " ").filter (· ≠ "")
    let a : Array Nat := (ws.drop 1).toArray.map (fun x => x.toNat?.getD 0)
    match ws.head? with
    | some "B" => board := ⟨a[0]!, a[1]!, a[2]!⟩
    | some "M" =>
      name := ws.getD 1 ""
      prec := if a[1]! == 1 then .fp16 else .int8
      dw := a[2]! == 1
      tun := a[3]! == 1
      layers := #[]
      mi := { prec := prec, dw := dw, gemm := false, conv := false }
    | some "I" => mi := { mi with gemm := a[0]! == 1, conv := a[1]! == 1 }
    | some "R" =>
      nR := nR + 1
      if line != DseRd.registryLine then
        bad := bad + 1
        msgs := msgs.push s!"R: models/platform_rd.json 和 DseRd.lean 抄的常数不一样
  python {line}
  lean   {DseRd.registryLine}"
    | some "Z" =>
      match layers[a[0]!]! with
      | none => nYskip := nYskip + 1
      | some l =>
        nZ := nZ + 1
        let (t, ti, buf) := (a[1]!, a[2]!, a[3]!)
        let r : DseRd.Rd := ⟨a[4]!, a[5]!, a[6]!⟩
        let v := DseRd.layerBestRd l t ti buf r
        if v != a[7]! then
          bad := bad + 1
          if msgs.size < 30 then
            msgs := msgs.push s!"Z {name} 层 {a[0]!} {t}x{ti} buf {buf} rd {r.bits}/{r.gw}/{r.cw}: python {a[7]!} | lean {v}"
    | some "V" | some "W" =>
      nV := nV + 1
      let all := ws.head? == some "W"
      if layers.any (·.isNone) then
        bad := bad + 1
        msgs := msgs.push s!"V {name}: 层表里有没建模的层,Lean 算不了选型"
      else
        let ls := layers.toList.filterMap id
        let legal := if all then DseRd.rdLegalAll else DseRd.rdLegal
        -- 候选域只留登记表 layer:conv 各项(conv.acc32、conv.wt_group)都成立的(DseCert.regOk;这些模型只有一个精度方案,权重全 8 位)
        let recs := (DseRd.recs2 board prec dw tun mi legal).filter (fun x => DseCert.regOk prec ls [] x.1.1 x.1.2.1 x.1.2.2)
        nVrec := nVrec + recs.length
        -- 目标值先算好(pick 里会反复取),再选;和 DseRd.unified2 是同一个 pick
        let vals := recs.map (fun x => (x, DseRd.netCostRd ls x))
        let r := DseRd.pick DseRd.mgNum DseRd.mgDen DseRd.platWidths (fun y : (Dse.Cand × DseRd.Rd) × Nat => y.1.2.bits)
          (fun y => y.2) (fun y => DseRd.luteqRd prec dw y.1.1 y.1.2) vals   -- = unified2(DseRd.unified2_eval)在登记表允许的那部分上
        let lean : List Nat := match r with
          | some ((c, rd), v) => [1, c.1, c.2.1, c.2.2, rd.bits, rd.gw, rd.cw, v,
              match DseRd.luteqRd prec dw c rd with | some q => q | none => 0, recs.length]
          | none => [0, 0, 0, 0, 0, 0, 0, 0, 0, recs.length]
        let lq := ws.getD 9 ""
        let py : List Nat := (a.extract 0 8).toList ++ [if lq == "-1" then 0 else a[8]!, a[9]!]
        let lqOk := match r with
          | some ((c, rd), _) => (DseRd.luteqRd prec dw c rd).isNone == (lq == "-1")
          | none => true
        if lean != py || !lqOk then
          bad := bad + 1
          if msgs.size < 30 then
            msgs := msgs.push s!"{ws.head?.getD ""} {name}: python {ws.drop 1} | lean {lean}"
        match r with
        | some ((c, rd), _) =>
          if !(DseRd.splitOk prec c.1 rd.bits) then
            nSplit := nSplit + 1
            msgs := msgs.push s!"前提 {name}: 选的读通路 {rd.bits} 不满足 array.read_half"
        | none => pure ()
    | some "L" => layers := layers.push (dseLayer ws)
    | some "C" =>
      nC := nC + 1
      let (t, ti) := (a[0]!, a[1]!)
      let lut := Dse.socLut prec dw t ti
      let dsp := Dse.socDsp prec t ti
      let br := Dse.socBram4 prec dw t ti none
      let ft := Dse.fits board prec dw t ti none
      let lq := Dse.luteq4 prec dw t ti none
      if lut != a[2]! || dsp != a[3]! || br != dseOpt (ws.getD 5 "") || ft != (a[5]! == 1) || lq != dseOpt (ws.getD 7 "") then
        bad := bad + 1
        if msgs.size < 30 then
          msgs := msgs.push s!"C {name} {t}x{ti}: python {ws.drop 3} | lean LUT {lut} DSP {dsp} BRAM×4 {dseOptStr br} fit {ft} LUTeq×4 {dseOptStr lq}"
    | some "F" =>
      nF := nF + 1
      let (t, ti, buf) := (a[0]!, a[1]!, a[2]!)
      let br := Dse.socBram4 prec dw t ti (some buf)
      let ft := Dse.fits board prec dw t ti (some buf)
      let lq := Dse.luteq4 prec dw t ti (some buf)
      if br != dseOpt (ws.getD 4 "") || ft != (a[4]! == 1) || lq != dseOpt (ws.getD 6 "") then
        bad := bad + 1
        if msgs.size < 30 then
          msgs := msgs.push s!"F {name} {t}x{ti} 缓存 {buf}: python {ws.drop 4} | lean BRAM×4 {dseOptStr br} fit {ft} LUTeq×4 {dseOptStr lq}"
    | some "T" =>
      nT := nT + 1
      let n := a[0]!
      let py := (a.extract 1 (n + 1)).toList
      let over := a[n + 1]!
      let (lt, lo) := Dse.tiers (fun t => Dse.fits board prec dw t t none)
      if lt != py || lo != (if over == 0 then none else some over) then
        bad := bad + 1
        if msgs.size < 30 then
          msgs := msgs.push s!"T {name}: python {py} / {over} | lean {lt} / {lo}"
    | some "Y" =>
      match layers[a[0]!]! with
      | none => nYskip := nYskip + 1
      | some l =>
        nY := nY + 1
        let (t, ti, buf, ddw) := (a[1]!, a[2]!, a[3]!, a[4]!)
        let v := match l with
          | .cnn c => Dse.layerLat c t ti buf ddw (a[6]! == 1)
          | .tf x => Dse.tLat x t ti ddw
        if v != a[7]! then
          bad := bad + 1
          if msgs.size < 30 then
            msgs := msgs.push s!"Y {name} 层 {a[0]!} {t}x{ti} buf {buf} ddw {ddw} reuse {a[5]!}{a[6]!}: python {a[7]!} | lean {v}"
    | some "U" =>
      nU := nU + 1
      if layers.any (·.isNone) then
        bad := bad + 1
        msgs := msgs.push s!"U {name}: 层表里有没建模的层,Lean 算不了选型"
      else
        let ls := layers.toList.filterMap id
        let r := Dse.unified board prec dw tun (Dse.netCost ls)
        let lean : Nat × Nat × Nat × Nat := match r with
          | some c => (c.1, c.2.1, c.2.2, Dse.netCost ls c)
          | none => (0, 0, 0, 0)
        if lean != (a[0]!, a[1]!, a[2]!, a[3]!) then
          bad := bad + 1
          if msgs.size < 30 then
            msgs := msgs.push s!"U {name}: python {a[0]!}x{a[1]!} 缓存 {a[2]!} {a[3]!} | lean {lean}"
        match r with
        | some c =>
          nBus := nBus + 1
          if Dse.minDramDw prec c.1 > 256 then
            nBusBad := nBusBad + 1
            msgs := msgs.push s!"总线 {name}: 选了 Tout {c.1},min_dram_dw {Dse.minDramDw prec c.1} > 256"
          for l in ls do
            match l with
            | .cnn cl =>
              if cl.kind == .conv || cl.kind == .convres || cl.kind == .fc then
                nPrem := nPrem + 1
                if !(Dse.premOk cl c.2.1) then
                  nPremBad := nPremBad + 1
                  if msgs.size < 30 then
                    msgs := msgs.push s!"前提 {name}: cin {cl.dep.cin} k {cl.dep.kyE}x{cl.dep.kxE} Tin {c.2.1} 不满足 premOk"
            | .tf _ => pure ()
        | none => pure ()
    | _ => pure ()
  for m in msgs do IO.println m
  let total := nC + nF + nT + nY + nU + nR + nZ + nV
  IO.println s!"dse-check: 成本/预算 {nC + nF} 项(缓存不给 {nC}、按缓存档 {nF})、档位 {nT} 项、层延迟 {nY} 项、整网选型 {nU} 项、读通路登记表 {nR} 项、读通路层延迟 {nZ} 项、两段选择 {nV} 项(Lean 枚举的候选 {nVrec} 条),共 {total} 项 —— 与 Python 不一致 {bad} 项"
  IO.println s!"dse-check: 没建模、跳过的层延迟 {nYskip} 项;选出的配置下 {nPrem} 个卷积/fc 层查 premOk,不满足 {nPremBad} 个;{nBus} 个选型查位宽规则,不满足 {nBusBad} 个;两段选择查 array.read_half,不满足 {nSplit} 个"
  return (if bad == 0 && nPremBad == 0 && nBusBad == 0 && nYskip == 0 && nSplit == 0 then 0 else 1)

def main (args : List String) : IO UInt32 := do
  match args with
  | ["conv", path] => checkConv path
  | ["dse-check", path] => dseCheck path
  | ["requant-vectors", path, n] => genRequant path (n.toNat?.getD 100000)
  | ["fp-vectors", dir, n] => genFp dir (n.toNat?.getD 20000)
  | ["fp2-vectors", dir, n] => genFp2 dir (n.toNat?.getD 20000)
  | ["mvm-vectors", dir] => genMvm dir 0
  | ["mvm-vectors", dir, w] => genMvm dir (w.toNat?.getD 0)
  | ["mvm-vectors", dir, w, t] => genMvm dir (w.toNat?.getD 0) (t.toNat?.getD 16)
  | "mvm-case" :: dir :: t :: sd :: specs => do
    -- 反例搜索的钩子(formal/cosim/cex_search.py):每个 spec = mode,k,n,m[,dmode](rsqrt 固定 0x3e000)
    let ops := specs.filterMap fun sp =>
      match (sp.splitOn ",").map (·.toNat?.getD 0) with
      | [mo, k, n, m] => some (⟨mo, k, n, m, 0, 0x3e000⟩ : MvmOp)
      | [mo, k, n, m, d] => some (⟨mo, k, n, m, d, 0x3e000⟩ : MvmOp)
      | _ => none
    if ops.length != specs.length || ops.isEmpty then
      IO.eprintln "用法: i8ref mvm-case <目录> <Tout> <种子> mode,k,n,m[,dmode] …"; return 2
    genMvm dir 0 (t.toNat?.getD 16) ops (sd.toNat?.getD 1)
  | ["softmax-vectors", dir] => genSoftmax dir 0
  | ["softmax-vectors", dir, w] => genSoftmax dir (w.toNat?.getD 0)
  | ["softmax-vectors", dir, w, t] => genSoftmax dir (w.toNat?.getD 0) (t.toNat?.getD 16)
  | ["ln-sweep"] => lnSweep
  | ["ln-vectors", dir] => genLn dir 0
  | ["ln-vectors", dir, w] => genLn dir (w.toNat?.getD 0)
  | ["ln-vectors", dir, w, t] => genLn dir (w.toNat?.getD 0) (t.toNat?.getD 16)
  | ["filter-vectors", dir] => genFilter dir 0
  | ["filter-vectors", dir, w] => genFilter dir (w.toNat?.getD 0)
  | ["filter-vectors", dir, w, t] => genFilter dir (w.toNat?.getD 0) (t.toNat?.getD 16)
  | ["filter-vectors", dir, w, t, pl] => genFilter dir (w.toNat?.getD 0) (t.toNat?.getD 16) (pl == "1")
  | ["elem-vectors", dir] => genElem dir 0
  | ["elem-vectors", dir, w] => genElem dir (w.toNat?.getD 0)
  | ["elem-vectors", dir, w, lut] => genElem dir (w.toNat?.getD 0) lut
  | ["elem-vectors", dir, w, lut, t] => genElem dir (w.toNat?.getD 0) lut (t.toNat?.getD 16)
  | ["chpool-vectors", dir] => genChpool dir 0
  | ["chpool-vectors", dir, w] => genChpool dir (w.toNat?.getD 0)
  | ["chpool-vectors", dir, w, t] => genChpool dir (w.toNat?.getD 0) (t.toNat?.getD 16)
  | ["pool-vectors", dir, w, t, fl] => genPool dir (w.toNat?.getD 0) (t.toNat?.getD 16) (fl == "1")
  | ["dw-vectors", dir, w, l] => genDw dir (w.toNat?.getD 0) (l.toNat?.getD 32)
  | "dw-case" :: dir :: l :: pad :: sd :: specs => do
    -- 反例搜索的钩子:每个 spec = NG,Hin,Win,Sy,Sx,Py,Px,relu(0/1),inOff,outOff;pad = 每行输入后面空的字节数
    let ops := specs.filterMap fun sp =>
      match (sp.splitOn ",").map (·.toNat?.getD 0) with
      | [ng, hi, wi, sy, sx, py, px, r, io, oo] => some (⟨ng, hi, wi, sy, sx, py, px, r == 1, io, oo⟩ : DwOp)
      | _ => none
    if ops.length != specs.length || ops.isEmpty then
      IO.eprintln "用法: i8ref dw-case <目录> <每拍通道数> <行尾空字节> <种子> NG,Hin,Win,Sy,Sx,Py,Px,relu,inOff,outOff …"; return 2
    genDw dir 0 (l.toNat?.getD 32) ops (pad.toNat?.getD 0) (sd.toNat?.getD 0)
  | ["gelu-vectors", dir, n] => genGelu dir (n.toNat?.getD 20000)
  | ["mx-check", dir] => mxCheck dir
  | ["convfp-vectors", dir] => genConvFp dir 0
  | ["convfp-vectors", dir, w] => genConvFp dir (w.toNat?.getD 0)
  | ["convfp-vectors", dir, w, t, ti] => genConvFp dir (w.toNat?.getD 0) (t.toNat?.getD 16) (ti.toNat?.getD 16)
  | _ =>
    IO.eprintln "用法: i8ref conv <dump 文件> | i8ref requant-vectors <输出文件> <随机向量个数> | i8ref fp-vectors <目录> <每个配置的随机向量个数> | i8ref fp2-vectors <目录> <每个配置的随机向量个数> | i8ref mvm-vectors <目录> | i8ref softmax-vectors <目录> | i8ref gelu-vectors <目录> <随机的拍数> | i8ref mx-check <用例目录>"
    return 2
