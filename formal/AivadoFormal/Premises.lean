import AivadoFormal.Dse
import AivadoFormal.DseRd
import AivadoFormal.Resizer
import AivadoFormal.Depthwise
import AivadoFormal.GemmSched
import AivadoFormal.MxKmax
import AivadoFormal.MxF8
import AivadoFormal.MxGroup
import AivadoFormal.MxRd
import AivadoFormal.Rd2Path
import AivadoFormal.Credit
import AivadoFormal.Xbar
import AivadoFormal.DmaNest
import AivadoFormal.CsrBerr
import AivadoFormal.BufReady
import AivadoFormal.DwFetch

/-
  定理前提登记表(premise registry,改进清单第 31 / 34 项;2026-12-09)。

  每个当作「保证」用的算子定理都有前提(累加器位宽够、读口不窄于算子口的一半、缓存装得下、维度不为 0、地址对齐……)。
  这些前提由谁来保证,原来散在 DSE、生成器、起跑检查、co-sim 监视器里,没有一张表。这里把它们写成**配置参数上的谓词**
  (一个很小的表达式语言 `E` / `P`),每一项登记:
    · 谓词本身(`pred`;FSM / 运行时那几项没有静态谓词,是 `none`);
    · 它保护的定理(`theorems`,用 ``name 字面量写,定理改名 / 删掉时这个文件编不过);
    · 违反时出什么事的反例定理(`breaks`,有的话);
    · DSE 侧证明「DSE 的输出满足它」的定理(`dseProof`,有的话);
    · 谁来保证(`guards`:生成时的静态检查 / DSE 约束 / RTL 展开期报错 / 硬件起跑检查(拒绝集合)/ FSM 定理 + co-sim 监视器 /
      运行时总线错误上报 / 固件生成)。
  第 3 节的「连接引理」证明:谓词求值为真 ⇒ 对应定理的那条假设成立(谓词不是随手写的,和定理的假设是同一件事)。

  `lake exe premises` 把整张表印成 JSON(models/premises.json 就是它的输出,不手写);
  `scripts/check_premises.py` 重新生成并逐字比对(check_all 的 premises 一项),
  `models/premise_check.py` 读这个 JSON,在每条生成路径上求值(CLI generate、DSE 输出、GUI 导出含跳过 DSE 的手工画布、自定义算子)。
-/

namespace Aivado
namespace Premise

/-! ## 1. 表达式语言 -/

/-- 配置参数上的自然数式。`cdiv` 是 ⌈a/b⌉(b = 0 时为 0,和 `Dse.ceilDiv` 同一个函数);`mod` 是 a mod b(b = 0 时为 a)。
    `sub`(自然数减法,不够减时为 0)和 `pow2`(2^a)是第二个生成器(hls4ml 的定点位宽,`SecondGen/`)加的,
    Aivado 自己的登记项不用它们(加在最后,原有各项的输出逐字节不变)。 -/
inductive E where
  | lit (n : Nat)
  | var (s : String)
  | add (a b : E)
  | mul (a b : E)
  | cdiv (a b : E)
  | mod (a b : E)
  | sub (a b : E)
  | pow2 (a : E)
  deriving Repr, Inhabited

/-- 谓词。`mem a xs`:a 是 xs 里的一个。 -/
inductive P where
  | tt
  | le (a b : E)
  | lt (a b : E)
  | eq (a b : E)
  | mem (a : E) (xs : List Nat)
  | and (p q : P)
  | or (p q : P)
  | imp (p q : P)
  deriving Repr, Inhabited

/-- 参数环境:名字 → 值(没给的名字由 Python 侧拒绝,见 models/premise_check.py)。 -/
abbrev Env := String → Nat

def E.eval (env : Env) : E → Nat
  | .lit n => n
  | .var s => env s
  | .add a b => a.eval env + b.eval env
  | .mul a b => a.eval env * b.eval env
  | .cdiv a b => Dse.ceilDiv (a.eval env) (b.eval env)
  | .mod a b => a.eval env % b.eval env
  | .sub a b => a.eval env - b.eval env
  | .pow2 a => 2 ^ a.eval env

def P.eval (env : Env) : P → Bool
  | .tt => true
  | .le a b => Nat.ble (a.eval env) (b.eval env)
  | .lt a b => Nat.ble (a.eval env + 1) (b.eval env)
  | .eq a b => Nat.beq (a.eval env) (b.eval env)
  | .mem a xs => xs.any (fun x => Nat.beq (a.eval env) x)
  | .and p q => p.eval env && q.eval env
  | .or p q => p.eval env || q.eval env
  | .imp p q => !p.eval env || q.eval env

/-- 写谓词用的简写。 -/
def v (s : String) : E := .var s
def n (k : Nat) : E := .lit k
def ands : List P → P
  | [] => .tt
  | [p] => p
  | p :: ps => .and p (ands ps)

/-! ## 2. 登记项 -/

/-- 保证人的种类。 -/
inductive Kind where
  | static      -- 生成时的静态检查(models/premise_check.py,每条生成路径都调)
  | dse         -- DSE 的搜索空间 / 选型约束(DSE 只会选满足它的)
  | elab        -- RTL 展开期报错(参数不合法时综合 / 仿真编不过)
  | startCheck  -- 硬件起跑检查:不合法的配置置 STATUS.err、不 busy、一个字不写(拒绝集合 formal/cosim/run_refuse.sh 等)
  | fsm         -- FSM 定理 + co-sim 监视器(结构上成立,不依赖配置;监视器在仿真里逐拍核对)
  | runtime     -- 运行时上报(STATUS.berr)
  | firmware    -- 固件生成 / 驱动按它切分调用(调用参数由它保证)
  deriving Repr, Inhabited, BEq

def Kind.key : Kind → String
  | .static => "static" | .dse => "dse" | .elab => "elab" | .startCheck => "start_check"
  | .fsm => "fsm_monitor" | .runtime => "runtime" | .firmware => "firmware"

structure Guard where
  kind : Kind
  ref : String          -- 文件 / 规则 / 拒绝集合 / 监视器
  deriving Repr, Inhabited

/-- 一项前提。`scope` 说明在什么上求值:
    soc(整颗 SoC)、op:array(每个带阵列口的算子 convint8 / convdw / conv / matrix / elem)、op:conv(conv / convint8 / convdw)、
    hw:mx(MX 算子的构建参数)、layer:conv / layer:dw / layer:mx(有模型时,层表的每一层 + 选的硬件)、
    call:gemm / call:mx / call:nest(一次调用的寄存器值,生成时不知道,由起跑检查 / 固件保证)、
    fsm / runtime(没有静态谓词)。 -/
structure Entry where
  id : String
  scope : String
  zh : String
  en : String
  pred : Option P
  theorems : List Lean.Name
  breaks : List Lean.Name := []
  dseProof : List Lean.Name := []
  guards : List Guard
  gap : String := ""
  deriving Inhabited

/-! ### 谓词(单独写成 def,第 3 节的连接引理引用它们) -/

/-- Tout ≤ Tin ≤ 2·Tout。 -/
def pTinRange : P := .and (.le (v "tout") (v "tin")) (.le (v "tin") (.mul (n 2) (v "tout")))

/-- 读口不窄于算子口的一半:pw·Tout ≤ DRAM_DW(pw = 4 INT8 / 8 FP16,= `Dse.minDramDw`)。2026-12-09 起不是登记表的谓词了
    (位宽转换器拆突发以后它只是「一笔就够、不用拆」的条件,见 `readHalf_burst`);`array.read_half` 现在用 `pReadSplit`。 -/
def pReadHalf : P := .le (.mul (v "pw") (v "tout")) (v "dram_dw")

/-- 降宽比整除 256:DRAM_DW > 0,且算子口 2·pw·Tout 整除 256·DRAM_DW(即 R = 算子口 / DRAM_DW 整除 256)。
    `axi_width_resizer` 的降宽分支把折算后超过 256 拍的突发拆成每段 ≤ 256 拍(Resizer.lean 的 `rzd_split_*`),
    段界要落在宽拍边界上(`rzd_split_dvd` 的 256 % R = 0)。 -/
def pReadSplit : P :=
  .and (.lt (n 0) (v "dram_dw"))
       (.eq (.mod (.mul (n 256) (v "dram_dw")) (.mul (n 2) (.mul (v "pw") (v "tout")))) (n 0))

/-- 卷积 / fc 层(部署的形状):维度不为 0、累加和放得进 32 位(CHin·Ky·Kx ≤ 131071)。 -/
def pConvAcc : P :=
  ands [.lt (n 0) (v "tin"), .lt (n 0) (v "cin"), .lt (n 0) (v "ky"), .lt (n 0) (v "kx"),
        .le (.mul (.mul (v "cin") (v "ky")) (v "kx")) (n 131071)]

/-- 权重位宽是 RTL 能编的两种之一(wt_bits ∈ {4, 8}),且一组 Tout 个输出通道的权重(输入通道按 Tin 补齐,按位宽打包)
    严格小于权重缓存:Ky·Kx·cinPad·Tout·wt_bits < 8·wt_buf(位)。
    权重 SRAM 的容量是 2^WT_BUF_LOG2BITS **位**,一行 TIN·WT_DW 位(conv_top.v / conv_buf.v 的
    SINGLE_WT_BRAM_DEPTH = 2^WT_BUF_LOG2BITS / (WT_DW·TIN) / WT_BRAM_NUM;INT4 档 WT_DW = 4),固件按打包后的字节切批
    (gen_firmware.split_of:per_group = k·k·Tout·cinPad·wt_dw / 8)。2026-12-10 之前按 INT8 的字节查(INT4 偏保守一倍)。 -/
def pConvWtGroup : P :=
  .and (.mem (v "wt_bits") [4, 8])
    (.lt (.mul (.mul (.mul (.mul (v "ky") (v "kx")) (.mul (.cdiv (v "cin") (v "tin")) (v "tin"))) (v "tout")) (v "wt_bits"))
         (.mul (n 8) (v "wt_buf")))

/-- depthwise:核是方的(引擎只有一个核尺寸 K)且 ≤ 16 项。 -/
def pDwKernel : P := .and (.eq (v "ky") (v "kx")) (.le (.mul (v "ky") (v "kx")) (n 16))

/-- depthwise 一次调用:合并读的行步长 = Win·每拍字节数。 -/
def pDwStride : P := .eq (v "line_stride") (.mul (v "win") (v "lane_bytes"))

/-- MX 激活缓存容量 KMAX 是 2048 … 32768 里的 2 的幂。 -/
def pMxKmax : P := .mem (v "kmax") [2048, 4096, 8192, 16384, 32768]

/-- 编进 MXFP8 E5M2 时 KMAX ≤ 8192。 -/
def pMxE5m2 : P := .imp (.eq (v "has_e5m2") (n 1)) (.le (v "kmax") (n 8192))

/-- MX 阵列行数 ≥ 1。 -/
def pMxRows : P := .lt (n 0) (v "mx_rows")

/-- MX 一层:K 是 64 的正整数倍且 ≤ KMAX;N 是 16 的正整数倍且 ≤ 1,048,560。 -/
def pMxShape : P :=
  ands [.lt (n 0) (v "k"), .eq (.mod (v "k") (n 64)) (n 0), .le (v "k") (v "kmax"),
        .lt (n 0) (v "n"), .eq (.mod (v "n") (n 16)) (n 0), .le (v "n") (n 1048560)]

/-- GEMM 一次调用:一批的 B 装得进权重缓存 ⌈n/T⌉·(⌈k/T⌉·T) ≤ 缓存行数。 -/
def pGemmWt : P :=
  .le (.mul (.cdiv (v "n") (v "t")) (.mul (.cdiv (v "k") (v "t")) (v "t"))) (v "wt_rows")

/-- GEMM 一次调用:一批的 A 装得进激活缓存 ⌈k/T⌉·apw·m ≤ 缓存行数。 -/
def pGemmAct : P :=
  .le (.mul (.mul (.cdiv (v "k") (v "t")) (v "apw")) (v "m")) (v "act_rows")

/-- 公共 DMA 地址循环:每一层的次数都不为 0。 -/
def pNestPos : P := .lt (n 0) (v "cnt_min")

/-- MX 的地址 / 步长按 32 字节对齐;512 位读口时权重基址按 64 字节对齐。 -/
def pMxAlign : P :=
  .and (.eq (.mod (v "addr_or") (n 32)) (n 0))
       (.imp (.eq (v "rd512") (n 1)) (.eq (.mod (v "wt_base") (n 64)) (n 0)))

/-! ### 表 -/

def g (k : Kind) (r : String) : Guard := ⟨k, r⟩

def registry : List Entry := [
  { id := "conv.tin_range", scope := "op:conv",
    zh := "卷积阵列的输入并行度在 Tout 和 2·Tout 之间(Tout ≤ Tin ≤ 2·Tout)",
    en := "the conv array's input parallelism lies between Tout and 2·Tout (Tout ≤ Tin ≤ 2·Tout)",
    pred := some pTinRange,
    theorems := [``Aivado.Dse.bus_ok, ``Aivado.Dse.socLut_big],
    dseProof := [``Aivado.Dse.tinsOf_legal],
    guards := [g .static "models/premise_check.py", g .dse "models/dse.py tin_range (Dse.tinsOf)",
               g .static "gui/acc_win_export.py _export_params (Tin 档位检查)"],
    gap := "用到它的是 DSE 的定理(位宽、成本);RTL 侧(conv_post_pack 的 Tin / Tout 比值只做 1 和 2)还没有 Lean 定理" },
  { id := "array.read_half", scope := "op:array",
    zh := "DRAM 读口和算子口的降宽比 R = 算子口 / DRAM_DW 整除 256(2·pw·Tout 整除 256·DRAM_DW;INT8 pw = 4,FP16 pw = 8):" ++
          "一笔 128 拍的突发降宽后拆成每段 ≤ 256 拍的几笔,段界落在宽拍边界上,加起来一拍不差(2026-12-09 起位宽转换器拆突发;" ++
          "以前要求读口不窄于算子口的一半,pw·Tout ≤ DRAM_DW)",
    en := "the down-sizing ratio R = operator port / DRAM_DW divides 256 (2·pw·Tout divides 256·DRAM_DW; INT8 pw = 4, FP16 pw = 8): " ++
          "a 128-beat burst is split after down-sizing into pieces of at most 256 beats, on wide-beat boundaries, summing to the " ++
          "exact length (the width converter splits bursts since 2026-12-09; before, the read port had to be at least half the " ++
          "operator port, pw·Tout ≤ DRAM_DW)",
    pred := some pReadSplit,
    theorems := [``Aivado.rzd_split_sum, ``Aivado.rzd_split_fits, ``Aivado.rzd_split_dvd],
    dseProof := [``Aivado.DseRd.unified2_premise, ``Aivado.DseRd.tableSelect_spec],
    guards := [g .static "models/premise_check.py", g .dse "models/dse.py rd_narrow_legal(burst_split)",
               g .dse "models/dse.py _rd_pick(读通路宽度:DseRd.rdLegal 含 splitOk = 这条谓词,splitOk_pReadSplit)",
               g .static "scripts/check_axi_param_consistency.py (入库的 build tcl)"],
    gap := "只覆盖降宽(DRAM_DW ≤ 算子口);升宽(DRAM_DW > 算子口)走 axi_width_resizer 的另一条路,不在 rzd_split_* 里。" ++
           "R ≤ 2 时一笔就够、不拆(readHalf_burst / Dse.burst_exact);R > 2 时拆,延迟按 DSE 的窄平台模型算" },
  { id := "conv.acc32", scope := "layer:conv",
    zh := "卷积 / fc 层(部署的形状)维度不为 0,累加和放得进 32 位累加器(CHin·Ky·Kx ≤ 131071)",
    en := "conv / fc layers (deployed shape) have non-zero dimensions and the sum fits the 32-bit accumulator (CHin·Ky·Kx ≤ 131071)",
    pred := some pConvAcc,
    theorems := [``Aivado.Dse.dse_layer_correct_pc, ``Aivado.Dse.premOk_spec],
    guards := [g .static "models/premise_check.py", g .static "models/check_config.py (S 规则:维度为正)",
               g .startCheck "scripts/csr/specs/convi8.json start_guard"] },
  { id := "conv.wt_group", scope := "layer:conv",
    zh := "权重位宽是 4 或 8(INT4 / INT8 权重档),一组 Tout 个输出通道的权重(输入通道按 Tin 补齐、按位宽打包)严格小于权重缓存",
    en := "the weight width is 4 or 8 (INT4 / INT8 weight tier) and the weights of one group of Tout output channels " ++
          "(input channels padded to Tin, packed at the weight width) are strictly smaller than the weight buffer",
    pred := some pConvWtGroup,
    theorems := [``Aivado.Dse.convBatch_fits, ``Aivado.Dse.choutSplit_fits],
    breaks := [``Aivado.Dse.dse_batch_group_overflow, ``Aivado.Dse.choutSplit_tin_gap],
    guards := [g .static "models/premise_check.py",
               g .dse "models/dse.py unified_best 候选域(premise_check.dse_candidate_violations;Lean DseCert.regOk / domain)",
               g .dse "models/dse_to_build.py buffer_defines(钉的缓存装不下最大一组时拒绝)",
               g .elab "src/operator/ops/conv/conv_top.v (WT_FMT_SET 只能是 INT4 或 INT8,g_bad_wt_fmt_set)"],
    gap := "models/gen_firmware.py 的 split_of 在一组就装不下时仍按 1 组切(max(1, …)),不拒绝,所以固件生成不算保证人" },
  { id := "dw.kernel", scope := "layer:dw",
    zh := "depthwise 核是方的(Ky = Kx:引擎只有一个核尺寸 K,scripts/csr/specs/dw.json)且不超过 16 项(Ky·Kx ≤ 16):加权和放得进 32 位",
    en := "the depthwise kernel is square (Ky = Kx: the engine has a single kernel size K, scripts/csr/specs/dw.json) and has at most 16 taps (Ky·Kx ≤ 16): the weighted sum fits 32 bits",
    pred := some pDwKernel,
    theorems := [``Aivado.dw_acc_fits32],
    guards := [g .static "models/premise_check.py"] },
  { id := "dw.line_stride", scope := "call:dw",
    zh := "depthwise 一次调用:合并读的行步长 = Win·每拍字节数(一笔连读 n 行时第二行的地址才对)",
    en := "one depthwise call: the merged-read line stride equals Win·bytes per beat (otherwise the second row of a merged read is fetched from the wrong address)",
    pred := some pDwStride,
    theorems := [``DwFetch.merged_read_rows],
    breaks := [``DwFetch.merged_read_wrong],
    guards := [g .firmware "固件和寄存器表都写 Win·DW_LANES(sdk/baremetal 的 dw 驱动)"],
    gap := "起跑检查(dw_engine cfg_bad)只查行步长按拍对齐,不查它等于 Win·B;只有固件一个保证人" },
  { id := "mx.kmax", scope := "hw:mx",
    zh := "MX 激活缓存容量 KMAX 是 2048 … 32768 里的 2 的幂",
    en := "the MX activation buffer capacity KMAX is a power of two in 2048 … 32768",
    pred := some pMxKmax,
    theorems := [``Aivado.mxKmax_M_range, ``Aivado.mxKmax_widths, ``Aivado.mxKmax_acc_fits_48],
    guards := [g .static "models/premise_check.py", g .dse "models/dse_to_build.py pick_mx_kmax",
               g .elab "src/operator/ops/mx/mx_shell.v (kmax_not_supported_by_mx)"] },
  { id := "mx.e5m2_kmax", scope := "hw:mx",
    zh := "编进 MXFP8 E5M2 时 KMAX ≤ 8192(64 位累加器只够 256 块)",
    en := "with MXFP8 E5M2 compiled in, KMAX ≤ 8192 (the 64-bit accumulator holds 256 blocks only)",
    pred := some pMxE5m2,
    theorems := [``Aivado.mxM5_acc_fits_64],
    breaks := [``Aivado.mxM5_acc_1024_overflows],
    guards := [g .static "models/premise_check.py", g .elab "src/operator/ops/mx/mx_shell.v (kmax_not_supported_by_mx)"] },
  { id := "mx.rows", scope := "hw:mx",
    zh := "MX 阵列至少一行(MX_ROWS ≥ 1)",
    en := "the MX array has at least one row (MX_ROWS ≥ 1)",
    pred := some pMxRows,
    theorems := [``Aivado.MxGroup.seg_run_rank, ``Aivado.MxGroup.w_run_rank],
    guards := [g .static "models/premise_check.py", g .dse "models/dse_to_build.py pick_mx_rows"] },
  { id := "mx.shape", scope := "layer:mx",
    zh := "MX 一层:K 是 64 的正整数倍且 ≤ KMAX,N 是 16 的正整数倍且 ≤ 1,048,560",
    en := "an MX layer: K is a positive multiple of 64 and ≤ KMAX, N is a positive multiple of 16 and ≤ 1,048,560",
    pred := some pMxShape,
    theorems := [``Aivado.mxKmax_widths, ``Aivado.mxKmax_nb, ``Aivado.mxF8_row_beats],
    guards := [g .static "models/premise_check.py", g .dse "models/dse_to_build.py pick_mx_kmax",
               g .startCheck "src/operator/ops/mx/mx_fsm.v cfg_bad"] },
  { id := "gemm.wt_capacity", scope := "call:gemm",
    zh := "GEMM 一次调用的 B 装得进权重缓存:⌈n/T⌉·(⌈k/T⌉·T) ≤ 缓存行数(交付配置 512 行)",
    en := "the B operand of one GEMM call fits the weight buffer: ⌈n/T⌉·(⌈k/T⌉·T) ≤ buffer rows (512 in the delivered configuration)",
    pred := some pGemmWt,
    theorems := [``Aivado.GemmSched.wt_addr_lt_depth],
    breaks := [``Aivado.over_capacity_overwrites],
    guards := [g .firmware "固件按权重缓存切批(gen_firmware / 驱动)", g .startCheck "scripts/csr/specs/gemm.json start_guard",
               g .startCheck "formal/cosim/run_mvm.sh MVMSET=46(期望拒绝)"] },
  { id := "gemm.act_capacity", scope := "call:gemm",
    zh := "GEMM 一次调用的 A 装得进激活缓存:⌈k/T⌉·apw·m ≤ 缓存行数(交付配置 4096 行)",
    en := "the A operand of one GEMM call fits the activation buffer: ⌈k/T⌉·apw·m ≤ buffer rows (4096 in the delivered configuration)",
    pred := some pGemmAct,
    theorems := [``Aivado.GemmSched.dat_addr_lt],
    breaks := [``Aivado.over_capacity_overwrites],
    guards := [g .firmware "固件按激活缓存切 m", g .startCheck "scripts/csr/specs/gemm.json start_guard",
               g .startCheck "formal/cosim/run_refuse.sh gemm_datbuf"] },
  { id := "nest.nonzero", scope := "call:nest",
    zh := "公共 DMA 地址循环(common_dma_nest)每一层的次数都不为 0",
    en := "every level of the common DMA address loop (common_dma_nest) has a non-zero count",
    pred := some pNestPos,
    theorems := [``DmaNest.nest_run_rank, ``DmaNest.nest_run_last],
    breaks := [``DmaNest.rtl_radix_zero],
    guards := [g .static "models/check_config.py (S 规则:维度为正)",
               g .startCheck "formal/cosim/run_refuse.sh gemm_m0 softmax_h0 ln_m0 chpool_n0 elem_t0 elem_rows0",
               g .startCheck "formal/cosim/run_mvm.sh MVMSET=42(Weight_Head = 0,期望拒绝)",
               g .startCheck "scripts/csr/specs/*.json start_guard"] },
  { id := "mx.align", scope := "call:mx",
    zh := "MX 的基址 / 步长按 32 字节对齐(一笔突发不跨 4 KB 页);512 位读口时权重基址按 64 字节对齐",
    en := "MX base addresses / strides are 32-byte aligned (no burst crosses a 4 KB page); with the 512-bit read port the weight base is 64-byte aligned",
    pred := some pMxAlign,
    theorems := [``MxRd.bursts_no_cross, ``Rd2Path.mx_no_cross],
    breaks := [``MxRd.cross_unaligned, ``Rd2Path.unaligned_cross],
    guards := [g .startCheck "src/operator/ops/mx/mx_fsm.v cfg_bad_al", g .fsm "formal/cosim/lean_mxrd_monitor.v",
               g .firmware "固件的地址分配(32 / 64 字节对齐)"] },
  { id := "mcif.credit", scope := "fsm",
    zh := "MCIF 读口的 credit 数不超过回读 FIFO 深度(不丢拍)",
    en := "MCIF read-port credits never exceed the read-back FIFO depth (no beat is lost)",
    pred := none,
    theorems := [``Aivado.fifo_never_overflows, ``Aivado.credit_returns],
    guards := [g .fsm "formal/cosim/lean_mcif_monitor.v", g .elab "src/operator/common/TOP_defines.vh MCIF_RD_CREDIT_NUM"] },
  { id := "xbar.no_lost", scope := "fsm",
    zh := "数据 crossbar 的写地址不丢(修过的仲裁)",
    en := "the data crossbar never loses a write address (the fixed arbiter)",
    pred := none,
    theorems := [``Aivado.xw_fixed_no_lost, ``Aivado.xr_r_route],
    breaks := [``Aivado.xw_lost_reachable],
    guards := [g .fsm "formal/cosim/lean_xbar_monitor.v"] },
  { id := "bus.berr", scope := "runtime",
    zh := "总线错误(SLVERR / DECERR)在 busy 期间锁进 STATUS.berr、报给发起它的算子",
    en := "a bus error (SLVERR / DECERR) during busy is latched into STATUS.berr of the operator that issued it",
    pred := none,
    theorems := [``CsrBerr.run_exact, ``CsrBerr.owner_gets_error],
    breaks := [``CsrBerr.old_never_reports],
    guards := [g .runtime "STATUS.berr(驱动在调用结束时查)"] }
]

/-! ## 3. 连接引理:谓词为真 ⇒ 定理的那条假设 -/

set_option linter.unusedSimpArgs false

theorem tinRange_sound (env : Env) (h : pTinRange.eval env = true) :
    env "tout" ≤ env "tin" ∧ env "tin" ≤ 2 * env "tout" := by
  simp [pTinRange, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq] at h
  omega

/-- 读口谓词 ⇒ `Dse.burst_exact` 的 hmin(按精度)。 -/
theorem readHalf_sound (env : Env) (p : Dse.Prec) (h : pReadHalf.eval env = true)
    (hp : env "pw" = (match p with | .int8 => 4 | .fp16 => 8)) :
    Dse.minDramDw p (env "tout") ≤ env "dram_dw" := by
  simp [pReadHalf, P.eval, E.eval, v, Nat.ble_eq, Nat.beq_eq] at h
  cases p <;> simp only [Dse.minDramDw] <;> simp only at hp <;> rw [hp] at h <;> exact h

/-- 组合:读口谓词 + 降宽比 R ⇒ 一笔突发降宽后长度准确、不超过 256 拍。 -/
theorem readHalf_burst (env : Env) (p : Dse.Prec) (h : pReadHalf.eval env = true)
    (hp : env "pw" = (match p with | .int8 => 4 | .fp16 => 8)) (ht : 0 < env "tout") (R : Nat) (hR : 0 < R)
    (hdiv : env "dram_dw" * R = Dse.opDw p (env "tout")) :
    (127 + 1) * R ≤ 256 ∧ rzdLenQ R 127 + 1 = (127 + 1) * R :=
  Dse.burst_exact p (env "tout") (env "dram_dw") R ht hR hdiv (readHalf_sound env p h hp)

/-- 拆突发的读口谓词 ⇒ 降宽比 R(DRAM_DW·R = 算子口)整除 256。 -/
theorem readSplit_ratio (env : Env) (p : Dse.Prec) (h : pReadSplit.eval env = true)
    (hp : env "pw" = (match p with | .int8 => 4 | .fp16 => 8)) (R : Nat)
    (hdiv : env "dram_dw" * R = Dse.opDw p (env "tout")) : 256 % R = 0 := by
  simp [pReadSplit, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq] at h
  obtain ⟨hd, hm⟩ := h
  have hop : Dse.opDw p (env "tout") = 2 * (env "pw" * env "tout") := by
    cases p <;> simp only [Dse.opDw, Dse.minDramDw] <;> simp only at hp <;> rw [hp]
  rw [hop] at hdiv
  rw [← hdiv] at hm
  obtain ⟨k, hk⟩ := Nat.dvd_of_mod_eq_zero hm
  have e : env "dram_dw" * 256 = env "dram_dw" * (R * k) := by
    rw [Nat.mul_comm (env "dram_dw") 256, hk, Nat.mul_assoc]
  have h256 : 256 = R * k := Nat.eq_of_mul_eq_mul_left (by omega) e
  rw [h256]
  exact Nat.mul_mod_right R k

/-- ★`array.read_half` 的定理(2026-12-09 起):谓词成立时,一笔 128 拍的突发(n = 128·R 个窄拍)拆成的各段
    加起来正好是 n、每段申报的长度装得进 8 位(不截断)、段界落在宽拍边界上。对照 `rzd_len_short`(不拆时截断 → 挂死)。 -/
theorem readSplit_burst (env : Env) (p : Dse.Prec) (h : pReadSplit.eval env = true)
    (hp : env "pw" = (match p with | .int8 => 4 | .fp16 => 8)) (R : Nat)
    (hdiv : env "dram_dw" * R = Dse.opDw p (env "tout")) :
    natSum (rzdSplit ((127 + 1) * R)) = (127 + 1) * R ∧
    ∀ c, c ∈ rzdSplit ((127 + 1) * R) → (c - 1) % 256 + 1 = c ∧ c % R = 0 := by
  have hR := readSplit_ratio env p h hp R hdiv
  have hn : (127 + 1) * R % R = 0 := Nat.mul_mod_left (127 + 1) R
  exact ⟨rzd_split_sum _, fun c hc => ⟨rzd_split_fits _ c hc, rzd_split_dvd R _ hR hn c hc⟩⟩

/-- DSE 第二段(`DseRd.lean`)用的 `splitOk p t bits` 就是这条谓词:pw 按精度、tout = Tout、dram_dw = min(平台, 256)
    (SoC 侧的 DRAM 位宽)。`DseRd.unified2_premise` / `DseRd.tableSelect_spec` 说 DSE 选出来的读通路 splitOk 成立,
    合起来就是「DSE 的输出满足 `array.read_half`」。 -/
theorem splitOk_pReadSplit (env : Env) (p : Dse.Prec) (t bits : Nat)
    (hp : env "pw" = (match p with | .int8 => 4 | .fp16 => 8)) (ht : env "tout" = t)
    (hd : env "dram_dw" = DseRd.socDw bits) (h : DseRd.splitOk p t bits = true) :
    pReadSplit.eval env = true := by
  simp only [DseRd.splitOk, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq] at h
  have hm : Dse.minDramDw p t = env "pw" * env "tout" := by
    cases p <;> simp only [Dse.minDramDw] <;> simp only at hp <;> rw [hp, ht]
  rw [hm, ← hd] at h
  simp [pReadSplit, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq]
  omega

/-- 例:GPT-2 钉 {Tout 16, 读通路 64}(FP16 口 256 位,R = 4):旧谓词不成立(8·16 = 128 > 64),新谓词成立。 -/
theorem readSplit_gpt2_t16_64 :
    pReadSplit.eval (fun s => if s = "pw" then 8 else if s = "tout" then 16 else if s = "dram_dw" then 64 else 0) = true ∧
    pReadHalf.eval (fun s => if s = "pw" then 8 else if s = "tout" then 16 else if s = "dram_dw" then 64 else 0) = false := by
  decide

theorem convAcc_sound (env : Env) (h : pConvAcc.eval env = true) :
    0 < env "tin" ∧ 0 < env "cin" ∧ 0 < env "ky" ∧ 0 < env "kx" ∧ env "cin" * env "ky" * env "kx" ≤ 131071 := by
  simp [pConvAcc, ands, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq] at h
  exact h

/-- 权重组谓词 ⇒ `Dse.convBatch_fits` 的 hfit(perCog < buf):perCog = Ky·Kx·cinPad·Tout·wt_bits / 8 是打包后一组的字节数
    (cinPad 按 Tin 补齐;= gen_firmware.split_of 的 per_group)。 -/
theorem convWtGroup_sound (env : Env) (h : pConvWtGroup.eval env = true) :
    env "ky" * env "kx" * (Dse.ceilDiv (env "cin") (env "tin") * env "tin") * env "tout" * env "wt_bits" / 8 < env "wt_buf" := by
  simp [pConvWtGroup, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq] at h
  rw [Nat.div_lt_iff_lt_mul (by decide)]
  omega

/-- depthwise 核谓词 ⇒ `dw_acc_fits32` 的 hK(K = Ky)。2026-12-10 起方核是谓词的一部分(原来是连接引理的「结构」假设)。 -/
theorem dwKernel_sound (env : Env) (h : pDwKernel.eval env = true) :
    env "ky" * env "ky" ≤ 16 := by
  simp [pDwKernel, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq] at h
  obtain ⟨hsq, h⟩ := h
  rw [hsq] at h ⊢; exact h

/-- KMAX 谓词 ⇒ KMAX = 2^kl、11 ≤ kl ≤ 15(`mxKmax_M_range` 的假设)。 -/
theorem mxKmax_sound (env : Env) (h : pMxKmax.eval env = true) :
    ∃ kl, 11 ≤ kl ∧ kl ≤ 15 ∧ env "kmax" = 2 ^ kl := by
  simp [pMxKmax, P.eval, E.eval, v, Nat.ble_eq, Nat.beq_eq] at h
  rcases h with h | h | h | h | h
  · exact ⟨11, by omega, by omega, by rw [h]⟩
  · exact ⟨12, by omega, by omega, by rw [h]⟩
  · exact ⟨13, by omega, by omega, by rw [h]⟩
  · exact ⟨14, by omega, by omega, by rw [h]⟩
  · exact ⟨15, by omega, by omega, by rw [h]⟩

/-- MX 层形状 ⇒ `mxF8_row_beats` 的假设(64 ≤ K、K mod 64 = 0)和 K ≤ KMAX。 -/
theorem mxShape_sound (env : Env) (h : pMxShape.eval env = true) :
    64 ≤ env "k" ∧ env "k" % 64 = 0 ∧ env "k" ≤ env "kmax" := by
  simp [pMxShape, ands, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq] at h
  omega

/-- E5M2 谓词 + MX 层形状 ⇒ 块数 K/32 ≤ 256(`mxM5_acc_fits_64` 的 hn)。 -/
theorem mxE5m2_blocks (env : Env) (he : pMxE5m2.eval env = true) (hs : pMxShape.eval env = true)
    (h1 : env "has_e5m2" = 1) : env "k" / 32 ≤ 256 := by
  simp [pMxE5m2, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq] at he
  obtain ⟨_, _, hk⟩ := mxShape_sound env hs
  rcases he with he | he
  · rw [h1] at he; exact absurd he (by decide)
  · omega

theorem mxRows_sound (env : Env) (h : pMxRows.eval env = true) : 0 < env "mx_rows" := by
  simp [pMxRows, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq] at h
  omega

/-- GEMM 权重缓存谓词 ⇒ `GemmSched.wt_addr_lt_depth` 的 hD(c.N = ⌈n/T⌉、c.K = ⌈k/T⌉、c.T = T、D = 缓存行数)。 -/
theorem gemmWt_sound (env : Env) (h : pGemmWt.eval env = true) (c : GemmSched.Cfg)
    (hN : c.N = Dse.ceilDiv (env "n") (env "t")) (hK : c.K = Dse.ceilDiv (env "k") (env "t")) (hT : c.T = env "t") :
    c.N * (c.K * c.T) ≤ env "wt_rows" := by
  simp [pGemmWt, P.eval, E.eval, v, Nat.ble_eq, Nat.beq_eq] at h
  rw [hN, hK, hT]; exact h

theorem nestPos_sound (env : Env) (h : pNestPos.eval env = true) : 0 < env "cnt_min" := by
  simp [pNestPos, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq] at h
  omega

/-- 对齐谓词 ⇒ `MxRd.bursts_no_cross` 的 ha(各基址 / 步长的按位或 mod 32 = 0 由 Python 侧交上来)。 -/
theorem mxAlign_sound (env : Env) (h : pMxAlign.eval env = true) :
    env "addr_or" % 32 = 0 ∧ (env "rd512" = 1 → env "wt_base" % 64 = 0) := by
  simp [pMxAlign, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq] at h
  obtain ⟨h1, h2⟩ := h
  refine ⟨h1, fun hr => ?_⟩
  rcases h2 with h2 | h2
  · rw [hr] at h2; exact absurd h2 (by decide)
  · exact h2

/-! ## 4. 输出(JSON;不依赖 Lean.Json,输出逐字节稳定) -/

def hexDigit (k : Nat) : Char := "0123456789abcdef".toList.getD k '0'

def jstr (s : String) : String :=
  let body := s.foldl (fun acc c =>
    if c = '"' then acc ++ "\\\""
    else if c = '\\' then acc ++ "\\\\"
    else if c = '\n' then acc ++ "\\n"
    else if c.toNat < 32 then acc ++ "\\u00" ++ (hexDigit (c.toNat / 16)).toString ++ (hexDigit (c.toNat % 16)).toString
    else acc.push c) ""
  "\"" ++ body ++ "\""

def jlist (xs : List String) : String := "[" ++ ", ".intercalate xs ++ "]"

def jobj (kvs : List (String × String)) : String :=
  "{" ++ ", ".intercalate (kvs.map fun (k, x) => jstr k ++ ": " ++ x) ++ "}"

def E.json : E → String
  | .lit k => jobj [("lit", toString k)]
  | .var s => jobj [("var", jstr s)]
  | .add a b => jobj [("op", jstr "add"), ("args", jlist [a.json, b.json])]
  | .mul a b => jobj [("op", jstr "mul"), ("args", jlist [a.json, b.json])]
  | .cdiv a b => jobj [("op", jstr "cdiv"), ("args", jlist [a.json, b.json])]
  | .mod a b => jobj [("op", jstr "mod"), ("args", jlist [a.json, b.json])]
  | .sub a b => jobj [("op", jstr "sub"), ("args", jlist [a.json, b.json])]
  | .pow2 a => jobj [("op", jstr "pow2"), ("args", jlist [a.json])]

def P.json : P → String
  | .tt => jobj [("op", jstr "true")]
  | .le a b => jobj [("op", jstr "le"), ("args", jlist [a.json, b.json])]
  | .lt a b => jobj [("op", jstr "lt"), ("args", jlist [a.json, b.json])]
  | .eq a b => jobj [("op", jstr "eq"), ("args", jlist [a.json, b.json])]
  | .mem a xs => jobj [("op", jstr "mem"), ("args", jlist [a.json]), ("set", jlist (xs.map toString))]
  | .and p q => jobj [("op", jstr "and"), ("args", jlist [p.json, q.json])]
  | .or p q => jobj [("op", jstr "or"), ("args", jlist [p.json, q.json])]
  | .imp p q => jobj [("op", jstr "imp"), ("args", jlist [p.json, q.json])]

/-- 给人看的写法(文档和报错里用)。 -/
def E.show : E → String
  | .lit k => toString k
  | .var s => s
  | .add a b => "(" ++ a.show ++ " + " ++ b.show ++ ")"
  | .mul a b => a.show ++ "·" ++ b.show
  | .cdiv a b => "⌈" ++ a.show ++ "/" ++ b.show ++ "⌉"
  | .mod a b => "(" ++ a.show ++ " mod " ++ b.show ++ ")"
  | .sub a b => "(" ++ a.show ++ " - " ++ b.show ++ ")"
  | .pow2 a => "2^" ++ (match a with | .lit _ | .var _ => a.show | _ => "(" ++ a.show ++ ")")

def P.show : P → String
  | .tt => "true"
  | .le a b => a.show ++ " ≤ " ++ b.show
  | .lt a b => a.show ++ " < " ++ b.show
  | .eq a b => a.show ++ " = " ++ b.show
  | .mem a xs => a.show ++ " ∈ {" ++ ", ".intercalate (xs.map toString) ++ "}"
  | .and p q => p.show ++ " ∧ " ++ q.show
  | .or p q => "(" ++ p.show ++ " ∨ " ++ q.show ++ ")"
  | .imp p q => "(" ++ p.show ++ " → " ++ q.show ++ ")"

def names (xs : List Lean.Name) : String := jlist (xs.map fun x => jstr x.toString)

/-- 一项印成一行 JSON 对象。 -/
def Entry.json (e : Entry) : String :=
  "    " ++ jobj [
    ("id", jstr e.id), ("scope", jstr e.scope), ("zh", jstr e.zh), ("en", jstr e.en),
    ("pred", match e.pred with | some p => p.json | none => "null"),
    ("pred_text", match e.pred with | some p => jstr p.show | none => "null"),
    ("theorems", names e.theorems), ("breaks", names e.breaks), ("dse_proof", names e.dseProof),
    ("guards", jlist (e.guards.map fun gd => jobj [("kind", jstr gd.kind.key), ("ref", jstr gd.ref)])),
    ("gap", jstr e.gap)]

/-- 变量表:名字、作用域、中文、英文。 -/
def vars : List (String × String × String × String) := [
  ("tout", "op:array op:conv layer:conv", "算子阵列的 Tout(这个算子的有效档位)", "the operator's array Tout (its effective tier)"),
  ("tin", "op:conv layer:conv", "卷积阵列的输入并行度 Tin(base_Tin)", "the conv array's input parallelism Tin (base_Tin)"),
  ("pw", "op:array", "每个 Tout 通道算子口要的位数的一半:INT8 4、FP16 8(Dse.minDramDw)", "half the operator port bits per Tout lane: INT8 4, FP16 8 (Dse.minDramDw)"),
  ("dram_dw", "op:array", "片外 DRAM 数据宽(DRAM 节点 / --dram-dw)", "off-chip DRAM data width (DRAM node / --dram-dw)"),
  ("cin", "layer:conv", "输入通道(部署的形状:im2col 的层 = cin·ky·kx)", "input channels (deployed shape: an im2col layer has cin·ky·kx)"),
  ("ky", "layer:conv layer:dw", "核高(fc 为 1)", "kernel height (1 for fc)"),
  ("kx", "layer:conv layer:dw", "核宽(fc 为 1)", "kernel width (1 for fc)"),
  ("wt_buf", "layer:conv", "卷积权重缓存(字节):WT_BUF_LOG2_OVR 或 RTL 缺省", "conv weight buffer (bytes): WT_BUF_LOG2_OVR or the RTL default"),
  ("wt_bits", "layer:conv", "卷积权重位宽:INT8 8、INT4 4(CONV_WT_FMT_SET = 16'h0001;DSE 里按精度方案)", "conv weight width: INT8 8, INT4 4 (CONV_WT_FMT_SET = 16'h0001; in the DSE from the precision scheme)"),
  ("win", "call:dw", "depthwise 输入宽", "depthwise input width"),
  ("line_stride", "call:dw", "depthwise 合并读的行步长(字节)", "depthwise merged-read line stride (bytes)"),
  ("lane_bytes", "call:dw", "depthwise 每拍字节数", "depthwise bytes per beat"),
  ("kmax", "hw:mx layer:mx", "MX 激活缓存容量(MX_KMAX,缺省 8192)", "MX activation buffer capacity (MX_KMAX, default 8192)"),
  ("has_e5m2", "hw:mx", "MX 格式集合里有 MXFP8 E5M2(1 / 0)", "the MX format set contains MXFP8 E5M2 (1 / 0)"),
  ("mx_rows", "hw:mx", "MX 阵列行数(MX_ROWS,缺省 1)", "MX array rows (MX_ROWS, default 1)"),
  ("k", "layer:mx call:gemm", "一行权重的长度 K", "the length K of a weight row"),
  ("n", "layer:mx call:gemm", "输出列数 N", "output columns N"),
  ("t", "call:gemm", "GEMM 的 Tout", "GEMM Tout"),
  ("m", "call:gemm", "A 的行数(token)", "rows of A (tokens)"),
  ("apw", "call:gemm", "act_per_wt_minus1 + 1", "act_per_wt_minus1 + 1"),
  ("wt_rows", "call:gemm", "GEMM 权重缓存行数", "GEMM weight buffer rows"),
  ("act_rows", "call:gemm", "GEMM 激活缓存行数", "GEMM activation buffer rows"),
  ("cnt_min", "call:nest", "公共 DMA 地址循环各层次数的最小值", "the smallest level count of the common DMA address loop"),
  ("addr_or", "call:mx", "MX 各基址和步长按位或", "bitwise OR of the MX base addresses and strides"),
  ("wt_base", "call:mx", "MX 权重基址", "MX weight base address"),
  ("rd512", "call:mx", "512 位读口(1 / 0)", "512-bit read port (1 / 0)")]

/-- 自检:id 不重复、每项至少一个定理和一个保证人;返回错误(空 = 没问题)。 -/
def validate : List String :=
  let ids := registry.map (·.id)
  let dup := ids.filter fun i => (ids.filter (· == i)).length > 1
  (dup.map fun i => "duplicate id " ++ i) ++
  (registry.filter (·.theorems.isEmpty)).map (fun e => "no theorem: " ++ e.id) ++
  (registry.filter (·.guards.isEmpty)).map (fun e => "no guard: " ++ e.id)

def registryJson : String :=
  "{\n" ++
  "  \"generator\": \"formal/AivadoFormal/Premises.lean (lake exe premises); do not edit\",\n" ++
  "  \"version\": 1,\n" ++
  "  \"vars\": [\n" ++ ",\n".intercalate (vars.map fun (nm, sc, zh, en) =>
      "    " ++ jobj [("name", jstr nm), ("scope", jstr sc), ("zh", jstr zh), ("en", jstr en)]) ++ "\n  ],\n" ++
  "  \"premises\": [\n" ++ ",\n".intercalate (registry.map Entry.json) ++ "\n  ]\n}"

end Premise
end Aivado
