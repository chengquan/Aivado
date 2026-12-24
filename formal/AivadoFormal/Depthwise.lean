/-
Depthwise.lean —— 深度可分卷积引擎(ops/dw:dw_engine + dw_mac_array)的模型和定理。

每条通路(一个通道)独立:窗口内 K×K 个 INT8 像素与 K×K 个 INT8 权重逐项相乘求和(32 位),再过逐通道重量化
(和 INT8 卷积是同一个模块 common_core_requant,Requant.lean 里已经证过它对所有输入等于规格)。
引擎自己管:横向 / 纵向 padding(图外补零)、8 槽的行缓冲(槽号 = 行号低 3 位)、读写两侧按 4 KB 页切块、无反压的 MAC 后面的 skid FIFO + 信用。

  · dw_acc_fits32      K×K ≤ 16 个乘积之和放得进 32 位,不回绕
  · dw_out_eq_spec     一个输出 = 规格(乘、加舍入量、右移、加偏置、ReLU、饱和),没有前提
  · dw_slot_inj        相差不到 8 行的两个行号落在不同的槽 —— 取数领先计算不超过 8 行时,正在灌的行不会盖住正在算的行
  · dw_page_eq_split   引擎算「到页边界还有几拍」的写法(128 − 地址[11:5])在地址按拍对齐时就是 Split4k.lean 的 spBound,
                       所以读写两侧的切块直接套 sp_chunk_ok / sp_split_beats / sp_split_ok
  · dw_skid_inv / dw_skid_tight   「skid 里的拍数 + 已发射还没出 MAC 的拍数 < 7 才发射」,而刚决定发射的那一个要晚一拍才算进去 ⇒
                       三者之和不超过 8,8 深的 skid FIFO 正好不溢出;门槛 7 是紧的(写成 8 会溢出)
  · dw_slot_safe / dw_pad_no_credit_collides   查了行信用的行落下去不会盖住还要用的行;padding 行那一支没有查信用,
                       取数正好领先 8 行时它落在窗口最老那一行的槽上(仿真里复现了,见 README 第十七轮)

对拍:formal/cosim/tb_pool_lean.v(编译宏 LEAN_DUT_DW 时被测设计换成壳 dw_shell)用的期望值是这里的 dwOut;跑法 formal/cosim/run_dw.sh。
-/
import AivadoFormal.Requant
import AivadoFormal.Split4k

namespace Aivado

/-- 窗口里第 (ky, kx) 个像素:输入行 oy·Sy + ky − Py、列 ox·Sx + kx − Px,落在图外(行不在 [0,Hin)、列不在 [0,Win))补零。 -/
def dwPx (Hin Win Sy Sx Py Px : Nat) (img : Nat → Nat → Int) (oy ox ky kx : Nat) : Int :=
  let r : Int := (oy * Sy + ky : Nat) - (Py : Int)
  let c : Int := (ox * Sx + kx : Nat) - (Px : Int)
  if 0 ≤ r ∧ r < Hin ∧ 0 ≤ c ∧ c < Win then img r.toNat c.toNat else 0

/-- 一条通路的加权和:第 k 个 tap(k = ky·K + kx)的像素 × 权重,K×K 项相加。 -/
def dwAcc (K : Nat) (win wt : Nat → Int) : Int := dot (K * K) win wt

/-- 硬件算的一个输出(一条通路):32 位的和过逐通道重量化(pc_mode 恒 1)。mult 18 位、bias 16 位、shift 5 位,按有符号 / 无符号的位型给。 -/
def dwOut (K : Nat) (win wt : Nat → Int) (shift : Nat) (relu : Bool) (mult bias : Int) : Int :=
  (requantPcRtl (BitVec.ofInt 32 (dwAcc K win wt)) (BitVec.ofNat 5 shift) relu true
    (BitVec.ofInt 18 mult) (BitVec.ofInt 16 bias)).toInt

/-- K×K 不超过 16 项(引擎里 KK 的上限)时,加权和放得进 32 位。 -/
theorem dw_acc_fits32 (K : Nat) (hK : K * K ≤ 16) (win wt : Nat → Int)
    (hw : ∀ k, k < K * K → IsI8 (win k)) (ht : ∀ k, k < K * K → IsI8 (wt k)) :
    (BitVec.ofInt 32 (dwAcc K win wt)).toInt = dwAcc K win wt := by
  obtain ⟨h1, h2⟩ := dot_bounds (K * K) win wt hw ht
  have hn : ((K * K : Nat) : Int) ≤ 16 := by exact_mod_cast hK
  have hn0 : (0 : Int) ≤ ((K * K : Nat) : Int) := Int.natCast_nonneg _
  unfold dwAcc
  generalize dot (K * K) win wt = a at h1 h2
  generalize ((K * K : Nat) : Int) = n at h1 h2 hn hn0
  rw [BitVec.toInt_ofInt]
  apply Int.bmod_eq_of_le <;> omega

/-- ★一个输出 = 规格:(和 × mult + 舍入量) 右移 shift 位、加 bias、ReLU、饱和到 INT8。
    mult / bias / shift 是寄存器里那几位读出来的数(18 位有符号、16 位有符号、5 位无符号)。 -/
theorem dw_out_eq_spec (K : Nat) (hK : K * K ≤ 16) (win wt : Nat → Int)
    (hw : ∀ k, k < K * K → IsI8 (win k)) (ht : ∀ k, k < K * K → IsI8 (wt k))
    (shift : Nat) (hs : shift < 32) (relu : Bool) (mult bias : Int)
    (hm : -131072 ≤ mult ∧ mult ≤ 131071) (hb : -32768 ≤ bias ∧ bias ≤ 32767) :
    dwOut K win wt shift relu mult bias = requantPcSpec (dwAcc K win wt) mult bias shift relu := by
  unfold dwOut
  rw [requantPcRtl_mode1_eq_spec, dw_acc_fits32 K hK win wt hw ht]
  have e1 : (BitVec.ofInt 18 mult).toInt = mult := by
    rw [BitVec.toInt_ofInt]; apply Int.bmod_eq_of_le <;> omega
  have e2 : (BitVec.ofInt 16 bias).toInt = bias := by
    rw [BitVec.toInt_ofInt]; apply Int.bmod_eq_of_le <;> omega
  have e3 : (BitVec.ofNat 5 shift).toNat = shift := by
    rw [BitVec.toNat_ofNat]; exact Nat.mod_eq_of_lt hs
  rw [e1, e2, e3]

/-- 行缓冲 8 个槽,槽号 = 行号低 3 位。相差不到 8 行的两个不同行号一定落在不同的槽:
    取数最多领先窗口最老那一行 8 行(FETCH_WIN ≤ LB_ROWS),所以正在灌的行和正在算的 K 行不会撞槽。 -/
theorem dw_slot_inj (r1 r2 : Nat) (h : r1 % 8 = r2 % 8) (hd : r1 < r2 + 8 ∧ r2 < r1 + 8) : r1 = r2 := by
  omega

/-- 引擎读写两侧「到页边界还有几拍」写的是 128 − 地址[11:5](每拍 32 字节)。地址按拍对齐时它就是 Split4k.lean 的 spBound 32,
    于是 rd_len / wr_len = min(剩下的拍数, 它) 就是 spChunk 32 —— 不跨页、不多不少那几条直接可用。 -/
theorem dw_page_eq_split (addr left : Nat) (ha : addr % 32 = 0) :
    128 - addr % 4096 / 32 = spBound 32 addr ∧
    (if left < 128 - addr % 4096 / 32 then left else 128 - addr % 4096 / 32) = spChunk 32 addr left := by
  have e : 128 - addr % 4096 / 32 = spBound 32 addr := by unfold spBound; omega
  refine ⟨e, ?_⟩
  rw [e]; unfold spChunk
  by_cases h : left < spBound 32 addr
  · have h2 : ¬ left > spBound 32 addr := by omega
    simp [h, h2]
  · by_cases h3 : left = spBound 32 addr
    · simp [h3]
    · have h2 : left > spBound 32 addr := by omega
      simp [h, h2]

/-! ## skid FIFO 的信用

MAC 是固定 3 拍延迟、不能停的流水线,写口随时可能不收。引擎的做法:算出来的像素先进 8 深的 skid FIFO;
发射一个像素(comp_vld)的条件是「skid 里现有的拍数 + 已发射还没出 MAC 的拍数 < 7」。 -/

structure Skid where
  cnt : Nat       -- skid FIFO 里现有几拍(skid_cnt)
  fly : Nat       -- 已发射、还没从 MAC 出来的拍数(inflight)
  pend : Bool     -- comp_vld:上一拍决定发射的那一个,这一拍才开始算进 inflight
  deriving DecidableEq, Repr

/-- 一拍。want = 计算侧这一拍想发射;out = 这一拍 MAC 吐出一个(要求 fly > 0);ack = 写口收走一个(要求 cnt > 0)。
    thr = 发射的门槛(RTL 里是 SKID_DEPTH − 1 = 7):「cnt + fly < thr」才发射 —— 注意这个判断看不到 pend(comp_vld 是寄存器,
    inflight 要再下一拍才加上它),所以连着两拍都可能判成「还有位置」。 -/
def skidStep (thr : Nat) (s : Skid) (want out ack : Bool) : Skid :=
  let launch := want && decide (s.cnt + s.fly < thr)
  let o := out && decide (0 < s.fly)
  let a := ack && decide (0 < s.cnt)
  { cnt := s.cnt + (if o then 1 else 0) - (if a then 1 else 0)
    fly := s.fly + (if s.pend then 1 else 0) - (if o then 1 else 0)
    pend := launch }

def skidRun (thr : Nat) (inp : Nat → Bool × Bool × Bool) : Nat → Skid
  | 0 => ⟨0, 0, false⟩
  | t + 1 => skidStep thr (skidRun thr inp t) (inp t).1 (inp t).2.1 (inp t).2.2

/-- ★任何输入下「skid 里的 + 在 MAC 里的 + 正在发射的」不超过门槛 + 1。门槛是 7 时就是 8:8 深的 skid FIFO 正好不溢出。 -/
theorem dw_skid_inv (thr : Nat) (inp : Nat → Bool × Bool × Bool) (t : Nat) :
    (skidRun thr inp t).cnt + (skidRun thr inp t).fly + (if (skidRun thr inp t).pend then 1 else 0) ≤ thr + 1 := by
  induction t with
  | zero => simp [skidRun]
  | succ t ih =>
    simp only [skidRun, skidStep]
    by_cases h1 : (inp t).1 = true <;> by_cases h2 : (inp t).2.1 = true <;> by_cases h3 : (inp t).2.2 = true <;>
      by_cases h4 : (skidRun thr inp t).cnt + (skidRun thr inp t).fly < thr <;> by_cases h5 : 0 < (skidRun thr inp t).fly <;>
      by_cases h6 : 0 < (skidRun thr inp t).cnt <;> by_cases h7 : (skidRun thr inp t).pend = true <;>
      simp [h1, h2, h3, h4, h5, h6, h7] at ih ⊢ <;> omega

/-- 门槛 7 是紧的:一直想发射、MAC 3 拍后吐出、写口一直不收,skid 里正好攒到 8 拍(第 14 拍)。门槛写成 8 就会到 9。 -/
theorem dw_skid_tight :
    (skidRun 7 (fun t => (true, decide (3 ≤ t), false)) 14).cnt = 8 ∧
    (skidRun 8 (fun t => (true, decide (3 ≤ t), false)) 15).cnt = 9 := by decide

/-! ## 行缓冲:一行什么时候可以落进槽里

第 r 行落在槽 r mod 8。窗口最老的一行是 wbr(win_base_row),第 wbr 行及以后的行都还要用。
取真实数据行之前引擎会查行信用(fetch_row < wbr + 8);纵向 padding 的行不去取数,只把槽标成「补零」—— 而这一支【没有查信用】。 -/

/-- 查了信用(r < wbr + 8)的行,落下去的槽里不会是还要用的行:第 wbr .. r−1 行都不在槽 r mod 8 上。 -/
theorem dw_slot_safe (wbr r r' : Nat) (hc : r < wbr + 8) (h1 : wbr ≤ r') (h2 : r' < r) : r' % 8 ≠ r % 8 := by
  omega

/-- 没查信用时:取数正好领先 8 行(r = wbr + 8)的那一行,落下去的槽就是窗口最老那一行(第 wbr 行)所在的槽。
    padding 行走的就是这一支 —— 底部的 padding 行在取数把信用用完之后紧接着到来时,会把窗口正在用的第 wbr 行标成补零。 -/
theorem dw_pad_no_credit_collides (wbr : Nat) : (wbr + 8) % 8 = wbr % 8 := by
  omega

/-! ## 行信用的状态机(第十八轮)

把上面两条接成一个会走的模型:取数一行一行往前落(`fr` = 下一个要落的行号,带 padding 的坐标),窗口最老一行 `wbr` 只增不减。
三种规则:
* `mcif`  —— 现在的 RTL,输入从 DRAM 取:真实行要 `fr < wbr + 8`,padding 行不查;
* `stream`—— 现在的 RTL,融合(流输入):真实行要 `fr + 1 < wbr + 8`(`cred_rows > 1`,比上一种多留一行),padding 行不查;
* `fixed` —— 候选改法:两种行都要 `fr < wbr + 8`。
「安全」= 允许落的那一行满足 `fr < wbr + 8`(`dw_slot_safe` 的前提;不满足时 `dw_pad_no_credit_collides` 说它正落在第 wbr 行的槽上)。
窗口在模型里可以任意时刻前进(真的引擎只在算完一输出行之后前进)—— 行为只多不少,所以「安全」的结论对真的引擎也成立;
两条反例里窗口每次前进时它要的三行都已经落了,是真的引擎走得出来的次序。 -/

structure LbSt where
  wbr : Nat     -- 窗口最老一行(win_base_row)
  fr  : Nat     -- 下一个要落的行(fetch_row)
  deriving DecidableEq, Repr

inductive LbRule where
  | mcif | stream | fixed
  deriving DecidableEq, Repr

/-- 这一刻允许落第 fr 行。 -/
def lbCan (rule : LbRule) (isPad : Nat → Bool) (s : LbSt) : Bool :=
  match rule with
  | .mcif   => isPad s.fr || decide (s.fr < s.wbr + 8)
  | .stream => isPad s.fr || decide (s.fr + 1 < s.wbr + 8)
  | .fixed  => decide (s.fr < s.wbr + 8)

/-- 一步:adv = true 窗口前进一行;否则取数侧在允许时落一行。 -/
def lbStep (rule : LbRule) (isPad : Nat → Bool) (s : LbSt) (adv : Bool) : LbSt :=
  match adv with
  | true  => { s with wbr := s.wbr + 1 }
  | false =>
    match lbCan rule isPad s with
    | true  => { s with fr := s.fr + 1 }
    | false => s

def lbRun (rule : LbRule) (isPad : Nat → Bool) (s : LbSt) : List Bool → LbSt
  | [] => s
  | a :: as => lbRun rule isPad (lbStep rule isPad s a) as

/-- 允许落的那一行不压在窗口还要用的槽上。 -/
def lbSafe (rule : LbRule) (isPad : Nat → Bool) (s : LbSt) : Prop :=
  lbCan rule isPad s = true → s.fr < s.wbr + 8

/-- 前提:第 8 行以后没有连着两行 padding(顶部的 padding 行行号都小于 8,不受限;底部最多一行)。 -/
def LbOnePad (isPad : Nat → Bool) : Prop :=
  ∀ r, isPad r = true → isPad (r + 1) = true → r + 1 < 8

/-- 融合那条路的不变式:取数最多领先 8 行,而且正好领先 8 行时上一行一定是 padding。 -/
def LbJ (isPad : Nat → Bool) (s : LbSt) : Prop :=
  s.fr ≤ s.wbr + 8 ∧ (s.fr = s.wbr + 8 → 0 < s.fr ∧ isPad (s.fr - 1) = true)

/-- 不变式成立时,融合那条路这一刻是安全的。 -/
theorem lb_stream_safe (isPad : Nat → Bool) (hH : LbOnePad isPad) (s : LbSt) (hJ : LbJ isPad s) :
    lbSafe .stream isPad s := by
  intro hc
  simp only [lbCan, Bool.or_eq_true, decide_eq_true_eq] at hc
  obtain ⟨h1, h2⟩ := hJ
  rcases hc with hp | hr
  · by_cases e : s.fr = s.wbr + 8
    · obtain ⟨hpos, hprev⟩ := h2 e
      have h3 : s.fr - 1 + 1 = s.fr := Nat.sub_add_cancel hpos
      have h4 := hH (s.fr - 1) hprev (by rw [h3]; exact hp)
      omega
    · omega
  · omega

/-- 不变式每一步都保持。 -/
theorem lb_stream_inv_step (isPad : Nat → Bool) (hH : LbOnePad isPad) (s : LbSt) (adv : Bool) (hJ : LbJ isPad s) :
    LbJ isPad (lbStep .stream isPad s adv) := by
  have hs := lb_stream_safe isPad hH s hJ
  obtain ⟨h1, h2⟩ := hJ
  cases adv with
  | true =>
    refine ⟨?_, ?_⟩
    · show s.fr ≤ s.wbr + 1 + 8
      omega
    · intro e
      have e' : s.fr = s.wbr + 1 + 8 := e
      omega
  | false =>
    cases hc : lbCan .stream isPad s with
    | false =>
      simp only [lbStep, hc]
      exact ⟨h1, h2⟩
    | true =>
      have hlt := hs hc
      simp only [lbStep, hc]
      refine ⟨?_, ?_⟩
      · show s.fr + 1 ≤ s.wbr + 8
        omega
      · intro e
        have e' : s.fr + 1 = s.wbr + 8 := e
        refine ⟨Nat.succ_pos _, ?_⟩
        show isPad (s.fr + 1 - 1) = true
        rw [Nat.add_sub_cancel]
        simp only [lbCan, Bool.or_eq_true, decide_eq_true_eq] at hc
        rcases hc with hp | hr
        · exact hp
        · omega

theorem lb_stream_inv_run (isPad : Nat → Bool) (hH : LbOnePad isPad) (acts : List Bool) :
    ∀ s, LbJ isPad s → LbJ isPad (lbRun .stream isPad s acts) := by
  induction acts with
  | nil => intro s h; exact h
  | cons a as ih => intro s h; exact ih _ (lb_stream_inv_step isPad hH s a h)

/-- ★融合(流输入)、底部最多一行 padding:从头开始,不管窗口什么时候前进,落下去的行永远不压在窗口还要用的槽上。 -/
theorem lb_stream_safe_run (isPad : Nat → Bool) (hH : LbOnePad isPad) (acts : List Bool) :
    lbSafe .stream isPad (lbRun .stream isPad ⟨0, 0⟩ acts) := by
  apply lb_stream_safe isPad hH
  apply lb_stream_inv_run isPad hH
  exact ⟨by show (0 : Nat) ≤ 0 + 8; omega, by intro e; have e' : (0 : Nat) = 0 + 8 := e; omega⟩

/-- ★候选改法(padding 行也等行信用):什么形状、什么次序都安全。 -/
theorem lb_fixed_safe (isPad : Nat → Bool) (s : LbSt) : lbSafe .fixed isPad s := by
  intro hc
  simpa [lbCan] using hc

/-- 从 DRAM 取(现在的 RTL)会撞:8 行输入、上下各一行 padding(第 0 行和第 9 行)。取数先落第 0~7 行,窗口前进一行,
    再落第 8 行(最后一行真实数据,信用正好用完),紧接着的第 9 行是 padding —— 允许落,而 9 = 1 + 8,压在第 1 行的槽上。
    仿真里看到的就是这个次序(56 行时是「第 57 行落在还放着第 49 行的槽上,窗口最老一行是第 49 行」)。 -/
theorem lb_mcif_collides :
    let isPad : Nat → Bool := fun r => r == 0 || r == 9
    let s := lbRun .mcif isPad ⟨0, 0⟩ [false, false, false, false, false, false, false, false, true, false]
    s = ⟨1, 9⟩ ∧ lbCan .mcif isPad s = true ∧ ¬ (s.fr < s.wbr + 8) := by decide

/-- 融合那条路多留的一行只盖得住一行:底部有两行 padding(8 行输入,第 0、1 行和第 10、11 行是 padding)时,
    第二行 padding 照样压在窗口最老一行的槽上(11 = 3 + 8)。`LbOnePad` 这个前提去不掉。 -/
theorem lb_stream_two_pads_collide :
    let isPad : Nat → Bool := fun r => r < 2 || r ≥ 10
    let s := lbRun .stream isPad ⟨0, 0⟩
      [false, false, false, false, false, false, false, true, false, true, false, true, false, false]
    s = ⟨3, 11⟩ ∧ lbCan .stream isPad s = true ∧ ¬ (s.fr < s.wbr + 8) := by decide

/-- 同样两个形状用候选改法走同样的次序:停在信用上,不撞。 -/
theorem lb_fixed_same_traces :
    (let isPad : Nat → Bool := fun r => r == 0 || r == 9
     lbCan .fixed isPad (lbRun .fixed isPad ⟨0, 0⟩ [false, false, false, false, false, false, false, false, true, false]) = false) ∧
    (let isPad : Nat → Bool := fun r => r < 2 || r ≥ 10
     lbCan .fixed isPad (lbRun .fixed isPad ⟨0, 0⟩
       [false, false, false, false, false, false, false, true, false, true, false, true, false, false]) = false) := by decide

end Aivado
