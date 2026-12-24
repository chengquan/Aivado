/-
Pool.lean —— INT8 空间池化(ops/pool)的模型和定理。

硬件把二维池化拆成两级一维的:先沿宽度(pool_1d_calculation,每通道 12 位),再沿高度(pool_2d_calculation,每通道 16 位),
整幅图由软件切成宽度 tile × 高度 tile,硬件按寄存器里的数去数。这里分四部分:

  1. 窗口归约 plWin(min / max / 求和;带 padding 的窗口第一个元素先与 0 比)
       · plWin_sum / plWin_max_* / plWin_min_*    它算的就是窗口里各元素(带 padding 时再加一个 0)的和 / 最大 / 最小
       · plWin_bounds8 / plWin_bounds12           逐级的范围:窗口 ≤ 15 个 INT8 时 12 位够,再叠 ≤ 16 行时 16 位够
       · plWinW_eq                                带截位的硬件模型在这个范围里与不截位的相同
  2. 输出一级 plOut(min / max 取低 8 位;avg 乘 One_div_KxKy、取 [15:8]、可选加 bit 7)
       · pl_avg_fits / plOut_avg                  avg 的乘积不溢出 16 位、结果不溢出 8 位(RTL 注释里那句 won't overflow)
       · pl_avg_pow2 / pl_avg_round               Kx·Ky 整除 256 时 floor 档就是 ⌊和 / (Kx·Ky)⌋;默认档是四舍五入
  3. 切块:寄存器 → 每个 tile 的尺寸、起点、读地址(PlCfg)
       · pl_wbias / pl_col / pl_hbias             固件那套切法下,tile 里的读地址换算回整幅图就是标准窗口的列 / 行
       · plCfgOk                                  一个可以直接算的检查:各 tile 不超缓冲深度、读次数寄存器 = 实际读次数 …
  4. ping-pong 缓冲写侧的握手(pool_1d_dat2buf / pool_2d_dat2buf + 两个缓冲 + 读侧)
       · pp_step_inv / pp_safe                    上游不在「一行最后一拍被收下的下一拍」给数据 ⇒ 不会有数据被握手却没写进缓冲
       · pp_drop_iff / pp_rdy_mismatch            丢数只有这一种情形;「两个 rdy 的或」与「被选中那个的 rdy」也只在这一种拍上不同
       · pp_drop_reachable                        没有这个前提时确实会丢(一条具体的输入序列)
       · pp_fix_inv / pp_fix_no_drop              把对上游的 ready 换成「被选中那个缓冲的 rdy」之后,任何输入都不丢

       · pp_rd_or                                读侧「有一个可读」与「被选中的可读」不会分叉(pool_2d_fsm 头注里那条疑点)
  5. 「下游 FIFO 这一拍不满就发读」而数据下一拍才到(rfStep)
       · rf_drop_reachable / rf_fix_safe          现在的写法会多进一个而被丢;留一个空位之后对任何输入都不丢

对拍:formal/cosim/tb_pool_lean.v 用的期望值就是这里的 plPix;监视器 lean_pool_monitor.v 把第 4 部分的模型接在 RTL 旁边逐拍比。
-/
import AivadoFormal.Int8Mac

namespace Aivado

/-! ## 1. 窗口归约 -/

/-- 归约方式(CTRL 的子功能,B4 之前的 reg2 pooling_method:0 = min,1 = max,其它 = avg;avg 在这两级里只求和)。 -/
inductive PlM where
  | min | max | sum
  deriving DecidableEq, Repr

/-- 一步(win_acc_nxt 在 kx_cnt ≠ 0 时的取值),写法照 RTL:新元素 x 与累计值 acc 比。 -/
def plStep (m : PlM) (acc x : Int) : Int :=
  match m with
  | .min => if x > acc then acc else x
  | .max => if x > acc then x else acc
  | .sum => x + acc

/-- 窗口第一个元素(kx_cnt = 0):pad = 这个窗口挨着 padding。min / max 先与 0 比,求和不变。 -/
def plFirst (m : PlM) (pad : Bool) (x : Int) : Int :=
  if pad then
    match m with
    | .min => if x > 0 then 0 else x
    | .max => if x > 0 then x else 0
    | .sum => x
  else x

/-- 下标 0..k 这 k+1 个元素归约的结果。 -/
def plWin (m : PlM) (pad : Bool) (x : Nat → Int) : Nat → Int
  | 0 => plFirst m pad (x 0)
  | k + 1 => plStep m (plWin m pad x k) (x (k + 1))

/-- 求和:就是这 k+1 个元素的和,padding 不影响(相当于加了若干个 0)。 -/
theorem plWin_sum (pad : Bool) (x : Nat → Int) (k : Nat) : plWin .sum pad x k = sumTo (k + 1) x := by
  induction k with
  | zero => cases pad <;> simp [plWin, plFirst, sumTo]
  | succ k ih => simp only [plWin, plStep, ih, sumTo]; omega

/-- max:不小于窗口里的每一个元素。 -/
theorem plWin_max_ge (pad : Bool) (x : Nat → Int) (k i : Nat) (hi : i ≤ k) : x i ≤ plWin .max pad x k := by
  induction k with
  | zero =>
    have : i = 0 := by omega
    subst this
    cases pad
    · simp [plWin, plFirst]
    · by_cases h : x 0 > 0
      · simp [plWin, plFirst, h]
      · simp only [plWin, plFirst, h, ↓reduceIte]; omega
  | succ k ih =>
    simp only [plWin, plStep]
    by_cases h : i = k + 1
    · subst h; split <;> omega
    · have := ih (by omega); split <;> omega

/-- max:带 padding 时不小于 0。 -/
theorem plWin_max_pad (x : Nat → Int) (k : Nat) : 0 ≤ plWin .max true x k := by
  induction k with
  | zero => by_cases h : x 0 > 0 <;> simp [plWin, plFirst, h] <;> omega
  | succ k ih => simp only [plWin, plStep]; split <;> omega

/-- max:取到的是窗口里的某个元素,或者(带 padding 时)是 0。三条合起来:它就是「窗口元素 ∪ {padding 的 0}」的最大值。 -/
theorem plWin_max_attained (pad : Bool) (x : Nat → Int) (k : Nat) :
    (∃ i, i ≤ k ∧ plWin .max pad x k = x i) ∨ (pad = true ∧ plWin .max pad x k = 0) := by
  induction k with
  | zero =>
    cases pad
    · left; exact ⟨0, Nat.le_refl 0, by simp [plWin, plFirst]⟩
    · by_cases h : x 0 > 0
      · left; exact ⟨0, Nat.le_refl 0, by simp [plWin, plFirst, h]⟩
      · right; exact ⟨rfl, by simp [plWin, plFirst, h]⟩
  | succ k ih =>
    simp only [plWin, plStep]
    by_cases h : x (k + 1) > plWin .max pad x k
    · left; exact ⟨k + 1, Nat.le_refl _, by simp [h]⟩
    · simp only [h, ↓reduceIte]
      rcases ih with ⟨i, hi, e⟩ | ⟨hp, e⟩
      · left; exact ⟨i, by omega, e⟩
      · right; exact ⟨hp, e⟩

/-- min:不大于窗口里的每一个元素。 -/
theorem plWin_min_le (pad : Bool) (x : Nat → Int) (k i : Nat) (hi : i ≤ k) : plWin .min pad x k ≤ x i := by
  induction k with
  | zero =>
    have : i = 0 := by omega
    subst this
    cases pad
    · simp [plWin, plFirst]
    · by_cases h : x 0 > 0
      · simp [plWin, plFirst, h] <;> omega
      · simp only [plWin, plFirst, h, ↓reduceIte]; omega
  | succ k ih =>
    simp only [plWin, plStep]
    by_cases h : i = k + 1
    · subst h; split <;> omega
    · have := ih (by omega); split <;> omega

/-- min:带 padding 时不大于 0。 -/
theorem plWin_min_pad (x : Nat → Int) (k : Nat) : plWin .min true x k ≤ 0 := by
  induction k with
  | zero => by_cases h : x 0 > 0 <;> simp [plWin, plFirst, h] <;> omega
  | succ k ih => simp only [plWin, plStep]; split <;> omega

/-- min:取到的是窗口里的某个元素,或者(带 padding 时)是 0。 -/
theorem plWin_min_attained (pad : Bool) (x : Nat → Int) (k : Nat) :
    (∃ i, i ≤ k ∧ plWin .min pad x k = x i) ∨ (pad = true ∧ plWin .min pad x k = 0) := by
  induction k with
  | zero =>
    cases pad
    · left; exact ⟨0, Nat.le_refl 0, by simp [plWin, plFirst]⟩
    · by_cases h : x 0 > 0
      · right; exact ⟨rfl, by simp [plWin, plFirst, h]⟩
      · left; exact ⟨0, Nat.le_refl 0, by simp [plWin, plFirst, h]⟩
  | succ k ih =>
    simp only [plWin, plStep]
    by_cases h : x (k + 1) > plWin .min pad x k
    · simp only [h, ↓reduceIte]
      rcases ih with ⟨i, hi, e⟩ | ⟨hp, e⟩
      · left; exact ⟨i, by omega, e⟩
      · right; exact ⟨hp, e⟩
    · left; exact ⟨k + 1, Nat.le_refl _, by simp [h]⟩

/-- 范围(1D 级):元素是 INT8 时,k+1 个元素归约的结果在 [−128(k+1), 127(k+1)] 里(min / max 当然更窄,这里只为位宽)。 -/
theorem plWin_bounds8 (m : PlM) (pad : Bool) (x : Nat → Int) (k : Nat)
    (hx : ∀ i, i ≤ k → -128 ≤ x i ∧ x i ≤ 127) :
    -128 * ((k : Int) + 1) ≤ plWin m pad x k ∧ plWin m pad x k ≤ 127 * ((k : Int) + 1) := by
  induction k with
  | zero =>
    have h := hx 0 (Nat.le_refl 0)
    cases pad <;> cases m <;> simp only [plWin, plFirst] <;> (try split) <;> omega
  | succ k ih =>
    have hk := hx (k + 1) (Nat.le_refl _)
    have ih' := ih (fun i hi => hx i (by omega))
    cases m <;> simp only [plWin, plStep] <;> (try split) <;> omega

/-- 范围(2D 级):元素是 1D 级的结果(窗口 ≤ 15 列,落在 [−1920, 1905])时,k+1 行归约的结果在 [−1920(k+1), 1905(k+1)] 里。 -/
theorem plWin_bounds12 (m : PlM) (pad : Bool) (x : Nat → Int) (k : Nat)
    (hx : ∀ i, i ≤ k → -1920 ≤ x i ∧ x i ≤ 1905) :
    -1920 * ((k : Int) + 1) ≤ plWin m pad x k ∧ plWin m pad x k ≤ 1905 * ((k : Int) + 1) := by
  induction k with
  | zero =>
    have h := hx 0 (Nat.le_refl 0)
    cases pad <;> cases m <;> simp only [plWin, plFirst] <;> (try split) <;> omega
  | succ k ih =>
    have hk := hx (k + 1) (Nat.le_refl _)
    have ih' := ih (fun i hi => hx i (by omega))
    cases m <;> simp only [plWin, plStep] <;> (try split) <;> omega

/-- 把一个整数截成 8 / 12 / 16 位有符号数(寄存器只有这么宽)。 -/
def sx8 (v : Int) : Int := (v + 128) % 256 - 128
def sx12 (v : Int) : Int := (v + 2048) % 4096 - 2048
def sx16 (v : Int) : Int := (v + 32768) % 65536 - 32768

theorem sx8_id (v : Int) (h : -128 ≤ v ∧ v ≤ 127) : sx8 v = v := by unfold sx8; omega
theorem sx12_id (v : Int) (h : -2048 ≤ v ∧ v ≤ 2047) : sx12 v = v := by unfold sx12; omega
theorem sx16_id (v : Int) (h : -32768 ≤ v ∧ v ≤ 32767) : sx16 v = v := by unfold sx16; omega

/-- 硬件的归约:每一步的结果都存进一个只有 w 位的寄存器(wr = 截位)。 -/
def plWinW (wr : Int → Int) (m : PlM) (pad : Bool) (x : Nat → Int) : Nat → Int
  | 0 => wr (plFirst m pad (x 0))
  | k + 1 => wr (plStep m (plWinW wr m pad x k) (x (k + 1)))

/-- 每一步都没超出寄存器的范围时,带截位的与不带的相同。 -/
theorem plWinW_eq (wr : Int → Int) (m : PlM) (pad : Bool) (x : Nat → Int) (k : Nat)
    (h : ∀ j, j ≤ k → wr (plWin m pad x j) = plWin m pad x j) :
    plWinW wr m pad x k = plWin m pad x k := by
  induction k with
  | zero => have := h 0 (Nat.le_refl 0); simpa [plWinW, plWin] using this
  | succ k ih =>
    have e := ih (fun j hj => h j (by omega))
    have := h (k + 1) (Nat.le_refl _)
    simp only [plWinW, e]
    simpa [plWin] using this

/-- ★1D 级 12 位够用:窗口不超过 15 列(kx_cnt 是 4 位)、输入是 INT8 时,12 位的 win_acc 不会回绕。 -/
theorem pl1d_fits12 (m : PlM) (pad : Bool) (x : Nat → Int) (k : Nat) (hk : k < 15)
    (hx : ∀ i, i ≤ k → -128 ≤ x i ∧ x i ≤ 127) :
    plWinW sx12 m pad x k = plWin m pad x k ∧ -1920 ≤ plWin m pad x k ∧ plWin m pad x k ≤ 1905 := by
  have hb := plWin_bounds8 m pad x k hx
  refine ⟨plWinW_eq sx12 m pad x k (fun j hj => ?_), by omega, by omega⟩
  have hbj := plWin_bounds8 m pad x j (fun i hi => hx i (by omega))
  exact sx12_id _ (by omega)

/-- ★2D 级 16 位够用:tile 不超过 16 行(h_ky_cnt 是 4 位)、每行是上面那个范围里的 1D 结果时,16 位的 win_acc 不会回绕。 -/
theorem pl2d_fits16 (m : PlM) (pad : Bool) (x : Nat → Int) (k : Nat) (hk : k < 16)
    (hx : ∀ i, i ≤ k → -1920 ≤ x i ∧ x i ≤ 1905) :
    plWinW sx16 m pad x k = plWin m pad x k ∧ -30720 ≤ plWin m pad x k ∧ plWin m pad x k ≤ 30480 := by
  have hb := plWin_bounds12 m pad x k hx
  refine ⟨plWinW_eq sx16 m pad x k (fun j hj => ?_), by omega, by omega⟩
  have hbj := plWin_bounds12 m pad x j (fun i hi => hx i (by omega))
  exact sx16_id _ (by omega)

/-! ## 2. 输出一级 -/

/-- 一路输出(pool_2d_calculation 第 4 节;Tin_factor = 1):v = 2D 级的 16 位结果,r = One_div_KxKy(9 位,不带符号),
    fl = 编译宏 POOL_AVG_FLOOR。min / max 取低 8 位;avg:product = v × r 留低 16 位,取 [15:8],默认再加 bit 7。 -/
def plOut (m : PlM) (fl : Bool) (r : Int) (v : Int) : Int :=
  match m with
  | .sum => sx8 (sx16 (v * r) / 256 + (if fl then 0 else sx16 (v * r) / 128 % 2))
  | _ => sx8 v

/-- avg 的乘积不溢出:v 是 n 个 INT8 的和(n ≥ 1),乘数 r ≥ 0 且 r·n ≤ 256
    (固件写 r = ⌊256 / (Kx·Ky)⌋,窗口里真实元素的个数 n ≤ Kx·Ky)。 -/
theorem pl_avg_fits (v r n : Int) (hr : 0 ≤ r) (hrn : r * n ≤ 256)
    (hv : -128 * n ≤ v ∧ v ≤ 127 * n) : -32768 ≤ v * r ∧ v * r ≤ 32512 := by
  have h1 : 0 ≤ (127 * n - v) * r := Int.mul_nonneg (by omega) hr
  have h2 : 0 ≤ (v + 128 * n) * r := Int.mul_nonneg (by omega) hr
  have e1 : (127 * n - v) * r = 127 * (r * n) - v * r := by grind
  have e2 : (v + 128 * n) * r = v * r + 128 * (r * n) := by grind
  rw [e1] at h1; rw [e2] at h2
  constructor <;> omega

/-- ★avg 一路的输出:乘积不回绕,结果落在 INT8 里(RTL 注释 "won't overflow because it is mean OP" 说的就是这个)。
    floor 档 = ⌊v·r / 256⌋;默认档 = ⌊(v·r + 128) / 256⌋(四舍五入,.5 向上)。 -/
theorem plOut_avg (fl : Bool) (v r n : Int) (hr : 0 ≤ r) (hrn : r * n ≤ 256)
    (hv : -128 * n ≤ v ∧ v ≤ 127 * n) :
    plOut .sum fl r v = (if fl then v * r / 256 else (v * r + 128) / 256) ∧
    -128 ≤ plOut .sum fl r v ∧ plOut .sum fl r v ≤ 127 := by
  have hp := pl_avg_fits v r n hr hrn hv
  have e16 : sx16 (v * r) = v * r := sx16_id _ (by omega)
  simp only [plOut, e16]
  cases fl
  · simp only [Bool.false_eq_true, ↓reduceIte]
    have e : sx8 (v * r / 256 + v * r / 128 % 2) = (v * r + 128) / 256 := by unfold sx8; omega
    rw [e]; omega
  · simp only [↓reduceIte, Int.add_zero]
    have e : sx8 (v * r / 256) = v * r / 256 := sx8_id _ (by omega)
    rw [e]; omega

/-- Kx·Ky = N 整除 256(r·N = 256)时,floor 档的 avg 正好是 ⌊和 / N⌋。N 不整除 256 时乘数被截小,结果偏小(量的数见 README)。 -/
theorem pl_avg_pow2 (v r N : Int) (hr : 0 < r) (h : r * N = 256) : v * r / 256 = v / N := by
  rw [← h, Int.mul_comm r N]
  exact Int.mul_ediv_mul_of_pos_left v N hr

/-- min / max 一路的输出:结果本来就是 INT8,取低 8 位不变。 -/
theorem plOut_minmax (m : PlM) (hm : m ≠ .sum) (fl : Bool) (r v : Int) (hv : -128 ≤ v ∧ v ≤ 127) :
    plOut m fl r v = v := by
  cases m
  · exact sx8_id v hv
  · exact sx8_id v hv
  · exact absurd rfl hm

/-! ## 3. 切块:寄存器 → tile 的尺寸、起点、读地址 -/

/-- 和切块有关的寄存器(注释里是 B4 之前的寄存器号;B4 的位置见 docs/csr/pool_csr.md 末尾那张表)。 -/
structure PlCfg where
  Kx : Nat    -- 19
  Sx : Nat    -- 21
  Pl : Nat    -- 26 P_left
  Pr : Nat    -- 24 P_right
  nW : Nat    -- 12 split_w_num
  fwi : Nat   -- 13
  mwi : Nat   -- 14
  lwi : Nat   -- 15
  fwo : Nat   -- 16
  mwo : Nat   -- 17
  lwo : Nat   -- 18
  ovx : Nat   -- 35 overlap_x
  r1f : Nat   -- 37 first_1D_rd_addr_max(一行要从 1D 缓冲读几次)
  r1m : Nat   -- 38
  r1l : Nat   -- 39
  nH : Nat    -- 31 split_h_num(= 11 h_out)
  fhi : Nat   -- 32
  mhi : Nat   -- 33
  lhi : Nat   -- 34
  ovy : Nat   -- 36 overlap_y
  Pu : Nat    -- 27 P_up
  Pd : Nat    -- 30 P_down
  deriving Repr

namespace PlCfg

/-- 各级里那个 case(序号):0 取 first,最后一个取 last,其余取 middle;只有一个 tile 时取 first。 -/
def sel3 (n i : Nat) (f m l : Nat) : Nat := if i = 0 then f else if i = n - 1 then l else m

def wIn (c : PlCfg) (tw : Nat) : Nat := sel3 c.nW tw c.fwi c.mwi c.lwi
def wOut (c : PlCfg) (tw : Nat) : Nat := sel3 c.nW tw c.fwo c.mwo c.lwo
def rd1 (c : PlCfg) (tw : Nat) : Nat := sel3 c.nW tw c.r1f c.r1m c.r1l
def hIn (c : PlCfg) (th : Nat) : Nat := sel3 c.nH th c.fhi c.mhi c.lhi

/-- 宽度 tile 在整幅图里的起始列(pool_rdma 的 w_bias,不含 burst 号那一项)。 -/
def wBias (c : PlCfg) (tw : Nat) : Nat := if tw = 0 then 0 else (tw - 1) * (c.mwi - c.ovx) + c.fwi - c.ovx
/-- 高度 tile 的起始行(h_bias)。 -/
def hBias (c : PlCfg) (th : Nat) : Nat := if th = 0 then 0 else (th - 1) * (c.mhi - c.ovy) + c.fhi - c.ovy
/-- 宽度 tile 的第一个输出列在整幅图里的列号(pool_wdma 的 col_bias)。 -/
def oBias (c : PlCfg) (tw : Nat) : Nat := if tw = 0 then 0 else (tw - 1) * c.mwo + c.fwo

/-- 当前输出列是整幅图最左 / 最右的那一列(first_wout_region / last_wout_region)。 -/
def firstCol (tw o : Nat) : Bool := tw == 0 && o == 0
def lastCol (c : PlCfg) (tw o : Nat) : Bool := tw == c.nW - 1 && o == c.wOut tw - 1

/-- 窗口长度 Kx_now:最左列 Kx − P_left,最右列 Kx − P_right,其余 Kx(最左优先)。 -/
def kxNow (c : PlCfg) (tw o : Nat) : Nat :=
  if firstCol tw o then c.Kx - c.Pl else if c.lastCol tw o then c.Kx - c.Pr else c.Kx

/-- 读 1D 缓冲的地址(4 位;减法在硬件里是回绕的,这里照样算)。 -/
def rdAddr (c : PlCfg) (tw o kx : Nat) : Nat :=
  if tw = 0 ∧ o ≠ 0 then (o * c.Sx + kx + 4096 - c.Pl) % 16 else (o * c.Sx + kx) % 16

/-- 这个窗口挨着左 / 右 padding(1D 级)、上 / 下 padding(2D 级)。 -/
def pad1 (c : PlCfg) (tw o : Nat) : Bool := (firstCol tw o && decide (0 < c.Pl)) || (c.lastCol tw o && decide (0 < c.Pr))
def pad2 (c : PlCfg) (th : Nat) : Bool := (th == 0 && decide (0 < c.Pu)) || (th == c.nH - 1 && decide (0 < c.Pd))

/-- 一行里实际要读的次数 = 各输出列窗口长度之和。寄存器 37–39 必须正好等于它。 -/
def rdSum (c : PlCfg) (tw : Nat) : Nat := (List.range (c.wOut tw)).foldl (fun a o => a + c.kxNow tw o) 0

/-- 一份可以直接算的检查:硬件不检查、软件必须保证的那些条件。
    每个 tile:输入列数 1..16(1D 缓冲深 16)、输出列数 ≥ 1、输出列数 × 行数 ≤ 32(2D 缓冲深 32)、行数 1..16(4 位计数器)、
    每个窗口长度 1..15、读地址不回绕且落在写进去的范围里、读次数寄存器 = 实际读次数且 ≤ 31(寄存器 5 位)。 -/
def ok (c : PlCfg) : Bool :=
  decide (0 < c.nW) && decide (0 < c.nH) && decide (c.Kx ≤ 15) &&
  (List.range c.nW).all (fun tw =>
    decide (0 < c.wIn tw) && decide (c.wIn tw ≤ 16) && decide (0 < c.wOut tw) &&
    decide (c.rd1 tw = c.rdSum tw) && decide (c.rd1 tw ≤ 31) &&
    (List.range (c.wOut tw)).all (fun o =>
      decide (0 < c.kxNow tw o) &&
      (List.range (c.kxNow tw o)).all (fun kx =>
        decide ((if tw = 0 ∧ o ≠ 0 then c.Pl ≤ o * c.Sx else True)) &&
        decide ((if tw = 0 ∧ o ≠ 0 then o * c.Sx + kx - c.Pl else o * c.Sx + kx) < c.wIn tw))) &&
    (List.range c.nH).all (fun th => decide (c.wOut tw * c.hIn th ≤ 32))) &&
  (List.range c.nH).all (fun th => decide (0 < c.hIn th) && decide (c.hIn th ≤ 16))

end PlCfg

open PlCfg in
/-- 硬件算的一个 1D 结果:宽度 tile tw 的第 o 个输出列,row = 这一行在整幅图里的各列(一个通道)。 -/
def pl1D (c : PlCfg) (m : PlM) (row : Nat → Int) (tw o : Nat) : Int :=
  plWinW sx12 m (c.pad1 tw o) (fun kx => row (c.wBias tw + c.rdAddr tw o kx)) (c.kxNow tw o - 1)

open PlCfg in
/-- 硬件算的一个输出(一个通道):高度 tile th、宽度 tile tw 的第 o 个输出列;img r col = 输入特征图第 r 行第 col 列。
    写回的位置是输出第 th 行、第 oBias tw + o 列。 -/
def plPix (c : PlCfg) (m : PlM) (fl : Bool) (r : Int) (img : Nat → Nat → Int) (th tw o : Nat) : Int :=
  plOut m fl r (plWinW sx16 m (c.pad2 th) (fun k => pl1D c m (img (c.hBias th + k)) tw o) (c.hIn th - 1))

/-- 宽度方向固件那套切法满足的关系(sdk 里几份 run_pool 都是这么算的):
    overlap_x = Kx − Sx;中间 tile 的输入列数 = 输出列数 × Sx + overlap_x;第一个 tile 的输入列数 = (输出列数 − 1) × Sx + Kx − P_left;
    P_left ≤ Sx(只有最左的输出列碰得到左 padding —— 硬件只给这一列缩短窗口)。 -/
structure PlWRel (c : PlCfg) : Prop where
  h1 : c.ovx + c.Sx = c.Kx
  h2 : c.mwi = c.mwo * c.Sx + c.ovx
  h3 : c.fwi + c.Pl = (c.fwo - 1) * c.Sx + c.Kx
  h4 : 0 < c.fwo
  h5 : c.Pl ≤ c.Sx

/-- 第 tw 个(tw ≥ 1)宽度 tile 的起始列 = 它第一个输出列的列号 × Sx − P_left:正好是那个输出列的标准窗口的起点。 -/
theorem pl_wbias (c : PlCfg) (rel : PlWRel c) (tw : Nat) (h : 0 < tw) :
    c.wBias tw + c.Pl = c.oBias tw * c.Sx := by
  have e1 : c.mwi - c.ovx = c.mwo * c.Sx := by have := rel.h2; omega
  have e2 : (c.fwo - 1 + 1) * c.Sx = (c.fwo - 1) * c.Sx + c.Sx := Nat.succ_mul _ _
  have e3 : c.fwo - 1 + 1 = c.fwo := by have := rel.h4; omega
  rw [e3] at e2
  have h1 := rel.h1; have h3 := rel.h3; have h5 := rel.h5
  have ht : ¬ tw = 0 := by omega
  simp only [PlCfg.wBias, PlCfg.oBias, ht, ↓reduceIte, e1, Nat.add_mul, Nat.mul_assoc]
  omega

/-- ★切块不改变窗口的列:宽度 tile tw 的第 o 个输出列(不是整幅图最左那一列)读的第 kx 个元素,
    在整幅图里的列号 + P_left = (这个输出列在整幅图里的列号)× Sx + kx。也就是标准窗口的第 kx 列。
    (最左那一列:窗口缩短成 Kx − P_left,读地址 0..,对应标准窗口的第 P_left.. 列,见 pl_col_first。) -/
theorem pl_col (c : PlCfg) (rel : PlWRel c) (tw o kx : Nat) (hg : 0 < tw ∨ 0 < o)
    (hnw : (if tw = 0 then o * c.Sx + kx - c.Pl else o * c.Sx + kx) < 16)
    (hpl : tw = 0 → c.Pl ≤ o * c.Sx) :
    c.wBias tw + c.rdAddr tw o kx + c.Pl = (c.oBias tw + o) * c.Sx + kx := by
  by_cases ht : tw = 0
  · subst ht
    have ho : o ≠ 0 := by omega
    have hp := hpl rfl
    simp only [↓reduceIte] at hnw
    simp only [PlCfg.wBias, PlCfg.rdAddr, PlCfg.oBias, ↓reduceIte, ho, ne_eq, not_false_eq_true, and_self,
      Nat.zero_add]
    omega
  · have hb := pl_wbias c rel tw (by omega)
    simp only [ht, ↓reduceIte] at hnw
    simp only [PlCfg.rdAddr, ht, false_and, ↓reduceIte, Nat.add_mul]
    rw [Nat.mod_eq_of_lt hnw]
    omega

/-- 整幅图最左的输出列:读的是第 0 .. Kx − P_left − 1 列,即标准窗口去掉落在左 padding 里的那 P_left 列。 -/
theorem pl_col_first (c : PlCfg) (kx : Nat) (h : kx < 16) : c.wBias 0 + c.rdAddr 0 0 kx = kx := by
  simp only [PlCfg.wBias, PlCfg.rdAddr, ↓reduceIte, ne_eq, not_true_eq_false, and_false, Nat.zero_mul, Nat.zero_add]
  exact Nat.mod_eq_of_lt h

/-- 高度方向(固件的切法:每个高度 tile 出一行):overlap_y = Ky − Sy,中间 tile Ky 行,第一个 tile Ky − P_up 行。
    第 th 个(th ≥ 1)高度 tile 的起始行 + P_up = th × Sy:正好是第 th 个输出行的标准窗口的起点。 -/
theorem pl_hbias (c : PlCfg) (Ky Sy : Nat) (h1 : c.ovy + Sy = Ky) (h2 : c.mhi = Ky) (h3 : c.fhi + c.Pu = Ky)
    (h4 : c.Pu ≤ Sy) (th : Nat) (h : 0 < th) : c.hBias th + c.Pu = th * Sy := by
  have e1 : c.mhi - c.ovy = Sy := by omega
  have e2 : (th - 1 + 1) * Sy = (th - 1) * Sy + Sy := Nat.succ_mul _ _
  have e3 : th - 1 + 1 = th := by omega
  rw [e3] at e2
  have ht : ¬ th = 0 := by omega
  simp only [PlCfg.hBias, ht, ↓reduceIte, e1]
  omega

/-! ## 4. ping-pong 缓冲写侧的握手

两个缓冲轮流用:写侧(conv_dma_dat2buf)写满一个就换另一个,读侧(fsm)读完一个再换。缓冲各有一位 wr_mode:写到最后一个地址后转成
读模式,读满次数后转回写模式。写侧的写使能在握手之后打了一拍才到缓冲,所以最后一拍被收下之后的那一拍,pingpong_wr_sel 已经
翻了,而刚写完的缓冲还在写模式。RTL 对上游的 ready 是「两个缓冲 wr_rdy 的或」。

状态只留和握手有关的 7 位;一行有几列、要读几次由输入 wl / rl 给(「这一拍若被收下就是本行最后一拍」「这一次读若发生就是最后一次」),
所以下面的定理对任何行宽、任何读次数、每行不一样都成立。 -/

structure PP where
  wsel : Bool    -- pingpong_wr_sel:写侧选中哪个缓冲
  pv : Bool      -- 打过一拍的写使能(wr_dat_vld0 | wr_dat_vld1)
  pb : Bool      -- 它写的是哪个缓冲
  pl : Bool      -- 它是不是一行的最后一拍(写地址 = 个数 − 1)
  m0 : Bool      -- 缓冲 0 的 wr_mode
  m1 : Bool      -- 缓冲 1 的 wr_mode
  rsel : Bool    -- pingpong_rd_sel:读侧选中哪个缓冲
  deriving DecidableEq, Repr

def PP.mode (s : PP) (b : Bool) : Bool := if b then s.m1 else s.m0

def pp0 : PP := ⟨false, false, false, false, true, true, false⟩

/-- 对上游的 ready。fix = false:现在的 RTL(两个缓冲的或);fix = true:只看被选中的那个缓冲。 -/
def ppRdy (fix : Bool) (s : PP) : Bool := if fix then s.mode s.wsel else (s.m0 || s.m1)

/-- 这一拍有数据被握手、却写不进任何缓冲(被选中的那个不在写模式)。 -/
def ppDrop (fix : Bool) (s : PP) (vld : Bool) : Bool := vld && ppRdy fix s && !(s.mode s.wsel)

/-- 一拍。vld = 上游这一拍有数据;rd = 读侧这一拍想读(在工作、下游 FIFO 不满);wl / rl 见上。 -/
def ppStep (fix : Bool) (s : PP) (vld rd wl rl : Bool) : PP :=
  let acc := vld && ppRdy fix s
  let rlast := rd && !(s.mode s.rsel) && rl
  let nm (b : Bool) : Bool :=
    if rlast && (s.rsel == b) then true
    else if s.pv && (s.pb == b) && s.pl && s.mode b then false
    else s.mode b
  { wsel := if acc && wl then !s.wsel else s.wsel
    pv := acc && s.mode s.wsel
    pb := s.wsel
    pl := wl
    m0 := nm false
    m1 := nm true
    rsel := if rlast then !s.rsel else s.rsel }

/-- 不变式:写使能只落在写模式的缓冲上;最后一拍的写使能落在刚被换下的那个缓冲上;
    读写两侧的选择位和两个缓冲的模式之间的关系(读侧总是先读先写完的那个)。 -/
def ppInv (s : PP) : Bool :=
  (!s.pv || s.mode s.pb) &&
  (!(s.pv && s.pl) || (s.pb == !s.wsel)) &&
  (if s.pv && s.pl then
     s.rsel == (if s.mode s.wsel then !s.wsel else s.wsel)
   else if s.mode s.wsel then
     s.rsel == (if s.mode (!s.wsel) then s.wsel else !s.wsel)
   else
     !(s.mode (!s.wsel)) && (s.rsel == s.wsel))

private def ppChk (fix wsel pv pb pl m0 m1 rsel vld rd wl rl : Bool) : Bool :=
  let s : PP := ⟨wsel, pv, pb, pl, m0, m1, rsel⟩
  !(ppInv s) || (!fix && s.pv && s.pl && vld) ||
    (ppInv (ppStep fix s vld rd wl rl) && !(ppDrop fix s vld))

private theorem ppChk_all (fix wsel pv pb pl m0 m1 rsel vld rd wl rl : Bool) :
    ppChk fix wsel pv pb pl m0 m1 rsel vld rd wl rl = true := by
  cases fix <;> cases wsel <;> cases pv <;> cases pb <;> cases pl <;> cases m0 <;> cases m1 <;> cases rsel <;>
    cases vld <;> cases rd <;> cases wl <;> cases rl <;> rfl

/-- ★一步:不变式成立、并且「上一拍收下的是一行的最后一拍」时上游这一拍没有数据 ⇒ 不变式保持,这一拍不丢数。 -/
theorem pp_step_inv (s : PP) (vld rd wl rl : Bool) (hI : ppInv s = true)
    (hE : (s.pv && s.pl && vld) = false) :
    ppInv (ppStep false s vld rd wl rl) = true ∧ ppDrop false s vld = false := by
  have h := ppChk_all false s.wsel s.pv s.pb s.pl s.m0 s.m1 s.rsel vld rd wl rl
  simp only [ppChk, hI, hE, Bool.not_true, Bool.false_or, Bool.and_eq_true, Bool.not_eq_true',
    Bool.not_false, Bool.true_and] at h
  exact h

/-- 丢数只有一种情形:上一拍收下的是一行的最后一拍(pv ∧ pl),这一拍上游又有数据,而要写的那个缓冲还没被读完。 -/
theorem pp_drop_iff (s : PP) (vld : Bool) (hI : ppInv s = true) :
    ppDrop false s vld = (vld && s.pv && s.pl && !(s.mode s.wsel)) := by
  obtain ⟨wsel, pv, pb, pl, m0, m1, rsel⟩ := s
  revert hI
  cases wsel <;> cases pv <;> cases pb <;> cases pl <;> cases m0 <;> cases m1 <;> cases rsel <;> cases vld <;> decide

/-- 「两个 rdy 的或」与「被选中那个缓冲的 rdy」只在同一种拍上不同。 -/
theorem pp_rdy_mismatch (s : PP) (hI : ppInv s = true) :
    (ppRdy false s != s.mode s.wsel) = (s.pv && s.pl && !(s.mode s.wsel)) := by
  obtain ⟨wsel, pv, pb, pl, m0, m1, rsel⟩ := s
  revert hI
  cases wsel <;> cases pv <;> cases pb <;> cases pl <;> cases m0 <;> cases m1 <;> cases rsel <;> decide

/-- 读侧:「两个缓冲里有一个可读」与「被选中的那个可读」是一回事(不变式成立时)。
    pool_2d_fsm 的计数器推进条件用的是前者、发出的读用的是后者(头注里标了 ⚠);有这条,两者不会分叉。 -/
theorem pp_rd_or (s : PP) (hI : ppInv s = true) : (!s.m0 || !s.m1) = !(s.mode s.rsel) := by
  obtain ⟨wsel, pv, pb, pl, m0, m1, rsel⟩ := s
  revert hI
  cases wsel <;> cases pv <;> cases pb <;> cases pl <;> cases m0 <;> cases m1 <;> cases rsel <;> decide

/-- 从复位状态起跑 t 拍;inp t = 第 t 拍的 (vld, rd, wl, rl)。 -/
def ppRun (fix : Bool) (inp : Nat → Bool × Bool × Bool × Bool) : Nat → PP
  | 0 => pp0
  | t + 1 => ppStep fix (ppRun fix inp t) (inp t).1 (inp t).2.1 (inp t).2.2.1 (inp t).2.2.2

/-- ★现在的 RTL 在这个前提下是安全的:上游从不在「一行的最后一拍被收下的下一拍」给数据 ⇒ 任何时刻都不丢数。
    行宽、读得多快、下游怎么反压都不限。 -/
theorem pp_safe (inp : Nat → Bool × Bool × Bool × Bool)
    (hE : ∀ t, ((ppRun false inp t).pv && (ppRun false inp t).pl && (inp t).1) = false) (t : Nat) :
    ppInv (ppRun false inp t) = true ∧ ppDrop false (ppRun false inp t) (inp t).1 = false := by
  have hinv : ∀ t, ppInv (ppRun false inp t) = true := by
    intro t
    induction t with
    | zero => rfl
    | succ t ih => exact (pp_step_inv _ _ _ _ _ ih (hE t)).1
  exact ⟨hinv t, (pp_step_inv _ (inp t).1 (inp t).2.1 (inp t).2.2.1 (inp t).2.2.2 (hinv t) (hE t)).2⟩

/-- 没有这个前提时确实会丢。一行 1 列:第 0 拍收下第一行(写缓冲 0),第 1 拍收下第二行(写缓冲 1),
    第 2 拍缓冲 0 还没读完(读侧一直没读)、缓冲 1 的写使能还在路上,上游的第三行被握手,哪个缓冲也没写进去。 -/
theorem pp_drop_reachable :
    ppDrop false (ppRun false (fun _ => (true, false, true, true)) 2) true = true := by decide

/-- 改法:对上游的 ready 只看被选中的缓冲。这样定义上就不会「握手了却写不进」。 -/
theorem pp_fix_no_drop (s : PP) (vld : Bool) : ppDrop true s vld = false := by
  obtain ⟨wsel, pv, pb, pl, m0, m1, rsel⟩ := s
  cases wsel <;> cases m0 <;> cases m1 <;> cases vld <;> rfl

/-- 改法之下,不变式对任何输入都保持(不需要对上游的前提):读写两侧的次序关系没有被改坏。 -/
theorem pp_fix_inv (inp : Nat → Bool × Bool × Bool × Bool) (t : Nat) : ppInv (ppRun true inp t) = true := by
  induction t with
  | zero => rfl
  | succ t ih =>
    have h := ppChk_all true (ppRun true inp t).wsel (ppRun true inp t).pv (ppRun true inp t).pb (ppRun true inp t).pl
      (ppRun true inp t).m0 (ppRun true inp t).m1 (ppRun true inp t).rsel (inp t).1 (inp t).2.1 (inp t).2.2.1 (inp t).2.2.2
    simp only [ppChk, ih, Bool.not_true, Bool.false_or, Bool.false_and, Bool.and_eq_true] at h
    exact h.1

/-! ## 5. 「下游 FIFO 这一拍不满就发读」而读出的数据下一拍才到

pool_1d_fsm / pool_2d_fsm 发读只看计算级输入 FIFO 这一拍满不满(common_misc_hs_fifo 的 data_in_rdy;B3 前是一样的 pool_hs_fifo),缓冲是同步读,数据下一拍才进 FIFO;
FIFO 满的那一拍送来的数据不写入,也没有任何指示。pool_1d_calculation 的输出脉冲与 2D 入口 FIFO 之间是同一种关系。 -/

structure RF where
  occ : Nat      -- FIFO 里现有几项
  fly : Bool     -- 上一拍发了读,数据这一拍到
  lost : Nat     -- 到的时候 FIFO 已满、被丢掉的个数
  deriving DecidableEq, Repr

/-- 一拍。D = FIFO 深度;want = 上游这一拍想发读(在工作、缓冲可读);pop = 下游这一拍取走一项。
    fix = false:FIFO 不满(occ < D)就发;fix = true:至少还有两个空位(occ + 1 < D)才发。 -/
def rfStep (D : Nat) (fix : Bool) (s : RF) (want pop : Bool) : RF :=
  let push := s.fly && decide (s.occ < D)
  let drop := s.fly && !decide (s.occ < D)
  let popd := pop && decide (0 < s.occ)
  let issue := want && (if fix then decide (s.occ + 1 < D) else decide (s.occ < D))
  { occ := s.occ + (if push then 1 else 0) - (if popd then 1 else 0)
    fly := issue
    lost := s.lost + (if drop then 1 else 0) }

def rfRun (D : Nat) (fix : Bool) (inp : Nat → Bool × Bool) : Nat → RF
  | 0 => ⟨0, false, 0⟩
  | t + 1 => rfStep D fix (rfRun D fix inp t) (inp t).1 (inp t).2

/-- 现在的写法会丢:深 8 的 FIFO,上游一直想读、下游一直不取,第 10 拍时第 9 个数据到达,FIFO 已满。 -/
theorem rf_drop_reachable : (rfRun 8 false (fun _ => (true, false)) 10).lost = 1 := by decide

/-- ★留一个空位之后不丢:对任何输入,在路上的那一拍到达时 FIFO 一定不满。 -/
theorem rf_fix_safe (D : Nat) (inp : Nat → Bool × Bool) (t : Nat) :
    (rfRun D true inp t).lost = 0 ∧ ((rfRun D true inp t).fly = true → (rfRun D true inp t).occ < D) ∧
    (rfRun D true inp t).occ ≤ D := by
  induction t with
  | zero => simp [rfRun]
  | succ t ih =>
    obtain ⟨h1, h2, h3⟩ := ih
    simp only [rfRun, rfStep]
    by_cases hf : (rfRun D true inp t).fly = true
    · have hlt := h2 hf
      by_cases hw : (inp t).1 = true <;> by_cases hp : (inp t).2 = true <;>
        by_cases ho : (rfRun D true inp t).occ + 1 < D <;> by_cases hz : 0 < (rfRun D true inp t).occ <;>
        simp [hf, hlt, hw, hp, ho, hz, h1] <;> omega
    · have hf' : (rfRun D true inp t).fly = false := by simpa using hf
      by_cases hw : (inp t).1 = true <;> by_cases hp : (inp t).2 = true <;>
        by_cases ho : (rfRun D true inp t).occ + 1 < D <;> by_cases hz : 0 < (rfRun D true inp t).occ <;>
        simp [hf', hw, hp, ho, hz, h1] <;> omega

end Aivado
