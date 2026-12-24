/-
LayerNorm.lean —— LayerNorm / RMSNorm 算子(src/operator/ops/ln)。

一拍 = 一个像素的 16 个通道;一个像素有 G 个通道组。对每个像素在通道方向做归一化:
    stage0  把 γ、β 读进两块片上缓存(按通道组号存)
    stage1  读一遍输入:每拍求 Σx 和 Σx²(common_fp_fp16_tout_acc / common_fp_fp16_square_tout_acc),按像素跨通道组累加,
            乘 1/CH 得 mean 和 E[x²];variance = E[x²] − mean²;平方根倒数 → 1/σ;(mean, 1/σ) 按像素号写进片上 SRAM
    stage2  再读一遍输入:每路 (x − mean) × γ × (1/σ) + β,转回 FP16
每一块前几轮都有模型(taHw、tsaHw、add20、mul20、recipSqrt、f16to20、f20to16),这里的函数模型(lnOut)只是把它们按 RTL 的接法拼起来;
跨通道组的那两级累加(ln_mean_acc / ln_variance_acc)和矩阵乘的累加级是同一副骨架,Mvm.lean 的 acc_stripe 直接适用。

这一轮新写的是 stage2 的逐拍模型(LnS2)。stage2 的运算流水不看任何 valid,全靠固定拍数对齐:
输入拍在 T 收下,mean / 1/σ 的读地址同拍给出,γ 的读地址晚 1 拍,β 的晚 3 拍,结果在 T+6 写进输出寄存器;
输入一侧有信用反压,所以相邻两拍之间可以隔任意多拍。

证明了什么(都是对任意的「哪些拍收下输入」这个序列):
  · ln2_out —— T 拍收下的那一拍输入,T+6 时输出寄存器里的结果用的是它自己那个像素的 mean 和 1/σ、它自己那个通道组的 γ 和 β;
  · ln2_out 同时给出「超出有效像素数就清 0」那个标志取的是哪一拍的:**是 T 拍时像素计数器的值,而那个计数器是由 SRAM 读出的 valid(T+1)推进的**;
  · ln_mask_gap / ln_mask_stale —— 所以:前一拍(T−1)没有收数时,标志是这一拍自己的像素号算的(对);
    前一拍也收了数时,标志是**上一拍**的像素号算的(晚一个像素);
  · ln_mask_example —— 连续收数、每段 4 个像素、有效像素 2 个、2 个通道组时,8 拍的标志是「留留留清 清留留清」,本该是「留留清清 留留清清」。
    pixel_in = w_in(现有固件的用法)时两者没有区别。RTL 上有没有这回事,见 formal/README.md 第十轮(仿真里核对了)。

没有证的:四层嵌套计数器(w_cnt → ch_cnt → w_burst_cnt → h_cnt)合起来就是「第 n 拍的像素号 / 通道组号」(这里直接用 pix n、grp n);
片上缓存「给地址的下一拍出数」;离真正的 LayerNorm 多远(没有实数,对拍时量了)。整个算子与 RTL 的对拍见 formal/cosim/run_ln.sh。
-/
import AivadoFormal.Softmax

namespace Aivado

/-! ## 函数模型 -/

/-- 一个像素的 Σx:每个通道组一拍 16 路求和(common_fp_fp16_tout_acc),再跨通道组用 FP20 加法器累加(从 0 起)。x g i = 第 g 个通道组第 i 路。 -/
def lnSum (G : Nat) (x : Nat → Nat → Nat) : Nat :=
  accum (fun old d => (add20 old d).out) 0 (fun g _ => (taHw 4 16 true (x g)).out) G 0

/-- 一个像素的 Σx²(common_fp_fp16_square_tout_acc),同上。 -/
def lnSq (G : Nat) (x : Nat → Nat → Nat) : Nat :=
  accum (fun old d => (add20 old d).out) 0 (fun g _ => (tsaHw 4 16 true (x g)).out) G 0

/-- 把 FP20 位型的符号位翻过来(RTL 里的「减」都是「加上符号位取反的数」)。 -/
def neg20 (m : Nat) : Nat := if m / 524288 % 2 = 1 then m % 524288 else 524288 + m % 524288

/-- ln_mean_acc 给出的 mean = Σx × (1/CH)。rc = RECIP_CH 的低 20 位(B4 之前的 Reg13)。 -/
def lnMeanRaw (rc G : Nat) (x : Nat → Nat → Nat) : Nat := (mul20 (lnSum G x) rc).out

/-- 送进平方根倒数的 variance = E[x²] − mean²(rms_mode 时不减;减的是「符号位置 1 的 mean²」,不是取反)。 -/
def lnVar (rms : Bool) (rc G : Nat) (x : Nat → Nat → Nat) : Nat :=
  let mean := lnMeanRaw rc G x
  let msq := (mul20 mean mean).out
  let ex2 := (mul20 (lnSq G x) rc).out
  (add20 ex2 (if rms then 0 else 524288 + msq % 524288)).out

/-- 写进 SRAM 的 mean(rms_mode 时是 0)和 1/σ(没有加 eps)。 -/
def lnMean (rms : Bool) (rc G : Nat) (x : Nat → Nat → Nat) : Nat := if rms then 0 else lnMeanRaw rc G x
def lnRs (rms : Bool) (rc G : Nat) (x : Nat → Nat → Nat) : Nat := recipSqrt (lnVar rms rc G x)

/-- ln_calculation 的一路:(v − mean) × γ × (1/σ) + β。lnMode = NORM.layer_norm_mode(B4 之前的 Reg15[0];为 0 时减的是 0)。 -/
def lnElem (lnMode : Bool) (mean rs v gam bet : Nat) : Nat :=
  let d := (add20 (f16to20 v) (if lnMode then neg20 mean else 0)).out
  let a := (mul20 d (f16to20 gam)).out
  let b := (mul20 a rs).out
  f20to16 (add20 b (f16to20 bet)).out

/-- 整个算子对一个像素第 g 个通道组第 i 路的输出(不含「超出有效像素数清 0」)。 -/
def lnOut (lnMode rms : Bool) (rc G : Nat) (x gam bet : Nat → Nat → Nat) (g i : Nat) : Nat :=
  lnElem lnMode (lnMean rms rc G x) (lnRs rms rc G x) (x g i) (gam g i) (bet g i)

/-! ### 任意 Tout(一拍 T 路)

2026-12-02:上面几条把一拍写死成 16 路。RTL 的求和树按 Tout 展开(log2 Tout 层),下面是一拍 T 路的版本,
T = 16 时和上面逐字相同(lnSumT_16 等);对拍生成器在 Tout 8 / 32 用这一组。 -/

def lnSumT (T G : Nat) (x : Nat → Nat → Nat) : Nat :=
  accum (fun old d => (add20 old d).out) 0 (fun g _ => (taHw (Nat.log2 T) T true (x g)).out) G 0

def lnSqT (T G : Nat) (x : Nat → Nat → Nat) : Nat :=
  accum (fun old d => (add20 old d).out) 0 (fun g _ => (tsaHw (Nat.log2 T) T true (x g)).out) G 0

def lnMeanRawT (T rc G : Nat) (x : Nat → Nat → Nat) : Nat := (mul20 (lnSumT T G x) rc).out

def lnVarT (T : Nat) (rms : Bool) (rc G : Nat) (x : Nat → Nat → Nat) : Nat :=
  let mean := lnMeanRawT T rc G x
  let msq := (mul20 mean mean).out
  let ex2 := (mul20 (lnSqT T G x) rc).out
  (add20 ex2 (if rms then 0 else 524288 + msq % 524288)).out

def lnMeanT (T : Nat) (rms : Bool) (rc G : Nat) (x : Nat → Nat → Nat) : Nat := if rms then 0 else lnMeanRawT T rc G x
def lnRsT (T : Nat) (rms : Bool) (rc G : Nat) (x : Nat → Nat → Nat) : Nat := recipSqrt (lnVarT T rms rc G x)

def lnOutT (T : Nat) (lnMode rms : Bool) (rc G : Nat) (x gam bet : Nat → Nat → Nat) (g i : Nat) : Nat :=
  lnElem lnMode (lnMeanT T rms rc G x) (lnRsT T rms rc G x) (x g i) (gam g i) (bet g i)

theorem lnSumT_16 (G : Nat) (x : Nat → Nat → Nat) : lnSumT 16 G x = lnSum G x := by
  have h : Nat.log2 16 = 4 := by decide
  simp only [lnSumT, lnSum, h]

theorem lnSqT_16 (G : Nat) (x : Nat → Nat → Nat) : lnSqT 16 G x = lnSq G x := by
  have h : Nat.log2 16 = 4 := by decide
  simp only [lnSqT, lnSq, h]

theorem lnOutT_16 (lnMode rms : Bool) (rc G : Nat) (x gam bet : Nat → Nat → Nat) (g i : Nat) :
    lnOutT 16 lnMode rms rc G x gam bet g i = lnOut lnMode rms rc G x gam bet g i := by
  simp only [lnOutT, lnOut, lnMeanT, lnMean, lnRsT, lnRs, lnVarT, lnVar, lnMeanRawT, lnMeanRaw, lnSumT_16, lnSqT_16]

/-! ## stage2 的逐拍模型:固定拍数的对齐 -/

/-- 输出寄存器里的一项:是第几拍输入算出来的、各个操作数取自哪里、写入时用的清 0 标志。 -/
structure LnTag where
  beat : Nat      -- 第几拍输入
  meanPix : Nat   -- mean 取自 SRAM 的哪个像素号
  wtGrp : Nat     -- γ 取自哪个通道组
  rsPix : Nat     -- 1/σ 取自 SRAM 的哪个像素号
  biasGrp : Nat   -- β 取自哪个通道组
  keep : Bool     -- cnt_less_than_pixel_dly:为假时这一拍输出清 0
  deriving DecidableEq, Repr

/-- stage2 里和对齐有关的寄存器。数据用标签代替(第几拍、哪个像素、哪个通道组)。 -/
structure LnS2 where
  n : Nat                       -- ln_ctrl:已经收下几拍(w_cnt / ch_cnt / w_burst_cnt / h_cnt 合起来)
  ofv : Option Nat              -- original_feature(_vld):上一拍收下的是第几拍
  rdMean : Option Nat           -- SRAM 读出口:上一拍读的是哪个像素(同时带 mean 和 1/σ)
  wtEn : Bool                   -- rd_wt_en
  wtAddr : Nat                  -- rd_wt_addr
  wtDat : Option Nat            -- γ 缓存读出口
  rs0 : Option Nat              -- recip_deviation_d0
  rs1 : Option Nat              -- recip_deviation_d1
  bEn1 : Bool
  bAd1 : Nat
  bEn2 : Bool
  bAd2 : Nat
  bEn : Bool                    -- rd_bias_en
  bAd : Nat                     -- rd_bias_addr
  bDat : Option Nat             -- β 缓存读出口
  cnt : Nat                     -- ln_calculation 的像素计数器数到第几拍(由 mean_vld 推进)
  f0 : Bool                     -- cnt_less_than_pixel 的 5 级移位寄存器
  f1 : Bool
  f2 : Bool
  f3 : Bool
  f4 : Bool
  p1 : Option (Nat × Option Nat)                                        -- difference:哪一拍、用的哪个 mean
  p2 : Option (Nat × Option Nat × Option Nat)                           -- × γ
  p3 : Option (Nat × Option Nat × Option Nat × Option Nat)              -- × 1/σ
  p4 : Option (Nat × Option Nat × Option Nat × Option Nat × Option Nat) -- + β
  out : Option (Nat × Option Nat × Option Nat × Option Nat × Option Nat × Bool)  -- dat_out 和写入时用的标志

def LnS2.init : LnS2 :=
  ⟨0, none, none, false, 0, none, none, none, false, 0, false, 0, false, 0, none, 0,
   false, false, false, false, false, none, none, none, none, none⟩

/-- 一拍。acc = 这一拍 ln_ctrl 收下一拍输入(rd_resp_vld & rd_resp_rdy)。pix n / grp n = 第 n 拍的像素号 / 通道组号,P = pixel_in。 -/
def LnS2.step (pix grp : Nat → Nat) (P : Nat) (acc : Bool) (s : LnS2) : LnS2 :=
  { n := s.n + (if acc then 1 else 0)
    ofv := if acc then some s.n else none
    rdMean := if acc then some (pix s.n) else none            -- rd_mean_en / rd_mean_addr 是组合的,SRAM 下一拍出数
    wtEn := acc
    wtAddr := grp s.n                                          -- rd_wt_addr <= ch_cnt
    wtDat := if s.wtEn then some s.wtAddr else none
    rs0 := s.rdMean
    rs1 := s.rs0
    bEn1 := acc
    bAd1 := grp s.n
    bEn2 := s.bEn1
    bAd2 := s.bAd1
    bEn := s.bEn2
    bAd := s.bAd2
    bDat := if s.bEn then some s.bAd else none
    cnt := s.cnt + (if s.ofv.isSome then 1 else 0)             -- mean_vld 与 original_feature_vld 同拍
    f0 := decide (pix s.cnt < P)                               -- cnt_less_than_pixel 是计数器的组合函数,不看 vld
    f1 := s.f0
    f2 := s.f1
    f3 := s.f2
    f4 := s.f3
    p1 := s.ofv.map (fun k => (k, s.rdMean))
    p2 := s.p1.map (fun (k, m) => (k, m, s.wtDat))
    p3 := s.p2.map (fun (k, m, w) => (k, m, w, s.rs1))
    p4 := s.p3.map (fun (k, m, w, r) => (k, m, w, r, s.bDat))
    out := s.p4.map (fun (k, m, w, r, b) => (k, m, w, r, b, s.f4)) }

/-- 从复位起跑 t 拍之后的状态。 -/
def ln2Run (pix grp : Nat → Nat) (P : Nat) (acc : Nat → Bool) : Nat → LnS2
  | 0 => LnS2.init
  | t + 1 => LnS2.step pix grp P (acc t) (ln2Run pix grp P acc t)

/-- 前 t 拍里收下了几拍输入。 -/
def accCount (acc : Nat → Bool) : Nat → Nat
  | 0 => 0
  | t + 1 => accCount acc t + (if acc t then 1 else 0)

theorem ln2_n (pix grp : Nat → Nat) (P : Nat) (acc : Nat → Bool) (t : Nat) :
    (ln2Run pix grp P acc t).n = accCount acc t := by
  induction t with
  | zero => rfl
  | succ t ih => simp only [ln2Run, LnS2.step, accCount, ih]

/-- 像素计数器比 ln_ctrl 的拍计数晚一拍:t+1 拍时它等于「前 t 拍里收下的拍数」。 -/
theorem ln2_cnt (pix grp : Nat → Nat) (P : Nat) (acc : Nat → Bool) (t : Nat) :
    (ln2Run pix grp P acc (t + 1)).cnt = accCount acc t := by
  induction t with
  | zero => rfl
  | succ t ih =>
    have h : (ln2Run pix grp P acc (t + 1 + 1)).cnt
        = (ln2Run pix grp P acc (t + 1)).cnt + (if acc t then 1 else 0) := by
      simp only [ln2Run, LnS2.step]
      by_cases ha : acc t = true <;> simp [ha]
    rw [h, ih]; rfl

/-- T 拍时像素计数器的值:T = 0 时是 0,否则是「前 T−1 拍里收下的拍数」。 -/
def cntAt (acc : Nat → Bool) (t : Nat) : Nat := accCount acc (t - 1)

theorem ln2_cnt_at (pix grp : Nat → Nat) (P : Nat) (acc : Nat → Bool) (t : Nat) :
    (ln2Run pix grp P acc t).cnt = cntAt acc t := by
  cases t with
  | zero => rfl
  | succ t => exact ln2_cnt pix grp P acc t

/-- ★对齐:T 拍收下的那一拍(第 k = accCount acc T 拍),T+6 时在输出寄存器里;它用的 mean 和 1/σ 是它自己那个像素的,
    γ 和 β 是它自己那个通道组的 —— 不管前后隔了多少拍。清 0 标志是 T 拍时像素计数器的值算的。T 拍没有收数时,T+6 的输出寄存器不带有效拍。 -/
theorem ln2_out (pix grp : Nat → Nat) (P : Nat) (acc : Nat → Bool) (t : Nat) :
    (ln2Run pix grp P acc (t + 6)).out =
      if acc t then
        some (accCount acc t, some (pix (accCount acc t)), some (grp (accCount acc t)),
              some (pix (accCount acc t)), some (grp (accCount acc t)), decide (pix (cntAt acc t) < P))
      else none := by
  have hn := ln2_n pix grp P acc t
  have hc := ln2_cnt_at pix grp P acc t
  simp only [ln2Run, LnS2.step, hn, hc]
  by_cases ha : acc t = true <;> simp [ha]

/-- 前一拍没有收数(或者这是第 0 拍)时,T 拍的像素计数器正好是这一拍自己的序号:清 0 标志是对的。 -/
theorem ln_mask_gap (acc : Nat → Bool) (t : Nat) (h : t = 0 ∨ acc (t - 1) = false) :
    cntAt acc t = accCount acc t := by
  cases t with
  | zero => rfl
  | succ t =>
    have h' : acc t = false := by
      rcases h with h | h
      · omega
      · simpa using h
    simp [cntAt, accCount, h']

/-- 前一拍也收了数时,T 拍的像素计数器还停在上一拍的序号上:清 0 标志是按上一拍的像素号算的。 -/
theorem ln_mask_stale (acc : Nat → Bool) (t : Nat) (ht : 0 < t) (h : acc (t - 1) = true) :
    cntAt acc t + 1 = accCount acc t := by
  cases t with
  | zero => omega
  | succ t =>
    have h' : acc t = true := by simpa using h
    simp [cntAt, accCount, h']

/-- 具体的例子:每拍都收数,每个通道组 4 个像素,有效像素 2 个。前 8 拍(两个通道组)写进输出寄存器时用的标志
    是「留留留清 清留留清」;按意图应当是「留留清清 留留清清」:像素 2 没有清掉,第二个通道组的像素 0 被清掉了。 -/
theorem ln_mask_example :
    (List.range 8).map (fun t => (ln2Run (fun n => n % 4) (fun n => n / 4) 2 (fun _ => true) (t + 6)).out.map (·.2.2.2.2.2))
      = [some true, some true, some true, some false, some false, some true, some true, some false] ∧
    (List.range 8).map (fun t => decide (t % 4 < 2))
      = [true, true, false, false, true, true, false, false] := by
  decide +kernel

/-- 修复分支的做法:清 0 标志晚一拍取样(少延一拍)。T+1 拍时像素计数器的值正好是「T 拍之前收下的拍数」,
    也就是 T 拍收下的那一拍自己的序号,与前一拍收没收数无关(对照 ln_mask_stale:在 T 拍取样时,前一拍也收了数就少 1)。 -/
theorem ln_mask_fixed (acc : Nat → Bool) (t : Nat) : cntAt acc (t + 1) = accCount acc t := by
  simp [cntAt]

end Aivado
