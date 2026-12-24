/-
Filter.lean —— Filter 算子(src/operator/ops/filter):FP16 的 1D 卷积 + 输出平方的分组累加 + 按门限挑滑窗。

软件一次完整的运算是:S0(装权重)→ S1 若干次(每次一片)→ S2(挑滑窗、写索引)。
    S1  把一片输入装进行缓冲(首片左边沿复制、末片右边沿复制、装完整体左移 input_vld_start_index 个样本),
        然后每个输出点读 G 组窗口(每组 21 个样本,配 21 个权重做一次 21 路乘加),G 组用 FP20 加法器累加,转 FP16 写回;
        每个输出点读完,行缓冲左移 1 个样本(步长固定为 1)。每个输出点的 FP20 平方另送平方累加。
    平方累加  每 25 个平方值求和成一组,共 400 组。
    S2  每个 pattern(10 个)40 组求总和 A;相邻两组的和 B(每个 pattern 39 个滑窗);B > A × 系数 就算命中,
        命中的 16 位索引每 TOUT 个拼一拍,最后再强制吐一拍尾巴;写回 ⌈命中数 / TOUT⌉ 拍。
运算块前几轮都有模型(ffmHw 5 21 = common_fp_fp16fp16_mac_21acc_top、add20、mul20、f20to16),这里的函数模型只是把它们按 RTL 的接法拼起来。

这一轮证了什么:
  · lbShiftN_buf / lb_view —— 行缓冲左移 n 次之后第 i 项 = 原来的第 i+n 项,移出头的地方是 x_last;
  · flt_tile_first / flt_tile_mid / flt_tile_last —— **切片不改变结果**:按固件的切法(每片输入的起点比输出的起点早 Px + start 个样本),
    首片、中间片、末片里第 n 个输出点第 t 个 tap 读到的,都是「两头按边沿值延长的整条信号」的第 (输出序号 + t − Px) 个样本;
  · rd_inv —— 读节拍:不管 credit 让它在哪些拍停下,第 j 次读(j = n·G + g)读的是「移了 n 次的行缓冲」的第 g 组窗口;
  · wc_inv / wc_fifo_le —— S1 的信用不是标准写法(一次读扣 1,下游取走一拍加 G·TOUT,「未满」拿常数 2 比),第 2 轮的定理套不上。
    这里单独证:对任意的读 / 取走次序,读出去的组数 ≤ 2·G·TOUT + G·TOUT × 已取走的拍数;所以结果 FIFO 里至多 2 拍(= 它的深度),
    即使上一片在打包寄存器里留了不满一拍的点也成立;那个「拿 2 比」的写法只在不读的时候起作用,不影响这个界;
  · pk_inv / pk_pushed / pk_residue —— S2 的打包(改之前的 RTL):推进索引 FIFO 的拍数恒为 ⌊命中数/T⌋ + 1,而写回只取 ⌈命中数/T⌉ 拍。
    pk_pushed_fixed —— 改之后(本分支):尾拍只在有尾巴时推,拍数正好是 ⌈命中数/T⌉。
    **命中数是 T 的整数倍(含 0)时 FIFO 里剩下 1 拍没人取**,其余情况正好取空。剩下的那一拍会排在下一次 S2 的最前面
    (这是从模型推出来的,RTL 上是否如此见 formal/README.md 第十一轮,仿真里核对了)。

没有证的:装行缓冲是按拍、按槽写的,这里直接用装完之后的样子(lbLoad),「按拍写 = 这个样子」由对拍守着;
两个 fsm(数据侧、权重侧)逐拍同步是靠两份逻辑逐行相同,仿真监视器在看;平方累加、S2 的几层计数器 = 这里的下标;
离实数的卷积多远(误差界可以由第 5、6 轮的定理拼,没有做)。整个算子与 RTL 的对拍见 formal/cosim/run_filter.sh。
-/
import AivadoFormal.LayerNorm

namespace Aivado

private theorem ifT {α : Type} {c : Prop} [Decidable c] (h : c) (a b : α) : (if c then a else b) = a := by simp [h]
private theorem ifF {α : Type} {c : Prop} [Decidable c] (h : ¬ c) (a b : α) : (if c then a else b) = b := by simp [h]

/-! ## 1. 行缓冲:左移 -/

/-- 行缓冲:buf i(i < LEN)是第 i 个样本的寄存器;xl 是 x_last(RTL 里 line_buf[LEN] 是它的组合拷贝,左移时从这里移入)。 -/
structure LB where
  buf : Nat → Nat
  xl : Nat

/-- 整条左移 1 个样本。 -/
def lbShift (LEN : Nat) (b : LB) : LB := ⟨fun i => if i + 1 < LEN then b.buf (i + 1) else b.xl, b.xl⟩

def lbShiftN (LEN : Nat) : Nat → LB → LB
  | 0, b => b
  | n + 1, b => lbShift LEN (lbShiftN LEN n b)

/-- 左移 n 次之后第 i 项的闭式。 -/
def lbAt (LEN : Nat) (b : LB) (n i : Nat) : Nat := if i + n < LEN then b.buf (i + n) else b.xl

theorem lbShiftN_xl (LEN : Nat) (b : LB) (n : Nat) : (lbShiftN LEN n b).xl = b.xl := by
  induction n with
  | zero => rfl
  | succ n ih => simp only [lbShiftN, lbShift]; exact ih

theorem lbShiftN_buf (LEN : Nat) (b : LB) (n i : Nat) (hi : i < LEN) :
    (lbShiftN LEN n b).buf i = lbAt LEN b n i := by
  induction n generalizing i with
  | zero => simp [lbShiftN, lbAt, hi]
  | succ n ih =>
    simp only [lbShiftN, lbShift]
    by_cases h : i + 1 < LEN
    · rw [ifT h, ih (i + 1) h]
      simp only [lbAt]
      have e : i + 1 + n = i + (n + 1) := by omega
      rw [e]
    · rw [ifF h, lbShiftN_xl]
      simp only [lbAt]
      have : ¬ (i + (n + 1) < LEN) := by omega
      rw [ifF this]

/-- 先移 s 次(对齐)、再移 n 次(n 个输出点)之后的第 t 项。 -/
theorem lb_view (LEN : Nat) (b : LB) (s n t : Nat) (ht : t < LEN) :
    (lbShiftN LEN n (lbShiftN LEN s b)).buf t = if t + n + s < LEN then b.buf (t + n + s) else b.xl := by
  rw [lbShiftN_buf LEN _ n t ht]
  simp only [lbAt]
  by_cases h : t + n < LEN
  · rw [ifT h, lbShiftN_buf LEN b s (t + n) h]
    simp only [lbAt]
  · rw [ifF h, lbShiftN_xl]
    have : ¬ (t + n + s < LEN) := by omega
    rw [ifF this]

/-! ## 2. 装一片:首片 / 末片 / 中间片 -/

/-- 一片装完之后(对齐移位之前)的行缓冲。x k = 这一片从 DDR 读回的第 k 个样本(第 k/T 拍的第 k%T 路),D = 样本数(slice_dat_in_num,B4 之前的 reg5),
    T = TOUT。mode = 1 首片:前 S 个槽填第 0 个样本,数据从第 S 个槽起放(S = (Px + start) / T);
    mode = 4 末片:下标 ≥ D 的全部填成最后一个有效样本,x_last 也存它;其它值:原样放。没写到的地方保持原值。 -/
def lbLoad (T mode Px s D : Nat) (x : Nat → Nat) (b : LB) : LB :=
  if mode = 1 then
    ⟨fun i => if i < (Px + s) / T * T then x 0
              else if i < ((Px + s) / T + (D + T - 1) / T) * T then x (i - (Px + s) / T * T) else b.buf i, b.xl⟩
  else if mode = 4 then ⟨fun i => if i < D then x i else x (D - 1), x (D - 1)⟩
  else ⟨fun i => if i < (D + T - 1) / T * T then x i else b.buf i, b.xl⟩

/-- 装完、对齐(左移 s = input_vld_start_index 次)之后。 -/
def lbAligned (LEN T mode Px s D : Nat) (x : Nat → Nat) (b : LB) : LB := lbShiftN LEN s (lbLoad T mode Px s D x b)

/-- 第 n 个输出点、第 t 个 tap(t = 21·组号 + 组内序号)读到的样本。 -/
def fltTap (LEN T mode Px s D : Nat) (x : Nat → Nat) (b : LB) (n t : Nat) : Nat :=
  (lbShiftN LEN n (lbAligned LEN T mode Px s D x b)).buf t

/-- 「两头按边沿值延长的整条信号」X(长 M)上,第 o 个输出、第 t 个 tap 该用的样本:下标 o + t − Px,小于 0 取第 0 个,超过 M−1 取最后一个。 -/
def convSample (X : Nat → Nat) (M Px o t : Nat) : Nat := X (min (M - 1) (o + t - Px))

/-- 首片(这一片的输入从整条信号的第 0 个样本起):Px + start 是 T 的整数倍(固件这样取 start)时,
    第 n 个输出点第 t 个 tap 读到的就是 convSample(左边不够的地方是第 0 个样本)。 -/
theorem flt_tile_first (LEN T Px s D M S : Nat) (X : Nat → Nat) (b : LB) (n t : Nat) (hT : 0 < T)
    (hS : Px + s = S * T) (hfit : (S + (D + T - 1) / T) * T ≤ LEN)
    (hin : t + n + s < (S + (D + T - 1) / T) * T) (hM : t + n ≤ Px + (M - 1)) :
    fltTap LEN T 1 Px s D X b n t = convSample X M Px n t := by
  have hdiv : (Px + s) / T = S := by rw [hS]; exact Nat.mul_div_cancel S hT
  have ht : t < LEN := by omega
  simp only [fltTap, lbAligned]
  rw [lb_view LEN _ s n t ht]
  have h1 : t + n + s < LEN := by omega
  rw [ifT h1]
  simp only [lbLoad, ↓reduceIte, hdiv, convSample]
  rw [← hS]
  by_cases h2 : t + n + s < Px + s
  · rw [ifT h2]
    congr 1
    omega
  · rw [ifF h2]
    have h3 : t + n + s < (S + (D + T - 1) / T) * T := hin
    rw [ifT h3]
    congr 1
    omega

/-- 中间片:这一片的输入从整条信号的第 ib 个样本起,输出从第 ob 个起,ib + start + Px = ob(固件的切法)。 -/
theorem flt_tile_mid (LEN T mode Px s D M ib ob : Nat) (X : Nat → Nat) (b : LB) (n t : Nat)
    (hm1 : mode ≠ 1) (hm4 : mode ≠ 4) (hbase : ib + s + Px = ob)
    (hfit : (D + T - 1) / T * T ≤ LEN) (hin : t + n + s < (D + T - 1) / T * T) (hM : ib + t + n + s ≤ M - 1) :
    fltTap LEN T mode Px s D (fun k => X (ib + k)) b n t = convSample X M Px (ob + n) t := by
  have ht : t < LEN := by omega
  simp only [fltTap, lbAligned]
  rw [lb_view LEN _ s n t ht]
  have h1 : t + n + s < LEN := by omega
  rw [ifT h1]
  simp only [lbLoad, ifF hm1, ifF hm4, convSample]
  rw [ifT hin]
  congr 1
  omega

/-- 末片:输入从第 ib 个样本起、正好到整条信号的末尾(ib + D = M)。不需要「窗口不出界」的前提:
    出界的地方读到的是 x_last = 最后一个样本,正是右边沿该填的值。 -/
theorem flt_tile_last (LEN T Px s D M ib ob : Nat) (X : Nat → Nat) (b : LB) (n t : Nat)
    (hbase : ib + s + Px = ob) (hD : 0 < D) (hfit : D ≤ LEN) (hend : ib + D = M) (ht : t < LEN) :
    fltTap LEN T 4 Px s D (fun k => X (ib + k)) b n t = convSample X M Px (ob + n) t := by
  simp only [fltTap, lbAligned]
  rw [lb_view LEN _ s n t ht]
  have e4 : (4 : Nat) ≠ 1 := by decide
  simp only [lbLoad, ifF e4, ↓reduceIte, convSample]
  by_cases h1 : t + n + s < LEN
  · rw [ifT h1]
    by_cases h2 : t + n + s < D
    · rw [ifT h2]
      congr 1
      omega
    · rw [ifF h2]
      congr 1
      omega
  · rw [ifF h1]
    congr 1
    omega

/-! ## 3. 读节拍:filter_s1_dat_fsm(filter_s1_wt_fsm 与它逐行相同) -/

/-- tin = Tin_cnt(当前输出点的第几组),out = Out_cnt(第几个输出点),b = 行缓冲。 -/
structure RdS where
  b : LB
  tin : Nat
  out : Nat

/-- 一拍:go = working 且 credit 不为 0。读一组;是这个点的最后一组时,同一拍行缓冲左移 1(读到的是移之前的)。 -/
def rdStep (LEN G : Nat) (s : RdS) (go : Bool) : RdS :=
  if go then (if s.tin + 1 = G then ⟨lbShift LEN s.b, 0, s.out + 1⟩ else ⟨s.b, s.tin + 1, s.out⟩) else s

def rdRun (LEN G : Nat) (go : Nat → Bool) (b0 : LB) : Nat → RdS
  | 0 => ⟨b0, 0, 0⟩
  | t + 1 => rdStep LEN G (rdRun LEN G go b0 t) (go t)

/-- 对任意的停顿序列:到第 t 拍为止一共读了 accCount go t 次 = out·G + tin 次,此时行缓冲正好是「移了 out 次的」。
    所以第 j 次读(j = n·G + g)读的是第 n 个输出点的第 g 组窗口。 -/
theorem rd_inv (LEN G : Nat) (go : Nat → Bool) (b0 : LB) (hG : 0 < G) (t : Nat) :
    (rdRun LEN G go b0 t).b = lbShiftN LEN (rdRun LEN G go b0 t).out b0 ∧
    (rdRun LEN G go b0 t).tin < G ∧
    (rdRun LEN G go b0 t).out * G + (rdRun LEN G go b0 t).tin = accCount go t := by
  induction t with
  | zero => simp [rdRun, lbShiftN, accCount, hG]
  | succ t ih =>
    obtain ⟨hb, ht, hc⟩ := ih
    simp only [rdRun, accCount, rdStep]
    by_cases hgo : go t = true
    · by_cases hl : (rdRun LEN G go b0 t).tin + 1 = G
      · simp only [hgo, hl, ↓reduceIte]
        refine ⟨?_, hG, ?_⟩
        · rw [hb]; rfl
        · rw [Nat.succ_mul]; omega
      · simp only [hgo, hl, ↓reduceIte]
        refine ⟨hb, by omega, by omega⟩
    · simp only [hgo, Bool.false_eq_true, ↓reduceIte]
      exact ⟨hb, ht, by omega⟩

/-- 所以第 t 拍若在读,读到的第 k 个样本 = 原行缓冲(装好、对齐之后)的第 21·tin + k + out 个(没出界时)。 -/
theorem rd_window (LEN G : Nat) (go : Nat → Bool) (b0 : LB) (hG : 0 < G) (t i : Nat) (hi : i < LEN) :
    (rdRun LEN G go b0 t).b.buf i = lbAt LEN b0 (rdRun LEN G go b0 t).out i := by
  rw [(rd_inv LEN G go b0 hG t).1, lbShiftN_buf LEN b0 _ i hi]

/-! ## 4. 函数模型 -/

/-- 一个输出点的 FP20 累加值:G 组,每组一次 21 路乘加(common_fp_fp16fp16_mac_21acc_top),FP20 加法器从 0 起依次加。
    wt g k / dat g k = 第 g 组第 k 个权重 / 样本(FP16 位型)。 -/
def fltAcc (G : Nat) (wt dat : Nat → Nat → Nat) : Nat :=
  accum (fun x y => (add20 x y).out) 0 (fun g _ => (ffmHw 5 21 true (wt g) (dat g)).out) G 0

/-- 写回 DDR 的 FP16 输出,和送平方累加的 FP20 平方。 -/
def fltOut (acc : Nat) : Nat := f20to16 acc
def fltSq (acc : Nat) : Nat := (mul20 acc acc).out

/-- 平方累加的第 q 组:第 25q .. 25q+24 个平方值的和(从 0 起依次加)。sq j = 整次运算第 j 个输出点的平方。 -/
def acc25 (sq : Nat → Nat) (q : Nat) : Nat :=
  accum (fun x y => (add20 x y).out) 0 (fun j _ => sq (25 * q + j)) 25 0

/-- S2:pattern p 的总和 A(40 组)、第 w 个滑窗的和 B(第 w、w+1 两组)、门限、是否命中、命中时写出的索引。e q = acc25_buf 的第 q 项。 -/
def s2A (e : Nat → Nat) (p : Nat) : Nat := accum (fun x y => (add20 x y).out) 0 (fun g _ => e (40 * p + g)) 40 0
def s2B (e : Nat → Nat) (p w : Nat) : Nat := (add20 (add20 0 (e (40 * p + w))).out (e (40 * p + w + 1))).out
def s2Thr (e : Nat → Nat) (factor p : Nat) : Nat := (mul20 (s2A e p) factor).out
def s2Hit (e : Nat → Nat) (factor p w : Nat) : Bool := decide (s2Thr e factor p < s2B e p w)
def s2Index (p w : Nat) : Nat := (40 * p + w + 1) * 25 % 65536

/-- S2 的比较(`B_in > A_threshold`)是把两个 FP20 位型当无符号整数比。两边符号位都是 0、小的那个指数域不为 0 时,
    位型的大小次序就是数值(绝对值,单位 2^-43)的大小次序。 -/
theorem fp20_order (a b : Nat) (hb : b < 524288) (ha : 8192 ≤ a) (h : a < b) : fp20Mag a < fp20Mag b := by
  unfold fp20Mag fp20Man fp20Exp
  have hea : a / 8192 % 64 = a / 8192 := Nat.mod_eq_of_lt (by omega)
  have heb : b / 8192 % 64 = b / 8192 := Nat.mod_eq_of_lt (by omega)
  have ha0 : a / 8192 ≠ 0 := by omega
  have hb0 : b / 8192 ≠ 0 := by omega
  rw [hea, heb]
  simp only [ha0, hb0, ↓reduceIte]
  by_cases he : a / 8192 = b / 8192
  · rw [he]
    exact Nat.mul_lt_mul_of_pos_right (by omega) (Nat.two_pow_pos _)
  · obtain ⟨d, hd⟩ : ∃ d, b / 8192 - 1 = (a / 8192 - 1) + (d + 1) := ⟨b / 8192 - a / 8192 - 1, by omega⟩
    rw [hd, Nat.pow_add, Nat.pow_succ]
    have hP : 0 < 2 ^ (a / 8192 - 1) := Nat.two_pow_pos _
    have hQ : 0 < 2 ^ d := Nat.two_pow_pos _
    have h1 : (8192 + a % 8192) * 2 ^ (a / 8192 - 1) < 16384 * 2 ^ (a / 8192 - 1) :=
      Nat.mul_lt_mul_of_pos_right (by omega) hP
    have h2 : 2 ^ (a / 8192 - 1) * 2 ≤ 2 ^ (a / 8192 - 1) * (2 ^ d * 2) := Nat.mul_le_mul_left _ (by omega)
    have h3 : 8192 * (2 ^ (a / 8192 - 1) * 2) ≤ (8192 + b % 8192) * (2 ^ (a / 8192 - 1) * (2 ^ d * 2)) :=
      Nat.mul_le_mul (by omega) h2
    omega

/-! ## 5. S1 的信用(带权) -/

/-- c = credit_cnt,R = 已经读出去的组数,Dq = 结果 FIFO 被取走的拍数。 -/
structure WC where
  c : Nat
  R : Nat
  Dq : Nat

/-- 一拍。K = wt_group_num × TOUT(一拍输出要读的组数)。working 且 c ≠ 0 就读一组(扣 1);deq = 下游取走一拍(加 K)。
    不读、只取走的那一支:RTL 写的是「c ≠ 2 才加」。 -/
def wcStep (K : Nat) (s : WC) (working deq : Bool) : WC :=
  if working && decide (0 < s.c) then
    ⟨if deq then s.c + K - 1 else s.c - 1, s.R + 1, s.Dq + (if deq then 1 else 0)⟩
  else
    ⟨if deq then (if s.c = 2 then s.c else s.c + K) else s.c, s.R, s.Dq + (if deq then 1 else 0)⟩

def wcRun (K : Nat) (inp : Nat → Bool × Bool) : Nat → WC
  | 0 => ⟨2 * K, 0, 0⟩
  | t + 1 => wcStep K (wcRun K inp t) (inp t).1 (inp t).2

/-- 对任意的 working / 取走序列:credit + 已读组数 ≤ 2K + K × 已取走拍数。
    (正在读的时候 c ≠ 0;c = 2 时也在读,所以「c ≠ 2 才加」那一支只在不读的时候走到,只会少加、不会多加。) -/
theorem wc_inv (K : Nat) (inp : Nat → Bool × Bool) (t : Nat) :
    (wcRun K inp t).c + (wcRun K inp t).R ≤ 2 * K + K * (wcRun K inp t).Dq := by
  induction t with
  | zero => simp [wcRun]
  | succ t ih =>
    simp only [wcRun, wcStep]
    by_cases hw : ((inp t).1 && decide (0 < (wcRun K inp t).c)) = true
    · have hc : 0 < (wcRun K inp t).c := by
        simp only [Bool.and_eq_true, decide_eq_true_eq] at hw; exact hw.2
      by_cases hd : (inp t).2 = true
      · simp only [hw, hd, ↓reduceIte, Nat.mul_succ]; omega
      · simp only [hw, hd, Bool.false_eq_true, ↓reduceIte, Nat.add_zero]; omega
    · by_cases hd : (inp t).2 = true
      · by_cases h2 : (wcRun K inp t).c = 2
        · have hw2 : ((inp t).1 && decide (0 < 2)) = false := by
            rw [h2] at hw; simpa using hw
          simp only [hd, h2, hw2, Bool.false_eq_true, ↓reduceIte, Nat.mul_succ]; omega
        · simp only [hw, hd, h2, Bool.false_eq_true, ↓reduceIte, Nat.mul_succ]; omega
      · simp only [hw, hd, Bool.false_eq_true, ↓reduceIte, Nat.add_zero]; exact ih

/-- 结果 FIFO 不会超过 2 拍。F = 到此刻为止打包出来、推进 FIFO 的拍数;每拍要凑满 TOUT 个输出点 = 读 K 组,
    上一片留在打包寄存器里的点折合 r 组(r < K),所以 F·K ≤ r + R。结论:F ≤ 已取走拍数 + 2。 -/
theorem wc_fifo_le (K : Nat) (inp : Nat → Bool × Bool) (t r F : Nat) (hr : r < K)
    (hF : F * K ≤ r + (wcRun K inp t).R) : F ≤ (wcRun K inp t).Dq + 2 := by
  have h := wc_inv K inp t
  have h3 : F * K < ((wcRun K inp t).Dq + 3) * K := by
    have e : ((wcRun K inp t).Dq + 3) * K = K * (wcRun K inp t).Dq + 3 * K := by
      rw [Nat.add_mul, Nat.mul_comm]
    omega
  have := Nat.lt_of_mul_lt_mul_right h3
  omega

/-! ## 6. S2 的打包与残留 -/

/-- hold = index_hold 的各路,cnt = Tout_cnt,beats = 已经推进索引 FIFO 的拍(每拍是「路号 → 16 位索引」),hits = hit_num。 -/
structure Pk where
  hold : Nat → Nat
  cnt : Nat
  beats : List (Nat → Nat)
  hits : Nat

def pk0 : Pk := ⟨fun _ => 0, 0, [], 0⟩

/-- 一个滑窗:命中时把索引放进 hold 的第 cnt 路;凑满 T 个时这一拍 = {这个索引, hold} 推进 FIFO(hold 不清,旧值留着)。 -/
def pkStep (T : Nat) (s : Pk) (w : Bool × Nat) : Pk :=
  if w.1 then
    if s.cnt + 1 = T then ⟨s.hold, 0, s.beats ++ [fun j => if j + 1 = T then w.2 else s.hold j], s.hits + 1⟩
    else ⟨fun j => if j = s.cnt then w.2 else s.hold j, s.cnt + 1, s.beats, s.hits + 1⟩
  else s

/-- 全部滑窗比完后 done 那一拍无条件再推一拍:最高一路是 0,其余是 hold(前 cnt 路是尾巴上的命中,后面是旧值)。 -/
def pkTail (T : Nat) (s : Pk) : Nat → Nat := fun j => if j + 1 = T then 0 else s.hold j

/-- 推进 FIFO 的全部拍。 -/
def pkPushed (T : Nat) (l : List (Bool × Nat)) : List (Nat → Nat) :=
  (l.foldl (pkStep T) pk0).beats ++ [pkTail T (l.foldl (pkStep T) pk0)]

theorem pk_inv (T : Nat) (hT : 0 < T) (l : List (Bool × Nat)) (s : Pk)
    (h : s.hits = s.beats.length * T + s.cnt ∧ s.cnt < T) :
    (l.foldl (pkStep T) s).hits = (l.foldl (pkStep T) s).beats.length * T + (l.foldl (pkStep T) s).cnt ∧
    (l.foldl (pkStep T) s).cnt < T := by
  induction l generalizing s with
  | nil => exact h
  | cons w l ih =>
    simp only [List.foldl]
    apply ih
    obtain ⟨h1, h2⟩ := h
    simp only [pkStep]
    by_cases hw : w.1 = true
    · by_cases hc : s.cnt + 1 = T
      · simp only [hw, hc, ↓reduceIte, List.length_append, List.length_singleton, Nat.succ_mul]
        omega
      · simp only [hw, hc, ↓reduceIte]
        omega
    · simp only [hw, Bool.false_eq_true, ↓reduceIte]
      exact ⟨h1, h2⟩

/-- 推进 FIFO 的拍数 = ⌊命中数 / T⌋ + 1。 -/
theorem pk_pushed (T : Nat) (hT : 0 < T) (l : List (Bool × Nat)) :
    (pkPushed T l).length = (l.foldl (pkStep T) pk0).hits / T + 1 := by
  obtain ⟨h1, h2⟩ := pk_inv T hT l pk0 (by simp [pk0, hT])
  simp only [pkPushed, List.length_append, List.length_singleton]
  rw [h1, Nat.add_comm _ (l.foldl (pkStep T) pk0).cnt, Nat.add_mul_div_right _ _ hT, Nat.div_eq_of_lt h2]
  omega

/-- 写回只取 ⌈命中数 / T⌉ 拍(u_s2_wdma 的拍数;B5 起是 common_dma_wr,之前是 filter_wdma,B3 前叫 filter_s2_wdma)。所以:命中数是 T 的整数倍(含 0)时 FIFO 里剩 1 拍,否则正好取空。 -/
theorem pk_residue (T : Nat) (hT : 0 < T) (l : List (Bool × Nat)) :
    (pkPushed T l).length - ((l.foldl (pkStep T) pk0).hits + T - 1) / T =
      if (l.foldl (pkStep T) pk0).hits % T = 0 then 1 else 0 := by
  rw [pk_pushed T hT l]
  obtain ⟨h1, h2⟩ := pk_inv T hT l pk0 (by simp [pk0, hT])
  rw [h1]
  have hmod : ((l.foldl (pkStep T) pk0).beats.length * T + (l.foldl (pkStep T) pk0).cnt) % T
      = (l.foldl (pkStep T) pk0).cnt := by
    rw [Nat.add_comm, Nat.add_mul_mod_self_right, Nat.mod_eq_of_lt h2]
  have hdiv : ((l.foldl (pkStep T) pk0).beats.length * T + (l.foldl (pkStep T) pk0).cnt) / T
      = (l.foldl (pkStep T) pk0).beats.length := by
    rw [Nat.add_comm, Nat.add_mul_div_right _ _ hT, Nat.div_eq_of_lt h2]; omega
  rw [hmod, hdiv]
  by_cases hc : (l.foldl (pkStep T) pk0).cnt = 0
  · rw [ifT hc, hc]
    have e : ((l.foldl (pkStep T) pk0).beats.length * T + 0 + T - 1) / T = (l.foldl (pkStep T) pk0).beats.length := by
      have e1 : (l.foldl (pkStep T) pk0).beats.length * T + 0 + T - 1
          = (T - 1) + (l.foldl (pkStep T) pk0).beats.length * T := by omega
      rw [e1, Nat.add_mul_div_right _ _ hT, Nat.div_eq_of_lt (by omega)]; omega
    rw [e]; omega
  · rw [ifF hc]
    have e : ((l.foldl (pkStep T) pk0).beats.length * T + (l.foldl (pkStep T) pk0).cnt + T - 1) / T
        = (l.foldl (pkStep T) pk0).beats.length + 1 := by
      have e1 : (l.foldl (pkStep T) pk0).beats.length * T + (l.foldl (pkStep T) pk0).cnt + T - 1
          = ((l.foldl (pkStep T) pk0).cnt - 1) + ((l.foldl (pkStep T) pk0).beats.length + 1) * T := by
        rw [Nat.add_mul]; omega
      rw [e1, Nat.add_mul_div_right _ _ hT, Nat.div_eq_of_lt (by omega)]; omega
    rw [e]; omega

/-- 改后(分支 fix-ln-mask-f2w-rows 的 RTL):done 那一拍只在还有没凑满的索引(cnt ≠ 0)时才推尾拍。 -/
def pkPushedFixed (T : Nat) (l : List (Bool × Nat)) : List (Nat → Nat) :=
  (l.foldl (pkStep T) pk0).beats ++
    (if (l.foldl (pkStep T) pk0).cnt = 0 then [] else [pkTail T (l.foldl (pkStep T) pk0)])

/-- 改后推进 FIFO 的拍数正好是写回要取的 ⌈命中数 / T⌉ 拍:不再有残留。 -/
theorem pk_pushed_fixed (T : Nat) (hT : 0 < T) (l : List (Bool × Nat)) :
    (pkPushedFixed T l).length = ((l.foldl (pkStep T) pk0).hits + T - 1) / T := by
  obtain ⟨h1, h2⟩ := pk_inv T hT l pk0 (by simp [pk0, hT])
  rw [h1]
  simp only [pkPushedFixed, List.length_append]
  by_cases hc : (l.foldl (pkStep T) pk0).cnt = 0
  · rw [ifT hc, hc]
    have e1 : (l.foldl (pkStep T) pk0).beats.length * T + 0 + T - 1
        = (T - 1) + (l.foldl (pkStep T) pk0).beats.length * T := by omega
    rw [e1, Nat.add_mul_div_right _ _ hT, Nat.div_eq_of_lt (by omega)]; simp
  · rw [ifF hc]
    have e1 : (l.foldl (pkStep T) pk0).beats.length * T + (l.foldl (pkStep T) pk0).cnt + T - 1
        = ((l.foldl (pkStep T) pk0).cnt - 1) + ((l.foldl (pkStep T) pk0).beats.length + 1) * T := by
      rw [Nat.add_mul]; omega
    rw [e1, Nat.add_mul_div_right _ _ hT, Nat.div_eq_of_lt (by omega)]; simp

/-- 例:T = 4,6 个滑窗里命中 4 个(正好一拍)。推进 FIFO 2 拍,写回只取 1 拍,剩 1 拍。 -/
theorem pk_example :
    (pkPushed 4 [(true, 25), (false, 50), (true, 75), (true, 100), (true, 125), (false, 150)]).length = 2 ∧
    ([(true, 25), (false, 50), (true, 75), (true, 100), (true, 125), (false, 150)].foldl (pkStep 4) pk0).hits = 4 := by
  decide

end Aivado
