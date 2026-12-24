import AivadoFormal.MxRd

/-
DwFetch.lean —— 深度可分卷积引擎(src/operator/ops/dw/dw_engine.v)取数 FSM 的读请求和计算 FSM 的写命令(第五十四轮)。
  Depthwise.lean(第十七、十八轮)做了数值、行缓冲的信用和槽位(lb_fixed_safe 等);「取数和计算两个状态机发哪些读写、
  多组切换」此前没有模型(第 7 节)。

「硬件模型」(一组之内,行号 = 含 padding 的行号 fetch_row,真实行 = fetch_row − Py):
  · padding 行(真实行 < 0 或 ≥ Hin)不去取,fetch_row + 1;
  · 真实行:一笔取 n 行(1 ≤ n ≤ 还剩的真实行,n 由信用和页内余量选),读 n·Win 拍、从 in_base_g + 真实行·line_stride 起**连续**读;
    之后 fetch_row + n。一组要取的行数 rows_total = (Hout − 1)·Sy + K。
  · 4 KB 切块:一笔 = min(剩下的拍数, 到页尾的拍数, 2^LOG2_BL)。以前这里写「和 MX 读 DMA 同一个写法(MxRd.bursts),不重复证」,
    那只在每拍 32 字节(Tout 32)时成立;Tout 16 / 8 一页 256 / 512 拍,RTL 也没有封顶,一笔超过 128 拍时包里 7 位的长度字段截位
    (2026-12-10 冻结回归 D1)。第 4 节按每拍字节数 B 和上限 BL 参数化重写(cblen / cbursts),cblen_mx 证 B = 32 时就是 MxRd.blen。

证明的是:
  1. merged_read_rows      line_stride = Win·B(每拍 B 字节)时,一笔 n 行连续读的第 k 拍 = 第 (行 + k / Win) 行、第 k mod Win 列 —— 正好是这 n 行;
     merged_read_wrong     line_stride ≠ Win·B 时第二行第一拍读错了地址(差 line_stride − Win·B 字节)。
                           RTL 的起跑检查(cfg_bad)只查 line_stride 按拍对齐,不查它等于 Win·B;固件和寄存器表都写 Win·DW_LANES,
                           硬件却在单行的那一笔里把它当真的步长用、合并的那一笔里不用 —— 同一个寄存器两种用法。
  2. fetch_cover           按上面的规则一组取完时,每个真实行恰好被读一次(fetchedRows = 真实行的列表,按次序),padding 行一个都不读。
  3. merged_all_real       一笔从真实行 r 起、n ≤ Hin − 真实行 的 n 行全是真实行(RTL 用 real_left 封顶的作用)。
  4. cblen_range / cblen_fits   每笔 1 ~ BL 拍,BL = 2^L 时「拍数 − 1」放得进 L 位的字段(任意 B | 4096);
     cbursts_sum / cbursts_no_cross   各笔加起来正好是段长;起始地址按拍对齐时每一笔都不跨 4 KB 页;
     cblen_t32 / cblen_mx  B = 32、BL = 128(Tout 32)时封顶不起作用,和修之前、和 MxRd.blen 逐笔相同;
     old_len_truncated / old_len_t8   修之前的反例:Tout 16 一笔 200 拍,7 位字段只装下 72 拍;Tout 8 一笔可到 512 拍。
-/
namespace DwFetch

/-- 合并读:从 base + r·stride 起连续读 n·W 拍,第 k 拍的地址。 -/
def mergedAddr (base stride B r k : Nat) : Nat := base + r * stride + k * B

/-- 第 (r + k / W) 行第 (k mod W) 列像素的地址。 -/
def pixAddr (base stride B W r k : Nat) : Nat := base + (r + k / W) * stride + (k % W) * B

theorem merged_read_rows (base B W r k : Nat) :
    mergedAddr base (W * B) B r k = pixAddr base (W * B) B W r k := by
  simp only [mergedAddr, pixAddr]
  have e := Nat.div_add_mod k W
  have h1 : k / W * (W * B) = W * (k / W) * B := by rw [Nat.mul_comm W (k / W), Nat.mul_assoc]
  have h2 : k * B = W * (k / W) * B + k % W * B := by rw [← Nat.add_mul, e]
  rw [Nat.add_mul, h1, h2]
  omega

/-- 步长不等于 Win·B:第二行第一拍(k = W)读到的地址和该读的差 stride − W·B。 -/
theorem merged_read_wrong (base stride B W r : Nat) (hW : 0 < W) (hs : stride ≠ W * B) :
    mergedAddr base stride B r W ≠ pixAddr base stride B W r W := by
  simp only [mergedAddr, pixAddr, Nat.div_self hW, Nat.mod_self, Nat.zero_mul, Nat.add_zero, Nat.add_mul, Nat.one_mul]
  intro h
  apply hs
  have : W * B = stride := by omega
  exact this.symm

/-- 真实行判定:行号 f(含 padding)、上 padding Py、输入高 Hin。 -/
def isReal (Py Hin f : Nat) : Bool := Py ≤ f && f - Py < Hin

/-- 取数规则:padding 行跳过;真实行一笔取 n(chunk f)行,1 ≤ n ≤ 剩下的真实行数。返回读到的真实行号(行号 − Py)。 -/
def fetched (Py Hin : Nat) (chunk : Nat → Nat) : Nat → Nat → List Nat
  | 0, _ => []
  | fuel + 1, f =>
    if isReal Py Hin f then
      let n := chunk f
      (List.range n).map (fun i => f - Py + i) ++ fetched Py Hin chunk fuel (f + n)
    else fetched Py Hin chunk fuel (f + 1)

/-- RTL 选的行数满足 1 ≤ n ≤ Hin − 真实行(cap_real)。 -/
def ChunkOk (Py Hin : Nat) (chunk : Nat → Nat) : Prop :=
  ∀ f, isReal Py Hin f = true → 1 ≤ chunk f ∧ chunk f ≤ Hin - (f - Py)

/-- 一笔从真实行起的 n 行都是真实行。 -/
theorem merged_all_real (Py Hin f n i : Nat) (hr : isReal Py Hin f = true) (hn : n ≤ Hin - (f - Py)) (hi : i < n) :
    isReal Py Hin (f + i) = true := by
  simp only [isReal, Bool.and_eq_true, decide_eq_true_eq] at hr ⊢
  omega

/-- 从行号 f 起(f ≥ Py 时)取完:读到的真实行就是 f − Py … Hin − 1,按次序、各一次。 -/
theorem fetch_tail (Py Hin : Nat) (chunk : Nat → Nat) (hc : ChunkOk Py Hin chunk) :
    ∀ fuel f, Py ≤ f → Hin - (f - Py) ≤ fuel →
      fetched Py Hin chunk fuel f = (List.range (Hin - (f - Py))).map (fun i => f - Py + i) := by
  intro fuel
  induction fuel with
  | zero =>
    intro f hf hfu
    have : Hin - (f - Py) = 0 := by omega
    simp [fetched, this]
  | succ fuel ih =>
    intro f hf hfu
    simp only [fetched]
    split
    · rename_i hr
      obtain ⟨h1, h2⟩ := hc f hr
      have hrest := ih (f + chunk f) (by omega) (by omega)
      rw [hrest]
      have hsplit : Hin - (f - Py) = chunk f + (Hin - (f + chunk f - Py)) := by omega
      conv => rhs; rw [hsplit, List.range_add]
      rw [List.map_append, List.map_map]
      congr 1
      apply List.map_congr_left
      intro i _
      simp only [Function.comp]
      omega
    · rename_i hr
      -- f ≥ Py 且不是真实行 ⇒ f − Py ≥ Hin:剩下 0 行
      simp only [isReal, Bool.and_eq_true, decide_eq_true_eq, not_and, Nat.not_lt] at hr
      have h0 : Hin - (f - Py) = 0 := by have := hr hf; omega
      rw [h0]
      have h0' : Hin - (f + 1 - Py) = 0 := by omega
      rw [ih (f + 1) (by omega) (by omega), h0']
      simp

/-- 一组从行号 0 起取:前 Py 行是 padding(跳过),之后读到的真实行正好是 0 … Hin − 1,各一次、按次序。 -/
theorem fetch_cover (Py Hin : Nat) (chunk : Nat → Nat) (hc : ChunkOk Py Hin chunk) (fuel : Nat) (hfu : Py + Hin ≤ fuel) :
    fetched Py Hin chunk fuel 0 = List.range Hin := by
  -- 先走过 Py 个 padding 行
  have skip : ∀ d j, Py - j = d → j ≤ Py → ∀ fu, d + Hin ≤ fu →
      fetched Py Hin chunk fu j = (List.range Hin).map (fun i => 0 + i) := by
    intro d
    induction d with
    | zero =>
      intro j hd hj fu hfu'
      have hjp : j = Py := by omega
      subst j
      rw [fetch_tail Py Hin chunk hc fu Py (Nat.le_refl _) (by omega)]
      simp
    | succ d ih' =>
      intro j hd hj fu hfu'
      cases fu with
      | zero => omega
      | succ fu =>
        simp only [fetched]
        have hnr : isReal Py Hin j = false := by simp [isReal]; omega
        rw [hnr]
        simp only [Bool.false_eq_true, ↓reduceIte]
        exact ih' (j + 1) (by omega) (by omega) fu (by omega)
  have := skip Py 0 (by omega) (Nat.zero_le _) fuel (by omega)
  simpa using this

/-! ### 融合时流的次序(第五十五轮)

conv(`conv_fsm_wt` / `conv_fsm_dat`)按「像素条在外、输出组在内」出数:一条 T 个像素(最后一条可以不满),
每条里先出第 0 组的这几个像素、再第 1 组……;dw 的 NG 循环按组主序收:先收第 0 组全部 P 个像素、再第 1 组。 -/

/-- conv 出的第几拍是第 co 组第 p 个像素(P 个像素、T 个一条、Co 组)。 -/
def convPos (T Co P co p : Nat) : Nat := p / T * (Co * T) + co * min T (P - p / T * T) + p % T

/-- dw 按组主序收:第 co 组第 p 个像素是第几拍。 -/
def dwPos (P co p : Nat) : Nat := co * P + p

/-- 只有一条(P ≤ T)时两个次序一致。 -/
theorem fuse_order_one_stripe (T Co P co p : Nat) (hP : P ≤ T) (hp : p < P) :
    convPos T Co P co p = dwPos P co p := by
  have hlt : p < T := Nat.lt_of_lt_of_le hp hP
  simp only [convPos, dwPos, Nat.div_eq_of_lt hlt, Nat.mod_eq_of_lt hlt, Nat.zero_mul, Nat.sub_zero, Nat.zero_add,
    Nat.min_eq_right hP]

/-- 只有一组时两个次序一致(固件的写法:一次调用一组)。 -/
theorem fuse_order_one_group (T P p : Nat) : convPos T 1 P 0 p = dwPos P 0 p := by
  simp only [convPos, dwPos, Nat.zero_mul, Nat.add_zero, Nat.one_mul, Nat.zero_add]
  have := Nat.div_add_mod p T
  rw [Nat.mul_comm] at this
  exact this

/-- 两条以上、两组以上:dw 当作第 0 组第 T 个像素收进来的那一拍,其实是 conv 出的第 1 组第 0 个像素。 -/
theorem fuse_order_mix (T Co P : Nat) (hP : T < P) :
    convPos T Co P 1 0 = dwPos P 0 T ∧ dwPos P 1 0 ≠ dwPos P 0 T := by
  simp only [convPos, dwPos, Nat.zero_div, Nat.zero_mul, Nat.sub_zero, Nat.zero_mod, Nat.one_mul, Nat.zero_add,
    Nat.add_zero]
  constructor
  · exact Nat.min_eq_left (Nat.le_of_lt hP)
  · omega

/-! ### 4 KB 切块 + 一笔的拍数上限(2026-12-10,冻结回归 D1;formal/README.md 前提 38)

RTL(`dw_engine.v` 的 `rd_len` / `wr_len`):每拍 B 字节(B = AXI_DW / 8:Tout 8 / 16 / 32 是 8 / 16 / 32),一页 4096 / B 拍,
「到页尾还剩几拍」= 4096 / B − a[11:log2 B];一笔 = min(剩下的拍数, 到页尾的拍数, BL),BL = 2^LOG2_BL = 128 是 MCIF 包里
「拍数 − 1」字段装得下的最大值。修之前没有 BL 这一项:B = 32 时一页正好 128 拍,看不出来;B = 16 / 8 时一笔可以到 256 / 512 拍,
字段截掉高位(`old_len_truncated`)。这里把切块按 B、BL 参数化写一遍(以前写的是「和 MxRd.bursts 同一个写法」,那只在 B = 32 时成立,
`cblen_mx` 把这句话变成定理)。 -/

/-- 到 4 KB 页尾还有几拍(每拍 B 字节)。 -/
def toPage (B a : Nat) : Nat := 4096 / B - a % 4096 / B

/-- 修之后的一笔拍数:min(剩下的 r 拍, 到页尾, BL)。 -/
def cblen (B BL a r : Nat) : Nat := min r (min (toPage B a) BL)

/-- 修之前:只按页切。 -/
def oblen (B a r : Nat) : Nat := min r (toPage B a)

/-- 一段连续读 / 写的请求列表(地址, 拍数);fuel 取段长就够。 -/
def cbursts (B BL : Nat) : Nat → Nat → Nat → List (Nat × Nat)
  | 0, _, _ => []
  | f + 1, a, r =>
    if r = 0 then []
    else (a, cblen B BL a r) :: cbursts B BL f (a + B * cblen B BL a r) (r - cblen B BL a r)

/-- 到页尾至少 1 拍、至多一页(B 整除 4096)。 -/
theorem toPage_range (B a : Nat) (hB : 0 < B) (hd : 4096 % B = 0) : 1 ≤ toPage B a ∧ toPage B a ≤ 4096 / B := by
  have h1 : a % 4096 < 4096 := Nat.mod_lt a (by decide)
  have e : 4096 = B * (4096 / B) := (Nat.mul_div_cancel' (Nat.dvd_of_mod_eq_zero hd)).symm
  have h2 : a % 4096 / B < 4096 / B := by
    rw [Nat.div_lt_iff_lt_mul hB]
    rw [Nat.mul_comm]
    omega
  unfold toPage
  generalize 4096 / B = P at h2 ⊢
  generalize a % 4096 / B = x at h2 ⊢
  omega

/-- 每一笔 1 ~ BL 拍、不超过剩下的拍数:「拍数 − 1」放得进 log2 BL 位的字段。 -/
theorem cblen_range (B BL a r : Nat) (hB : 0 < B) (hd : 4096 % B = 0) (hBL : 0 < BL) (hr : 0 < r) :
    1 ≤ cblen B BL a r ∧ cblen B BL a r ≤ r ∧ cblen B BL a r ≤ BL := by
  have := toPage_range B a hB hd
  simp only [cblen]
  omega

/-- 包里的字段:BL = 2^L 时 拍数 − 1 < 2^L(不截位)。 -/
theorem cblen_fits (B L a r : Nat) (hB : 0 < B) (hd : 4096 % B = 0) (hr : 0 < r) :
    cblen B (2 ^ L) a r - 1 < 2 ^ L := by
  have := cblen_range B (2 ^ L) a r hB hd (Nat.two_pow_pos L) hr
  omega

/-- 各笔拍数之和正好是段长。 -/
theorem cbursts_sum (B BL f a r : Nat) (hB : 0 < B) (hd : 4096 % B = 0) (hBL : 0 < BL) (hf : r ≤ f) :
    ((cbursts B BL f a r).map Prod.snd).sum = r := by
  induction f generalizing a r with
  | zero =>
    have : r = 0 := by omega
    subst this; rfl
  | succ f ih =>
    simp only [cbursts]
    split
    · rename_i h; simp [h]
    · rename_i h
      have hb := cblen_range B BL a r hB hd hBL (by omega)
      simp only [List.map_cons, List.sum_cons]
      rw [ih _ _ (by omega)]
      omega

/-- 起始地址按拍对齐(a ≡ 0 mod B,RTL 的起跑检查 cfg_bad 查基址 / 行距按拍对齐)时,每一笔都不跨 4 KB 页。 -/
theorem cbursts_no_cross (B BL f a r : Nat) (_hB : 0 < B) (hd : 4096 % B = 0) (ha : a % B = 0) :
    ∀ p ∈ cbursts B BL f a r, p.1 % 4096 + B * p.2 ≤ 4096 := by
  have hdv : B ∣ 4096 := Nat.dvd_of_mod_eq_zero hd
  induction f generalizing a r with
  | zero => intro p hp; simp [cbursts] at hp
  | succ f ih =>
    intro p hp
    simp only [cbursts] at hp
    split at hp
    · simp at hp
    · rcases List.mem_cons.mp hp with h | h
      · subst h
        show a % 4096 + B * cblen B BL a r ≤ 4096
        -- a mod 4096 也按 B 对齐(B 整除 4096)
        have hm : a % 4096 % B = 0 := by rw [Nat.mod_mod_of_dvd a hdv]; exact ha
        have e1 : a % 4096 = B * (a % 4096 / B) := (Nat.mul_div_cancel' (Nat.dvd_of_mod_eq_zero hm)).symm
        have e2 : 4096 = B * (4096 / B) := (Nat.mul_div_cancel' hdv).symm
        have hle : cblen B BL a r ≤ toPage B a := by simp only [cblen]; omega
        have : B * cblen B BL a r ≤ B * (4096 / B - a % 4096 / B) := Nat.mul_le_mul_left B hle
        rw [Nat.mul_sub] at this
        omega
      · exact ih _ _ (by simp [Nat.add_mod, ha, Nat.mul_mod_right]) p h

/-- B = 32、BL = 128(Tout 32,交付的 CNN bit)时封顶不起作用:和修之前的切法、和 MX 读 DMA 的 `MxRd.blen` 逐笔相同。 -/
theorem cblen_t32 (a r : Nat) : cblen 32 128 a r = oblen 32 a r := by
  have := toPage_range 32 a (by decide) (by decide)
  simp only [cblen, oblen]
  have : (4096 : Nat) / 32 = 128 := by decide
  omega

theorem cblen_mx (a r : Nat) : cblen 32 128 a r = MxRd.blen true a r := by
  have e : toPage 32 a = MxRd.to4k a := rfl
  have := MxRd.to4k_range a
  simp only [cblen, MxRd.blen, ↓reduceIte]
  rw [e]
  split <;> omega

/-- 修之前的反例:Tout 16(B = 16)从页首读 200 拍(两行 100 列合并的一笔),只按页切是一笔 200 拍;
    7 位字段装的是 (200 − 1) mod 128 = 71,MCIF 只发 72 拍,引擎却等 200 拍 —— 数据错位、op 不结束(冻结回归 D1 的现象)。
    修之后切成 128 + 72 两笔。 -/
theorem old_len_truncated :
    oblen 16 0 200 = 200 ∧ (oblen 16 0 200 - 1) % 2 ^ 7 + 1 = 72 ∧
    (cbursts 16 (2 ^ 7) 200 0 200).map Prod.snd = [128, 72] := by
  decide

/-- Tout 8(B = 8)一页 512 拍:修之前一笔最多 512 拍,是字段上限的 4 倍。 -/
theorem old_len_t8 : oblen 8 0 512 = 512 ∧ cblen 8 128 0 512 = 128 := by decide

end DwFetch
