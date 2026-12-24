import Lean
import AivadoFormal.Premises

/-
  定理前提登记表的「假设完备性」(改进清单 §22 第 44 条;2026-12-10)。

  审稿人的问题:登记表每一项有一条「谓词 ⇒ 定理假设」的连接引理,可没有任何东西说明**每个**被保护定理的**全部**假设都有着落;
  漏一条假设不会被发现。这个文件把它变成机器检查(`#check_premise_cover`,`lake build` 时执行,不过就编不过):

  1. 对登记表(`registry ++ registryExtra`)引用的每一个被保护定理,枚举它类型里所有 Prop 类型的 binder(= 假设);
  2. `hypTable` 给每个定理逐条(按位置)写出这条假设由谁消掉,只许下面几类:
       lemma  一条登记的连接引理的结论(第 j 个合取项)—— 检查器把定理和引理各自的 ∀ 换成元变量,用 isDefEq 核对两者是同一个命题,
              而且引理的配置环境 env、∃ 的见证都不被特化(引理对任意配置都成立,不是碰巧对上);
       thm    库里另一条定理的结论(同样 isDefEq 核对);这条定理加入被检查的集合,它自己的假设也得逐条有着落;
       entry  一项没有静态谓词的登记项(固件 / 起跑检查 / 监视器 / 运行时),合同里按那一项的保证人归类;
       quant  有界量词的守卫(∀ i < n、∀ c ∈ 列表):定理对范围里的每个元素都成立,不是设计要满足的条件;
       scope  定理声明的适用范围 / 情形(例:只讲 Tout ≥ 64 的成本、「出错的那一拍」),范围外定理不说话;
       struct 构造上成立(RTL 常数、状态不变式的归纳),写理由,引用的定理检查存在;
       env    环境假设(下游最终会取走数据……);
       trust  信任边界(Lean 模型 ≡ RTL、操作数是 INT8 这类「模型的类型 = RTL 的位宽」)。
  3. 每条连接引理(`lemmaTable`)自己的 Prop 假设也逐条归类:pred(某一项登记的谓词求值为真,按谓词常量逐字核对)、
     bind(把定理的参数和配置变量对上的等式,如 R 的定义)、lemma(另一条连接引理)以及上面的 struct / scope / env / trust;
  4. 每一项有静态谓词的登记项都要有至少一条连接引理:引理的假设里有这一项的谓词,并且它要么消掉这一项某个定理的一条假设,
     要么它的证明直接用到这一项的某个定理(组合引理:谓词是实例化 / 容量上界,而不是定理的假设,例 `dw.line_stride`)。
  5. 另一个方向:登记项的 `dseProof`(「DSE 的输出满足这条前提」的定理)的 Prop 假设也逐条归类(`dseHypTable`);
     有谓词的项,它的每条 dseProof 定理都要有一条桥引理(`bridgeTable`):结论逐字是 `P.eval env <这一项的谓词> = true`,
     假设是 bind 或者那条 dseProof 定理结论的第 j 个合取项(isDefEq 核对,同一条定理的几行共用一个实例)。
     这样「DSE 证明了它的输出满足前提」不再只是登记表里写的名字(2026-12-10 并入 final 的 `DseRd` 之后加的)。

  结果(计数、逐条分类)在 `coverJson` 里,`lake exe premises --cover` 印成 models/premise_cover.json;
  models/premise_check.py 用它写每个生成工程的 assurance_contract.json(哪条是证明 + 静态查过的、哪条是起跑检查拒绝、
  哪条只有监视器 / 固件、哪条只上报、哪条是假设)。

  第 1 节是这一轮新加的两项登记(`registryExtra`),和原来的表分开放,方便和别的分支合并。
-/

namespace Aivado
namespace Premise

/-! ## 1. 新登记项(补完备性时查出来的) -/

/-- GEMM 一次调用:T、m、apw、k、n 都不为 0(`GemmSched.Cfg.Ok`:Tout、行数、组数都 > 0)。 -/
def pGemmShape : P :=
  ands [.lt (n 0) (v "t"), .lt (n 0) (v "m"), .lt (n 0) (v "apw"), .lt (n 0) (v "k"), .lt (n 0) (v "n")]

/-- 卷积阵列的 Tin 是 Tout 或 2·Tout(2026-12-10,剩余假设证明:原来 `convSplit_sound` 的「结构」假设 Tin mod Tout = 0)。 -/
def pTinRatio : P := .or (.eq (v "tin") (v "tout")) (.eq (v "tin") (.mul (n 2) (v "tout")))

def registryExtra : List Entry := [
  { id := "conv.pad_zero", scope := "data",
    zh := "卷积补齐的输入通道(CHin ≤ ci < G·Tin)对累加和贡献 0:打包把补齐的通道 / 权重写成 0",
    en := "the padded input channels of a convolution (CHin ≤ ci < G·Tin) contribute 0 to the sum: the packer writes zeros there",
    pred := none,
    theorems := [``Aivado.Dse.dse_layer_correct_pc],
    guards := [g .firmware "models/pack_cnn_classifier.py (pack_planes / np.pad 补零;其余 pack_*.py 同样按 Tin / Tout 补零)"],
    gap := "打包是 Python,没有证明;板上逐层 / 整网和 golden 逐字节相同是它的测试" },
  { id := "gemm.shape_nonzero", scope := "call:gemm",
    zh := "GEMM 一次调用的 Tout、m、act_per_wt、k、n 都不为 0(读循环的组数、块数、行数都 > 0)",
    en := "one GEMM call has non-zero Tout, m, act_per_wt, k and n (the read loops' group, block and row counts are positive)",
    pred := some pGemmShape,
    theorems := [``Aivado.GemmSched.dat_run_rank, ``Aivado.GemmSched.dat_run_last, ``Aivado.GemmSched.wt_run_rank],
    guards := [g .startCheck "scripts/csr/specs/gemm.json start_guard(m 不为 0;k、n 在 1 … 65520)",
               g .startCheck "formal/cosim/run_refuse.sh gemm_m0",
               g .firmware "固件按层表的形状填寄存器(没有 0 维的层)"],
    gap := "Tout > 0、act_per_wt ≥ 1 由寄存器编码保证(档位 8 / 16 / 32,字段是 minus1)" },
  { id := "conv.tin_ratio", scope := "op:conv",
    zh := "卷积阵列的 Tin 是 Tout 或 2·Tout(conv_post_pack 的 Tin / Tout 比只做 1 和 2;档位都是 2 的幂)",
    en := "the conv array's Tin is Tout or 2·Tout (conv_post_pack only handles the ratios 1 and 2; all tiers are powers of two)",
    pred := some pTinRatio,
    theorems := [``Aivado.Dse.choutSplit_fits],
    dseProof := [``Aivado.Dse.mem_tinsOf],
    guards := [g .static "models/premise_check.py", g .dse "models/dse.py tin_range(Dse.tinsOf:Tin ∈ {Tout, 2·Tout})"],
    gap := "2026-12-10 补(前提登记表剩余假设证明):原来 `convSplit_sound` 把 Tin mod Tout = 0 当「结构」假设(档位是 2 的幂,人工审过)" }
]

def allEntries : List Entry := registry ++ registryExtra

/-- DSE 的候选域(`DseCert.regOk`)只看 `registry` 里作用域是 layer:conv 的项(DseCert 不 import 本文件);这里核对补的
    `registryExtra` 里没有 layer:conv 的项,所以它和 models/premises.json(= `allEntries`)的 layer:conv 项是同一组。 -/
theorem registryExtra_no_layerConv : ∀ e ∈ registryExtra, e.scope ≠ "layer:conv" := by decide

/-! ## 2. 补的连接引理(谓词为真 ⇒ 定理的那条假设,写成和定理假设逐字相同的形状) -/

set_option linter.unusedSimpArgs false

/-- conv.acc32 ⇒ `Dse.premOk`(`dse_layer_correct_pc` / `premOk_spec` 的 hok)。原来的 `convAcc_sound` 只给出裸的不等式,
    和定理的假设(一个布尔函数 premOk)对不上;这里把层(部署的形状 `Layer.dep`)和配置变量对上。 -/
theorem convAcc_premOk (env : Env) (h : pConvAcc.eval env = true) (l : Dse.Layer)
    (hkind : (l.dep.kind == .conv || l.dep.kind == .convres || l.dep.kind == .fc) = true)
    (hcin : l.dep.cin = env "cin") (hky : l.dep.kyE = env "ky") (hkx : l.dep.kxE = env "kx") :
    Dse.premOk l (env "tin") = true := by
  obtain ⟨htin, hc, hy, hx, hs⟩ := convAcc_sound env h
  simp only [Dse.premOk, Bool.and_eq_true, decide_eq_true_eq]
  rw [hcin, hky, hkx]
  exact ⟨⟨⟨⟨⟨hkind, htin⟩, hc⟩, hy⟩, hx⟩, hs⟩

/-- 补到 c 的倍数不小于补到 b 的倍数(b 整除 c)。 -/
theorem ceil_mul_le (a b c : Nat) (hb : 0 < b) (hc : 0 < c) (hdiv : c % b = 0) :
    Dse.ceilDiv a b * b ≤ Dse.ceilDiv a c * c := by
  obtain ⟨q, hq⟩ := Nat.dvd_of_mod_eq_zero hdiv
  have hge := Dse.le_ceilDiv_mul a c hc
  have e : Dse.ceilDiv a c * c = (Dse.ceilDiv a c * q) * b := by
    rw [hq, Nat.mul_comm b q, Nat.mul_assoc]
  rw [e] at hge ⊢
  generalize Dse.ceilDiv a c * q = m at hge ⊢
  apply Nat.mul_le_mul_right
  unfold Dse.ceilDiv
  have : (a + b - 1) / b < m + 1 := by
    rw [Nat.div_lt_iff_lt_mul hb, Nat.succ_mul]
    omega
  omega

theorem tinRatio_sound (env : Env) (h : pTinRatio.eval env = true) :
    env "tin" = env "tout" ∨ env "tin" = 2 * env "tout" := by
  simp [pTinRatio, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq] at h
  exact h

/-- conv.acc32 + conv.tin_ratio + conv.wt_group ⇒ `Dse.choutSplit_fits` 的两条假设。
    `choutSplit` 按 Tout 补输入通道、只有一个核尺寸 k;谓词按 Tin 补。Tin 是 Tout 的倍数(conv.tin_ratio)、核是方的时,
    按 Tin 补的一组不小于按 Tout 补的一组,所以谓词蕴含它的假设(反过来不成立,见 `Dse.choutSplit_tin_gap`)。
    `choutSplit`(gen_firmware._chout_split)按 INT8 的字节数切,只用在 INT8 权重上(MobileNetV2 那条固件路径);
    INT4 权重的模型走 split_of(按打包的字节数,`convBatch_fits`),所以这里是 wt_bits = 8 的情形。 -/
theorem convSplit_sound (env : Env) (ha : pConvAcc.eval env = true) (hr : pTinRatio.eval env = true)
    (hw : pConvWtGroup.eval env = true) (hsq : env "ky" = env "kx") (hwb : env "wt_bits" = 8) :
    0 < env "ky" * env "ky" * env "tout" * (Dse.ceilDiv (env "cin") (env "tout") * env "tout") ∧
    env "ky" * env "ky" * env "tout" * (Dse.ceilDiv (env "cin") (env "tout") * env "tout") ≤ env "wt_buf" := by
  obtain ⟨htin, hc, hy, _, _⟩ := convAcc_sound env ha
  have hrat := tinRatio_sound env hr
  have h2 : env "tin" ≤ 2 * env "tout" := by omega
  have htier : env "tin" % env "tout" = 0 := by
    rcases hrat with e | e
    · rw [e]; exact Nat.mod_self _
    · rw [e]; exact Nat.mul_mod_left _ _
  have hg := convWtGroup_sound env hw
  rw [hwb, Nat.mul_div_cancel _ (by decide)] at hg
  have htout : 0 < env "tout" := by omega
  have hmin := ceil_mul_le (env "cin") (env "tout") (env "tin") htout htin htier
  have hpos := Nat.mul_pos (Dse.ceilDiv_pos _ _ hc htout) htout
  refine ⟨Nat.mul_pos (Nat.mul_pos (Nat.mul_pos hy hy) htout) hpos, ?_⟩
  have e : env "ky" * env "kx" * (Dse.ceilDiv (env "cin") (env "tin") * env "tin") * env "tout" =
      env "ky" * env "ky" * env "tout" * (Dse.ceilDiv (env "cin") (env "tin") * env "tin") := by
    rw [hsq]; exact Nat.mul_right_comm _ _ _
  rw [e] at hg
  have := Nat.mul_le_mul_left (env "ky" * env "ky" * env "tout") hmin
  omega

/-- dw.line_stride ⇒ 在配置的行步长上,合并读的地址 = 逐像素的地址(`DwFetch.merged_read_rows` 是按 W·B 写的,
    谓词就是「步长 = Win·每拍字节数」,所以这是一条组合引理:没有假设可消,谓词决定定理用在哪个实例上)。 -/
theorem dwStride_sound (env : Env) (h : pDwStride.eval env = true) (base r k : Nat) :
    DwFetch.mergedAddr base (env "line_stride") (env "lane_bytes") r k =
      DwFetch.pixAddr base (env "line_stride") (env "lane_bytes") (env "win") r k := by
  simp [pDwStride, P.eval, E.eval, v, Nat.beq_eq] at h
  rw [h]
  exact DwFetch.merged_read_rows base (env "lane_bytes") (env "win") r k

/-- mx.kmax + mx.shape ⇒ `mxKmax_widths` 的两条假设(M = KMAX / 1024)。 -/
theorem mxWidths_sound (env : Env) (hk : pMxKmax.eval env = true) (hs : pMxShape.eval env = true) :
    1 ≤ env "kmax" / 1024 ∧ env "k" ≤ 1024 * (env "kmax" / 1024) := by
  obtain ⟨_, _, hle⟩ := mxShape_sound env hs
  simp [pMxKmax, P.eval, E.eval, v, Nat.beq_eq] at hk
  rcases hk with h | h | h | h | h <;> rw [h] at hle ⊢ <;> omega

/-- mx.kmax + mx.shape ⇒ KMAX = 2^kl、kl ≤ 15、K ≤ 2^kl(`mxKmax_nb` 的两条假设,同一个 kl)。 -/
theorem mxNb_sound (env : Env) (hk : pMxKmax.eval env = true) (hs : pMxShape.eval env = true) :
    ∃ kl, 11 ≤ kl ∧ kl ≤ 15 ∧ env "kmax" = 2 ^ kl ∧ env "k" ≤ 2 ^ kl := by
  obtain ⟨kl, h1, h2, h3⟩ := mxKmax_sound env hk
  obtain ⟨_, _, hle⟩ := mxShape_sound env hs
  exact ⟨kl, h1, h2, h3, h3 ▸ hle⟩

/-- mx.kmax + mx.shape ⇒ 一行的块和不超过 1024 个(`mxKmax_acc_fits_48` 的 ps.length ≤ 1024;块数 = K/32)。 -/
theorem mxBlocks_sound (env : Env) (hk : pMxKmax.eval env = true) (hs : pMxShape.eval env = true)
    (ps : List Int) (hlen : ps.length = env "k" / 32) : ps.length ≤ 1024 := by
  obtain ⟨kl, _, h2, _, h4⟩ := mxNb_sound env hk hs
  rw [hlen]
  exact mxKmax_nb kl (env "k") h2 h4

/-- mx.rows + mx.shape ⇒ `MxGroup.WC.Ok`(R > 0、输出拍数 OB = N/16 > 0)。token 数是 mx_fsm 锁存的 `cfg_nt = ntReg NT`,
    恒 > 0(`MxGroup.ntReg_pos`;2026-12-10 以前这一条是「结构」假设 0 < c.nt)。对 NT > 0,`ntReg NT = NT`,所以这个实例
    覆盖每一个正的 token 数。 -/
theorem mxWc_ok (env : Env) (hr : pMxRows.eval env = true) (hs : pMxShape.eval env = true) (c : MxGroup.WC) (NT : Nat)
    (hR : c.R = env "mx_rows") (hOB : c.OB = env "n" / 16) : ({ c with nt := MxGroup.ntReg NT } : MxGroup.WC).Ok := by
  have := mxRows_sound env hr
  simp [pMxShape, ands, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq] at hs
  refine ⟨?_, MxGroup.ntReg_pos NT, ?_⟩ <;> dsimp only <;> omega

/-- gemm.shape_nonzero ⇒ `GemmSched.Cfg.Ok`(c.T = Tout、c.M = act_per_wt·m、c.K = ⌈k/T⌉、c.N = ⌈n/T⌉)。 -/
theorem gemmShape_ok (env : Env) (h : pGemmShape.eval env = true) (c : GemmSched.Cfg) (hT : c.T = env "t")
    (hM : c.M = env "apw" * env "m") (hK : c.K = Dse.ceilDiv (env "k") (env "t"))
    (hN : c.N = Dse.ceilDiv (env "n") (env "t")) : c.Ok := by
  simp [pGemmShape, ands, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq] at h
  obtain ⟨ht, hm, ha, hk, hn⟩ := h
  exact ⟨by omega, by rw [hM]; exact Nat.mul_pos ha hm, by rw [hK]; exact Dse.ceilDiv_pos _ _ hk ht,
    by rw [hN]; exact Dse.ceilDiv_pos _ _ hn ht⟩

/-- gemm.act_capacity ⇒ 激活读循环的 DAT BUF 地址落在缓存里(组合 `GemmSched.dat_addr_lt`:定理给 k·M + m < K·M,
    谓词给 K·M ≤ 缓存行数)。原来这一项没有连接引理:定理没有容量假设,谓词无处可接。 -/
theorem gemmAct_sound (env : Env) (h : pGemmAct.eval env = true) (c : GemmSched.Cfg) (hok : c.Ok)
    (hK : c.K = Dse.ceilDiv (env "k") (env "t")) (hM : c.M = env "apw" * env "m")
    (s : GemmSched.DS) (hi : GemmSched.DInv c s) : GemmSched.datAddr c s < env "act_rows" := by
  have hlt := GemmSched.dat_addr_lt c hok s hi
  simp [pGemmAct, P.eval, E.eval, v, Nat.ble_eq, Nat.beq_eq] at h
  rw [hK, hM, ← Nat.mul_assoc] at hlt
  omega

/-- nest.nonzero ⇒ `DmaNest.Pos`(每一层的次数 ≥ 最小值 cnt_min > 0)。 -/
theorem nestPos_list (env : Env) (h : pNestPos.eval env = true) (ls : List DmaNest.Lv)
    (hmin : ∀ l ∈ ls, env "cnt_min" ≤ l.1) : DmaNest.Pos ls := by
  have h0 := nestPos_sound env h
  induction ls with
  | nil => trivial
  | cons a t ih =>
    obtain ⟨r, x⟩ := a
    have hr := hmin (r, x) (List.mem_cons_self ..)
    exact ⟨by simp only at hr; omega, ih (fun l hl => hmin l (List.mem_cons_of_mem _ hl))⟩

/-- 按位或里的每一个数,低 5 位都是 0。 -/
theorem or_low_zero (b x : Nat) (hb : b ||| x = x) (hx : x % 32 = 0) : b % 32 = 0 := by
  apply Nat.eq_of_testBit_eq
  intro i
  have h32 : (32 : Nat) = 2 ^ 5 := rfl
  rw [h32, Nat.testBit_mod_two_pow, Nat.zero_testBit]
  by_cases hi : i < 5
  · have e1 := congrArg (Nat.testBit · i) hb
    simp only [Nat.testBit_or] at e1
    have e2 := congrArg (Nat.testBit · i) hx
    simp only [h32, Nat.testBit_mod_two_pow, Nat.zero_testBit, hi, decide_true, Bool.true_and] at e2
    rw [e2] at e1
    simp only [Bool.or_false] at e1
    simp [hi, e1]
  · simp [hi]

/-- mx.align ⇒ MX 的每一个读地址(某个基址 + i·某个步长,基址和步长都并在 addr_or 里)按 32 字节对齐
    (`MxRd.bursts_no_cross` 的 ha)。原来的 `mxAlign_sound` 只说 addr_or 本身对齐。 -/
theorem mxAlign_addr (env : Env) (h : pMxAlign.eval env = true) (b s i : Nat)
    (hb : b ||| env "addr_or" = env "addr_or") (hs : s ||| env "addr_or" = env "addr_or") :
    (b + i * s) % 32 = 0 := by
  have hx := (mxAlign_sound env h).1
  have h1 := or_low_zero b _ hb hx
  have h2 := or_low_zero s _ hs hx
  rw [Nat.add_mod, Nat.mul_mod, h1, h2]
  simp

/-- mx.align ⇒ 512 位读口时权重读地址(权重基址 + 整 64 字节拍)按 64 字节对齐(`Rd2Path.mx_no_cross` 的 ha)。 -/
theorem mxAlign_wt512 (env : Env) (h : pMxAlign.eval env = true) (hr : env "rd512" = 1) (j : Nat) :
    (env "wt_base" + 64 * j) % 64 = 0 := by
  have := (mxAlign_sound env h).2 hr
  omega

/-- 桥引理(DSE ⇒ 谓词):`Dse.tinsOf_legal` 给出的 t ≤ ti ≤ 2·t 就是 `conv.tin_range` 的谓词(Tout = t、Tin = ti)。 -/
theorem tinRange_of_dse (env : Env) (t ti : Nat) (ht : env "tout" = t) (hi : env "tin" = ti)
    (h1 : t ≤ ti) (h2 : ti ≤ 2 * t) : pTinRange.eval env = true := by
  simp [pTinRange, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq]
  omega

/-- 桥引理(DSE ⇒ 谓词):`Dse.mem_tinsOf` 给出的 ti = t ∨ ti = 2·t 就是 `conv.tin_ratio` 的谓词。 -/
theorem tinRatio_of_dse (env : Env) (t ti : Nat) (ht : env "tout" = t) (hi : env "tin" = ti)
    (h : ti = t ∨ ti = 2 * t) : pTinRatio.eval env = true := by
  simp [pTinRatio, P.eval, E.eval, v, n, Nat.ble_eq, Nat.beq_eq]
  omega

/-! ## 3. 分类表 -/

/-- 一条假设由谁消掉。 -/
inductive H where
  | lemma (l : Lean.Name) (j : Nat)                  -- 连接引理结论的第 j 个合取项(isDefEq 核对)
  | thm (t : Lean.Name) (j : Nat) (why : String)     -- 库里另一条定理结论的第 j 个合取项(isDefEq 核对;它的假设也要归类)
  | entry (id : String) (why : String)               -- 没有静态谓词的登记项
  | pred (id : String)                               -- (只用于引理)这一项登记的谓词求值为真
  | bind (why : String)                              -- (只用于引理)定理参数 ↔ 配置变量的对应
  | quant (why : String)
  | scope (why : String)
  | struct (why : String) (refs : List Lean.Name := [])
  | env (why : String)
  | trust (why : String)
  deriving Inhabited

def H.cls : H → String
  | .lemma .. => "lemma" | .thm .. => "theorem" | .entry .. => "entry" | .pred .. => "pred" | .bind .. => "bind"
  | .quant .. => "quant" | .scope .. => "scope" | .struct .. => "struct" | .env .. => "env" | .trust .. => "trust"

def H.ref : H → String
  | .lemma l _ => l.toString | .thm t _ _ => t.toString | .entry i _ => i | .pred i => i
  | .struct _ rs => ", ".intercalate (rs.map (·.toString)) | _ => ""

def H.why : H → String
  | .thm _ _ w | .entry _ w | .bind w | .quant w | .scope w | .struct w _ | .env w | .trust w => w
  | _ => ""

def H.conj : H → Option Nat
  | .lemma _ j | .thm _ j _ => some j
  | _ => none

/-- 被保护定理(以及 thm 引进来的定理):每个 Prop binder 按位置一条。 -/
def hypTable : List (Lean.Name × List H) := [
  (``Aivado.Dse.bus_ok, [
    .scope "定理只讲资源不超过 ZCU102 的板子(LUT ≤ 274080)",
    .scope "定理只讲资源不超过 ZCU102 的板子(DSP ≤ 2520)",
    .lemma ``tinRange_sound 0,
    .scope "定理讲的是 DSE 在预算内选出的配置(Dse.fits);跳过 DSE 的手工画布不在它的范围里,读口那条由 array.read_half 单独查"]),
  (``Aivado.Dse.socLut_big, [
    .scope "成本模型的这一段只讲 Tout ≥ 64 的档(更小的档走另一段公式)",
    .lemma ``tinRange_sound 0]),
  (``Aivado.rzd_split_sum, []),
  (``Aivado.rzd_split_fits, [.quant "∀ c ∈ rzdSplit n:拆出来的每一段"]),
  (``Aivado.rzd_split_dvd, [
    .lemma ``readSplit_ratio 0,
    .thm ``Nat.mul_mod_left 0 "n = (len+1)·R:一笔宽突发降宽后的窄拍数是 R 的倍数",
    .quant "∀ c ∈ rzdSplit n:拆出来的每一段"]),
  (``Aivado.Dse.dse_layer_correct_pc, [
    .lemma ``convAcc_premOk 0,
    .quant "p < N:一组里的第 p 个像素",
    .entry "conv.pad_zero" "补齐的输入通道贡献 0:打包补零",
    .thm ``Aivado.i8_tensor_codes 0 "输入张量是 8 位码按补码读出的整数(i8v),INT8",
    .thm ``Aivado.i8_tensor_codes 1 "权重张量是 8 位码按补码读出的整数(i8v),INT8"]),
  (``Aivado.i8_tensor_codes, []),
  (``Aivado.Dse.premOk_spec, [.lemma ``convAcc_premOk 0]),
  (``Aivado.Dse.convBatch_fits, [.lemma ``convWtGroup_sound 0]),
  (``Aivado.Dse.choutSplit_fits, [.lemma ``convSplit_sound 0, .lemma ``convSplit_sound 1]),
  (``Aivado.dw_acc_fits32, [
    .lemma ``dwKernel_sound 0,
    .thm ``Aivado.i8_window_codes 0 "∀ k < K·K:窗口里每个激活是 8 位码按补码读出的整数(i8v),INT8",
    .thm ``Aivado.i8_window_codes 1 "∀ k < K·K:每个权重是 8 位码按补码读出的整数(i8v),INT8"]),
  (``Aivado.i8_window_codes, []),
  (``DwFetch.merged_read_rows, []),
  (``Aivado.mxKmax_M_range, [.lemma ``mxKmax_sound 0, .lemma ``mxKmax_sound 1]),
  (``Aivado.mxKmax_widths, [.lemma ``mxWidths_sound 0, .lemma ``mxWidths_sound 1]),
  (``Aivado.mxKmax_acc_fits_48, [
    .thm ``Aivado.mx_blockSums_abs 1 "块和就是 MX 档算的块和(mxBlkSum:32 个权重码译码 × 32 个 MXINT8 激活码),|P_b| ≤ 2^19",
    .lemma ``mxBlocks_sound 0]),
  (``Aivado.mx_blockSums_abs, []),
  (``Aivado.mxM5_acc_fits_64, [
    .thm ``Aivado.fmt_block_P_fits 0 "E5M2 一块 32 个乘积之和 |P| < 2^44",
    .lemma ``mxE5m2_blocks 0]),
  (``Aivado.fmt_block_P_fits, [
    .thm ``Aivado.fmt_block_decoded 0 "一块是 fmt_block_mac 口上的 32 个元素码译出来的(fmtBlockW)",
    .thm ``Aivado.fmt_block_decoded 1 "译码后的权重元素在格式的最大值以内(fmt_range_bits:逐码证的 fmt_*_range)",
    .thm ``Aivado.fmt_block_decoded 2 "激活是 32 个 MXINT8 码(8 位补码)的整数值(fmtBlockA),|qa| ≤ 128"]),
  (``Aivado.fmt_block_decoded, []),
  (``Aivado.MxGroup.seg_run_rank, [
    .lemma ``mxRows_sound 0,
    .thm ``Aivado.MxGroup.ntReg_pos 0 "token 数是 mx_fsm 锁存的 cfg_nt = ntReg NT(NT = 0 钳成 1),恒 > 0",
    .quant "i < aTotal:从起跑起的第 i 段"]),
  (``Aivado.MxGroup.ntReg_pos, []),
  (``Aivado.MxGroup.w_run_rank, [.lemma ``mxWc_ok 0, .quant "i < wTotal:从起跑起的第 i 次写"]),
  (``Aivado.mxKmax_nb, [.lemma ``mxNb_sound 1, .lemma ``mxNb_sound 3]),
  (``Aivado.mxF8_row_beats, [.lemma ``mxShape_sound 0, .lemma ``mxShape_sound 1]),
  (``Aivado.GemmSched.wt_addr_lt_depth, [
    .thm ``Aivado.GemmSched.wt_run_rank 0 "权重读循环从起跑起第 i 次握手的状态满足不变式(wInv_init + wt_inv_step 的归纳,数到最后一次握手)",
    .lemma ``gemmWt_sound 0]),
  (``Aivado.GemmSched.wt_run_rank, [.lemma ``gemmShape_ok 0, .quant "i < wtTotal:第 i 次握手"]),
  (``Aivado.GemmSched.dat_addr_lt, [
    .lemma ``gemmShape_ok 0,
    .thm ``Aivado.GemmSched.dat_run_rank 0 "激活读循环从起跑起第 i 次握手的状态满足不变式"]),
  (``Aivado.GemmSched.dat_run_rank, [.lemma ``gemmShape_ok 0, .quant "i < datTotal:第 i 次握手"]),
  (``Aivado.GemmSched.dat_run_last, [.lemma ``gemmShape_ok 0]),
  (``DmaNest.nest_run_rank, [.lemma ``nestPos_list 0, .quant "i < tot:第 i 个地址"]),
  (``DmaNest.nest_run_last, [.lemma ``nestPos_list 0, .quant "i < tot:第 i 个地址"]),
  (``MxRd.bursts_no_cross, [.lemma ``mxAlign_addr 0, .quant "∀ p ∈ bursts:切出来的每一笔突发"]),
  (``Rd2Path.mx_no_cross, [
    .lemma ``mxAlign_wt512 0,
    .trust "一笔的拍数不超过到 4 KB 页尾的拍数:RTL(mx_dma_rd 的 512 位切法)这样算,co-sim 监视器 lean_mxrd_monitor 逐笔核对"]),
  (``Aivado.fifo_never_overflows, [.entry "mcif.credit" "credit 上限 C ≤ 回读 FIFO 深度 D(TOP_defines.vh 的常数)"]),
  (``Aivado.credit_returns, [
    .struct "放行到写 FIFO 的延迟 L > 0(MCIF 的流水级数,常数)",
    .struct "credit 上限 C > 0(MCIF_RD_CREDIT_NUM = AXI_BURST_LEN 或 2 倍)",
    .entry "mcif.credit" "C ≤ D",
    .env "下游连续 L+1 拍取数(活性:消费者最终会取走数据)"]),
  (``Aivado.xw_fixed_no_lost, []),
  (``Aivado.xr_r_route, []),
  (``CsrBerr.run_exact, [.scope "定理讲一次运行(从起跑到下一次起跑之间);新的起跑按设计清 berr"]),
  (``CsrBerr.owner_gets_error, [
    .scope "出错的那一拍不是起跑拍",
    .scope "情形:这一拍出错了",
    .scope "之后到观察点之间没有新的起跑(一次运行之内)"]),
  (``Nat.mul_mod_left, [])
]

/-- 钉住的实例:定理的这些变量在匹配之后必须正好是 env "<配置变量>"(防止「换一个实例也能对上」:
    例如 `socLut_big` 的 t ≤ tin 也能用 tinRange_sound 的第二个合取项对上 —— 那是 t := Tin、tin := 2·Tout,不是要的实例)。 -/
def pinTable : List (Lean.Name × List (String × String)) := [
  (``Aivado.Dse.bus_ok, [("t", "tout"), ("tin", "tin")]),
  (``Aivado.Dse.socLut_big, [("t", "tout"), ("tin", "tin")]),
  (``Aivado.Dse.dse_layer_correct_pc, [("tin", "tin")]),
  (``Aivado.Dse.premOk_spec, [("tin", "tin")]),
  (``Aivado.Dse.convBatch_fits, [("buf", "wt_buf")]),
  (``Aivado.Dse.choutSplit_fits, [("cin", "cin"), ("k", "ky"), ("tout", "tout"), ("cache", "wt_buf")]),
  (``Aivado.dw_acc_fits32, [("K", "ky")]),
  (``Aivado.mxKmax_widths, [("K", "k")]),
  (``Aivado.mxKmax_nb, [("K", "k")]),
  (``Aivado.mxF8_row_beats, [("K", "k")]),
  (``Aivado.MxGroup.seg_run_rank, [("R", "mx_rows")]),
  (``Aivado.GemmSched.wt_addr_lt_depth, [("D", "wt_rows")])
]

/-- 连接引理:每个 Prop binder 按位置一条。 -/
def lemmaTable : List (Lean.Name × List H) := [
  (``tinRange_sound, [.pred "conv.tin_range"]),
  (``readSplit_ratio, [
    .pred "array.read_half",
    .bind "pw 按精度取 4(INT8)/ 8(FP16):premise_check.ARRAY_PW 和 Dse.minDramDw 同一张表",
    .bind "R 的定义:DRAM_DW·R = 算子口位宽"]),
  (``readSplit_burst, [
    .pred "array.read_half",
    .bind "pw 按精度取 4(INT8)/ 8(FP16)",
    .bind "R 的定义:DRAM_DW·R = 算子口位宽"]),
  (``convAcc_premOk, [
    .pred "conv.acc32",
    .bind "layer:conv 的环境只给 conv / convres / fc 层建(premise_check.layer_envs)",
    .bind "cin = 部署形状的 CHin(premise_check._deployed ≡ Dse.Layer.dep,check_all 的 dse-lean 逐项比对 Python 和 Lean)",
    .bind "ky = 部署形状的核高(fc 为 1)",
    .bind "kx = 部署形状的核宽(fc 为 1)"]),
  (``convWtGroup_sound, [.pred "conv.wt_group"]),
  (``convSplit_sound, [
    .pred "conv.acc32", .pred "conv.tin_ratio", .pred "conv.wt_group",
    .struct ("方核:固件生成器的层格式只有一个核尺寸 k(models/gen_firmware.py split_of(cin, cout, k)),非方核写不进去。" ++
      "不写成 layer:conv 的谓词:DSE / CLI 按设计接受非方核(scripts/test_cli_errors.py net-w3-both-directions),谓词会让 DSE 拒绝它们"),
    .scope "情形:INT8 权重(_chout_split 按 INT8 字节切,只在 INT8 的 MobileNetV2 固件路径上用;INT4 权重走 split_of / convBatch_fits)"]),
  (``dwKernel_sound, [.pred "dw.kernel"]),
  (``dwStride_sound, [.pred "dw.line_stride"]),
  (``mxKmax_sound, [.pred "mx.kmax"]),
  (``mxWidths_sound, [.pred "mx.kmax", .pred "mx.shape"]),
  (``mxNb_sound, [.pred "mx.kmax", .pred "mx.shape"]),
  (``mxBlocks_sound, [
    .pred "mx.kmax", .pred "mx.shape",
    .bind "累加器每 32 个元素加一个块和:一行 K/32 个块和(Mx.lean 的 mxAcc 按块折叠)"]),
  (``mxShape_sound, [.pred "mx.shape"]),
  (``mxE5m2_blocks, [.pred "mx.e5m2_kmax", .pred "mx.shape", .scope "情形:编进了 MXFP8 E5M2"]),
  (``mxRows_sound, [.pred "mx.rows"]),
  (``mxWc_ok, [
    .pred "mx.rows", .pred "mx.shape",
    .bind "R = MX_ROWS(mx_post 的行数参数)",
    .bind "OB = N/16:每个 token 的输出拍数(一拍 16 路)"]),
  (``gemmWt_sound, [
    .pred "gemm.wt_capacity",
    .bind "c.N = ⌈n/T⌉(n 组数)", .bind "c.K = ⌈k/T⌉(k 组数)", .bind "c.T = Tout"]),
  (``gemmShape_ok, [
    .pred "gemm.shape_nonzero",
    .bind "c.T = Tout", .bind "c.M = act_per_wt·m(一批的激活行数;gemm_csr.v 起跑检查的同一个式子)",
    .bind "c.K = ⌈k/T⌉", .bind "c.N = ⌈n/T⌉"]),
  (``gemmAct_sound, [
    .pred "gemm.act_capacity",
    .lemma ``gemmShape_ok 0,
    .bind "c.K = ⌈k/T⌉", .bind "c.M = act_per_wt·m",
    .thm ``Aivado.GemmSched.dat_run_rank 0 "激活读循环可达状态的不变式"]),
  (``nestPos_list, [
    .pred "nest.nonzero",
    .bind "cnt_min 是各层次数的最小值(这个变量的定义)"]),
  (``mxAlign_addr, [
    .pred "mx.align",
    .bind "addr_or 是这次调用所有基址和步长的按位或(变量的定义;起跑检查 cfg_bad_al 对同一组寄存器的低位求或)",
    .bind "同上:步长也并在 addr_or 里"]),
  (``mxAlign_wt512, [.pred "mx.align", .scope "情形:编进了 512 位读口(ACC_MX_RD512)"])
]

/-- DSE 一侧(`Entry.dseProof`)的定理:每条 Prop 假设按位置一条。 -/
def dseHypTable : List (Lean.Name × List H) := [
  (``Aivado.Dse.tinsOf_legal, [.scope "ti 是 DSE 给 Tout = t 枚举的 Tin 档(tinsOf);定理讲的就是 DSE 的输出"]),
  (``Aivado.Dse.mem_tinsOf, [.scope "ti 是 DSE 给 Tout = t 枚举的 Tin 档(tinsOf);定理讲的就是 DSE 的输出"]),
  (``Aivado.DseRd.unified2_premise, [.scope "x 是 DSE 两段选择 unified2 的输出;定理讲的就是 DSE 的输出"]),
  (``Aivado.DseRd.tableSelect_spec, [.scope "r 是表驱动选择 tableSelect(= dse_to_build.pick_rd 那一段)的输出"])
]

/-- 桥引理:(引理, 它接的 dseProof 定理, 引理的每条 Prop 假设)。引理的结论必须逐字是那一项谓词求值为真。 -/
def bridgeTable : List (Lean.Name × Lean.Name × List H) := [
  (``tinRange_of_dse, ``Aivado.Dse.tinsOf_legal, [
    .bind "Tout = DSE 枚举时的 t", .bind "Tin = DSE 给出的 ti",
    .thm ``Aivado.Dse.tinsOf_legal 0 "t ≤ ti", .thm ``Aivado.Dse.tinsOf_legal 1 "ti ≤ 2·t"]),
  (``tinRatio_of_dse, ``Aivado.Dse.mem_tinsOf, [
    .bind "Tout = DSE 枚举时的 t", .bind "Tin = DSE 给出的 ti",
    .thm ``Aivado.Dse.mem_tinsOf 0 "ti = t ∨ ti = 2·t"]),
  (``splitOk_pReadSplit, ``Aivado.DseRd.unified2_premise, [
    .bind "pw 按精度取 4(INT8)/ 8(FP16)", .bind "Tout = DSE 选的档",
    .bind "DRAM_DW = min(平台读通路, 256)(SoC 侧的 DRAM 位宽,DseRd.socDw)",
    .thm ``Aivado.DseRd.unified2_premise 0 "选出来的读通路 splitOk"]),
  (``splitOk_pReadSplit, ``Aivado.DseRd.tableSelect_spec, [
    .bind "pw 按精度取 4(INT8)/ 8(FP16)", .bind "Tout = 表里那一条的档",
    .bind "DRAM_DW = min(平台读通路, 256)",
    .thm ``Aivado.DseRd.tableSelect_spec 2 "表驱动选出来的读通路 splitOk"])
]

/-- 信任边界:合同里每个工程都列的「没有证明的环节」(不随设计变,所以写在这里而不是 Python 里)。 -/
def trustBoundary : List (String × String × String) := [
  ("lean_rtl", "Lean 模型 ≡ RTL 没有证明:每个算子用 Lean 生成的向量对拍 RTL,另有 bind 到 RTL 的监视器逐拍核对",
   "Lean model ≡ RTL is not proved: each operator is co-simulated against Lean-generated vectors, and bind-attached monitors check the RTL cycle by cycle"),
  ("py_params", "Python 侧取参数(premise_check 的环境构造、DSE 的 Python 实现)是测试过的,不是证明:check_all 的 dse-lean 逐项比对 Python 和 Lean,premises 一项测反例配置",
   "Python parameter extraction (premise_check's environment construction, the DSE's Python implementation) is tested, not proved: check_all's dse-lean compares Python with Lean item by item, the premises item tests counterexample configurations"),
  ("toolchain", "综合 / 实现工具(Vivado)保持 RTL 的语义:厂商工具,不在本仓库的证明里",
   "synthesis / implementation (Vivado) preserves the RTL semantics: a vendor tool, outside this repository's proofs"),
  ("platform", "PS / DDR / AXI 互联按 AXI 协议工作(总线错误由 bus.berr 上报,不是证明)",
   "the PS / DDR / AXI interconnect follows the AXI protocol (bus errors are reported via bus.berr, not proved away)")
]

/-! ## 4. 检查器(`#check_premise_cover`) -/

open Lean Meta Elab Command

/-- 从 `registry` / `registryExtra` 的定义里读出每一项的 id 和谓词常量名(不手抄:直接走定义的 Expr)。 -/
partial def collectEntries (e : Expr) (acc : Array (String × Option Name)) : Array (String × Option Name) :=
  if e.isAppOfArity ``Entry.mk 10 then
    let args := e.getAppArgs
    let id := match args[0]!.consumeMData with | .lit (.strVal s) => s | _ => "?"
    let pr := args[4]!.consumeMData
    let pc := if pr.isAppOfArity ``Option.some 2 then pr.appArg!.consumeMData.constName? else none
    acc.push (id, pc)
  else match e with
    | .app f a => collectEntries a (collectEntries f acc)
    | .mdata _ b => collectEntries b acc
    | .lam _ t b _ => collectEntries b (collectEntries t acc)
    | .letE _ t v b _ => collectEntries b (collectEntries v (collectEntries t acc))
    | _ => acc

/-- 合取项:A ∧ B 拍平,∃ x, P x 用一个新元变量当见证打开。 -/
partial def conjuncts (e : Expr) (ws : Array Expr) : MetaM (Array Expr × Array Expr) := do
  let e ← instantiateMVars e
  match e.getAppFnArgs with
  | (``And, #[a, b]) =>
    let (l, ws) ← conjuncts a ws
    let (r, ws) ← conjuncts b ws
    return (l ++ r, ws)
  | (``Exists, #[ty, f]) =>
    let w ← mkFreshExprMVar ty
    conjuncts (f.beta #[w]) (ws.push w)
  | _ => return (#[e], ws)

def binderNames : Expr → List Name
  | .forallE nm _ b _ => nm :: binderNames b
  | .mdata _ b => binderNames b
  | _ => []

def trimWs (s : String) : String :=
  String.ofList ((s.toList.dropWhile Char.isWhitespace).reverse.dropWhile Char.isWhitespace).reverse

def oneLine (s : String) : String :=
  " ".intercalate ((s.splitOn "\n").map trimWs |>.filter (· ≠ ""))

/-- 一个常量类型里的 Prop binder:(位置, binder 名, 打印出来的类型)。 -/
def propHyps (nm : Name) : MetaM (Array (Nat × String × String)) := do
  let ci ← getConstInfo nm
  let names := binderNames ci.type
  forallTelescope ci.type fun xs _ => do
    let mut out := #[]
    for i in [:xs.size] do
      let t ← inferType xs[i]!
      if ← isProp t then
        let s := oneLine (toString (← ppExpr t))
        out := out.push (i, (names.getD i Name.anonymous).eraseMacroScopes.toString, s)
    return out

structure Inst where
  conj : Array Expr
  keep : Array Expr          -- env 元变量和 ∃ 见证:匹配之后必须仍是元变量

/-- 定理 / 引理一个实例:∀ 全换成元变量,结论拍成合取项。 -/
def instOf (nm : Name) : MetaM Inst := do
  let c ← mkConstWithFreshMVarLevels nm
  let (ys, _, body) ← forallMetaTelescope (← inferType c)
  let (cs, ws) ← conjuncts body #[]
  let mut keep := ws
  for y in ys do
    if (← inferType y).isConstOf ``Aivado.Premise.Env then keep := keep.push y
  return ⟨cs, keep⟩

/-- 在一个定理(或引理)的元变量实例里,逐条核对 lemma / thm 类的假设。返回错误。 -/
def matchRow (owner : Name) (row : List H) (predOf : String → Option Name) (isLemmaRow : Bool)
    (pins : List (String × String) := []) : MetaM (Array String) := do
  let c ← mkConstWithFreshMVarLevels owner
  let (xs, _, _) ← forallMetaTelescope (← inferType c)
  let names := binderNames (← getConstInfo owner).type
  let mut hyps := #[]
  for x in xs do
    let t ← inferType x
    if ← isProp t then hyps := hyps.push t
  if hyps.size != row.length then
    return #[s!"{owner}: {hyps.size} 条假设,表里写了 {row.length} 条"]
  let mut errs := #[]
  let mut cache : Std.HashMap Name Inst := {}
  let mut guards : Array (Expr × Expr) := #[]     -- quant 类:(被守卫的变量, 假设),全部匹配完之后核对
  for (t, hcls) in hyps.toList.zip row do
    let t ← instantiateMVars t
    match hcls with
    | .lemma l j | .thm l j _ =>
      let inst ← match cache.get? l with
        | some i => pure i
        | none => do
          let i ← instOf l
          pure i
      cache := cache.insert l inst
      if h : j < inst.conj.size then
        if ← isDefEq t inst.conj[j] then
          for k in inst.keep do
            unless (← instantiateMVars k).isMVar do
              errs := errs.push s!"{owner}: 用 {l} 消假设时把引理的配置环境 / 见证特化成了 {← ppExpr (← instantiateMVars k)}"
        else
          errs := errs.push s!"{owner}: 假设 `{← ppExpr t}` 和 {l} 的第 {j} 个合取项 `{← ppExpr inst.conj[j]}` 不是同一个命题"
      else
        errs := errs.push s!"{owner}: {l} 的结论只有 {inst.conj.size} 个合取项"
    | .pred id =>
      if !isLemmaRow then errs := errs.push s!"{owner}: pred 只用于连接引理"
      match predOf id with
      | none => errs := errs.push s!"{owner}: 登记表里没有带谓词的项 {id}"
      | some pc =>
        let ok := t.isAppOfArity ``Eq 3 && t.appArg!.isConstOf ``Bool.true &&
          (t.getArg! 1).isAppOfArity ``Aivado.Premise.P.eval 2 && (t.getArg! 1).appArg!.isConstOf pc
        unless ok do errs := errs.push s!"{owner}: 假设 `{← ppExpr t}` 不是 {id} 的谓词 {pc} 求值为真"
    | .bind _ => if !isLemmaRow then errs := errs.push s!"{owner}: bind 只用于连接引理"
    | .quant _ =>
      if t.isAppOfArity ``Membership.mem 5 then guards := guards.push (t.appArg!, t)
      else if t.isAppOfArity ``LT.lt 4 || t.isAppOfArity ``LE.le 4 then guards := guards.push (t.getArg! 2, t)
      else errs := errs.push s!"{owner}: quant 类的假设应是 x ∈ S / i < n 的守卫,这里是 `{← ppExpr t}`"
    | _ => pure ()
  -- 钉住的实例:定理的这个变量必须被实例化成 env "<配置变量>"(不是别的式子、不是别的变量)
  for (bn, var) in pins do
    match names.findIdx? (fun nm => nm.eraseMacroScopes.toString == bn) with
    | none => errs := errs.push s!"{owner}: 没有叫 {bn} 的变量(pinTable)"
    | some k =>
      let e ← instantiateMVars xs[k]!
      let ok := e.isApp && e.appFn!.isMVar && e.appArg! == mkStrLit var
      unless ok do errs := errs.push s!"{owner}: 变量 {bn} 应实例化成 env \"{var}\",实际是 `{← ppExpr e}`"
  -- quant 类不靠人审(2026-12-10):被守卫的必须是这条定理自己的一个 ∀ 变量(不是配置变量、不是别的式子),
  -- 而且所有匹配、钉住都做完之后仍然自由 —— 即这条假设只是结论 ∀ x, x ∈ S → … 的定义域,不是对设计的要求
  for (gv, t) in guards do
    let gv ← instantiateMVars gv
    unless gv.isMVar && xs.contains gv && !(← isProp (← inferType gv)) do
      errs := errs.push s!"{owner}: quant 类的假设 `{← ppExpr (← instantiateMVars t)}` 守卫的不是定理自己的一个自由变量"
  return errs

/-- 一张登记表和它的分类表(检查器 / 生成器的输入)。Aivado 的是 `aivadoSpec`;第二个生成器(`SecondGen/`)另给一份,
    同一个检查器、同一个生成器(2026-12-10,改进清单第 57 条:把方法搬到 hls4ml 时加的参数化,Aivado 的输出逐字节不变)。 -/
structure CoverSpec where
  entryDecls : List Lean.Name                              -- 从这些定义的 Expr 里读每一项的谓词常量
  entries : List Entry
  hypTable : List (Lean.Name × List H)
  pinTable : List (Lean.Name × List (String × String))
  lemmaTable : List (Lean.Name × List H)
  dseHypTable : List (Lean.Name × List H)
  bridgeTable : List (Lean.Name × Lean.Name × List H)
  trustBoundary : List (String × String × String)
  generator : String

def aivadoSpec : CoverSpec where
  entryDecls := [``registry, ``registryExtra]
  entries := allEntries
  hypTable := hypTable
  pinTable := pinTable
  lemmaTable := lemmaTable
  dseHypTable := dseHypTable
  bridgeTable := bridgeTable
  trustBoundary := trustBoundary
  generator := "formal/AivadoFormal/PremiseCover.lean (lake exe premises --cover); do not edit"

/-- 整套检查 + 生成报告 JSON,对一张登记表(`CoverSpec`)做。返回 (错误, JSON)。 -/
def coverCheckWith (sp : CoverSpec) : MetaM (Array String × String) := do
  let mut errs : Array String := #[]
  -- 登记项的 id → 谓词常量(从定义的 Expr 里读)
  let mut ents : Array (String × Option Name) := #[]
  for d in sp.entryDecls do
    let some val := (← getConstInfo d).value? | throwError "{d} 没有定义体"
    ents := collectEntries val ents
  if ents.size != sp.entries.length then
    errs := errs.push s!"从定义里读出 {ents.size} 项,sp.entries 有 {sp.entries.length} 项"
  for (e, (id, _)) in sp.entries.zip ents.toList do
    if e.id != id then errs := errs.push s!"登记项次序对不上:{e.id} / {id}"
  let predOf : String → Option Name := fun id => (ents.find? (·.1 == id)).bind (·.2)
  -- 被保护的定理:登记表里的全部 + thm 引进来的(闭包)
  let tbl := sp.hypTable
  let mut prot : Array Name := #[]
  for e in sp.entries do
    for t in e.theorems do
      unless prot.contains t do prot := prot.push t
  let mut i := 0
  while i < prot.size do
    let t := prot[i]!
    match tbl.find? (·.1 == t) with
    | none => errs := errs.push s!"定理 {t} 没有归类(sp.hypTable 里没有这一行)"
    | some (_, row) =>
      for hh in row do
        if let .thm t' _ _ := hh then
          unless prot.contains t' do prot := prot.push t'
    i := i + 1
  for (t, _) in tbl do
    unless prot.contains t do errs := errs.push s!"sp.hypTable 里的 {t} 不是任何登记项的定理,也没被 thm 引用(过时的一行)"
  for (t, _) in sp.pinTable do
    unless prot.contains t do errs := errs.push s!"sp.pinTable 里的 {t} 不是被检查的定理"
  let lemmaNames := sp.lemmaTable.map (·.1)
  -- 逐行核对
  for (t, row) in tbl do
    if prot.contains t then
      for hh in row do
        match hh with
        | .lemma l _ => unless lemmaNames.contains l do errs := errs.push s!"{t}: {l} 不在连接引理表里"
        | .entry id _ =>
          match sp.entries.find? (·.id == id) with
          | none => errs := errs.push s!"{t}: 没有登记项 {id}"
          | some e => if e.pred.isSome then errs := errs.push s!"{t}: {id} 有静态谓词,应该写成连接引理"
        | .struct w rs =>
          if w.isEmpty then errs := errs.push s!"{t}: struct 没写理由"
          for r in rs do
            unless (← getEnv).contains r do errs := errs.push s!"{t}: 引用的 {r} 不存在"
        | .scope w | .env w | .trust w | .quant w => if w.isEmpty then errs := errs.push s!"{t}: 没写理由"
        | _ => pure ()
      let pins := ((sp.pinTable.find? (·.1 == t)).map (·.2)).getD []
      errs := errs ++ (← matchRow t row predOf false pins)
  for (l, row) in sp.lemmaTable do
    for hh in row do
      if let .lemma l' _ := hh then
        unless lemmaNames.contains l' do errs := errs.push s!"{l}: {l'} 不在连接引理表里"
      if let .entry .. := hh then errs := errs.push s!"{l}: 引理的假设不用 entry 类"
    errs := errs ++ (← matchRow l row predOf true)
  -- 每一项带谓词的登记项至少一条连接引理(消掉它某个定理的假设,或证明里直接用到它的定理)
  let mut perEntry : Array (String × Array (Name × String)) := #[]
  for e in sp.entries do
    let mut ls : Array (Name × String) := #[]
    if e.pred.isSome then
      for (l, row) in sp.lemmaTable do
        let hasPred := row.any fun hh => match hh with | .pred id => id == e.id | _ => false
        if hasPred then
          let discharges := tbl.any fun (t, r) => e.theorems.contains t &&
            r.any fun hh => match hh with | .lemma l' _ => l' == l | _ => false
          let used := match (← getConstInfo l).value? (allowOpaque := true) with
            | some v => e.theorems.any fun t => v.getUsedConstants.contains t
            | none => false
          if discharges then ls := ls.push (l, "discharge")
          else if used then ls := ls.push (l, "compose")
      if ls.isEmpty then errs := errs.push s!"登记项 {e.id} 有谓词,但没有连接引理接到它的定理上"
    perEntry := perEntry.push (e.id, ls)
  -- DSE 一侧:dseProof 定理的假设全部归类;有谓词的项,每条 dseProof 定理都有桥引理接到谓词上
  let mut dseThms : Array (String × Name) := #[]
  for e in sp.entries do
    for t in e.dseProof do dseThms := dseThms.push (e.id, t)
  for (t, _) in sp.dseHypTable do
    unless dseThms.any (·.2 == t) do errs := errs.push s!"sp.dseHypTable 里的 {t} 不是任何登记项的 dseProof(过时的一行)"
  for (l, t, _) in sp.bridgeTable do
    unless dseThms.any (·.2 == t) do errs := errs.push s!"sp.bridgeTable 里 {l} 接的 {t} 不是任何登记项的 dseProof"
  let mut dseJs : Array String := #[]
  let mut nDse := 0
  let mut dcounts : Std.HashMap String Nat := {}
  for (id, t) in dseThms do
    let some e := sp.entries.find? (·.id == id) | continue
    match sp.dseHypTable.find? (·.1 == t) with
    | none => errs := errs.push s!"{id} 的 dseProof {t} 没有归类(sp.dseHypTable 里没有这一行)"
    | some (_, row) =>
      for hh in row do
        match hh with
        | .scope w | .env w | .trust w | .quant w | .struct w _ => if w.isEmpty then errs := errs.push s!"{t}: 没写理由"
        | .lemma .. | .pred _ | .bind _ | .entry .. | .thm .. => errs := errs.push s!"{t}: dseProof 的假设只用 scope / quant / struct / env / trust"
      errs := errs ++ (← matchRow t row predOf false)
    let bridges := sp.bridgeTable.filter (·.2.1 == t)
    let mut bjs : Array String := #[]
    for (l, _, row) in bridges do
      -- 结论逐字是这一项的谓词求值为真
      match e.pred, predOf id with
      | some _, some pc =>
        let concl ← forallTelescope (← getConstInfo l).type fun _ b => pure b
        let ok := concl.isAppOfArity ``Eq 3 && concl.appArg!.isConstOf ``Bool.true &&
          (concl.getArg! 1).isAppOfArity ``Aivado.Premise.P.eval 2 && (concl.getArg! 1).appArg!.isConstOf pc
        unless ok do errs := errs.push s!"桥引理 {l} 的结论不是 {id} 的谓词 {pc} 求值为真"
      | _, _ => errs := errs.push s!"桥引理 {l} 接的项 {id} 没有谓词"
      for hh in row do
        match hh with
        | .thm t' _ _ => unless t' == t do errs := errs.push s!"桥引理 {l}: 假设应来自 {t},这里写了 {t'}"
        | .bind _ => pure ()
        | _ => errs := errs.push s!"桥引理 {l}: 假设只用 bind 或 {t} 的结论"
      unless row.any (fun hh => match hh with | .thm .. => true | _ => false) do
        errs := errs.push s!"桥引理 {l}: 没有一条假设来自 {t}(没接上)"
      errs := errs ++ (← matchRow l row predOf true)
      bjs := bjs.push (jstr l.toString)
    if e.pred.isSome && bridges.isEmpty then
      errs := errs.push s!"登记项 {id} 的 dseProof {t} 没有桥引理接到它的谓词上"
    let hs ← propHyps t
    let row := ((sp.dseHypTable.find? (·.1 == t)).map (·.2)).getD []
    let mut items : Array String := #[]
    for ((k, nm, ty), hh) in hs.toList.zip row do
      items := items.push (jobj [("i", toString k), ("name", jstr nm), ("type", jstr ty), ("class", jstr hh.cls), ("why", jstr hh.why)])
      dcounts := dcounts.insert hh.cls (dcounts.getD hh.cls 0 + 1)
      nDse := nDse + 1
    dseJs := dseJs.push ("    " ++ jobj [("entry", jstr id), ("name", jstr t.toString), ("bridges", jlist bjs.toList),
      ("hyps", jlist items.toList)])
  -- 报告
  let hj (k : Nat) (nm ty : String) (hh : H) : String :=
    jobj ([("i", toString k), ("name", jstr nm), ("type", jstr ty), ("class", jstr hh.cls), ("ref", jstr hh.ref)] ++
      (match hh.conj with | some j => [("conj", toString j)] | none => []) ++ [("why", jstr hh.why)])
  let mut thmJs : Array String := #[]
  let mut counts : Std.HashMap String Nat := {}
  let mut nReg := 0
  let regThms := sp.entries.foldl (fun acc e => acc ++ e.theorems) []
  for t in prot do
    let some (_, row) := tbl.find? (·.1 == t) | continue
    let hs ← propHyps t
    let mut items : Array String := #[]
    for ((k, nm, ty), hh) in hs.toList.zip row do
      items := items.push (hj k nm ty hh)
      counts := counts.insert hh.cls (counts.getD hh.cls 0 + 1)
      if regThms.contains t then nReg := nReg + 1
    let es := (sp.entries.filter (·.theorems.contains t)).map (·.id)
    let pins := ((sp.pinTable.find? (·.1 == t)).map (·.2)).getD []
    thmJs := thmJs.push ("    " ++ jobj [("name", jstr t.toString), ("entries", jlist (es.map jstr)),
      ("instance", jobj (pins.map fun (b, x) => (b, jstr ("env \"" ++ x ++ "\"")))), ("hyps", jlist items.toList)])
  let mut lemJs : Array String := #[]
  let mut nLem := 0
  let mut lcounts : Std.HashMap String Nat := {}
  for (l, row) in sp.lemmaTable do
    let hs ← propHyps l
    let mut items : Array String := #[]
    for ((k, nm, ty), hh) in hs.toList.zip row do
      items := items.push (hj k nm ty hh)
      lcounts := lcounts.insert hh.cls (lcounts.getD hh.cls 0 + 1)
      nLem := nLem + 1
    let es := perEntry.filterMap fun (id, ls) => (ls.find? (·.1 == l)).map fun (_, kd) => jobj [("id", jstr id), ("kind", jstr kd)]
    lemJs := lemJs.push ("    " ++ jobj [("name", jstr l.toString), ("serves", jlist es.toList), ("hyps", jlist items.toList)])
  let order := ["lemma", "theorem", "entry", "struct", "quant", "scope", "env", "trust", "pred", "bind"]
  let cj (m : Std.HashMap String Nat) := jobj (order.filterMap fun k => (m.get? k).map fun c => (k, toString c))
  let total := counts.fold (fun a _ c => a + c) 0
  let entJs := perEntry.toList.map fun (id, ls) =>
    "    " ++ jobj [("id", jstr id), ("lemmas", jlist (ls.toList.map fun (l, kd) => jobj [("name", jstr l.toString), ("kind", jstr kd)]))]
  let tbJs := sp.trustBoundary.map fun (k, zh, en) => "    " ++ jobj [("id", jstr k), ("zh", jstr zh), ("en", jstr en)]
  let json := "{\n" ++
    "  \"generator\": \"" ++ sp.generator ++ "\",\n" ++
    "  \"summary\": " ++ jobj [("entries", toString sp.entries.length), ("theorems", toString prot.size),
        ("registry_theorems", toString regThms.eraseDups.length), ("hypotheses", toString total),
        ("registry_theorem_hypotheses", toString nReg), ("by_class", cj counts),
        ("lemmas", toString sp.lemmaTable.length), ("lemma_hypotheses", toString nLem), ("lemma_by_class", cj lcounts),
        ("dse_theorems", toString dseThms.size), ("dse_hypotheses", toString nDse), ("dse_by_class", cj dcounts),
        ("bridges", toString sp.bridgeTable.length)] ++ ",\n" ++
    "  \"trust_boundary\": [\n" ++ ",\n".intercalate tbJs ++ "\n  ],\n" ++
    "  \"entries\": [\n" ++ ",\n".intercalate entJs ++ "\n  ],\n" ++
    "  \"theorems\": [\n" ++ ",\n".intercalate thmJs.toList ++ "\n  ],\n" ++
    "  \"lemmas\": [\n" ++ ",\n".intercalate lemJs.toList ++ "\n  ],\n" ++
    "  \"dse_proofs\": [\n" ++ ",\n".intercalate dseJs.toList ++ "\n  ]\n}"
  return (errs, json)

def coverCheck : MetaM (Array String × String) := coverCheckWith aivadoSpec

/-- 跑检查;有错就报错(`lake build` 失败),没错就定义 `coverJson`。 -/
elab "#check_premise_cover" : command => do
  let (errs, json) ← liftTermElabM coverCheck
  unless errs.isEmpty do
    throwError m!"定理前提的假设完备性检查没过({errs.size} 处):\n" ++ "\n".intercalate errs.toList
  elabCommand (← `(def $(mkIdent `coverJson) : String := $(Syntax.mkStrLit json)))

#check_premise_cover

/-! ## 5. 输出(登记表 JSON 用 allEntries;`lake exe premises` 印它) -/

def validateAll : List String :=
  let ids := allEntries.map (·.id)
  let dup := ids.filter fun i => (ids.filter (· == i)).length > 1
  (dup.eraseDups.map fun i => "duplicate id " ++ i) ++
  (allEntries.filter (·.theorems.isEmpty)).map (fun e => "no theorem: " ++ e.id) ++
  (allEntries.filter (·.guards.isEmpty)).map (fun e => "no guard: " ++ e.id)

def registryJsonAll : String :=
  "{\n" ++
  "  \"generator\": \"formal/AivadoFormal/Premises.lean + PremiseCover.lean (lake exe premises); do not edit\",\n" ++
  "  \"version\": 1,\n" ++
  "  \"vars\": [\n" ++ ",\n".intercalate (vars.map fun (nm, sc, zh, en) =>
      "    " ++ jobj [("name", jstr nm), ("scope", jstr sc), ("zh", jstr zh), ("en", jstr en)]) ++ "\n  ],\n" ++
  "  \"premises\": [\n" ++ ",\n".intercalate (allEntries.map Entry.json) ++ "\n  ]\n}"

end Premise
end Aivado
