import AivadoFormal.SecondGen.FinnModel
import AivadoFormal.SecondGen.FinnSpec

/-
  P7 FINN 移植(四):模型 = 规格的定理,前提都是显式的假设(登记表 FinnPremises.lean 给每条假设归类)。

  · `dot_noact_correct` / `dot_act_correct` / `dot_bip_correct`:MVAU / VVAU 的一个输入向量,三种激活;
    `mvau_*` / `vvau_*` 是同一条定理按算子分开的名字(登记表按算子分作用域)。
  · `bsearch_correct`:thresholding.hpp 的二分查找 = 阈值计数(阈值排好序);`clampTC_le_iff`:输入 clamp 到
    cmp_type 不改变任何一个比较(对所有整数类型,构造上成立);`thr_correct`:Thresholding 一个输入。
  · `rq_correct`:Requant 一个输入(两次 float32 运算精确、不是 .5)。
  · `elt_correct`:ElementwiseBinary 一个元素(加 / 减 / 乘,类型最坏情况放得下)。
  · `maxpool_correct` / `qavg_correct` / `gap_correct`:Pool / GlobalAccPool。
-/

namespace Aivado
namespace SecondGen
namespace Finn

set_option linter.unusedSimpArgs false

/-! ## 0. 范围 -/

/-- 自然数形式的范围前提(和登记表的谓词同一个形状)⇒ y 在类型 ⟨w, s⟩ 里。 -/
theorem fits_of_nat (y : Int) (hi lo w s : Nat) (hs : s ≤ 1) (hw : 1 ≤ w) (h1 : hi < 2 ^ (w - s))
    (h2 : lo ≤ s * 2 ^ (w - 1)) (hy1 : y ≤ hi) (hy2 : -(lo : Int) ≤ y) :
    (Ty.mk w s).ok ∧ (Ty.mk w s).lo ≤ y ∧ y ≤ (Ty.mk w s).hi := by
  refine ⟨⟨hw, hs⟩, ?_, ?_⟩
  · simp only [Ty.lo]; omega
  · simp only [Ty.hi]; omega

theorem clog2_pos (x : Nat) (h : 2 ≤ x) : 1 ≤ clog2 x := by
  unfold clog2; split <;> omega

theorem pow_mono2 (a b : Nat) (h : a ≤ b) : 2 ^ a ≤ 2 ^ b := Nat.pow_le_pow_right (by decide) h

/-- ThresholdsActivation 的 result_t 放得下 ActVal + count(count ≤ N)。 -/
theorem resTy_exact (av : Int) (n c : Nat) (hn : 1 ≤ n) (hc : c ≤ n) : (resTy av n).wrap (av + c) = av + c := by
  unfold resTy
  split
  · rename_i hav
    have hx := le_pow_clog2 (n + av.toNat + 1)
    have hp := clog2_pos (n + av.toNat + 1) (by omega)
    apply wrap_of_fits
    · exact ⟨hp, Nat.zero_le 1⟩
    · simp [Ty.lo]; omega
    · simp only [Ty.hi, Nat.sub_zero]; omega
  · rename_i hav
    have hm1 := Nat.le_max_left ((-av).toNat) ((n : Int) + av + 1).toNat
    have hm2 := Nat.le_max_right ((-av).toNat) ((n : Int) + av + 1).toNat
    have i1 : -av ≤ ((max ((-av).toNat) ((n : Int) + av + 1).toNat : Nat) : Int) := by omega
    have i2 : (n : Int) + av + 1 ≤ ((max ((-av).toNat) ((n : Int) + av + 1).toNat : Nat) : Int) := by omega
    generalize max ((-av).toNat) ((n : Int) + av + 1).toNat = M at hm1 hm2 i1 i2 ⊢
    have hx := le_pow_clog2 M
    generalize clog2 M = L at hx ⊢
    apply wrap_of_fits
    · exact ⟨Nat.le_add_right 1 L, Nat.le_refl 1⟩
    · simp only [Ty.lo, Nat.add_sub_cancel_left, Nat.one_mul]; omega
    · simp only [Ty.hi, Nat.add_sub_cancel_left]; omega

/-! ## 1. MVAU / VVAU -/

/-- 折叠整除时,折叠的循环访问的输出 / 乘积就是 [0, MH) / [0, MW) 按顺序。 -/
theorem dotVec_unfold (m : DotM) (MW MH SIMD PE : Nat) (pr : Nat → Nat → Int) (thrOf : Nat → List Int)
    (hd : MW % SIMD = 0) (hdp : MH % PE = 0) :
    dotVec m MW MH SIMD PE pr thrOf = (List.range MH).map (fun o => dotCol m ((List.range MW).map (pr o)) (thrOf o)) := by
  unfold dotVec
  rw [foldIdx_eq, foldIdx_eq, Nat.div_mul_cancel (Nat.dvd_of_mod_eq_zero hd),
      Nat.div_mul_cancel (Nat.dvd_of_mod_eq_zero hdp)]

/-- noActivation:TAcc = 输出类型 ⟨kw, ks⟩,每路的和在里面 ⇒ 输出 = 精确的和。 -/
theorem dot_noact_correct (m : DotM) (MW MH SIMD PE : Nat) (pr : Nat → Nat → Int) (thrOf : Nat → List Int)
    (accHi accLo kw ks : Nat)
    (hact : m.act = none) (hk : m.k = Ty.mk kw ks)
    (hs : 0 < SIMD) (hd : MW % SIMD = 0) (hp : 0 < PE) (hdp : MH % PE = 0)
    (hcolHi : ∀ o, o < MH → lsum ((List.range MW).map (pr o)) ≤ accHi)
    (hcolLo : ∀ o, o < MH → -(accLo : Int) ≤ lsum ((List.range MW).map (pr o)))
    (hks : ks ≤ 1) (hkw : 1 ≤ kw) (h1 : accHi < 2 ^ (kw - ks)) (h2 : accLo ≤ ks * 2 ^ (kw - 1)) :
    dotVec m MW MH SIMD PE pr thrOf = dotSpecVec none false MW MH pr thrOf := by
  rw [dotVec_unfold m MW MH SIMD PE pr thrOf hd hdp]
  unfold dotSpecVec
  apply List.map_congr_left
  intro o ho
  rw [List.mem_range] at ho
  obtain ⟨hok, hl, hh⟩ : m.k.ok ∧ m.k.lo ≤ _ ∧ _ ≤ m.k.hi := by
    rw [hk]; exact fits_of_nat _ accHi accLo kw ks hks hkw h1 h2 (hcolHi o ho) (hcolLo o ho)
  simp only [dotCol, dotSpecCol, actOut, hact]
  exact accum_exact _ _ hok hl hh

/-- 有阈值、输出不是 BIPOLAR:TAcc = 阈值类型 ⟨kw, ks⟩,accDataType = ⟨aw, as⟩,输出 ⟨ow, os⟩,ActVal = actPos − actNeg。 -/
theorem dot_act_correct (m : DotM) (MW MH SIMD PE : Nat) (pr : Nat → Nat → Int) (thrOf : Nat → List Int)
    (accHi accLo kw ks aw as ow os actPos actNeg ns : Nat) (av : Int)
    (hact : m.act = some av) (hbip : m.bipO = false) (hk : m.k = Ty.mk kw ks) (ha : m.a = Ty.mk aw as)
    (hot : m.o = Ty.mk ow os) (hav : av = (actPos : Int) - actNeg)
    (hs : 0 < SIMD) (hd : MW % SIMD = 0) (hp : 0 < PE) (hdp : MH % PE = 0)
    (hcolHi : ∀ o, o < MH → lsum ((List.range MW).map (pr o)) ≤ accHi)
    (hcolLo : ∀ o, o < MH → -(accLo : Int) ≤ lsum ((List.range MW).map (pr o)))
    (hks : ks ≤ 1) (hkw : 1 ≤ kw) (h1 : accHi < 2 ^ (kw - ks)) (h2 : accLo ≤ ks * 2 ^ (kw - 1))
    (has : as ≤ 1) (haw : 1 ≤ aw) (h3 : accHi < 2 ^ (aw - as)) (h4 : accLo ≤ as * 2 ^ (aw - 1))
    (hthr : ∀ o, o < MH → ∀ t2 ∈ thrOf o,
      m.k.lo ≤ rcv m.a.lo m.a.hi t2 ∧ rcv m.a.lo m.a.hi t2 ≤ m.k.hi)
    (hlen : ∀ o, o < MH → (thrOf o).length = ns) (hns : 1 ≤ ns)
    (hos : os ≤ 1) (how : 1 ≤ ow)
    (h5 : actNeg ≤ os * 2 ^ (ow - 1) + actPos) (h6 : actPos + ns < 2 ^ (ow - os) + actNeg) :
    dotVec m MW MH SIMD PE pr thrOf = dotSpecVec (some av) false MW MH pr thrOf := by
  rw [dotVec_unfold m MW MH SIMD PE pr thrOf hd hdp]
  unfold dotSpecVec
  apply List.map_congr_left
  intro o ho
  rw [List.mem_range] at ho
  obtain ⟨hok, hl, hh⟩ : m.k.ok ∧ m.k.lo ≤ _ ∧ _ ≤ m.k.hi := by
    rw [hk]; exact fits_of_nat _ accHi accLo kw ks hks hkw h1 h2 (hcolHi o ho) (hcolLo o ho)
  obtain ⟨_, hal, hah⟩ : m.a.ok ∧ m.a.lo ≤ _ ∧ _ ≤ m.a.hi := by
    rw [ha]; exact fits_of_nat _ accHi accLo aw as has haw h3 h4 (hcolHi o ho) (hcolLo o ho)
  have hc := countLe2_le (thrOf o) (lsum ((List.range MW).map (pr o)))
  simp only [dotCol, dotSpecCol, actOut, hact, hbip]
  rw [accum_exact _ _ hok hl hh, countLe_rc m.k m.a.lo m.a.hi _ hok hal hah _ (hthr o ho),
      hlen o ho, resTy_exact av ns _ hns (by rw [hlen o ho] at hc; exact hc)]
  rw [hlen o ho] at hc
  simp only [Bool.false_eq_true, ↓reduceIte, hot]
  apply wrap_of_fits _ _ ⟨how, hos⟩
  · simp only [Ty.lo]; omega
  · simp only [Ty.hi]; omega

/-- 输出 BIPOLAR(按 BINARY = ⟨1, 0⟩ 导出,读回 2·y − 1):一个阈值、ActVal 是偶数时 = 2·count − 1。 -/
theorem dot_bip_correct (m : DotM) (MW MH SIMD PE : Nat) (pr : Nat → Nat → Int) (thrOf : Nat → List Int)
    (accHi accLo kw ks aw as actPos actNeg ns : Nat) (av : Int)
    (hact : m.act = some av) (hbip : m.bipO = true) (hk : m.k = Ty.mk kw ks) (ha : m.a = Ty.mk aw as)
    (hot : m.o = Ty.mk 1 0) (hav : av = (actPos : Int) - actNeg)
    (hs : 0 < SIMD) (hd : MW % SIMD = 0) (hp : 0 < PE) (hdp : MH % PE = 0)
    (hcolHi : ∀ o, o < MH → lsum ((List.range MW).map (pr o)) ≤ accHi)
    (hcolLo : ∀ o, o < MH → -(accLo : Int) ≤ lsum ((List.range MW).map (pr o)))
    (hks : ks ≤ 1) (hkw : 1 ≤ kw) (h1 : accHi < 2 ^ (kw - ks)) (h2 : accLo ≤ ks * 2 ^ (kw - 1))
    (has : as ≤ 1) (haw : 1 ≤ aw) (h3 : accHi < 2 ^ (aw - as)) (h4 : accLo ≤ as * 2 ^ (aw - 1))
    (hthr : ∀ o, o < MH → ∀ t2 ∈ thrOf o,
      m.k.lo ≤ rcv m.a.lo m.a.hi t2 ∧ rcv m.a.lo m.a.hi t2 ≤ m.k.hi)
    (hlen : ∀ o, o < MH → (thrOf o).length = ns)
    (h5 : ns = 1) (h6 : (actPos + actNeg) % 2 = 0) :
    dotVec m MW MH SIMD PE pr thrOf = dotSpecVec (some av) true MW MH pr thrOf := by
  rw [dotVec_unfold m MW MH SIMD PE pr thrOf hd hdp]
  unfold dotSpecVec
  apply List.map_congr_left
  intro o ho
  rw [List.mem_range] at ho
  obtain ⟨hok, hl, hh⟩ : m.k.ok ∧ m.k.lo ≤ _ ∧ _ ≤ m.k.hi := by
    rw [hk]; exact fits_of_nat _ accHi accLo kw ks hks hkw h1 h2 (hcolHi o ho) (hcolLo o ho)
  obtain ⟨_, hal, hah⟩ : m.a.ok ∧ m.a.lo ≤ _ ∧ _ ≤ m.a.hi := by
    rw [ha]; exact fits_of_nat _ accHi accLo aw as has haw h3 h4 (hcolHi o ho) (hcolLo o ho)
  have hc := countLe2_le (thrOf o) (lsum ((List.range MW).map (pr o)))
  rw [hlen o ho, h5] at hc
  simp only [dotCol, dotSpecCol, actOut, hact, hbip]
  rw [accum_exact _ _ hok hl hh, countLe_rc m.k m.a.lo m.a.hi _ hok hal hah _ (hthr o ho),
      hlen o ho, h5, resTy_exact av 1 _ (by decide) hc]
  simp only [↓reduceIte, hot, Ty.wrap]
  generalize countLe2 (thrOf o) (lsum ((List.range MW).map (pr o))) = c at hc ⊢
  simp
  omega

/-! MVAU / VVAU 的名字(同一条定理;VVAU 的 MW = k_h·k_w、MH = Channels,乘积 pr c k = x[k][c]·W[c][k])。 -/

theorem mvau_noact_correct (m : DotM) (MW MH SIMD PE : Nat) (pr : Nat → Nat → Int) (thrOf : Nat → List Int)
    (accHi accLo kw ks : Nat)
    (hact : m.act = none) (hk : m.k = Ty.mk kw ks)
    (hs : 0 < SIMD) (hd : MW % SIMD = 0) (hp : 0 < PE) (hdp : MH % PE = 0)
    (hcolHi : ∀ o, o < MH → lsum ((List.range MW).map (pr o)) ≤ accHi)
    (hcolLo : ∀ o, o < MH → -(accLo : Int) ≤ lsum ((List.range MW).map (pr o)))
    (hks : ks ≤ 1) (hkw : 1 ≤ kw) (h1 : accHi < 2 ^ (kw - ks)) (h2 : accLo ≤ ks * 2 ^ (kw - 1)) :
    dotVec m MW MH SIMD PE pr thrOf = dotSpecVec none false MW MH pr thrOf :=
  dot_noact_correct m MW MH SIMD PE pr thrOf accHi accLo kw ks hact hk hs hd hp hdp hcolHi hcolLo hks hkw h1 h2

theorem mvau_act_correct (m : DotM) (MW MH SIMD PE : Nat) (pr : Nat → Nat → Int) (thrOf : Nat → List Int)
    (accHi accLo kw ks aw as ow os actPos actNeg ns : Nat) (av : Int)
    (hact : m.act = some av) (hbip : m.bipO = false) (hk : m.k = Ty.mk kw ks) (ha : m.a = Ty.mk aw as)
    (hot : m.o = Ty.mk ow os) (hav : av = (actPos : Int) - actNeg)
    (hs : 0 < SIMD) (hd : MW % SIMD = 0) (hp : 0 < PE) (hdp : MH % PE = 0)
    (hcolHi : ∀ o, o < MH → lsum ((List.range MW).map (pr o)) ≤ accHi)
    (hcolLo : ∀ o, o < MH → -(accLo : Int) ≤ lsum ((List.range MW).map (pr o)))
    (hks : ks ≤ 1) (hkw : 1 ≤ kw) (h1 : accHi < 2 ^ (kw - ks)) (h2 : accLo ≤ ks * 2 ^ (kw - 1))
    (has : as ≤ 1) (haw : 1 ≤ aw) (h3 : accHi < 2 ^ (aw - as)) (h4 : accLo ≤ as * 2 ^ (aw - 1))
    (hthr : ∀ o, o < MH → ∀ t2 ∈ thrOf o,
      m.k.lo ≤ rcv m.a.lo m.a.hi t2 ∧ rcv m.a.lo m.a.hi t2 ≤ m.k.hi)
    (hlen : ∀ o, o < MH → (thrOf o).length = ns) (hns : 1 ≤ ns)
    (hos : os ≤ 1) (how : 1 ≤ ow)
    (h5 : actNeg ≤ os * 2 ^ (ow - 1) + actPos) (h6 : actPos + ns < 2 ^ (ow - os) + actNeg) :
    dotVec m MW MH SIMD PE pr thrOf = dotSpecVec (some av) false MW MH pr thrOf :=
  dot_act_correct m MW MH SIMD PE pr thrOf accHi accLo kw ks aw as ow os actPos actNeg ns av hact hbip hk ha hot hav hs hd hp hdp hcolHi hcolLo hks hkw h1 h2 has haw h3 h4 hthr hlen hns hos how h5 h6

theorem mvau_bip_correct (m : DotM) (MW MH SIMD PE : Nat) (pr : Nat → Nat → Int) (thrOf : Nat → List Int)
    (accHi accLo kw ks aw as actPos actNeg ns : Nat) (av : Int)
    (hact : m.act = some av) (hbip : m.bipO = true) (hk : m.k = Ty.mk kw ks) (ha : m.a = Ty.mk aw as)
    (hot : m.o = Ty.mk 1 0) (hav : av = (actPos : Int) - actNeg)
    (hs : 0 < SIMD) (hd : MW % SIMD = 0) (hp : 0 < PE) (hdp : MH % PE = 0)
    (hcolHi : ∀ o, o < MH → lsum ((List.range MW).map (pr o)) ≤ accHi)
    (hcolLo : ∀ o, o < MH → -(accLo : Int) ≤ lsum ((List.range MW).map (pr o)))
    (hks : ks ≤ 1) (hkw : 1 ≤ kw) (h1 : accHi < 2 ^ (kw - ks)) (h2 : accLo ≤ ks * 2 ^ (kw - 1))
    (has : as ≤ 1) (haw : 1 ≤ aw) (h3 : accHi < 2 ^ (aw - as)) (h4 : accLo ≤ as * 2 ^ (aw - 1))
    (hthr : ∀ o, o < MH → ∀ t2 ∈ thrOf o,
      m.k.lo ≤ rcv m.a.lo m.a.hi t2 ∧ rcv m.a.lo m.a.hi t2 ≤ m.k.hi)
    (hlen : ∀ o, o < MH → (thrOf o).length = ns)
    (h5 : ns = 1) (h6 : (actPos + actNeg) % 2 = 0) :
    dotVec m MW MH SIMD PE pr thrOf = dotSpecVec (some av) true MW MH pr thrOf :=
  dot_bip_correct m MW MH SIMD PE pr thrOf accHi accLo kw ks aw as actPos actNeg ns av hact hbip hk ha hot hav hs hd hp hdp hcolHi hcolLo hks hkw h1 h2 has haw h3 h4 hthr hlen h5 h6

theorem vvau_noact_correct (m : DotM) (MW MH SIMD PE : Nat) (pr : Nat → Nat → Int) (thrOf : Nat → List Int)
    (accHi accLo kw ks : Nat)
    (hact : m.act = none) (hk : m.k = Ty.mk kw ks)
    (hs : 0 < SIMD) (hd : MW % SIMD = 0) (hp : 0 < PE) (hdp : MH % PE = 0)
    (hcolHi : ∀ o, o < MH → lsum ((List.range MW).map (pr o)) ≤ accHi)
    (hcolLo : ∀ o, o < MH → -(accLo : Int) ≤ lsum ((List.range MW).map (pr o)))
    (hks : ks ≤ 1) (hkw : 1 ≤ kw) (h1 : accHi < 2 ^ (kw - ks)) (h2 : accLo ≤ ks * 2 ^ (kw - 1)) :
    dotVec m MW MH SIMD PE pr thrOf = dotSpecVec none false MW MH pr thrOf :=
  dot_noact_correct m MW MH SIMD PE pr thrOf accHi accLo kw ks hact hk hs hd hp hdp hcolHi hcolLo hks hkw h1 h2

theorem vvau_act_correct (m : DotM) (MW MH SIMD PE : Nat) (pr : Nat → Nat → Int) (thrOf : Nat → List Int)
    (accHi accLo kw ks aw as ow os actPos actNeg ns : Nat) (av : Int)
    (hact : m.act = some av) (hbip : m.bipO = false) (hk : m.k = Ty.mk kw ks) (ha : m.a = Ty.mk aw as)
    (hot : m.o = Ty.mk ow os) (hav : av = (actPos : Int) - actNeg)
    (hs : 0 < SIMD) (hd : MW % SIMD = 0) (hp : 0 < PE) (hdp : MH % PE = 0)
    (hcolHi : ∀ o, o < MH → lsum ((List.range MW).map (pr o)) ≤ accHi)
    (hcolLo : ∀ o, o < MH → -(accLo : Int) ≤ lsum ((List.range MW).map (pr o)))
    (hks : ks ≤ 1) (hkw : 1 ≤ kw) (h1 : accHi < 2 ^ (kw - ks)) (h2 : accLo ≤ ks * 2 ^ (kw - 1))
    (has : as ≤ 1) (haw : 1 ≤ aw) (h3 : accHi < 2 ^ (aw - as)) (h4 : accLo ≤ as * 2 ^ (aw - 1))
    (hthr : ∀ o, o < MH → ∀ t2 ∈ thrOf o,
      m.k.lo ≤ rcv m.a.lo m.a.hi t2 ∧ rcv m.a.lo m.a.hi t2 ≤ m.k.hi)
    (hlen : ∀ o, o < MH → (thrOf o).length = ns) (hns : 1 ≤ ns)
    (hos : os ≤ 1) (how : 1 ≤ ow)
    (h5 : actNeg ≤ os * 2 ^ (ow - 1) + actPos) (h6 : actPos + ns < 2 ^ (ow - os) + actNeg) :
    dotVec m MW MH SIMD PE pr thrOf = dotSpecVec (some av) false MW MH pr thrOf :=
  dot_act_correct m MW MH SIMD PE pr thrOf accHi accLo kw ks aw as ow os actPos actNeg ns av hact hbip hk ha hot hav hs hd hp hdp hcolHi hcolLo hks hkw h1 h2 has haw h3 h4 hthr hlen hns hos how h5 h6

theorem vvau_bip_correct (m : DotM) (MW MH SIMD PE : Nat) (pr : Nat → Nat → Int) (thrOf : Nat → List Int)
    (accHi accLo kw ks aw as actPos actNeg ns : Nat) (av : Int)
    (hact : m.act = some av) (hbip : m.bipO = true) (hk : m.k = Ty.mk kw ks) (ha : m.a = Ty.mk aw as)
    (hot : m.o = Ty.mk 1 0) (hav : av = (actPos : Int) - actNeg)
    (hs : 0 < SIMD) (hd : MW % SIMD = 0) (hp : 0 < PE) (hdp : MH % PE = 0)
    (hcolHi : ∀ o, o < MH → lsum ((List.range MW).map (pr o)) ≤ accHi)
    (hcolLo : ∀ o, o < MH → -(accLo : Int) ≤ lsum ((List.range MW).map (pr o)))
    (hks : ks ≤ 1) (hkw : 1 ≤ kw) (h1 : accHi < 2 ^ (kw - ks)) (h2 : accLo ≤ ks * 2 ^ (kw - 1))
    (has : as ≤ 1) (haw : 1 ≤ aw) (h3 : accHi < 2 ^ (aw - as)) (h4 : accLo ≤ as * 2 ^ (aw - 1))
    (hthr : ∀ o, o < MH → ∀ t2 ∈ thrOf o,
      m.k.lo ≤ rcv m.a.lo m.a.hi t2 ∧ rcv m.a.lo m.a.hi t2 ≤ m.k.hi)
    (hlen : ∀ o, o < MH → (thrOf o).length = ns)
    (h5 : ns = 1) (h6 : (actPos + actNeg) % 2 = 0) :
    dotVec m MW MH SIMD PE pr thrOf = dotSpecVec (some av) true MW MH pr thrOf :=
  dot_bip_correct m MW MH SIMD PE pr thrOf accHi accLo kw ks aw as actPos actNeg ns av hact hbip hk ha hot hav hs hd hp hdp hcolHi hcolLo hks hkw h1 h2 has haw h3 h4 hthr hlen h5 h6

/-! ## 2. Thresholding -/

/-- 排好序的阈值:第 i 个 ≤ x 当且仅当 i < count。 -/
theorem sorted_le_iff : ∀ (tv : List Int) (x : Int), tv.Pairwise (· ≤ ·) →
    ∀ i, i < tv.length → (tv.getD i 0 ≤ x ↔ i < countLe tv x)
  | [], _, _, i, hi => by simp at hi
  | t :: ts, x, hp, i, hi => by
    rw [List.pairwise_cons] at hp
    have ih := sorted_le_iff ts x hp.2
    simp only [countLe]
    by_cases ht : t ≤ x
    · simp only [ht, ↓reduceIte]
      cases i with
      | zero => simp only [List.getD_cons_zero]; constructor <;> intro <;> omega
      | succ j =>
        simp only [List.getD_cons_succ]
        have := ih j (by simp at hi; omega)
        omega
    · simp only [ht, ↓reduceIte, Nat.zero_add]
      have h0 : countLe ts x = 0 := by
        have : ∀ u ∈ ts, x < u := fun u hu => by have := hp.1 u hu; omega
        clear ih hp hi
        induction ts with
        | nil => rfl
        | cons u us ihu =>
          simp only [countLe]
          have hu := this u (List.mem_cons_self ..)
          rw [ihu (fun v hv => this v (List.mem_cons_of_mem _ hv))]
          simp; omega
      rw [h0]
      cases i with
      | zero => simp; omega
      | succ j =>
        simp only [List.getD_cons_succ]
        have hj : j < ts.length := by simp at hi; omega
        have hmem : ts.getD j 0 ∈ ts := by
          have : ts.getD j 0 = ts[j] := by simp [List.getD, List.getElem?_eq_getElem hj]
          rw [this]; exact List.getElem_mem hj
        have := hp.1 _ hmem
        omega

/-- 二分查找的一级:不变式 res 是 2^b 的倍数、res ≤ c < res + 2^b(b = M − S 是还没解的位数)。 -/
theorem bstage_inv (thr : Nat → Int) (N M S res c : Nat) (x : Int)
    (hthr : ∀ i, i < N → (thr i ≤ x ↔ i < c)) (hcN : c ≤ N) (hNM : N < 2 ^ M) (hS : S < M)
    (h0 : res % 2 ^ (M - S) = 0) (h1 : res ≤ c) (h2 : c < res + 2 ^ (M - S)) :
    bstage thr N M x res S % 2 ^ (M - (S + 1)) = 0 ∧ bstage thr N M x res S ≤ c ∧
      c < bstage thr N M x res S + 2 ^ (M - (S + 1)) := by
  have hb : M - S = (M - 1 - S) + 1 := by omega
  have hb' : M - (S + 1) = M - 1 - S := by omega
  rw [hb'] at *
  generalize hSN : M - 1 - S = SN at hb ⊢
  rw [hb, Nat.pow_succ] at h0 h2
  generalize hP : 2 ^ SN = P at h0 h2 ⊢
  have hPpos : 0 < P := by rw [← hP]; exact Nat.pow_pos (by decide)
  obtain ⟨q, hq⟩ : ∃ q, res = q * (P * 2) := ⟨res / (P * 2), (Nat.div_mul_cancel (Nat.dvd_of_mod_eq_zero h0)).symm⟩
  have hq2 : res = 2 * (q * P) := by rw [hq, Nat.mul_comm P 2, Nat.mul_left_comm]
  have hk : res / 2 ^ (SN + 1) = q := by rw [Nat.pow_succ, hP, hq, Nat.mul_div_cancel _ (by omega)]
  have hidx : (2 * q + 1) * P = 2 * (q * P) + P := by rw [Nat.add_mul, Nat.one_mul, Nat.mul_assoc]
  -- scope ⇔ res + P ≤ N
  have hscope : ((N / P + 1) / 2 == 2 ^ S || decide (q < (N / P + 1) / 2)) = decide (res + P ≤ N) := by
    have e1 : q < (N / P + 1) / 2 ↔ (2 * q + 1) * P ≤ N := by
      rw [← Nat.le_div_iff_mul_le hPpos]; omega
    have e2 : (N / P + 1) / 2 = 2 ^ S → q < (N / P + 1) / 2 := by
      intro hK
      rw [hK]
      have hM : 2 ^ M = 2 ^ S * (P * 2) := by
        rw [← hP, ← Nat.pow_succ, ← Nat.pow_add]; congr 1; omega
      have : q * (P * 2) < 2 ^ S * (P * 2) := by rw [← hq, ← hM]; omega
      exact Nat.lt_of_mul_lt_mul_right this
    by_cases hc1 : q < (N / P + 1) / 2
    · have := e1.mp hc1
      have hle : res + P ≤ N := by omega
      simp [hc1, hle]
    · have hne : ¬ ((N / P + 1) / 2 = 2 ^ S) := fun h => hc1 (e2 h)
      have := (not_congr e1).mp hc1
      have hgt : ¬ res + P ≤ N := by omega
      simp [hc1, hne, hgt]
  unfold bstage
  simp only [hSN, hk, hP]
  rw [hscope]
  by_cases hin : res + P ≤ c
  · have hidx' : (2 * q + 1) * P - 1 < N := by omega
    have hle : thr ((2 * q + 1) * P - 1) ≤ x := (hthr _ hidx').mpr (by omega)
    have hd : decide (res + P ≤ N) = true := by simp; omega
    rw [hd]
    simp only [hle, decide_true, Bool.and_self, ↓reduceIte]
    refine ⟨?_, by omega, by omega⟩
    have : res + P = (2 * q + 1) * P := by omega
    rw [this, Nat.mul_mod_left]
  · have hfalse : (decide (res + P ≤ N) && decide (thr ((2 * q + 1) * P - 1) ≤ x)) = false := by
      by_cases hN : res + P ≤ N
      · have : ¬ thr ((2 * q + 1) * P - 1) ≤ x := fun h => by
          have := (hthr _ (by omega)).mp h; omega
        simp [this]
      · simp [hN]
    rw [hfalse]
    simp only [Bool.false_eq_true, ↓reduceIte]
    refine ⟨?_, h1, by omega⟩
    rw [hq2, Nat.mul_comm 2, Nat.mul_assoc, Nat.mul_comm q, Nat.mul_assoc, Nat.mul_mod_right]

theorem bsearch_loop (thr : Nat → Int) (N M c : Nat) (x : Int)
    (hthr : ∀ i, i < N → (thr i ≤ x ↔ i < c)) (hcN : c ≤ N) (hNM : N < 2 ^ M) :
    ∀ S, S ≤ M → (List.range S).foldl (bstage thr N M x) 0 % 2 ^ (M - S) = 0 ∧
      (List.range S).foldl (bstage thr N M x) 0 ≤ c ∧ c < (List.range S).foldl (bstage thr N M x) 0 + 2 ^ (M - S)
  | 0, _ => by simp; omega
  | S + 1, hS => by
    obtain ⟨a, b, d⟩ := bsearch_loop thr N M c x hthr hcN hNM S (by omega)
    rw [List.range_succ, List.foldl_append]
    simp only [List.foldl_cons, List.foldl_nil]
    exact bstage_inv thr N M S _ c x hthr hcN hNM (by omega) a b d

/-- thresholding.hpp 的二分查找 = Σ(T_i ≤ x)(阈值排好序)。 -/
theorem bsearch_correct (tv : List Int) (x : Int) (hs : tv.Pairwise (· ≤ ·)) :
    bsearch (fun i => tv.getD i 0) tv.length x = countLe tv x := by
  have hc := countLe_le tv x
  have hthr := sorted_le_iff tv x hs
  have hN : tv.length < 2 ^ clog2 (tv.length + 1) := by have := le_pow_clog2 (tv.length + 1); omega
  obtain ⟨_, h1, h2⟩ := bsearch_loop (fun i => tv.getD i 0) tv.length (clog2 (tv.length + 1)) (countLe tv x) x
    hthr hc hN (clog2 (tv.length + 1)) (Nat.le_refl _)
  unfold bsearch
  simp only [Nat.sub_self, Nat.pow_zero] at h2
  omega

/-- cmp_type 的 clamp 不改变比较:对任意整数类型 TI、TT(构造上成立,文件说明里的「This preserves every comparison」)。 -/
theorem clampTC_le_iff (ti tt : Ty) (x t : Int) (hti : ti.ok) (htt : tt.ok)
    (hx : ti.lo ≤ x ∧ x ≤ ti.hi) (ht : tt.lo ≤ t ∧ t ≤ tt.hi) :
    t ≤ clampTC ti tt x ↔ t ≤ x := by
  obtain ⟨tiw, tis⟩ := ti
  obtain ⟨ttw, tts⟩ := tt
  obtain ⟨htw, hts⟩ := htt
  obtain ⟨hiw, his⟩ := hti
  dsimp only at htw hts hiw his
  simp only [Ty.hi, Ty.lo] at ht hx
  have m1 := pow_mono2 (ttw - tts) ttw (by omega)
  have hsplit := pow_split ttw htw
  have hts' : tts * 2 ^ (ttw - 1) ≤ 2 ^ (ttw - 1) := by
    rcases (show tts = 0 ∨ tts = 1 by omega) with h | h <;> subst h <;> simp
  unfold clampTC
  rcases (show tis = 0 ∨ tis = 1 by omega) with h | h <;> subst h
  · simp only [Ty.hi, Ty.lo, Nat.add_zero, Nat.sub_zero, Nat.zero_mul] at hx ⊢
    repeat' split
    all_goals omega
  · simp only [Ty.hi, Ty.lo, Nat.add_sub_cancel, Nat.one_mul] at hx ⊢
    repeat' split
    all_goals omega

/-- Thresholding 一个输入:处理过的这一行 tv 排好序、每个值在阈值类型里,输入在输入类型里;
    hprep 是 round_thresholds.py 的处理(排序、删恒定列、ActVal 加恒满足的列数)保持计数(信任边界,见登记表);
    输出范围放得下 ActVal … ActVal + N。 -/
theorem thr_correct (m : ThrM) (tv orig : List Int) (bias av : Int) (x : Int)
    (ow os actPos actNeg ns : Nat)
    (hbip : m.bipO = false) (hot : m.o = Ty.mk ow os) (hav : av = (actPos : Int) - actNeg)
    (hti : m.ti.ok) (htt : m.tt.ok)
    (hx : m.ti.lo ≤ x ∧ x ≤ m.ti.hi)
    (hsorted : tv.Pairwise (· ≤ ·))
    (htv : ∀ t ∈ tv, m.tt.lo ≤ t ∧ t ≤ m.tt.hi)
    (hprep : (countLe tv x : Int) + bias = av + countLe2 orig x)
    (hlen : orig.length = ns)
    (hos : os ≤ 1) (how : 1 ≤ ow)
    (h5 : actNeg ≤ os * 2 ^ (ow - 1) + actPos) (h6 : actPos + ns < 2 ^ (ow - os) + actNeg) :
    thrOne m tv bias x = thrSpec av false orig x := by
  unfold thrOne thrSpec
  have hmap : tv.map m.tt.wrap = tv := by
    conv => rhs; rw [← List.map_id tv]
    apply List.map_congr_left
    intro t ht
    exact wrap_of_fits _ _ htt (htv t ht).1 (htv t ht).2
  dsimp only
  rw [hmap]
  have hs := bsearch_correct tv (clampTC m.ti m.tt x) hsorted
  rw [hs]
  have hcl : countLe tv (clampTC m.ti m.tt x) = countLe tv x := by
    clear hs hprep hmap
    induction tv with
    | nil => rfl
    | cons t ts ih =>
      simp only [countLe]
      rw [List.pairwise_cons] at hsorted
      rw [ih hsorted.2 (fun u hu => htv u (List.mem_cons_of_mem _ hu))]
      have := clampTC_le_iff m.ti m.tt x t hti htt hx (htv t (List.mem_cons_self ..))
      by_cases h : t ≤ x
      · simp [h, this.mpr h]
      · have : ¬ t ≤ clampTC m.ti m.tt x := fun h' => h (this.mp h')
        simp [h, this]
  rw [hcl, hprep]
  have hc := countLe2_le orig x
  simp only [hbip, Bool.false_eq_true, ↓reduceIte, hot]
  apply wrap_of_fits _ _ ⟨how, hos⟩
  · simp only [Ty.lo]; omega
  · simp only [Ty.hi]; omega

/-! ## 3. Requant -/

theorem ediv_of_bounds (v c q : Int) (hc : 0 < c) (h1 : c * q ≤ v) (h2 : v < c * (q + 1)) : v / c = q := by
  have := (Int.ediv_emod_unique hc).mpr ⟨(by rw [Int.mul_comm]; omega : v - c * q + c * q = v), by omega,
    (by rw [Int.mul_add] at h2; omega : v - c * q < c)⟩
  exact this.1

/-- rne 的值:n / 2^149,余数超过一半时加一(余数不正好是一半)。 -/
theorem rne_val (n : Nat) (hnt : n % 2 ^ 149 ≠ 2 ^ 148) :
    rneNat n 149 = n / 2 ^ 149 + (if 2 ^ 148 < n % 2 ^ 149 then 1 else 0) := by
  unfold rneNat
  simp only [Nat.reduceEqDiff, ↓reduceIte, Nat.add_one_sub_one]
  by_cases hr : 2 ^ 148 < n % 2 ^ 149
  · simp [hr]
  · have : ¬ (n % 2 ^ 149 = 2 ^ 148) := hnt
    simp [hr, this]

/-- hls::lrintf(最近偶数)在不是 .5 的值上 = floor(v + 1/2)(qonnx Requant 的 round-half-up)。 -/
theorem lrintQ_floor (q : Int) (hnt : q.natAbs % 2 ^ 149 ≠ 2 ^ 148) : lrintQ q = (q + 2 ^ 148) / 2 ^ 149 := by
  unfold lrintQ
  dsimp only
  rw [rne_val _ hnt]
  have hd := Nat.div_add_mod q.natAbs (2 ^ 149)
  have hm := Nat.mod_lt q.natAbs (show 0 < 2 ^ 149 from Nat.pow_pos (by decide))
  have hP : (2 : Nat) ^ 149 = 2 * 2 ^ 148 := by rw [Nat.pow_succ]
  have hab : (q.natAbs : Int) = if q < 0 then -q else q := by
    split
    · rw [Int.ofNat_natAbs_of_nonpos (by omega)]
    · exact Int.natAbs_of_nonneg (by omega)
  generalize q.natAbs / 2 ^ 149 = d at hd ⊢
  generalize q.natAbs % 2 ^ 149 = r at hd hm hnt ⊢
  generalize q.natAbs = n at hd hab ⊢
  generalize hH : 2 ^ 148 = H at hP hnt ⊢
  rw [hP] at hd hm
  have hc : ((2 : Int) ^ 149) = 2 * (H : Int) := by
    have : ((2 ^ 149 : Nat) : Int) = (2 : Int) ^ 149 := by norm_cast
    rw [← this, hP]; norm_cast
  have hc2 : ((2 : Int) ^ 148) = (H : Int) := by rw [← hH]; norm_cast
  rw [hc, hc2]
  have hH0' : 0 < H := by rw [← hH]; exact Nat.pow_pos (by decide)
  have hH0 : 0 < (H : Int) := by omega
  have hdI : (n : Int) = 2 * ((H : Int) * (d : Int)) + r := by
    have : ((2 * H * d + r : Nat) : Int) = (n : Int) := by rw [hd]
    rw [← this]; push_cast; rw [Int.mul_assoc]
  have key : ∀ (D t j : Int), 2 * (H : Int) * j ≤ t → t < 2 * (H : Int) * j + 2 * (H : Int) →
      (2 * (H : Int) * D + t) / (2 * (H : Int)) = D + j := by
    intro D t j h1 h2
    rw [Int.add_comm, Int.add_mul_ediv_left _ _ (by omega), Int.add_comm]
    congr 1
    exact ediv_of_bounds t _ j (by omega) h1 (by rw [Int.mul_add, Int.mul_one]; exact h2)
  have e2 : 2 * (H : Int) * (d : Int) = 2 * ((H : Int) * (d : Int)) := Int.mul_assoc _ _ _
  have e3 : 2 * (H : Int) * (-(d : Int)) = -(2 * ((H : Int) * (d : Int))) := by
    rw [Int.mul_neg, Int.mul_assoc]
  by_cases hq : q < 0
  · simp only [hq, ↓reduceIte] at hab ⊢
    have hqv : q = -(2 * ((H : Int) * (d : Int))) - r := by omega
    by_cases hr : H < r
    · simp only [hr, ↓reduceIte]
      have := key (-(d : Int)) ((H : Int) - r) (-1) (by omega) (by omega)
      rw [e3] at this
      rw [hqv, show -(2 * ((H : Int) * (d : Int))) - (r : Int) + H = -(2 * ((H : Int) * (d : Int))) + (H - r) by omega,
          this]; push_cast; omega
    · simp only [hr, ↓reduceIte, Nat.add_zero]
      have := key (-(d : Int)) ((H : Int) - r) 0 (by omega) (by omega)
      rw [e3] at this
      rw [hqv, show -(2 * ((H : Int) * (d : Int))) - (r : Int) + H = -(2 * ((H : Int) * (d : Int))) + (H - r) by omega,
          this]; omega
  · simp only [hq, ↓reduceIte] at hab ⊢
    have hqv : q = 2 * ((H : Int) * (d : Int)) + r := by omega
    by_cases hr : H < r
    · simp only [hr, ↓reduceIte]
      have := key (d : Int) ((r : Int) + H) 1 (by omega) (by omega)
      rw [e2] at this
      rw [hqv, show 2 * ((H : Int) * (d : Int)) + (r : Int) + H = 2 * ((H : Int) * (d : Int)) + (r + H) by omega,
          this]; push_cast; omega
    · simp only [hr, ↓reduceIte, Nat.add_zero]
      have := key (d : Int) ((r : Int) + H) 0 (by omega) (by omega)
      rw [e2] at this
      rw [hqv, show 2 * ((H : Int) * (d : Int)) + (r : Int) + H = 2 * ((H : Int) * (d : Int)) + (r + H) by omega,
          this]; omega

theorem minmax_fit (ow os : Nat) (narrow : Bool) (hos : os ≤ 1) (how : 1 ≤ ow) :
    (Ty.mk ow os).lo ≤ minInt (os == 1) narrow ow ∧ maxInt (os == 1) narrow ow ≤ (Ty.mk ow os).hi ∧
      minInt (os == 1) narrow ow ≤ maxInt (os == 1) narrow ow := by
  have hsp := pow_split ow how
  have hp := pow_pos2 (ow - 1)
  have q1 : ((2 ^ ow : Nat) : Int) = (2 : Int) ^ ow := by norm_cast
  have q2 : ((2 ^ (ow - 1) : Nat) : Int) = (2 : Int) ^ (ow - 1) := by norm_cast
  have hspI : (2 : Int) ^ ow = 2 * (2 : Int) ^ (ow - 1) := by rw [← q1, ← q2]; exact_mod_cast hsp
  have hpI : (0 : Int) < (2 : Int) ^ (ow - 1) := by rw [← q2]; exact_mod_cast hp
  rcases Nat.lt_or_ge os 1 with h0 | h1
  · have : os = 0 := by omega
    subst this
    simp only [Ty.lo, Ty.hi, minInt, maxInt, Nat.sub_zero, Nat.zero_mul]
    cases narrow <;> simp <;> omega
  · have : os = 1 := by omega
    subst this
    simp only [Ty.lo, Ty.hi, minInt, maxInt, Nat.one_mul]
    cases narrow <;> simp <;> omega

/-- Requant 一个输入:三次 float32 运算(float(x)、x·s、+ b)都精确,x·s + b 不正好在 .5 上 ⇒ = 规格。
    sq、bq 是 s、b × 2^149;MIN / MAX 是输出类型的 min_int / max_int(requant_hls.py defines)。 -/
theorem rq_correct (m : RqM) (sq bq x : Int) (ow os : Nat) (narrow : Bool)
    (ho : m.o = Ty.mk ow os) (hmn : m.mn = minInt (os == 1) narrow ow) (hmx : m.mx = maxInt (os == 1) narrow ow)
    (hos : os ≤ 1) (how : 1 ≤ ow)
    (hx0 : round32 (x * 2 ^ 149) = x * 2 ^ 149)
    (hx1 : round32 (x * sq) = x * sq)
    (hx2 : round32 (x * sq + bq) = x * sq + bq)
    (hnt : (x * sq + bq).natAbs % 2 ^ 149 ≠ 2 ^ 148) :
    rqOne m sq bq x = rqSpec m.mn m.mx sq bq x := by
  unfold rqOne rqSpec
  have e : x * 2 ^ 149 * sq / 2 ^ 149 = x * sq := by
    rw [Int.mul_comm x, Int.mul_assoc, Int.mul_ediv_cancel_left _ (by decide)]
  simp only [hx0, e, hx1, hx2]
  rw [lrintQ_floor _ hnt]
  obtain ⟨h1, h2, h3⟩ := minmax_fit ow os narrow hos how
  rw [← hmn, ← ho] at h1
  rw [← hmx, ← ho] at h2
  rw [← hmn, ← hmx] at h3
  have hok : m.o.ok := by rw [ho]; exact ⟨how, hos⟩
  generalize (x * sq + bq + 2 ^ 148) / 2 ^ 149 = r
  repeat' split
  all_goals first
    | (rw [show max m.mn (min m.mx r) = m.mx by omega]; exact wrap_of_fits _ _ hok (by omega) (by omega))
    | (rw [show max m.mn (min m.mx r) = m.mn by omega]; exact wrap_of_fits _ _ hok (by omega) (by omega))
    | (rw [show max m.mn (min m.mx r) = r by omega]; exact wrap_of_fits _ _ hok (by omega) (by omega))

/-! ## 4. ElementwiseBinary(一个元素;广播的下标映射是信任边界) -/

theorem elt_add_correct (o : Ty) (l r : Int) (lHi lLo rHi rLo ow os : Nat) (ho : o = Ty.mk ow os)
    (hl1 : l ≤ lHi) (hl2 : -(lLo : Int) ≤ l) (hr1 : r ≤ rHi) (hr2 : -(rLo : Int) ≤ r)
    (hos : os ≤ 1) (how : 1 ≤ ow) (h1 : lHi + rHi < 2 ^ (ow - os)) (h2 : lLo + rLo ≤ os * 2 ^ (ow - 1)) :
    eltOne o .add l r = EOp.ap .add l r := by
  obtain ⟨hok, hlo, hhi⟩ := fits_of_nat (l + r) (lHi + rHi) (lLo + rLo) ow os hos how h1 h2 (by omega) (by omega)
  rw [ho]; exact wrap_of_fits _ _ hok hlo hhi

theorem elt_sub_correct (o : Ty) (l r : Int) (lHi lLo rHi rLo ow os : Nat) (ho : o = Ty.mk ow os)
    (hl1 : l ≤ lHi) (hl2 : -(lLo : Int) ≤ l) (hr1 : r ≤ rHi) (hr2 : -(rLo : Int) ≤ r)
    (hos : os ≤ 1) (how : 1 ≤ ow) (h1 : lHi + rLo < 2 ^ (ow - os)) (h2 : lLo + rHi ≤ os * 2 ^ (ow - 1)) :
    eltOne o .sub l r = EOp.ap .sub l r := by
  obtain ⟨hok, hlo, hhi⟩ := fits_of_nat (l - r) (lHi + rLo) (lLo + rHi) ow os hos how h1 h2 (by omega) (by omega)
  rw [ho]; exact wrap_of_fits _ _ hok hlo hhi

/-- 区间乘积的界:l ∈ [−a, b]、r ∈ [−c, d] ⇒ −max(b·c, a·d) ≤ l·r ≤ max(b·d, a·c)(写成四条)。 -/
theorem mul_bounds (l r : Int) (a b c d : Nat) (hl1 : l ≤ b) (hl2 : -(a : Int) ≤ l) (hr1 : r ≤ d) (hr2 : -(c : Int) ≤ r)
    (P N : Nat) (p1 : b * d ≤ P) (p2 : a * c ≤ P) (n1 : b * c ≤ N) (n2 : a * d ≤ N) :
    l * r ≤ P ∧ -(N : Int) ≤ l * r := by
  have cbd : ((b * d : Nat) : Int) = (b : Int) * d := by push_cast; rfl
  have cac : ((a * c : Nat) : Int) = (a : Int) * c := by push_cast; rfl
  have cbc : ((b * c : Nat) : Int) = (b : Int) * c := by push_cast; rfl
  have cad : ((a * d : Nat) : Int) = (a : Int) * d := by push_cast; rfl
  rcases Int.le_total 0 l with hl | hl <;> rcases Int.le_total 0 r with hr | hr
  · have u := Int.mul_le_mul hl1 hr1 hr (by omega)
    have v := Int.mul_nonneg hl hr
    constructor <;> omega
  · -- l ≥ 0, r ≤ 0:l·r ∈ [−b·c, 0]
    have u := Int.mul_le_mul hl1 (show -r ≤ (c : Int) by omega) (by omega) (by omega)
    have v := Int.mul_nonneg hl (show 0 ≤ -r by omega)
    rw [Int.mul_neg] at u v
    constructor <;> omega
  · have u := Int.mul_le_mul (show -l ≤ (a : Int) by omega) hr1 hr (by omega)
    have v := Int.mul_nonneg (show 0 ≤ -l by omega) hr
    rw [Int.neg_mul] at u v
    constructor <;> omega
  · have u := Int.mul_le_mul (show -l ≤ (a : Int) by omega) (show -r ≤ (c : Int) by omega) (by omega) (by omega)
    have v := Int.mul_nonneg (show 0 ≤ -l by omega) (show 0 ≤ -r by omega)
    rw [Int.neg_mul_neg] at u v
    constructor <;> omega

theorem elt_mul_correct (o : Ty) (l r : Int) (lHi lLo rHi rLo ow os : Nat) (ho : o = Ty.mk ow os)
    (hl1 : l ≤ lHi) (hl2 : -(lLo : Int) ≤ l) (hr1 : r ≤ rHi) (hr2 : -(rLo : Int) ≤ r)
    (hos : os ≤ 1) (how : 1 ≤ ow)
    (h1 : lHi * rHi < 2 ^ (ow - os)) (h2 : lLo * rLo < 2 ^ (ow - os))
    (h3 : lHi * rLo ≤ os * 2 ^ (ow - 1)) (h4 : lLo * rHi ≤ os * 2 ^ (ow - 1)) :
    eltOne o .mul l r = EOp.ap .mul l r := by
  obtain ⟨u, v⟩ := mul_bounds l r lLo lHi rLo rHi hl1 hl2 hr1 hr2 (2 ^ (ow - os) - 1) (os * 2 ^ (ow - 1))
    (by omega) (by omega) h3 h4
  obtain ⟨hok, hlo, hhi⟩ := fits_of_nat (l * r) (2 ^ (ow - os) - 1) (os * 2 ^ (ow - 1)) ow os hos how
    (by have := pow_pos2 (ow - os); omega) (Nat.le_refl _) u v
  rw [ho]; exact wrap_of_fits _ _ hok hlo hhi

/-! ## 5. Pool / GlobalAccPool -/

def mstep (a : Option Int) (v : Option Int) : Option Int :=
  match a, v with
  | none, v => v
  | some a, none => some a
  | some a, some b => some (max a b)

theorem maxSpec_eq (win : List (Option Int)) : maxSpec win = win.foldl mstep none := rfl

theorem maxWin_some (pad : Int) : ∀ (win : List (Option Int)) (u : Int), pad ≤ u →
    win.foldl mstep (some u) = some (win.foldl (fun a v => max a (v.getD pad)) u)
  | [], u, _ => rfl
  | none :: vs, u, h => by
    simp only [List.foldl_cons, mstep, Option.getD_none]
    rw [show max u pad = u by omega]
    exact maxWin_some pad vs u h
  | some b :: vs, u, h => by
    simp only [List.foldl_cons, mstep, Option.getD_some]
    exact maxWin_some pad vs (max u b) (by omega)

/-- MaxPool 一个窗口:PadValue = 初值 = min(TO)、真实像素都在 TO 里、窗口里至少有一个真实像素 ⇒ = 规格。 -/
theorem maxpool_correct (o : Ty) (pad : Int) (win : List (Option Int))
    (hpad : pad = o.lo) (hin : ∀ y, some y ∈ win → o.lo ≤ y) (hreal : ∃ y, some y ∈ win) :
    some (maxWin o pad win) = maxSpec win := by
  rw [maxSpec_eq]
  unfold maxWin
  induction win with
  | nil => obtain ⟨y, hy⟩ := hreal; simp at hy
  | cons v vs ih =>
    cases v with
    | none =>
      simp only [List.foldl_cons, mstep, Option.getD_none]
      rw [show max o.lo pad = o.lo by omega]
      apply ih (fun y hy => hin y (List.mem_cons_of_mem _ hy))
      obtain ⟨y, hy⟩ := hreal
      simp at hy
      exact ⟨y, hy⟩
    | some b =>
      simp only [List.foldl_cons, mstep, Option.getD_some]
      have hb := hin b (List.mem_cons_self ..)
      rw [show max o.lo b = b by omega]
      exact (maxWin_some pad vs b (by omega)).symm

/-- QuantAvgPool 一个窗口:窗口和的界 [−sLo, sHi](= k²·输入类型的界)放得下累加器 ⟨aw, as⟩,
    移位以后放得下输出 ⟨ow, os⟩ ⇒ = 规格。 -/
theorem qavg_correct (acc o : Ty) (shift : Nat) (win : List Int) (sHi sLo aw as ow os : Nat)
    (hacc : acc = Ty.mk aw as) (ho : o = Ty.mk ow os)
    (hs1 : lsum win ≤ sHi) (hs2 : -(sLo : Int) ≤ lsum win)
    (has : as ≤ 1) (haw : 1 ≤ aw) (h1 : sHi < 2 ^ (aw - as)) (h2 : sLo ≤ as * 2 ^ (aw - 1))
    (hos : os ≤ 1) (how : 1 ≤ ow) (h3 : sHi < 2 ^ (ow - os) * 2 ^ shift) (h4 : sLo ≤ os * 2 ^ (ow - 1) * 2 ^ shift) :
    qavgWin acc o shift win = qavgSpec shift win := by
  obtain ⟨hok, hl, hh⟩ := fits_of_nat _ sHi sLo aw as has haw h1 h2 hs1 hs2
  unfold qavgWin qavgSpec
  rw [hacc, accum_exact _ _ hok hl hh, ho]
  have hc : (0 : Int) < 2 ^ shift := by have := pow_pos2 shift; exact_mod_cast this
  have l1 := Int.mul_ediv_self_le (x := lsum win) (k := 2 ^ shift) (by omega)
  have l2 := Int.lt_mul_ediv_self_add (x := lsum win) (k := 2 ^ shift) hc
  generalize lsum win / 2 ^ shift = q at l1 l2 ⊢
  have cP : ((2 ^ (ow - os) * 2 ^ shift : Nat) : Int) = ((2 ^ (ow - os) : Nat) : Int) * (2 : Int) ^ shift := by
    push_cast; rfl
  have cN : ((os * 2 ^ (ow - 1) * 2 ^ shift : Nat) : Int) = ((os * 2 ^ (ow - 1) : Nat) : Int) * (2 : Int) ^ shift := by
    push_cast; rfl
  have h3' : (sHi : Int) < ((2 ^ (ow - os) : Nat) : Int) * (2 : Int) ^ shift := by rw [← cP]; exact_mod_cast h3
  have h4' : (sLo : Int) ≤ ((os * 2 ^ (ow - 1) : Nat) : Int) * (2 : Int) ^ shift := by rw [← cN]; exact_mod_cast h4
  apply wrap_of_fits _ _ ⟨how, hos⟩
  · simp only [Ty.lo]
    generalize ((os * 2 ^ (ow - 1) : Nat) : Int) = NN at h4' ⊢
    generalize (2 : Int) ^ shift = c at hc l1 l2 h4' ⊢
    rcases Int.lt_or_le q (-NN) with hq | hq
    · have := Int.mul_le_mul_of_nonneg_left (show q + 1 ≤ -NN by omega) (Int.le_of_lt hc)
      rw [Int.mul_add, Int.mul_one, Int.mul_neg] at this
      have := Int.mul_comm c NN
      omega
    · omega
  · simp only [Ty.hi]
    generalize ((2 ^ (ow - os) : Nat) : Int) = PP at h3' ⊢
    generalize (2 : Int) ^ shift = c at hc l1 l2 h3' ⊢
    rcases Int.lt_or_le q PP with hq | hq
    · omega
    · have := Int.mul_le_mul_of_nonneg_left hq (Int.le_of_lt hc)
      have := Int.mul_comm c PP
      omega

/-- GlobalAccPool 一个通道:和在输出类型里 ⇒ = 规格(SumPool<TO> 在 TO 里累加)。 -/
theorem gap_correct (o : Ty) (xs : List Int) (sHi sLo ow os : Nat) (ho : o = Ty.mk ow os)
    (hs1 : lsum xs ≤ sHi) (hs2 : -(sLo : Int) ≤ lsum xs)
    (hos : os ≤ 1) (how : 1 ≤ ow) (h1 : sHi < 2 ^ (ow - os)) (h2 : sLo ≤ os * 2 ^ (ow - 1)) :
    gapOne o xs = lsum xs := by
  obtain ⟨hok, hl, hh⟩ := fits_of_nat _ sHi sLo ow os hos how h1 h2 hs1 hs2
  unfold gapOne
  rw [ho]; exact accum_exact _ _ hok hl hh

end Finn
end SecondGen
end Aivado
