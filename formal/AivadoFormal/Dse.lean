import AivadoFormal.Resizer
import AivadoFormal.ConvSched

/-!
# Dse —— 设计空间探索(`models/dse.py`)核心的 Lean 模型

DSE 本身不是硬件。这里证的不是"估算准不准"(那要靠板上实测),而是只跟**搜索**有关的三件事:

1. **档位枚举完备且安全**(§3):`tout_tiers` 从 8 起翻倍、第一档放不下就停。成本随档位单调(§2 对标定表 + 旧式
   的混合成本逐段证出来),所以停下来不会漏掉更大的可行档,返回的正好是全部放得下的档。
2. **选型正确**(§4):`unified_best` 返回的 (Tout, Tin, 缓存) 在预算内,且按 (目标拍数, C_LUTeq) 的字典序
   不比二次幂档位空间里**任何**放得下的配置差(不只是枚举到的那些);拍数一样时取 C_LUTeq 小的,再一样取先出现的。
3. **输出满足 RTL 定理的前提**(§6):Tout ≤ Tin ≤ 2·Tout;DRAM 位宽 ≥ `min_dram_dw` 时位宽转换器申报的突发长度
   恰好等于实际长度(接 `Resizer.lean` 的 `rzd_len_exact`);ZCU102 / Genesys2 这类预算下选出的档一定满足这条
   位宽规则;层表通过 `premOk` 检查时,INT8 卷积端到端定理 `layer_correct_pc`(`ConvSched.lean`)的配置前提成立;
   固件按 256 KB 权重缓存切输出通道(`gen_firmware._chout_split`)时一次调用的权重放得进缓存。

成本 / 延迟式子照 `dse.py` 默认的**标定版**(`CALIB_ON`,2026-12-06 的常数)逐项抄过来,用精确的整数 / 有理数
算术(Python 里的 0.85、1.98、22.33、0.583、0.55675、27.10、10.57、100.9、2.95、0.87、25.5、0.44、3.043、1.3、0.1、0.6 …
都写成分数)。`i8ref dse-check`(`Main.lean`)用这里的函数把 `formal/dse/dse_dump.py` 导出的 Python 结果逐项
重算、逐项比。

**建模了的**(和 dse.py 逐项对拍):
- 成本:`soc_lut_cost`(实测表 / 带 depthwise 的整档 / 内插 / 旧式)、`soc_dsp_cost`(INT8 式子、FP16 查表)、
  `soc_bram_cost`(交付档实测 / 扫描表 + 内插 / FP16 查表)、`budget_check` / `fits_zcu102` 的三条预算、
  `soc_luteq_cost`(C_LUTeq);
- 档位 `tout_tiers`、Tin 档 `tin_range` / `tin_choices_for`;
- 层延迟 `layer_cost(...)["latency"]`:INT8 卷积一族(conv / convres / fc / pool / depthwise;12-06 的按调用
  卷积模型、条带、整组分批、im2col、pack)和 transformer 一族(proj 的 roofline + 升宽转换器 + 归约切段的部分和加
  split_add、mvm 的注意力式子和解码每头开销、没给 heads 时的结构式、softmax、ln / rmsnorm、逐元素的按调用模型、
  `only` 层记 0);
- 整网选型 `unified_best`:目标 = 层表走一遍(objective = table)、精度方案只有"不换格式"那一个的模型
  (CNN 全部、transformer 里没写 precision 段的),搜 Tout × Tin × 缓存,键 = (拍数, C_LUTeq)。

**没建模的**(不进对拍,也不在定理里):MX 算子的延迟(`mx_proj_cycles`,参数在格式登记表 JSON 里)和 MX 档的面积;
精度方案搜索(`precision_plan`)和 decode / request 目标(要 CPU 每 token 的实测常数);chpool / filter / convdw
三种层(交付的层表里没有);`DSE_RAW=1` 的未标定结构式;`explore()` 的逐层下界;CPU 胶水 `CAL_GLUE_FRAC`。
-/

namespace Aivado
namespace Dse

/-! ## 0. 小工具:上取整除法、Python 的 `round`、一个最小的有理数类型 -/

def ceilDiv (a b : Nat) : Nat := (a + b - 1) / b

theorem le_ceilDiv_mul (a b : Nat) (hb : 0 < b) : a ≤ ceilDiv a b * b := by
  unfold ceilDiv
  have h1 := Nat.div_add_mod (a + b - 1) b
  have h2 := Nat.mod_lt (a + b - 1) hb
  generalize (a + b - 1) / b = q at *
  generalize (a + b - 1) % b = r at *
  rw [Nat.mul_comm]
  omega

theorem ceilDiv_pos (a b : Nat) (ha : 0 < a) (hb : 0 < b) : 0 < ceilDiv a b := by
  unfold ceilDiv
  exact Nat.div_pos (by omega) hb

/-- Python 3 的 `round(n / d)`:四舍六入、恰好一半取偶(`soc_dsp_cost` 用它)。 -/
def roundHE (n d : Nat) : Nat :=
  let q := n / d
  let r := n % d
  if 2 * r < d then q else if d < 2 * r then q + 1 else if q % 2 = 0 then q else q + 1

theorem roundHE_exact (n d : Nat) (hd : 0 < d) (h : n % d = 0) : roundHE n d = n / d := by
  simp [roundHE, h, hd]

theorem roundHE_ge (n d : Nat) : n / d ≤ roundHE n d := by
  unfold roundHE
  simp only
  split
  · exact Nat.le_refl _
  · split
    · omega
    · split <;> omega

theorem roundHE_two_mono {a b : Nat} (h : a ≤ b) : roundHE a 2 ≤ roundHE b 2 := by
  unfold roundHE
  simp only
  split <;> split <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> omega

/-- 二进制对数(下取整),写成结构递归,内核算得动(`_ci8_bram` 的 `round(log2(buf·8))`;缓存档都是 2 的幂,两者相同)。 -/
def lg2 : Nat → Nat → Nat
  | 0, _ => 0
  | f + 1, n => if n < 2 then 0 else 1 + lg2 f (n / 2)

def lgOf (buf : Nat) : Nat := lg2 64 (buf * 8)

/-- 有理数(分母 > 0),只用来照抄 `dse.py` 里带小数的式子;每步约分只是为了让数小一点。 -/
structure Q where
  num : Int
  den : Nat
  deriving Repr, Inhabited

namespace Q
def norm (a : Q) : Q :=
  let g := Nat.gcd a.num.natAbs a.den
  if g ≤ 1 then a else ⟨a.num / (g : Int), a.den / g⟩
def frac (n d : Nat) : Q := norm ⟨n, d⟩
def nat (n : Nat) : Q := ⟨n, 1⟩
instance : OfNat Q n := ⟨⟨n, 1⟩⟩
instance : Add Q := ⟨fun a b => norm ⟨a.num * (b.den : Int) + b.num * (a.den : Int), a.den * b.den⟩⟩
instance : Sub Q := ⟨fun a b => norm ⟨a.num * (b.den : Int) - b.num * (a.den : Int), a.den * b.den⟩⟩
instance : Mul Q := ⟨fun a b => norm ⟨a.num * b.num, a.den * b.den⟩⟩
instance : Div Q := ⟨fun a b => norm ⟨a.num * (b.den : Int) * b.num.sign, a.den * b.num.natAbs⟩⟩
def le (a b : Q) : Bool := decide (a.num * (b.den : Int) ≤ b.num * (a.den : Int))
def max (a b : Q) : Q := if a.le b then b else a
def min (a b : Q) : Q := if a.le b then a else b
/-- 下取整(Python 的 `int()` 对正数就是它)。 -/
def floor (a : Q) : Int := a.num / (a.den : Int)
end Q

/-! ## 1. 成本模型(`soc_lut_cost` / `soc_dsp_cost` / `soc_bram_cost` / `budget_check` / `soc_luteq_cost`) -/

inductive Prec where
  | int8
  | fp16
  deriving DecidableEq, Repr, Inhabited

/-- 标定版的 SoC 基座(`CAL_SOC_BASE_LUT`,2026-12-06 纯 PS 平台重标)。 -/
def calSocBase : Prec → Nat
  | .int8 => 16479
  | .fp16 => 17499

/-- 加速器整体面积的实测表(`CAL_ACC_LUT`)。FP16 8×8 没有 OOC,是整片 `llm_t8_pso` 的 post-route 减 FP16 基座。 -/
def calAcc (p : Prec) (tout tin : Nat) : Option Nat :=
  if p = .int8 ∧ tout = 32 ∧ tin = 32 then some 91406
  else if p = .int8 ∧ tout = 32 ∧ tin = 64 then some 112287
  else if p = .fp16 ∧ tout = 16 ∧ tin = 16 then some 157330
  else if p = .fp16 ∧ tout = 8 ∧ tin = 8 then some 89727
  else none

def dwLut (dw : Bool) : Nat := if dw then 33638 else 0

/-- 标定版整片 LUT(`soc_lut_cost_calibrated`):① 带 depthwise 的 INT8 32×32 有整档实测(`CAL_ACC_LUT_WITH_OPS`);
    ② 基础档实测 + depthwise 单算子 33,638;③ INT8 且 PE 数在 [1024, 2048] 时两点内插 20.39·PE + 70,527
    (写成分数);④ 都不是 → `none`,调用方退回旧式。 -/
def calLut (p : Prec) (dw : Bool) (tout tin : Nat) : Option Nat :=
  if p = .int8 ∧ dw = true ∧ tout = 32 ∧ tin = 32 then some (calSocBase p + 125897)
  else match calAcc p tout tin with
    | some b => some (calSocBase p + b + dwLut dw)
    | none =>
      if p = .int8 ∧ 1024 ≤ tout * tin ∧ tout * tin ≤ 2048 then
        some ((100 * calSocBase p + 2039 * (tout * tin) + 7052700 + 100 * dwLut dw) / 100)
      else none

def peLut : Prec → Nat
  | .int8 => 60
  | .fp16 => 400

def opBaseLut : Prec → Nat
  | .int8 => 5560
  | .fp16 => 40600

/-- 旧式:`SOC_BASE_LUT + OP_BASE_LUT + Tout²·PE_LUT`(不看 Tin,也不加 depthwise)。 -/
def legacyLut (p : Prec) (tout : Nat) : Nat := 50000 + opBaseLut p + tout * tout * peLut p

def socLut (p : Prec) (dw : Bool) (tout tin : Nat) : Nat := (calLut p dw tout tin).getD (legacyLut p tout)

/-- `soc_dsp_cost`:INT8 每 PE 1 个 + 25 + 3.5·Tout;FP16 方阵 8 / 16 / 32 档查表 238 / 542 / 1,534,其余每 PE 542/256 个。
    Python 最后 `int(round(...))`,四舍五入取偶。 -/
def socDsp (p : Prec) (tout tin : Nat) : Nat :=
  match p with
  | .int8 => roundHE (2 * (tout * tin + 25) + 7 * tout) 2
  | .fp16 =>
    if tout = tin ∧ tout = 8 then 238
    else if tout = tin ∧ tout = 16 then 542
    else if tout = tin ∧ tout = 32 then 1534
    else roundHE (542 * (tout * tin)) 256

/-! BRAM(以 1/4 个 RAMB36 为单位,Python 里出现的 .5 / .25 都是整数)。 -/

/-- INT8 卷积扫描表 `SWEEP_CI8_BRAM`:(缓存 log2 位数, 1/4 tile)。 -/
def tab816 : List (Nat × Nat) := [(19, 120), (21, 290), (22, 518), (23, 974)]
def tab1616 : List (Nat × Nat) := [(19, 116), (21, 286), (22, 514), (23, 970)]
def tab1632 : List (Nat × Nat) := [(19, 124), (21, 350), (22, 578), (23, 1034)]
def tab3232 : List (Nat × Nat) := [(19, 116), (20, 228), (21, 342), (22, 570), (23, 1026)]
def tab3264 : List (Nat × Nat) := [(19, 132), (20, 244), (21, 472), (22, 700), (23, 1156)]
def sweepTables : List (List (Nat × Nat)) := [tab816, tab1616, tab1632, tab3232, tab3264]

def ci8Sweep (tout tin : Nat) : Option (List (Nat × Nat)) :=
  if tout = 8 ∧ tin = 16 then some tab816
  else if tout = 16 ∧ tin = 16 then some tab1616
  else if tout = 16 ∧ tin = 32 then some tab1632
  else if tout = 32 ∧ tin = 32 then some tab3232
  else if tout = 32 ∧ tin = 64 then some tab3264
  else none

/-- `_ci8_bram` 的查表:有这一档就直接取;没有就在两边最近的档之间线性内插(表按 log2 升序,所以"小于它的最后一个"
    就是 Python 的 max、"大于它的第一个"就是 min);两边缺一边返回 `none`。表的值随档递增,Nat 减法不截断。 -/
def interp4 (l : List (Nat × Nat)) (lg : Nat) : Option Nat :=
  match (l.find? (fun e => e.1 == lg)) with
  | some e => some e.2
  | none =>
    match (l.filter (fun e => decide (e.1 < lg))).getLast?, (l.filter (fun e => decide (lg < e.1))).head? with
    | some (lo, vlo), some (hi, vhi) => some (vlo + (vhi - vlo) * (lg - lo) / (hi - lo))
    | _, _ => none

def ci8Bram4 (tout tin buf : Nat) : Option Nat := (ci8Sweep tout tin).bind (fun l => interp4 l (lgOf buf))

/-- 交付档整加速器 OOC 实测的 FF / DSP / BRAM(1/4 tile)(`CAL_ACC_RES`);FP16 8×8 同 `calAcc`,整片反解。 -/
def accRes (p : Prec) (dw : Bool) (tout tin : Nat) : Option (Nat × Nat × Nat) :=
  if p = .int8 ∧ dw = false ∧ tout = 32 ∧ tin = 32 then some (86243, 1157, 342)
  else if p = .int8 ∧ dw = false ∧ tout = 32 ∧ tin = 64 then some (140498, 2181, 986)
  else if p = .int8 ∧ dw = true ∧ tout = 32 ∧ tin = 32 then some (95285, 1236, 612)
  else if p = .fp16 ∧ dw = false ∧ tout = 16 ∧ tin = 16 then some (55422, 538, 888)
  else if p = .fp16 ∧ dw = false ∧ tout = 8 ∧ tin = 8 then some (13380, 234, 900)
  else none

/-- SoC 基座的 FF / DSP / BRAM(1/4 tile)(`CAL_SOC_BASE_RES`)。 -/
def baseRes : Prec → Nat × Nat × Nat
  | .int8 => (23253, 4, 48)
  | .fp16 => (38667, 4, 48)

/-- FP16 整加速器(matrix + elem)按档的 BRAM(1/4 tile)(`FP16_ACC_BRAM_BY_TOUT`)。 -/
def fp16Bram4 (tout : Nat) : Option Nat :=
  if tout = 8 then some 900 else if tout = 16 then some 888 else if tout = 32 then some 916 else none

def dwBram4 (dw : Bool) : Nat := if dw then 270 else 0

/-- `soc_bram_cost`(1/4 tile)。`buf = none` 是交付 bit 自己的缓存:有整档实测就用实测,否则扫描表的 256 KB 档
    (+ depthwise 67.5);给了缓存就按扫描表计价。FP16 不看缓存,只有方阵档。查不到返回 `none`(预算不查这一项)。 -/
def socBram4 (p : Prec) (dw : Bool) (tout tin : Nat) (buf : Option Nat) : Option Nat :=
  match p with
  | .fp16 => if tout = tin then (fp16Bram4 tout).map (· + 48) else none
  | .int8 =>
    match buf with
    | none =>
      match accRes .int8 dw tout tin with
      | some r => some (48 + r.2.2)
      | none => (ci8Bram4 tout tin 262144).map (· + 48 + dwBram4 dw)
    | some b => (ci8Bram4 tout tin b).map (· + 48 + dwBram4 dw)

structure Board where
  lut : Nat
  dsp : Nat
  bram : Nat
  deriving Repr, Inhabited

def zcu102 : Board := ⟨274080, 2520, 912⟩
def genesys2 : Board := ⟨203800, 840, 445⟩

def lutOk (b : Board) (p : Prec) (dw : Bool) (tout tin : Nat) : Bool := decide (100 * socLut p dw tout tin ≤ 85 * b.lut)
def dspOk (b : Board) (p : Prec) (tout tin : Nat) : Bool := decide (socDsp p tout tin ≤ b.dsp)
def bramOk (b : Board) : Option Nat → Bool
  | none => true
  | some q => decide (q ≤ 4 * b.bram)

/-- `budget_check(...)["ok"]` / `fits_zcu102`:LUT ≤ 85%·总量、DSP ≤ 总量、BRAM ≤ 总量(估得出来的话)。 -/
def fits (b : Board) (p : Prec) (dw : Bool) (tout tin : Nat) (buf : Option Nat) : Bool :=
  lutOk b p dw tout tin && dspOk b p tout tin && bramOk b (socBram4 p dw tout tin buf)

/-- `soc_luteq_cost` × 4:C_LUTeq = LUT + 0.5·FF + 521.5·DSP + 586·BRAM36,只在标定过的档(`accRes`)上有值。 -/
def luteq4 (p : Prec) (dw : Bool) (tout tin : Nat) (buf : Option Nat) : Option Nat :=
  match accRes p dw tout tin, calLut p dw tout tin with
  | some (ff, dsp, br), some lut =>
    let bram := match buf with
      | none => some ((baseRes p).2.2 + br)
      | some _ => socBram4 p dw tout tin buf
    bram.map (fun b4 => 4 * lut + 2 * ((baseRes p).1 + ff) + 2086 * ((baseRes p).2.1 + dsp) + 586 * b4)
  | _, _ => none

/-! ## 2. 成本随档位单调(对上面这张混合成本表逐段证) -/

theorem legacy_mono (p : Prec) {a b : Nat} (h : a ≤ b) : legacyLut p a ≤ legacyLut p b := by
  unfold legacyLut
  have := Nat.mul_le_mul (Nat.mul_le_mul h h) (Nat.le_refl (peLut p))
  omega

/-- Tout ≥ 64 且 Tin ≥ Tout 时标定表和内插都够不着,走旧式。 -/
theorem calLut_big (p : Prec) (dw : Bool) (t tin : Nat) (ht : 64 ≤ t) (hti : t ≤ tin) :
    calLut p dw t tin = none := by
  have hpe : 64 * 64 ≤ t * tin := Nat.mul_le_mul ht (Nat.le_trans ht hti)
  have h0 : t ≠ 8 := by omega
  have h1 : t ≠ 32 := by omega
  have h2 : t ≠ 16 := by omega
  have h3 : ¬ t * tin ≤ 2048 := by omega
  simp [calLut, calAcc, h0, h1, h2, h3]

theorem socLut_big (p : Prec) (dw : Bool) (t tin : Nat) (ht : 64 ≤ t) (hti : t ≤ tin) :
    socLut p dw t tin = legacyLut p t := by
  simp [socLut, calLut_big p dw t tin ht hti]

theorem tier_ge_64 (i : Nat) : 64 ≤ 8 * 2 ^ (i + 3) := by
  have h1 : 2 ^ 3 ≤ 2 ^ (i + 3) := Nat.pow_le_pow_right (by decide) (by omega)
  have h2 : (2 : Nat) ^ 3 = 8 := by decide
  omega

theorem tier_double (i : Nat) : 8 * 2 ^ (i + 1) = 2 * (8 * 2 ^ i) := by
  rw [Nat.pow_succ]; omega

theorem tier_mul64 (i : Nat) : 8 * 2 ^ (i + 3) = 64 * 2 ^ i := by
  rw [Nat.pow_add]; omega

/-- ★LUT 沿档位序列 8、16、32、64、… 单调不减(Tin = Tout)。8 / 16 / 32 三档逐个算,64 起两边都是旧式。 -/
theorem socLut_tier_mono (p : Prec) (dw : Bool) :
    ∀ i, socLut p dw (8 * 2 ^ i) (8 * 2 ^ i) ≤ socLut p dw (8 * 2 ^ (i + 1)) (8 * 2 ^ (i + 1))
  | 0 => by cases p <;> cases dw <;> decide
  | 1 => by cases p <;> cases dw <;> decide
  | 2 => by cases p <;> cases dw <;> decide
  | i + 3 => by
      have h1 := tier_ge_64 i
      have hp : 2 ^ (i + 3) ≤ 2 ^ (i + 3 + 1) :=
        Nat.pow_le_pow_right (show 0 < 2 by decide) (show i + 3 ≤ i + 3 + 1 by omega)
      have h2 : 64 ≤ 8 * 2 ^ (i + 3 + 1) := by omega
      rw [socLut_big p dw (8 * 2 ^ (i + 3)) (8 * 2 ^ (i + 3)) h1 (Nat.le_refl _),
        socLut_big p dw (8 * 2 ^ (i + 3 + 1)) (8 * 2 ^ (i + 3 + 1)) h2 (Nat.le_refl _)]
      apply legacy_mono
      omega

/-- INT8 的 DSP 对 Tout、Tin 都单调(任意整数,不只是档位)。 -/
theorem socDsp_int8_mono {a b c d : Nat} (h1 : a ≤ c) (h2 : b ≤ d) :
    socDsp .int8 a b ≤ socDsp .int8 c d := by
  have := Nat.mul_le_mul h1 h2
  simp only [socDsp]
  exact roundHE_two_mono (by omega)

/-- 64 起的档,FP16 的 DSP 走每 PE 的式子,且 542·Tout·Tin 被 256 整除(四舍五入不起作用)。 -/
theorem socDsp_fp16_big (i k : Nat) (hk : k = 1 ∨ k = 2) :
    socDsp .fp16 (8 * 2 ^ (i + 3)) (k * (8 * 2 ^ (i + 3))) = 542 * ((8 * 2 ^ (i + 3)) * (k * (8 * 2 ^ (i + 3)))) / 256 := by
  have h64 := tier_ge_64 i
  have hm := tier_mul64 i
  generalize 8 * 2 ^ (i + 3) = t at *
  subst hm
  generalize 2 ^ i = x at *
  have hdiv : 542 * (64 * x * (k * (64 * x))) % 256 = 0 := by
    have e : 64 * x * (k * (64 * x)) = 64 * 64 * k * (x * x) := by ac_rfl
    rw [e]
    generalize x * x = y
    rcases hk with rfl | rfl <;> omega
  have hn8 : ¬ (64 * x = k * (64 * x) ∧ 64 * x = 8) := by omega
  have hn16 : ¬ (64 * x = k * (64 * x) ∧ 64 * x = 16) := by omega
  have hn32 : ¬ (64 * x = k * (64 * x) ∧ 64 * x = 32) := by omega
  simp only [socDsp, hn8, hn16, hn32, ↓reduceIte]
  exact roundHE_exact _ _ (by decide) hdiv

/-- ★DSP 沿档位序列单调不减(Tin = Tout)。FP16 的 8 / 16 / 32 是查表,逐个算;64 起是每 PE 的式子。 -/
theorem socDsp_tier_mono (p : Prec) :
    ∀ i, socDsp p (8 * 2 ^ i) (8 * 2 ^ i) ≤ socDsp p (8 * 2 ^ (i + 1)) (8 * 2 ^ (i + 1))
  | 0 => by cases p <;> decide
  | 1 => by cases p <;> decide
  | 2 => by cases p <;> decide
  | i + 3 => by
      have hle : 8 * 2 ^ (i + 3) ≤ 8 * 2 ^ (i + 3 + 1) := by rw [tier_double (i + 3)]; omega
      cases p with
      | int8 => exact socDsp_int8_mono hle hle
      | fp16 =>
        have e1 := socDsp_fp16_big i 1 (Or.inl rfl)
        have e2 := socDsp_fp16_big (i + 1) 1 (Or.inl rfl)
        simp only [Nat.one_mul] at e1 e2
        rw [e1, e2]
        exact Nat.div_le_div_right (Nat.mul_le_mul_left _ (Nat.mul_le_mul hle hle))

/-- ★同一个 Tout,Tin 从 Tout 加到 2·Tout,DSP 不减(档位上)。 -/
theorem socDsp_tin_mono (p : Prec) :
    ∀ i, socDsp p (8 * 2 ^ i) (8 * 2 ^ i) ≤ socDsp p (8 * 2 ^ i) (2 * (8 * 2 ^ i))
  | 0 => by cases p <;> decide
  | 1 => by cases p <;> decide
  | 2 => by cases p <;> decide
  | i + 3 => by
      cases p with
      | int8 => exact socDsp_int8_mono (Nat.le_refl _) (by omega)
      | fp16 =>
        have e1 := socDsp_fp16_big i 1 (Or.inl rfl)
        have e2 := socDsp_fp16_big i 2 (Or.inr rfl)
        simp only [Nat.one_mul] at e1
        rw [e1, e2]
        exact Nat.div_le_div_right (Nat.mul_le_mul_left _ (Nat.mul_le_mul_left _ (by omega)))

/-- 现实里出现的 (精度, 有无 depthwise) 组合:有 depthwise 层的模型一定是 INT8(depthwise 是卷积层)。 -/
def Realizable (p : Prec) (dw : Bool) : Prop := p = .int8 ∨ dw = false

/-- ★同一个 Tout,Tin 从 Tout 加到 2·Tout,LUT 不减(现实组合下)。 -/
theorem socLut_tin_mono (p : Prec) (dw : Bool) (hr : Realizable p dw) :
    ∀ i, socLut p dw (8 * 2 ^ i) (8 * 2 ^ i) ≤ socLut p dw (8 * 2 ^ i) (2 * (8 * 2 ^ i))
  | 0 => by rcases hr with h | h <;> subst h <;> (try cases p) <;> (try cases dw) <;> decide
  | 1 => by rcases hr with h | h <;> subst h <;> (try cases p) <;> (try cases dw) <;> decide
  | 2 => by rcases hr with h | h <;> subst h <;> (try cases p) <;> (try cases dw) <;> decide
  | i + 3 => by
      have h1 := tier_ge_64 i
      rw [socLut_big p dw (8 * 2 ^ (i + 3)) (8 * 2 ^ (i + 3)) h1 (Nat.le_refl _),
        socLut_big p dw (8 * 2 ^ (i + 3)) (2 * (8 * 2 ^ (i + 3))) h1 (by omega)]
      exact Nat.le_refl _

/-! BRAM 估算有上界,板子 BRAM 够多时这一条预算永远过。BRAM 的估算**不随档位单调**(没量过的档是 `none` = 不查),
    所以 §3、§4 的完备性要这个前提;ZCU102(912)、Genesys2(445)都满足。 -/

def bufChoices : List Nat := [65536, 131072, 262144, 524288, 1048576]

/-- 扫描表在 DSE 会用到的五个缓存档(和 `buf = none` 时的 256 KB)上,查出 / 插出来的值都不超过 1,156(= 289 tile)。 -/
theorem sweep_bound :
    ∀ l ∈ sweepTables, ∀ buf ∈ 262144 :: bufChoices, (interp4 l (lgOf buf)).all (· ≤ 1156) = true := by
  decide

theorem ci8Sweep_mem (t tin : Nat) (l : List (Nat × Nat)) (h : ci8Sweep t tin = some l) : l ∈ sweepTables := by
  unfold ci8Sweep at h
  split at h
  · cases h; simp [sweepTables]
  split at h
  · cases h; simp [sweepTables]
  split at h
  · cases h; simp [sweepTables]
  split at h
  · cases h; simp [sweepTables]
  split at h
  · cases h; simp [sweepTables]
  · cases h

theorem ci8Bram4_le (t tin buf v : Nat) (hb : buf ∈ 262144 :: bufChoices) (h : ci8Bram4 t tin buf = some v) :
    v ≤ 1156 := by
  unfold ci8Bram4 at h
  cases hs : ci8Sweep t tin with
  | none => simp [hs] at h
  | some l =>
    simp only [hs, Option.bind_some] at h
    have := sweep_bound l (ci8Sweep_mem t tin l hs) buf hb
    rw [h] at this
    simpa using this

theorem accRes_bram_le (p : Prec) (dw : Bool) (t tin : Nat) (r : Nat × Nat × Nat) (h : accRes p dw t tin = some r) :
    r.2.2 ≤ 986 := by
  unfold accRes at h
  split at h
  · cases h; decide
  split at h
  · cases h; decide
  split at h
  · cases h; decide
  split at h
  · cases h; decide
  split at h
  · cases h; decide
  · cases h

/-- ★BRAM 估算(缓存不给或取 DSE 的五档之一)不超过 1,474 个 1/4 tile(= 368.5 tile:64×32、1 MB、带 depthwise)。 -/
theorem socBram4_le (p : Prec) (dw : Bool) (t tin : Nat) (buf : Option Nat)
    (hbuf : buf = none ∨ ∃ x ∈ bufChoices, buf = some x) (v : Nat) (h : socBram4 p dw t tin buf = some v) :
    v ≤ 1474 := by
  have hd : dwBram4 dw ≤ 270 := by cases dw <;> decide
  cases p with
  | fp16 =>
    simp only [socBram4] at h
    split at h
    · unfold fp16Bram4 at h
      split at h
      · simp at h; omega
      split at h
      · simp at h; omega
      split at h
      · simp at h; omega
      · simp at h
    · cases h
  | int8 =>
    simp only [socBram4] at h
    rcases hbuf with rfl | ⟨x, hx, rfl⟩
    · simp only at h
      cases hr : accRes .int8 dw t tin with
      | some r =>
        rw [hr] at h
        have := accRes_bram_le _ _ _ _ r hr
        simp at h; omega
      | none =>
        rw [hr] at h
        cases hc : ci8Bram4 t tin 262144 with
        | none => rw [hc] at h; cases h
        | some w =>
          rw [hc] at h
          have := ci8Bram4_le t tin 262144 w (by simp) hc
          simp at h; omega
    · simp only at h
      cases hc : ci8Bram4 t tin x with
      | none => rw [hc] at h; cases h
      | some w =>
        rw [hc] at h
        have := ci8Bram4_le t tin x w (List.mem_cons_of_mem _ hx) hc
        simp at h; omega

/-- 板子的 BRAM 够放下任何一档的估算(≥ 369 个 RAMB36)。 -/
def BramRoomy (b : Board) : Prop := 369 ≤ b.bram

theorem bramOk_roomy (b : Board) (hb : BramRoomy b) (p : Prec) (dw : Bool) (t tin : Nat) (buf : Option Nat)
    (hbuf : buf = none ∨ ∃ x ∈ bufChoices, buf = some x) : bramOk b (socBram4 p dw t tin buf) = true := by
  cases h : socBram4 p dw t tin buf with
  | none => rfl
  | some v =>
    have := socBram4_le p dw t tin buf hbuf v h
    unfold BramRoomy at hb
    simp only [bramOk, decide_eq_true_eq]
    omega

theorem fits_roomy (b : Board) (hb : BramRoomy b) (p : Prec) (dw : Bool) (t tin : Nat) (buf : Option Nat)
    (hbuf : buf = none ∨ ∃ x ∈ bufChoices, buf = some x) :
    fits b p dw t tin buf = (lutOk b p dw t tin && dspOk b p t tin) := by
  simp [fits, bramOk_roomy b hb p dw t tin buf hbuf]

theorem fits_of_le (b : Board) (hb : BramRoomy b) (p : Prec) (dw : Bool) {a a' c c' : Nat} {buf buf' : Option Nat}
    (hbuf : buf = none ∨ ∃ x ∈ bufChoices, buf = some x) (hbuf' : buf' = none ∨ ∃ x ∈ bufChoices, buf' = some x)
    (hl : socLut p dw a a' ≤ socLut p dw c c') (hd : socDsp p a a' ≤ socDsp p c c') :
    fits b p dw c c' buf' = true → fits b p dw a a' buf = true := by
  rw [fits_roomy b hb p dw a a' buf hbuf, fits_roomy b hb p dw c c' buf' hbuf']
  simp only [lutOk, dspOk, Bool.and_eq_true, decide_eq_true_eq]
  intro ⟨h1, h2⟩
  exact ⟨by omega, by omega⟩

/-! ## 3. 档位枚举(`tout_tiers`) -/

/-- 从 t 起翻倍,最多 n 档;某档放不下就停,并报告它。 -/
def tiersFrom (ok : Nat → Bool) : Nat → Nat → List Nat × Option Nat
  | 0, _ => ([], none)
  | n + 1, t => if ok t then (t :: (tiersFrom ok n (2 * t)).1, (tiersFrom ok n (2 * t)).2) else ([], some t)

/-- `tout_tiers`:TOUT_MIN = 8,一直到 TOUT_LIMIT = 4096(8·2⁰ … 8·2⁹,十档)。 -/
def tiers (ok : Nat → Bool) : List Nat × Option Nat := tiersFrom ok 10 8

/-- 沿 t·2^i 这条序列"大档放得下 ⇒ 小一档也放得下"。 -/
def Antitone2 (ok : Nat → Bool) (t : Nat) : Prop := ∀ i, ok (t * 2 ^ (i + 1)) = true → ok (t * 2 ^ i) = true

theorem pow_shift (t i : Nat) : 2 * t * 2 ^ i = t * 2 ^ (i + 1) := by
  rw [Nat.pow_succ, Nat.mul_comm 2 t, Nat.mul_assoc, Nat.mul_comm 2 (2 ^ i)]

theorem antitone2_shift (ok : Nat → Bool) (t : Nat) (h : Antitone2 ok t) : Antitone2 ok (2 * t) := by
  intro i hi
  rw [pow_shift] at hi ⊢
  exact h (i + 1) hi

theorem antitone2_down (ok : Nat → Bool) (t : Nat) (h : Antitone2 ok t) :
    ∀ i, ok (t * 2 ^ i) = true → ok t = true
  | 0, hi => by simpa using hi
  | i + 1, hi => antitone2_down ok t h i (h i hi)

/-- 返回的档都放得下。 -/
theorem tiersFrom_sound (ok : Nat → Bool) :
    ∀ n t x, x ∈ (tiersFrom ok n t).1 → ok x = true
  | 0, _, _, hx => by simp [tiersFrom] at hx
  | n + 1, t, x, hx => by
      unfold tiersFrom at hx
      by_cases h : ok t = true
      · simp only [h, ↓reduceIte] at hx
        simp only [List.mem_cons] at hx
        rcases hx with rfl | hx
        · exact h
        · exact tiersFrom_sound ok n (2 * t) x hx
      · simp only [h] at hx
        simp at hx

/-- 返回的档都在 t·2^i(i < n)这条序列上。 -/
theorem tiersFrom_shape (ok : Nat → Bool) :
    ∀ n t x, x ∈ (tiersFrom ok n t).1 → ∃ i, i < n ∧ x = t * 2 ^ i
  | 0, _, _, hx => by simp [tiersFrom] at hx
  | n + 1, t, x, hx => by
      unfold tiersFrom at hx
      by_cases h : ok t = true
      · simp only [h, ↓reduceIte] at hx
        simp only [List.mem_cons] at hx
        rcases hx with rfl | hx
        · exact ⟨0, by omega, by simp⟩
        · obtain ⟨i, hi, rfl⟩ := tiersFrom_shape ok n (2 * t) x hx
          exact ⟨i + 1, by omega, pow_shift t i⟩
      · simp only [h] at hx
        simp at hx

/-- ★完备:在单调的前提下,序列上每个放得下的档(i < n)都被返回 —— "第一档放不下就停"不漏档。 -/
theorem tiersFrom_complete (ok : Nat → Bool) :
    ∀ n t, Antitone2 ok t → ∀ i, i < n → ok (t * 2 ^ i) = true → t * 2 ^ i ∈ (tiersFrom ok n t).1
  | 0, _, _, _, hi, _ => absurd hi (Nat.not_lt_zero _)
  | n + 1, t, hmono, i, hi, hok => by
      have ht : ok t = true := antitone2_down ok t hmono i hok
      unfold tiersFrom
      simp only [ht, ↓reduceIte]
      simp only [List.mem_cons]
      cases i with
      | zero => left; simp
      | succ j =>
        right
        rw [← pow_shift] at hok ⊢
        exact tiersFrom_complete ok n (2 * t) (antitone2_shift ok t hmono) j (by omega) hok

/-- ★停下来的那一档放不下;在单调的前提下,它之后每一档也都放不下。 -/
theorem tiersFrom_stop (ok : Nat → Bool) :
    ∀ n t s, Antitone2 ok t → (tiersFrom ok n t).2 = some s →
      ok s = false ∧ ∀ j, ok (s * 2 ^ j) = false
  | 0, _, _, _, hs => by simp [tiersFrom] at hs
  | n + 1, t, s, hmono, hs => by
      unfold tiersFrom at hs
      by_cases h : ok t = true
      · simp only [h, ↓reduceIte] at hs
        exact tiersFrom_stop ok n (2 * t) s (antitone2_shift ok t hmono) hs
      · simp [h] at hs
        subst hs
        have hf : ok t = false := by simpa using h
        refine ⟨hf, fun j => ?_⟩
        cases hj : ok (t * 2 ^ j) with
        | false => rfl
        | true =>
          have := antitone2_down ok t hmono j hj
          rw [hf] at this
          exact absurd this (by decide)

/-- 档位判定 = 最小阵列(Tin = Tout、交付缓存)放不放得下;BRAM 够多的板子上沿档位序列反单调。 -/
theorem tierOk_antitone (b : Board) (hb : BramRoomy b) (p : Prec) (dw : Bool) :
    Antitone2 (fun t => fits b p dw t t none) 8 := by
  intro i h
  exact fits_of_le b hb p dw (Or.inl rfl) (Or.inl rfl) (socLut_tier_mono p dw i) (socDsp_tier_mono p i) h

/-! ## 4. 整网选型(`unified_best`) -/

def tinMin : Nat := 16

/-- `tin_range`:Tin ∈ {Tout, 2·Tout} 且 ≥ TIN_MIN。 -/
def tinRange (t : Nat) : List Nat := [t, 2 * t].filter (fun x => decide (tinMin ≤ x))

/-- `tin_choices_for`:没有 base_Tin 旋钮的模型只许 Tin = Tout。 -/
def tinsOf (tun : Bool) (t : Nat) : List Nat := if tun then tinRange t else [t]

theorem mem_tinsOf (tun : Bool) (t ti : Nat) (h : ti ∈ tinsOf tun t) : ti = t ∨ ti = 2 * t := by
  unfold tinsOf tinRange at h
  split at h
  · simp only [List.mem_filter, List.mem_cons, List.not_mem_nil, or_false] at h
    exact h.1
  · simp at h; exact Or.inl h

/-- `unified_best` 搜的缓存:INT8 搜五档(`BUF_CHOICES`),FP16 固定 1 MB(矩阵引擎的缓存不影响延迟)。 -/
def bufsOf (p : Prec) : List Nat := if p = .int8 then bufChoices else [1048576]

/-- 预算和 C_LUTeq 只对 INT8 按缓存计价(`buf if prec == "int8" else None`)。 -/
def bufArg (p : Prec) (buf : Nat) : Option Nat := if p = .int8 then some buf else none

theorem bufArg_ok (p : Prec) (buf : Nat) (h : buf ∈ bufsOf p) :
    bufArg p buf = none ∨ ∃ x ∈ bufChoices, bufArg p buf = some x := by
  unfold bufArg
  unfold bufsOf at h
  split
  · rename_i hp; simp only [hp, ↓reduceIte] at h; exact Or.inr ⟨buf, h, rfl⟩
  · exact Or.inl rfl

/-- 选型的比较键:(目标拍数, C_LUTeq × 4);没标定过的档 C_LUTeq 是 `none` = 无穷大(Python 的 `float("inf")`)。 -/
abbrev Key := Nat × Option Nat

def optLt : Option Nat → Option Nat → Bool
  | some a, some b => decide (a < b)
  | some _, none => true
  | none, _ => false

/-- Python 元组的 `<`(字典序)。 -/
def keyLt (a b : Key) : Bool := decide (a.1 < b.1) || (decide (a.1 = b.1) && optLt a.2 b.2)

theorem keyLt_irrefl (a : Key) : keyLt a a = false := by
  rcases a with ⟨a1, _ | a2⟩ <;> simp [keyLt, optLt]

theorem keyLt_asymm (a b : Key) (h : keyLt a b = true) : keyLt b a = false := by
  rcases a with ⟨a1, _ | a2⟩ <;> rcases b with ⟨b1, _ | b2⟩ <;> simp [keyLt, optLt] at h ⊢ <;> omega

/-- 严格弱序:a < c 时,任何 b 要么在 a 之上、要么在 c 之下。 -/
theorem keyLt_cotrans (a b c : Key) (h : keyLt a c = true) : keyLt a b = true ∨ keyLt b c = true := by
  rcases a with ⟨a1, _ | a2⟩ <;> rcases b with ⟨b1, _ | b2⟩ <;> rcases c with ⟨c1, _ | c2⟩ <;>
    simp [keyLt, optLt] at h ⊢ <;> omega

/-- 严格更小才替换 = 取第一个最小的(Python 里 `key < best_key`)。 -/
def argminFirst {α : Type} (key : α → Key) : List α → Option α
  | [] => none
  | x :: xs =>
    match argminFirst key xs with
    | none => some x
    | some y => if keyLt (key y) (key x) then some y else some x

theorem argminFirst_mem {α : Type} (key : α → Key) :
    ∀ (l : List α) y, argminFirst key l = some y → y ∈ l
  | [], _, h => by simp [argminFirst] at h
  | x :: xs, y, h => by
      unfold argminFirst at h
      cases hxs : argminFirst key xs with
      | none =>
        rw [hxs] at h
        simp at h; subst h; simp
      | some w =>
        rw [hxs] at h
        by_cases hlt : keyLt (key w) (key x) = true
        · simp [hlt] at h; subst h
          exact List.mem_cons_of_mem _ (argminFirst_mem key xs w hxs)
        · simp [hlt] at h; subst h; simp

theorem argminFirst_some {α : Type} (key : α → Key) :
    ∀ (l : List α), l ≠ [] → (argminFirst key l).isSome
  | [], h => absurd rfl h
  | x :: xs, _ => by
      unfold argminFirst
      cases argminFirst key xs with
      | none => rfl
      | some w => by_cases hlt : keyLt (key w) (key x) = true <;> simp [hlt]

/-- 选出来的没有谁比它严格小。 -/
theorem argminFirst_le {α : Type} (key : α → Key) :
    ∀ (l : List α) y, argminFirst key l = some y → ∀ z ∈ l, keyLt (key z) (key y) = false
  | [], _, h => by simp [argminFirst] at h
  | x :: xs, y, h => by
      intro z hz
      simp only [List.mem_cons] at hz
      unfold argminFirst at h
      cases hxs : argminFirst key xs with
      | none =>
        rw [hxs] at h
        simp at h; subst h
        rcases hz with rfl | hz
        · exact keyLt_irrefl _
        · have hs := argminFirst_some key xs (List.ne_nil_of_mem hz)
          rw [hxs] at hs
          simp at hs
      | some w =>
        rw [hxs] at h
        have ih := argminFirst_le key xs w hxs
        by_cases hlt : keyLt (key w) (key x) = true
        · simp [hlt] at h; subst h
          rcases hz with rfl | hz
          · exact keyLt_asymm _ _ hlt
          · exact ih z hz
        · simp [hlt] at h; subst h
          rcases hz with rfl | hz
          · exact keyLt_irrefl _
          · cases hzx : keyLt (key z) (key x) with
            | false => rfl
            | true =>
              rcases keyLt_cotrans _ (key w) _ hzx with h1 | h1
              · rw [ih z hz] at h1; cases h1
              · exact absurd h1 hlt

/-- 并列时取先出现的:头一个就是最小的,就选它。 -/
theorem argminFirst_head {α : Type} (key : α → Key) (x : α) (xs : List α)
    (h : ∀ z ∈ xs, keyLt (key z) (key x) = false) : argminFirst key (x :: xs) = some x := by
  unfold argminFirst
  cases hxs : argminFirst key xs with
  | none => rfl
  | some y =>
    have := h y (argminFirst_mem key xs y hxs)
    simp [this]

/-- 一个候选 = (Tout, Tin, 缓存字节)。 -/
abbrev Cand := Nat × Nat × Nat

/-- `unified_best` 走的候选:枚举到的档 × 该档允许的 Tin × 缓存档,过预算(`selectable`)。次序同 Python 的循环。 -/
def cands (b : Board) (p : Prec) (dw tun : Bool) : List Cand :=
  (tiers (fun t => fits b p dw t t none)).1.flatMap (fun t =>
    (tinsOf tun t).flatMap (fun ti =>
      ((bufsOf p).filter (fun buf => fits b p dw t ti (bufArg p buf))).map (fun buf => (t, ti, buf))))

/-- 比较键:(目标拍数, C_LUTeq)。 -/
def keyOf (p : Prec) (dw : Bool) (value : Cand → Nat) (c : Cand) : Key :=
  (value c, luteq4 p dw c.1 c.2.1 (bufArg p c.2.2))

def unified (b : Board) (p : Prec) (dw tun : Bool) (value : Cand → Nat) : Option Cand :=
  argminFirst (keyOf p dw value) (cands b p dw tun)

/-- 候选里的都放得下,档位在 8·2^i(i < 10)上,Tin、缓存都是该档允许的。 -/
theorem cands_sound (b : Board) (p : Prec) (dw tun : Bool) (c : Cand) (h : c ∈ cands b p dw tun) :
    fits b p dw c.1 c.2.1 (bufArg p c.2.2) = true ∧ (∃ i, i < 10 ∧ c.1 = 8 * 2 ^ i) ∧
      c.2.1 ∈ tinsOf tun c.1 ∧ c.2.2 ∈ bufsOf p := by
  unfold cands tiers at h
  simp only [List.mem_flatMap, List.mem_map, List.mem_filter] at h
  obtain ⟨t, ht, ti, hti, buf, ⟨hbuf, hf⟩, rfl⟩ := h
  obtain ⟨i, hi, rfl⟩ := tiersFrom_shape _ 10 8 t ht
  exact ⟨hf, ⟨i, hi, rfl⟩, hti, hbuf⟩

/-- ★完备:二次幂档位空间里每个放得下的 (Tout, Tin, 缓存) 都在候选里(不只是"枚举到的档")。 -/
theorem cands_complete (b : Board) (hb : BramRoomy b) (p : Prec) (dw tun : Bool) (hr : Realizable p dw)
    (i ti buf : Nat) (hi : i < 10) (hti : ti ∈ tinsOf tun (8 * 2 ^ i)) (hbuf : buf ∈ bufsOf p)
    (hf : fits b p dw (8 * 2 ^ i) ti (bufArg p buf) = true) : (8 * 2 ^ i, ti, buf) ∈ cands b p dw tun := by
  have hsq : fits b p dw (8 * 2 ^ i) (8 * 2 ^ i) none = true := by
    rcases mem_tinsOf tun _ ti hti with rfl | rfl
    · exact fits_of_le b hb p dw (Or.inl rfl) (bufArg_ok p buf hbuf) (Nat.le_refl _) (Nat.le_refl _) hf
    · exact fits_of_le b hb p dw (Or.inl rfl) (bufArg_ok p buf hbuf) (socLut_tin_mono p dw hr i)
        (socDsp_tin_mono p i) hf
  have hmem := tiersFrom_complete (fun t => fits b p dw t t none) 10 8 (tierOk_antitone b hb p dw) i hi hsq
  unfold cands tiers
  simp only [List.mem_flatMap, List.mem_map, List.mem_filter]
  exact ⟨8 * 2 ^ i, hmem, ti, hti, buf, ⟨hbuf, hf⟩, rfl⟩

/-- ★★选型正确:选出来的放得下、在档位空间里,且按 (拍数, C_LUTeq) 的字典序,档位空间里没有哪个放得下的配置比它严格好。 -/
theorem unified_opt (b : Board) (hb : BramRoomy b) (p : Prec) (dw tun : Bool) (hr : Realizable p dw)
    (value : Cand → Nat) (c : Cand) (h : unified b p dw tun value = some c) :
    fits b p dw c.1 c.2.1 (bufArg p c.2.2) = true ∧ (∃ i, i < 10 ∧ c.1 = 8 * 2 ^ i) ∧
    c.2.1 ∈ tinsOf tun c.1 ∧ c.2.2 ∈ bufsOf p ∧
    ∀ i ti buf, i < 10 → ti ∈ tinsOf tun (8 * 2 ^ i) → buf ∈ bufsOf p →
      fits b p dw (8 * 2 ^ i) ti (bufArg p buf) = true →
      keyLt (keyOf p dw value (8 * 2 ^ i, ti, buf)) (keyOf p dw value c) = false := by
  have hm := argminFirst_mem (keyOf p dw value) _ c h
  obtain ⟨h1, h2, h3, h4⟩ := cands_sound b p dw tun c hm
  refine ⟨h1, h2, h3, h4, fun i ti buf hi hti hbuf hf => ?_⟩
  exact argminFirst_le _ _ c h _ (cands_complete b hb p dw tun hr i ti buf hi hti hbuf hf)

/-- ★★推论(原来那条定理的结论):选出来的模型延迟 ≤ 档位空间里任何一个放得下的配置。 -/
theorem unified_opt_value (b : Board) (hb : BramRoomy b) (p : Prec) (dw tun : Bool) (hr : Realizable p dw)
    (value : Cand → Nat) (c : Cand) (h : unified b p dw tun value = some c)
    (i ti buf : Nat) (hi : i < 10) (hti : ti ∈ tinsOf tun (8 * 2 ^ i)) (hbuf : buf ∈ bufsOf p)
    (hf : fits b p dw (8 * 2 ^ i) ti (bufArg p buf) = true) : value c ≤ value (8 * 2 ^ i, ti, buf) := by
  have hn := (unified_opt b hb p dw tun hr value c h).2.2.2.2 i ti buf hi hti hbuf hf
  apply Nat.le_of_not_lt
  intro hlt
  have h2 : keyLt (keyOf p dw value (8 * 2 ^ i, ti, buf)) (keyOf p dw value c) = true := by
    simp [keyLt, keyOf, hlt]
  rw [hn] at h2
  cases h2

/-- 档位空间里只要有一个放得下的配置,`unified_best` 就一定选出一个(不会说"一档都装不下")。 -/
theorem unified_some (b : Board) (hb : BramRoomy b) (p : Prec) (dw tun : Bool) (hr : Realizable p dw)
    (value : Cand → Nat) (i ti buf : Nat) (hi : i < 10) (hti : ti ∈ tinsOf tun (8 * 2 ^ i))
    (hbuf : buf ∈ bufsOf p) (hf : fits b p dw (8 * 2 ^ i) ti (bufArg p buf) = true) :
    (unified b p dw tun value).isSome := by
  unfold unified
  apply argminFirst_some
  intro hnil
  have := cands_complete b hb p dw tun hr i ti buf hi hti hbuf hf
  rw [hnil] at this
  simp at this

/-! ## 5. 层延迟(`layer_cost(...)["latency"]`,标定版) -/

/-! ### 5.1 INT8 卷积一族(conv / convres / fc / pool / depthwise) -/

inductive LKind where
  | conv
  | convres
  | fc
  | pool
  | dw
  deriving DecidableEq, Repr, Inhabited

/-- 层表里的一层:`h / w` 是输入尺寸;`im2col` = 部署时在主机上摊平成 1×1(ResNet-50 / MobileNetV2 的 stem);
    `pack` = 固件把几张图沿通道打包成一趟(ResNet-20 前 7 层);`avoidLoneTail` = 固件切批时不让最后一批只剩一组
    输出通道(层表的 `avoid_lone_tail`,交付的 VGG-16 手写固件)。 -/
structure Layer where
  kind : LKind
  cin : Nat
  cout : Nat
  h : Nat
  w : Nat
  ky : Nat
  kx : Nat
  stride : Nat
  im2col : Bool := false
  pack : Nat := 1
  avoidLoneTail : Bool := false
  /-- 权重位宽:8 = INT8;4 = INT4 权重档(配方 int4w,W4A8;`_Evaluator` 按精度方案给卷积 / fc 层加的 `wt_bits`)。
      只缩权重字节(权重流、分批);激活、输出仍是 INT8。层表本身没有这个字段,由精度方案(DseCert.lean 的 K 行)给。 -/
  wtBits : Nat := 8
  deriving Repr, Inhabited

/-- 部署的形状:im2col 的 conv 变成 cin·ky·kx 个输入通道的 1×1、按输出分辨率读(`layer_cost` 开头那一段)。 -/
def Layer.dep (l : Layer) : Layer :=
  if l.im2col && (l.kind == .conv || l.kind == .convres) then
    { l with cin := l.cin * l.ky * l.kx, ky := 1, kx := 1, h := ceilDiv l.h l.stride, w := ceilDiv l.w l.stride,
             stride := 1, im2col := false }
  else l

def Layer.isFc (l : Layer) : Bool := l.kind == .fc
def Layer.kyE (l : Layer) : Nat := if l.isFc then 1 else l.ky
def Layer.kxE (l : Layer) : Nat := if l.isFc then 1 else l.kx
def Layer.hE (l : Layer) : Nat := if l.isFc then 1 else l.h
def Layer.wE (l : Layer) : Nat := if l.isFc then 1 else l.w

/-- INT8 卷积的激活缓存(`CONV_DAT_BUF_BYTES` = 128 KB,不随权重缓存那个旋钮变)。 -/
def convDatBuf : Nat := 131072

/-- 每批少装一组,直到最后一批不只剩一组(`layer_cost` 里 avoid_lone_tail 那个 while:`g > 2` 且 `groups % g == 1` 时 `g -= 1`)。 -/
def dropLone (groups : Nat) : Nat → Nat
  | 0 => 0
  | g + 1 => if 2 < g + 1 ∧ groups % (g + 1) = 1 then dropLone groups g else g + 1

/-- 权重批数 `n_wt_batch`:卷积 / fc 的权重不小于缓存时按整组输出通道分批(一组 = Tout 个输出通道、
    ky·kx·cin_pad·Tout 字节;一批 ⌊(缓存 − 1) / 一组⌋ 组、至少 1 组,照生成的固件「一次调用的权重严格小于缓存」;
    `alt`(avoid_lone_tail)时再按 `dropLone` 减),否则 ⌈总量 / 缓存⌉(至少 1)。2026-12-07 之前是 ⌊缓存 / 一组⌋、权重大于缓存才分。 -/
def nWtBatch (convFc alt : Bool) (ky kx cinPad coutPad tout buf : Nat) (wb : Nat := 8) : Nat :=
  -- wb = 权重位宽(INT4 权重档 4):总量 ⌈字节·wb/8⌉,一组 ky·kx·cin_pad·Tout·wb/8(Python 里是分数,⌊(缓存 − 1) / 一组⌋ 照分数算)
  let wtTotal := ceilDiv (ky * kx * coutPad * cinPad * wb) 8
  if convFc && decide (wtTotal ≥ buf) then
    let perCog8 := ky * kx * cinPad * tout * wb
    let groups := ceilDiv coutPad tout
    let g0 := max 1 ((buf - 1) * 8 / max 8 perCog8)
    ceilDiv groups (if alt then dropLone groups g0 else g0)
  else if wtTotal = 0 then 1 else max 1 (ceilDiv wtTotal buf)

/-- 卷积的条带:输入整个装得下激活缓存就一次算完;否则一条带读进 ⌊缓存 / 一行字节⌋ 行,出 (行数 − ky) / stride + 1 行。
    返回 (条带数, 各条带读进来的输入行数之和)。 -/
def convStrips (cinPad h w ky stride hout : Nat) : Nat × Nat :=
  if cinPad * h * w ≤ convDatBuf then (1, h)
  else
    let rowsFit := max ky (convDatBuf / max 1 (cinPad * w))
    let oh := max 1 ((rowsFit - ky) / max 1 stride + 1)
    let n := ceilDiv hout oh
    (n, (List.range n).foldl (fun acc j => acc + ((min oh (hout - j * oh) - 1) * stride + ky)) 0)

/-- 按调用的卷积模型(`_compute_conv` 的标定分支,2026-12-07 版)。一层 = S 条带 × B 权重批 次调用:
      要装激活的调用    W/BW + max(F + max(0, A/BWA − F/G), (A + O + R)/BWO) − 0.25·min(F, W/BW)
      激活在缓存里的调用 max(F, W/BWR, (O + R)/BWO) + 0.75·min(F, W/BWR)(两种调用共用一个重叠比例)
      每读进来一段激活   max(0, 30 − 1.3·w);每次调用 1,500
    F / W / A / O 是每次调用的阵列拍数 / 权重 / 激活 / 输出(带残差 ×2)字节;带宽 BW 21.5、BWA 18、BWO 27、
    BWR 34(Tin < 64)/ 26(Tin ≥ 64)B/拍,随 DRAM_DW/256 缩放。 -/
def convCal (tout tin ddw : Nat) (datReuse hasRes : Bool) (F S B rows welem cinPad coutPad hout wout w : Nat)
    (ws : Option (Q × Q) := none) : Nat :=
  let s : Q := Q.frac ddw 256
  let C := S * B
  let nr := S * (if datReuse then 1 else B)
  let flc : Q := Q.frac F C
  let wtc : Q := Q.frac welem B
  let seg := rows * (cinPad / max 1 tin) * (if datReuse then 1 else B)
  let g := max 1 (ceilDiv (ceilDiv coutPad tout) B)
  let outc : Q := Q.frac (coutPad * hout * wout * (if hasRes then 2 else 1)) C
  let actc : Q := Q.frac (cinPad * w * rows) S
  -- `ws`:读通路加宽时两条权重流(第一次装 / 复用时)的带宽倍数(`rd_wt_scale`,DseRd.lean 的 `wsConv`);`none` = 256 位平台、原生装载
  let bw : Q := match ws with | none => Q.frac 43 2 * s | some (a, _) => Q.frac 43 2 * s * a
  let bwa : Q := 18 * s
  let bwo : Q := 27 * s
  let bwr : Q := match ws with | none => (if 64 ≤ tin then 26 else 34) * s | some (_, b) => (if 64 ≤ tin then 26 else 34) * s * b
  let segWait := Q.max 0 (30 - Q.frac 13 10 * Q.nat w)
  let wn := wtc / bw
  let fa := flc + Q.max 0 (actc / bwa - flc / Q.nat g)
  let nrCall := wn + Q.max fa ((actc + outc) / bwo) - Q.frac 1 4 * Q.min flc wn
  let wr := wtc / bwr
  let rCall := Q.max (Q.max flc wr) (outc / bwo) + Q.frac 3 4 * Q.min flc wr
  (Q.nat nr * nrCall + Q.nat (C - nr) * rCall + segWait * Q.nat seg + 1500 * Q.nat C).floor.toNat

/-- POOL:⌊1.98 · (2·读拍 + 2·写拍 + 每输出行 28)⌋,按 2×2 s2 写死(`_compute_pool`)。 -/
def poolCycles (cin h w tout : Nat) : Nat :=
  let cig := ceilDiv cin tout
  let c0 := 2 * (cig * h * w) + 2 * (cig * ceilDiv h 2 * ceilDiv w 2) + ceilDiv h 2 * 28
  c0 * 198 / 100

/-- depthwise:max(阵列 floor, 字节 / 22.33)(`_compute_depthwise`;2026-12-09 纯 PS 重标,原来 23.2)。 -/
def dwCycles (h w hout wout coutPad tout : Nat) : Nat :=
  let g := ceilDiv coutPad tout
  max (hout * wout * g + 7) (((h * w + hout * wout) * g * tout + g * (9 * tout + 160)) * 100 / 2233)

/-- 一层在 (Tout, Tin, 缓存, DRAM 位宽, 激活驻留) 下的延迟(拍);最后不低于 log₂Tin + 9,打包的层除以 pack。 -/
def layerLat (l0 : Layer) (tout tin buf ddw : Nat) (datReuse : Bool) (ws : Option (Q × Q) := none) : Nat :=
  let l := l0.dep
  let h := l.hE
  let w := l.wE
  let ky := l.kyE
  let kx := l.kxE
  let cin := l.cin
  let cout := if l.kind == .pool then l.cin else l.cout
  let hout := ceilDiv h l.stride
  let wout := ceilDiv w l.stride
  let cinPad := ceilDiv cin tin * tin
  let coutPad := ceilDiv cout tout * tout
  let conv := l.kind == .conv || l.kind == .convres
  let wb := if conv || l.isFc then l.wtBits else 8
  let B := nWtBatch (conv || l.isFc) l.avoidLoneTail ky kx cinPad coutPad tout buf wb
  let (S, rows) := if conv then convStrips cinPad h w ky l.stride hout
                   else (max 1 (ceilDiv (cinPad * h * w) buf), h)
  let outPix := hout * wout
  let nTiles := ceilDiv coutPad tout * ceilDiv cinPad tin * ky * kx
  let F := if outPix ≤ 1 then nTiles * tout else outPix * nTiles + 7
  let compute :=
    match l.kind with
    | .pool => poolCycles cin h w tout
    | .dw => dwCycles h w hout wout coutPad tout
    | _ => convCal tout tin ddw datReuse (l.kind == .convres) F S B rows (ky * kx * cinPad * coutPad * wb / 8)
             cinPad coutPad hout wout w ws
  let c := max compute (Nat.log2 tin + 9)
  if l0.pack > 1 then c / l0.pack else c

/-- `reuse_options` 的四种里取最快(只有激活驻留影响延迟)。 -/
def layerBest (l : Layer) (tout tin buf ddw : Nat) : Nat :=
  min (layerLat l tout tin buf ddw false) (layerLat l tout tin buf ddw true)

/-! ### 5.2 transformer 一族(proj / mvm / softmax / ln / elementwise;`only` 层记 0) -/

/-- 字段照层表;0 表示层表里没写(用 dse.py 的缺省)。 -/
inductive TLayer where
  /-- 线性投影 [token × cin] × [cin × cout];`redMax` = 固件切归约的段长(`red_max`,缺省 512)。 -/
  | proj (cin cout token redMax : Nat)
  /-- 注意力矩阵乘:`heads = 0` 时按单次驱动的结构式(F2W / TRP),否则按 heads 个头的 QKᵀ / AV。 -/
  | mvm (token wi wo : Nat) (f2w : Bool) (heads headDim qRows callsPerHead : Nat)
  | softmax (token heads qRows : Nat)
  | ln (token chin : Nat)
  | elem (cin h w : Nat) (op name : String)
  /-- `only` 层:只在某种固件 / 看法下才有,缺省记 0 拍。 -/
  | skip
  deriving Repr, Inhabited

/-- 逐元素引擎一次调用(`elem_call_cycles`):72 + 每拍 2.00(查表 2.95)+ 每行 28;一拍 Tout 个元素,
    解码(token ≤ 1)时一行,多 token 时每个通道片一行。 -/
def elemCall (cin tokens tout : Nat) (lut : Bool) : Nat :=
  let beats := ceilDiv cin tout * tokens
  let lines := if tokens ≤ 1 then 1 else ceilDiv cin tout
  (7200 + (if lut then 295 else 200) * beats + 2800 * lines) / 100

/-- 查表模式(`_elem_is_lut` 和 `op = silu_mul`):GELU / gelu_new / silu·mul,或名字以 gelu / _act 结尾。 -/
def elemLut (op name : String) : Bool :=
  op == "silu_mul" || op == "gelu" || op == "lut" || name.toLower.endsWith "gelu" || name.toLower.endsWith "_act"

/-- 矩阵口比 DRAM 窄时读路上的升宽转换器(`_upsize_read_cycles`):窄拍数 + 每 128 拍突发 36 拍。 -/
def upsize (nbytes tout ddw : Nat) : Nat :=
  let port := 16 * tout
  if ddw ≤ port then 0
  else
    let beats := ceilDiv nbytes (port / 8)
    beats + ceilDiv beats 128 * 36

def tCompute (l : TLayer) (tout tin ddw : Nat) : Nat :=
  match l with
  | .proj cin cout tok _ =>
    -- roofline:max(MAC / (Tout·Tin) / 0.87, 字节 / (25.5·DRAM_DW/256), 升宽转换器)
    let cp := ceilDiv cin tin * tin
    let op := ceilDiv cout tout * tout
    let mac := tok * cp * op
    let byt := 2 * (cp * op + tok * (cp + op))
    max (max (mac * 100 / (tout * tin * 87)) (byt * 2560 / (255 * ddw))) (upsize byt tout ddw)
  | .mvm tok wi wo f2w heads hd0 q0 cph =>
    if heads = 0 then
      -- 结构式(没标定):F2W 90 + 3.043·读拍 + 0.38·块数;TRP 58 + 2.057·读拍 + 29.54·块数(填充随 Tout)
      let dat := tok * ceilDiv (max wi wo) tout
      let nt := ceilDiv tok tout
      if f2w then (1000 * (17 + (tout + 1) + 64) + 3043 * dat + 380 * nt) / 1000
      else (1000 * (17 + (tout + 1) + 32) + 2057 * dat + 29540 * nt) / 1000
    else
      -- 注意力:max(MAC / (Tout·Tin) / 0.44, 字节 / (25.5·DRAM_DW/256));解码一步(查询行 1)每头每次调用再加 491
      -- (2026-12-09 按注意力轮询直接量,MX / FP16 两种固件同一个数;原来 509)
      let hd := if hd0 = 0 then max wi wo else hd0
      let q := if q0 = 0 then tok else q0
      let mac := heads * q * tok * hd
      let byt := heads * 2 * (q * hd + tok * hd + q * tok)
      let c := max (mac * 100 / (tout * tin * 44)) (byt * 2560 / (255 * ddw))
      if q = 1 then c + heads * (if cph = 0 then 1 else cph) * 491 else c
  | .softmax tok heads0 q0 =>
    -- ⌊0.583 · heads · (6·查询行·⌈token/Tout⌉ + 3·⌈token/32⌉·35)⌋
    let heads := if heads0 = 0 then 1 else heads0
    let q := if q0 = 0 then tok else q0
    let c0 := 6 * (q * ceilDiv tok tout) + 3 * ceilDiv tok 32 * 35
    583 * heads * c0 / 1000
  | .ln tok ch =>
    -- 按 128 个 token 分段(ln_ctrl_top 每段重跑 stage 0 ~ 2),每段 Ts 个 token:
    --   100.9 + chg·(27.10 + 10.57·[Ts ≥ 2]) + 2.227·chg·Ts(T ≥ 2 时每个通道组单独一笔读突发,T = 1 走 KV 模式长突发)
    -- 合起来 ⌊(22270·token·chg + chg·(271000·nseg + 105700·n2) + 1009000·nseg) / 10000⌋,n2 = Ts ≥ 2 的段数
    let chg := ceilDiv ch tout
    let nseg := ceilDiv tok 128
    let n2 := if tok - 128 * (nseg - 1) = 1 then nseg - 1 else nseg
    (22270 * tok * chg + chg * (271000 * nseg + 105700 * n2) + 1009000 * nseg) / 10000
  | .elem cin h w op name => elemCall cin (h * w) tout (elemLut op name)
  | .skip => 0

/-- 归约切段的部分和加(`split_add`):cin 超过 red_max 时切成 ⌈cin / red_max⌉ 段,后面每段一次逐元素加。 -/
def splitAdd (l : TLayer) (tout : Nat) : Nat :=
  match l with
  | .proj cin cout tok redMax =>
    let chunks := ceilDiv cin (max 1 redMax)
    if chunks > 1 then (chunks - 1) * elemCall cout tok tout false else 0
  | _ => 0

def tLat (l : TLayer) (tout tin ddw : Nat) : Nat :=
  match l with
  | .skip => 0
  | _ => max (tCompute l tout tin ddw) (Nat.log2 tin + 9) + splitAdd l tout

/-- 层表里的一层(卷积一族或 transformer 一族)。 -/
inductive AnyLayer where
  | cnn (l : Layer)
  | tf (l : TLayer)
  deriving Repr, Inhabited

/-- `_Evaluator._lc`:四种复用里取最快。 -/
def anyBest (l : AnyLayer) (tout tin buf ddw : Nat) : Nat :=
  match l with
  | .cnn c => layerBest c tout tin buf ddw
  | .tf t => tLat t tout tin ddw

/-- `unified_best` 的目标(objective = table):DRAM_DW 取平台值 256,各层最快之和。 -/
def netCost (ls : List AnyLayer) (c : Cand) : Nat :=
  ls.foldl (fun acc l => acc + anyBest l c.1 c.2.1 c.2.2 256) 0

/-! ## 6. 输出满足 RTL 定理的前提 -/

/-- Tin 档满足阵列约束 Tout ≤ Tin ≤ 2·Tout。 -/
theorem tinsOf_legal (tun : Bool) (t ti : Nat) (h : ti ∈ tinsOf tun t) : t ≤ ti ∧ ti ≤ 2 * t := by
  rcases mem_tinsOf tun t ti h with rfl | rfl <;> omega

/-- `min_dram_dw`:INT8 4·Tout,FP16 8·Tout。 -/
def minDramDw (p : Prec) (t : Nat) : Nat := (match p with | .int8 => 4 | .fp16 => 8) * t

/-- 算子对外的 AXI 数据位宽:INT8 8·Tout,其余 16·Tout(`gen_acc_top.op_dw_of`)。 -/
def opDw (p : Prec) (t : Nat) : Nat := 2 * minDramDw p t

/-- ★DRAM 位宽不小于 `min_dram_dw` 时,算子一笔 128 拍的突发降宽后不超过 256 拍,位宽转换器申报的长度 = 实际长度
    (`Resizer.lean` 的 `rzd_len_exact`);R = 算子位宽 / DRAM 位宽。 -/
theorem burst_exact (p : Prec) (t dram R : Nat) (ht : 0 < t) (hR : 0 < R)
    (hdiv : dram * R = opDw p t) (hmin : minDramDw p t ≤ dram) :
    (127 + 1) * R ≤ 256 ∧ rzdLenQ R 127 + 1 = (127 + 1) * R := by
  have hmpos : 0 < minDramDw p t := by cases p <;> simp [minDramDw] <;> omega
  have hd : 0 < dram := by omega
  have h2 : dram * R ≤ dram * 2 := by unfold opDw at hdiv; omega
  have hR2 : R ≤ 2 := Nat.le_of_mul_le_mul_left h2 hd
  have hb : (127 + 1) * R ≤ 256 := by omega
  exact ⟨hb, rzd_len_exact R 127 hR hb⟩

theorem socLut_fp16 (dw : Bool) (t tin : Nat) (ht : t ≠ 16) (ht8 : t ≠ 8) : socLut .fp16 dw t tin = legacyLut .fp16 t := by
  simp [socLut, calLut, calAcc, ht, ht8]

/-- ★预算不超过 ZCU102(LUT ≤ 274,080、DSP ≤ 2,520)时,`fits` 判过的 (Tout, Tin)(Tout ≤ Tin)一定满足平台 DRAM
    位宽 256 的位宽规则 —— `unified_best` 把 DRAM_DW 钉在 256 却不查 `min_dram_dw`,在这类板子上不会出事。 -/
theorem bus_ok (b : Board) (hl : b.lut ≤ 274080) (hd : b.dsp ≤ 2520) (p : Prec) (dw : Bool) (t tin : Nat)
    (buf : Option Nat) (hti : t ≤ tin) (h : fits b p dw t tin buf = true) : minDramDw p t ≤ 256 := by
  simp only [fits, lutOk, dspOk, Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨⟨hlut, hdsp⟩, _⟩ := h
  have hsq : t * t ≤ t * tin := Nat.mul_le_mul_left t hti
  cases p with
  | int8 =>
    simp only [socDsp] at hdsp
    have hge := roundHE_ge (2 * (t * tin + 25) + 7 * t) 2
    simp only [minDramDw]
    by_cases hbig : 65 ≤ t
    · have : 65 * 65 ≤ t * t := Nat.mul_le_mul hbig hbig
      omega
    · omega
  | fp16 =>
    simp only [minDramDw]
    by_cases hbig : 33 ≤ t
    · rw [socLut_fp16 dw t tin (by omega) (by omega)] at hlut
      have : 33 * 33 ≤ t * t := Nat.mul_le_mul hbig hbig
      simp only [legacyLut, opBaseLut, peLut] at hlut
      have : 33 * 33 * 400 ≤ t * t * 400 := Nat.mul_le_mul_right 400 this
      omega
    · omega

/-- 固件切输出通道(`gen_firmware._chout_split`):一组 = Tout 个输出通道的权重(k·k·Tout·cip 字节,cip 按 Tout 补齐),
    缓存放得下几组就一次算几组。 -/
def choutSplit (cin cout k tout cache : Nat) : Nat :=
  let cip := ceilDiv cin tout * tout
  let pg := k * k * tout * cip
  if pg = 0 then cout else min cout (max 1 (cache / pg) * tout)

/-- ★一组放得下时,一次调用的权重(按这个函数自己的 cip 记)放得进缓存;切出来的是 Tout 的整数倍,或者就是全部。 -/
theorem choutSplit_fits (cin cout k tout cache : Nat)
    (hpg : 0 < k * k * tout * (ceilDiv cin tout * tout))
    (hfit : k * k * tout * (ceilDiv cin tout * tout) ≤ cache) :
    choutSplit cin cout k tout cache * (k * k * (ceilDiv cin tout * tout)) ≤ cache ∧
    choutSplit cin cout k tout cache ≤ cout ∧
    (choutSplit cin cout k tout cache = cout ∨ choutSplit cin cout k tout cache % tout = 0) := by
  unfold choutSplit
  simp only
  generalize ceilDiv cin tout * tout = cip at *
  have hne : k * k * tout * cip ≠ 0 := by omega
  simp only [hne, ↓reduceIte]
  generalize hg : cache / (k * k * tout * cip) = g
  have hg1 : 1 ≤ g := by
    rw [← hg]; exact Nat.div_pos hfit hpg
  have hmax : max 1 g = g := by omega
  rw [hmax]
  have hq : g * (k * k * tout * cip) ≤ cache := by
    rw [← hg]; exact Nat.div_mul_le_self cache _
  refine ⟨?_, Nat.min_le_left _ _, ?_⟩
  · have e : g * tout * (k * k * cip) = g * (k * k * tout * cip) := by
      rw [Nat.mul_assoc, Nat.mul_assoc, Nat.mul_assoc, Nat.mul_assoc]
      congr 1
      rw [Nat.mul_comm tout, Nat.mul_assoc, Nat.mul_assoc, Nat.mul_comm tout cip]
    have := Nat.mul_le_mul_right (k * k * cip) (Nat.min_le_right cout (g * tout))
    omega
  · by_cases hc : cout ≤ g * tout
    · left; exact Nat.min_eq_left hc
    · right; rw [Nat.min_eq_right (by omega)]; exact Nat.mul_mod_left g tout

/-- ⚠ 发现:`_chout_split` 按 Tout 补齐 cin,硬件按 Tin 补齐。Tin = 2·Tout 时会低估一倍:
    cin = 32、cout = 512、3×3、Tout = 32、Tin = 64、缓存 256 KB → 一次切 512 个通道,它记的权重 147,456 B 放得下,
    按 Tin 补齐的实际权重 294,912 B 放不下。(只有 MobileNetV2 走这个函数,它是 Tin = Tout,所以目前碰不到。) -/
theorem choutSplit_tin_gap :
    choutSplit 32 512 3 32 262144 = 512 ∧
    512 * (3 * 3 * (ceilDiv 32 32 * 32)) = 147456 ∧
    512 * (3 * 3 * (ceilDiv 32 64 * 64)) = 294912 ∧ 262144 < 294912 := by decide

theorem dropLone_le (groups : Nat) : ∀ g, dropLone groups g ≤ g
  | 0 => by simp [dropLone]
  | g + 1 => by
    simp only [dropLone]
    split
    · have := dropLone_le groups g; omega
    · exact Nat.le_refl _

theorem dropLone_pos (groups : Nat) : ∀ g, 1 ≤ g → 1 ≤ dropLone groups g
  | 0, h => absurd h (by omega)
  | g + 1, _ => by
    simp only [dropLone]
    split
    · rename_i hc; exact dropLone_pos groups g (by omega)
    · omega

/-- `dropLone` 停下来时,要么每批不多于 2 组,要么最后一批不是单独一组。 -/
theorem dropLone_tail (groups : Nat) : ∀ g, dropLone groups g ≤ 2 ∨ groups % dropLone groups g ≠ 1
  | 0 => by simp [dropLone]
  | g + 1 => by
    simp only [dropLone]
    split
    · exact dropLone_tail groups g
    · rename_i hc
      by_cases h2 : 2 < g + 1
      · right; intro h; exact hc ⟨h2, h⟩
      · left; omega

/-- ★`layer_cost` 的标定版分批(2026-12-07 版:一批 ⌊(缓存 − 1) / 一组⌋ 组、至少 1 组,`avoid_lone_tail` 时再 `dropLone`):
    一组严格小于缓存时,每批的权重严格小于缓存(生成的固件 `split_of` 的要求),每批至少 1 组,批数 × 每批组数盖住全部输出通道组;
    `avoid_lone_tail` 时最后一批不只剩一组(每批多于 2 组的话)。
    一组的字节数 perCog 是打包后的(INT4 权重档按位宽减半,`split_of` 的 per_group);2026-12-10 起不再要求 perCog > 0
    (perCog = 0 时每批的权重是 0,结论照样成立),登记表的 `conv.wt_group` 只要给出 perCog < buf。 -/
theorem convBatch_fits (perCog groups buf : Nat) (alt : Bool) (hfit : perCog < buf) :
    let g0 := max 1 ((buf - 1) / max 1 perCog)
    let g := if alt then dropLone groups g0 else g0
    g * perCog < buf ∧ 1 ≤ g ∧ groups ≤ ceilDiv groups g * g ∧
    (alt = true → g ≤ 2 ∨ groups % g ≠ 1) := by
  intro g0 g
  have hg1 : 1 ≤ g0 := Nat.le_max_left _ _
  have hle : g ≤ g0 := by
    simp only [g]; split
    · exact dropLone_le groups g0
    · exact Nat.le_refl _
  have hpos : 1 ≤ g := by
    simp only [g]; split
    · exact dropLone_pos groups g0 hg1
    · exact hg1
  refine ⟨?_, hpos, le_ceilDiv_mul groups g hpos, ?_⟩
  · rcases Nat.eq_zero_or_pos perCog with h0 | hp
    · rw [h0, Nat.mul_zero]; omega
    · have h1 : max 1 perCog = perCog := by omega
      have hg0 : g0 = max 1 ((buf - 1) / perCog) := by simp only [g0, h1]
      have hg : 1 ≤ (buf - 1) / perCog := Nat.div_pos (by omega) hp
      have hg0' : g0 = (buf - 1) / perCog := by rw [hg0]; omega
      have hq : g0 * perCog ≤ buf - 1 := by rw [hg0']; exact Nat.div_mul_le_self _ _
      have := Nat.mul_le_mul_right perCog hle
      omega
  · intro ha
    simp only [g, ha, ↓reduceIte]
    exact dropLone_tail groups g0

/-- ⚠ 还剩的一点(只影响估算):一组的权重本身就不小于缓存时,`layer_cost` 仍按一批一组估,而那一批放不进缓存。
    VGG16 的 512→512 3×3 层、Tout = 32、64 KB 缓存:一组 147,456 B > 65,536 B。
    (12-02 记的"按 ⌈cout_pad / 批数⌉ 切、一批 69,120 B 放不下"已随标定版分批改掉。) -/
theorem dse_batch_group_overflow :
    3 * 3 * 512 * 32 = 147456 ∧ 65536 < 147456 ∧ max 1 ((65536 - 1) / max 1 147456) = 1 := by decide

/-- 2026-12-07 分批改法的两个板上例子(和固件的调用次数一致):
    ① VGG-16 64×32、512 KB、512→512 3×3(一组 147,456 B):手写固件(avoid_lone_tail)8 批、不标是 6 批,
       老的 ⌊缓存 / 一组⌋ 也是 6 批 —— 板上是 8 次调用;
    ② ResNet-50 64×32、1 MB、2048→512 1×1(整层正好 1,048,576 B = 缓存):生成的固件要求严格小于缓存,分 2 批;
       老规则(大于缓存才分)记成 1 批 —— 板上是 2 次调用。 -/
theorem dse_batch_board_cases :
    nWtBatch true true 3 3 512 512 32 524288 = 8 ∧ nWtBatch true false 3 3 512 512 32 524288 = 6 ∧
    ceilDiv (ceilDiv 512 32) (max 1 (524288 / max 1 147456)) = 6 ∧
    nWtBatch true false 1 1 2048 512 32 1048576 = 2 ∧ ¬ (1 * 1 * 512 * 2048 > 1048576) := by decide

/-- 层表一层要满足的、`layer_correct_pc` 里跟配置有关的前提(按部署的形状 `Layer.dep`):是卷积 / fc、通道和核非空、
    Tin > 0、累加和放得进 32 位(CHin·Ky·Kx ≤ 131071)。 -/
def premOk (l0 : Layer) (tin : Nat) : Bool :=
  let l := l0.dep
  (l.kind == .conv || l.kind == .convres || l.kind == .fc) &&
  decide (0 < tin) && decide (0 < l.cin) && decide (0 < l.kyE) && decide (0 < l.kxE) &&
  decide (l.cin * l.kyE * l.kxE ≤ 131071)

/-- 层表一层(部署的形状)+ DSE 选的 (Tout, Tin) → `ConvSched.lean` 的卷积几何;G = ⌈CHin / Tin⌉(寄存器里的 CHin_div_Tin)。 -/
def cfgOf (l0 : Layer) (tout tin Hin Win Wout Sy Sx Py Px : Nat) : ConvCfg :=
  let l := l0.dep
  { CHin := l.cin, Hin := Hin, Win := Win, Wout := Wout, Ky := l.kyE, Kx := l.kxE,
    Sy := Sy, Sx := Sx, Py := Py, Px := Px, TIN := tin, TOUT := tout, G := ceilDiv l.cin tin }

theorem premOk_spec (l : Layer) (tout tin Hin Win Wout Sy Sx Py Px : Nat) (h : premOk l tin = true) :
    let c := cfgOf l tout tin Hin Win Wout Sy Sx Py Px
    0 < c.G ∧ 0 < c.Ky ∧ 0 < c.Kx ∧ c.CHin ≤ c.G * c.TIN ∧ c.CHin * c.Ky * c.Kx ≤ 131071 := by
  simp only [premOk, Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨⟨⟨⟨⟨_, htin⟩, hcin⟩, hky⟩, hkx⟩, hsz⟩ := h
  simp only [cfgOf]
  exact ⟨ceilDiv_pos _ _ hcin htin, hky, hkx, le_ceilDiv_mul _ _ htin, hsz⟩

/-- ★★DSE 输出 ⇒ INT8 卷积端到端定理的前提:层表通过 `premOk` 的层,在 DSE 选的 (Tout, Tin) 下,
    硬件循环 + 32 位累加 + 逐通道重量化的结果 = 规格(只剩输入 / 权重是 INT8、补齐的通道贡献 0 这两条数据前提)。 -/
theorem dse_layer_correct_pc (l : Layer) (tout tin Hin Win Wout Sy Sx Py Px : Nat)
    (hok : premOk l tin = true)
    (x : Nat → Nat → Nat → Int) (w : Nat → Nat → Nat → Nat → Int) (st cg N : Nat) (m : AccMem) (p j : Nat)
    (shift : BitVec 5) (relu : Bool) (mult : BitVec 18) (bias : BitVec 16) (hp : p < N)
    (hpad : ∀ co ho wo ci ky kx, (cfgOf l tout tin Hin Win Wout Sy Sx Py Px).CHin ≤ ci →
      tapTerm (cfgOf l tout tin Hin Win Wout Sy Sx Py Px) x w co ho wo ci ky kx = 0)
    (hx : ∀ ci h w', IsI8 (x ci h w')) (hw : ∀ co ci ky kx, IsI8 (w co ci ky kx)) :
    let c := cfgOf l tout tin Hin Win Wout Sy Sx Py Px
    (requantPcRtl (BitVec.ofInt 32 (runGroup c x w st cg N m p j)) shift relu true mult bias).toInt =
      requantPcSpec
        (convAt c x w (cg * c.TOUT + j) ((st * c.TOUT + p) / c.Wout) ((st * c.TOUT + p) % c.Wout))
        mult.toInt bias.toInt shift.toNat relu := by
  obtain ⟨hG, hKy, hKx, hcov, hsize⟩ := premOk_spec l tout tin Hin Win Wout Sy Sx Py Px hok
  exact layer_correct_pc _ x w st cg N m p j shift relu mult bias hG hKy hKx hp hcov hpad hx hw hsize

end Dse
end Aivado
