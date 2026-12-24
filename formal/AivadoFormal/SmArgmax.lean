/-
SmArgmax.lean —— Softmax 引擎上的 argmax 旁路(src/operator/ops/softmax:softmax_s0_top 里 common_fp_fp16_argmax_tree(B3 前叫 softmax_argmax)的索引那一半、
  softmax_s0_cal.v 的 tp_argidx / argmax_out、softmax_s0_top.v 的 argmax_pack;软件从矩阵窗口的读槽 22 读 {行最大值 FP16, 通道号 16 位})。
  谁在用:acc_qwen.c 的 hw_argmax_logits(-DHW_ARGMAX,build_qwen.sh 默认带):lm_head 的 logits 分三段各跑一次 1 行的 softmax,读槽 22,
  CPU 再在三段之间取最大 —— 生成的 token 就是它。第九轮只做了 softmax 的数值,这条旁路没有模型。

硬件的做法:一拍 16 路先过比较树(每个比较器同时带着索引),得到(拍内最大值, 拍内第几路);再和这一行运行中的最大值比 ——
数值那一路用同一个比较器(旧值是 A、新值是 B),索引那一路用「键」比:键 = 把 FP16 位型变成可以按无符号数比的 16 位数
(非负数异或 0x8000,负数按位取反),新的键**严格大于**旧的键才换索引;一行的第一个通道组无条件收下。

这里证的:① 旁路不改数值那一路(argTree16_fst / smRowArg_fst);② 比较树给出的索引指着的正是它给出的那个数(argTree16_ok);
③ 键的次序就是比较器的次序(fpKey_cmpOut:较大者的键 = 两个键里大的那个);④ 整行:读出来的通道号落在**最早**取到最大键的那个通道组里
(sm_arg_first_group)—— 通道组之间「先到先得」,与固件 CPU 版 argmax_logits 的次序一致。
⑤ 通道组里面:改之前(formal 第三十一轮查出)16 路里有并列的最大值时,比较树按「先分奇偶路、再一级一级往上」的次序定胜负,
和位置无关(arg_tie_examples_old:第 1、2 路并列最大时硬件给第 2 路,CPU 版给第 1 路)。2026-12-01 起比较器在两个数逐位相同时
选索引小的那个(cmpIdx),并列时给出最小的那一路(arg_tie_examples)—— 和 CPU 版一样。
-/
import AivadoFormal.Softmax
import AivadoFormal.HeadLoop

namespace Aivado

/-! ## 比较树的索引那一半 -/

/-- 带着索引的比较器:选 A 时连 A 的索引一起选。两个数逐位相同(并列)时选索引小的那个
    (2026-12-01 起的 RTL;原来是 `if cmpSel a.1 b.1 then a else b`,并列时和位置无关 —— 见 cmpIdxOld、arg_tie_examples_old)。 -/
def cmpIdx (a b : Nat × Nat) : Nat × Nat :=
  if a.1 = b.1 then (if a.2 < b.2 then a else b) else if cmpSel a.1 b.1 then a else b

/-- 改之前的比较器(只留着给反例用)。 -/
def cmpIdxOld (a b : Nat × Nat) : Nat × Nat := if cmpSel a.1 b.1 then a else b

/-- common_fp_fp16_argmax_tree(16 路)连同索引:(最大值, 第几路)。 -/
def argTree16 (xs : Nat → Nat) : Nat × Nat :=
  let l0 : Nat → Nat × Nat := fun j => cmpIdx (xs (8 + j), 8 + j) (xs j, j)
  let l1 : Nat → Nat × Nat := fun j => cmpIdx (l0 (4 + j)) (l0 j)
  let l2 : Nat → Nat × Nat := fun j => cmpIdx (l1 (2 + j)) (l1 j)
  cmpIdx (l2 1) (l2 0)

theorem cmpIdx_fst (a b : Nat × Nat) : (cmpIdx a b).1 = cmpOut a.1 b.1 := by
  unfold cmpIdx cmpOut
  by_cases h : a.1 = b.1
  · simp only [h, ↓reduceIte]; split <;> split <;> simp_all
  · simp only [h, ↓reduceIte]; split <;> rfl

/-- ★带索引的比较树,数值那一半就是第九轮的 cmpTree16:旁路不改数值。 -/
theorem argTree16_fst (xs : Nat → Nat) : (argTree16 xs).1 = cmpTree16 xs := by
  simp [argTree16, cmpTree16, cmpIdx_fst]

theorem cmpIdx_ok {xs : Nat → Nat} {a b : Nat × Nat}
    (ha : a.1 = xs a.2 ∧ a.2 < 16) (hb : b.1 = xs b.2 ∧ b.2 < 16) :
    (cmpIdx a b).1 = xs (cmpIdx a b).2 ∧ (cmpIdx a b).2 < 16 := by
  unfold cmpIdx; split <;> (try split) <;> assumption

/-- ★比较树给出的索引在 16 以内,并且指着的正是它给出的那个数。 -/
theorem argTree16_ok (xs : Nat → Nat) :
    (argTree16 xs).1 = xs (argTree16 xs).2 ∧ (argTree16 xs).2 < 16 := by
  have leaf : ∀ j, j < 16 → ((xs j, j) : Nat × Nat).1 = xs ((xs j, j) : Nat × Nat).2 ∧ ((xs j, j) : Nat × Nat).2 < 16 :=
    fun j hj => ⟨rfl, hj⟩
  have l0 : ∀ j, j < 8 → (cmpIdx (xs (8 + j), 8 + j) (xs j, j)).1 = xs (cmpIdx (xs (8 + j), 8 + j) (xs j, j)).2 ∧
      (cmpIdx (xs (8 + j), 8 + j) (xs j, j)).2 < 16 :=
    fun j hj => cmpIdx_ok (leaf (8 + j) (by omega)) (leaf j (by omega))
  simp only [argTree16]
  exact cmpIdx_ok
    (cmpIdx_ok (cmpIdx_ok (l0 (4 + (2 + 1)) (by omega)) (l0 (2 + 1) (by omega)))
               (cmpIdx_ok (l0 (4 + 1) (by omega)) (l0 1 (by omega))))
    (cmpIdx_ok (cmpIdx_ok (l0 (4 + (2 + 0)) (by omega)) (l0 (2 + 0) (by omega)))
               (cmpIdx_ok (l0 (4 + 0) (by omega)) (l0 0 (by omega))))

/-! ## 键 -/

/-- 固件和 softmax_s0_cal 用的键:非负数异或 0x8000,负数按位取反(16 位)。数值越大键越大;+0 的键比 −0 大 1。 -/
def fpKey (x : Nat) : Nat := if x / 32768 % 2 = 1 then 65535 - x % 65536 else x % 65536 + 32768

/-- 比较器什么时候选 A:A 非负而 B 为负;或者都为负而 |A| ≤ |B|;或者都非负而 |A| > |B|(绝对值 = 低 15 位)。 -/
theorem cmpSel_iff (a b : Nat) :
    cmpSel a b = true ↔
      ((a / 32768 % 2 ≠ 1 ∧ b / 32768 % 2 = 1) ∨
       (a / 32768 % 2 = 1 ∧ b / 32768 % 2 = 1 ∧ a % 32768 ≤ b % 32768) ∨
       (a / 32768 % 2 ≠ 1 ∧ b / 32768 % 2 ≠ 1 ∧ b % 32768 < a % 32768)) := by
  have ea : a % 32768 = a / 1024 % 32 * 1024 + a % 1024 := by omega
  have eb : b % 32768 = b / 1024 % 32 * 1024 + b % 1024 := by omega
  have ra : a % 1024 < 1024 := by omega
  have rb : b % 1024 < 1024 := by omega
  unfold cmpSel
  by_cases sa : a / 32768 % 2 = 1 <;> by_cases sb : b / 32768 % 2 = 1 <;>
    by_cases h1 : a / 1024 % 32 < b / 1024 % 32 <;>
    by_cases h2 : b / 1024 % 32 < a / 1024 % 32 <;>
    by_cases h3 : b % 1024 < a % 1024 <;>
    simp [sa, sb, h1, h2, h3] <;> omega

/-- ★键的次序就是比较器的次序:较大者的键 = 两个键里大的那个(16 位的位型)。 -/
theorem fpKey_cmpOut (a b : Nat) (ha : a < 65536) (hb : b < 65536) :
    fpKey (cmpOut a b) = max (fpKey a) (fpKey b) := by
  have hs := cmpSel_iff a b
  unfold cmpOut
  rw [Nat.max_def]
  rcases Bool.eq_false_or_eq_true (cmpSel a b) with hc | hc
  · have h := hs.mp hc
    simp only [hc, ↓reduceIte]
    unfold fpKey
    by_cases sa : a / 32768 % 2 = 1 <;> by_cases sb : b / 32768 % 2 = 1 <;>
      simp only [sa, sb, ↓reduceIte] <;> split <;> omega
  · have h : ¬((a / 32768 % 2 ≠ 1 ∧ b / 32768 % 2 = 1) ∨
       (a / 32768 % 2 = 1 ∧ b / 32768 % 2 = 1 ∧ a % 32768 ≤ b % 32768) ∨
       (a / 32768 % 2 ≠ 1 ∧ b / 32768 % 2 ≠ 1 ∧ b % 32768 < a % 32768)) := by
      intro hh; have := hs.mpr hh; rw [hc] at this; exact Bool.false_ne_true this
    simp only [hc, Bool.false_eq_true, ↓reduceIte]
    unfold fpKey
    by_cases sa : a / 32768 % 2 = 1 <;> by_cases sb : b / 32768 % 2 = 1 <;>
      simp only [sa, sb, ↓reduceIte] <;> split <;> omega

/-! ## 一整行 -/

/-- softmax_s0_cal 的行状态:(运行中的最大值, 它的通道号)。跑完前 G 个通道组之后的值。
    第一个通道组无条件收下索引(旧值按 0xFBFF 算);之后新的键严格大于旧的键才换。 -/
def smRowArg (xm : Nat → Nat → Nat) : Nat → Nat × Nat
  | 0 => (64511, 0)
  | g + 1 =>
    ((cmpOut (smRowArg xm g).1 (argTree16 (xm g)).1),
     if g = 0 ∨ fpKey (smRowArg xm g).1 < fpKey (argTree16 (xm g)).1 then g * 16 + (argTree16 (xm g)).2
     else (smRowArg xm g).2)

/-- 读槽 22 的那个字:高 16 位是行最大值,低 16 位是通道号。 -/
def smAmxPack (G : Nat) (xm : Nat → Nat → Nat) : Nat := (smRowArg xm G).1 * 65536 + (smRowArg xm G).2 % 65536

/-! ### 任意 Tout(一拍 T = 2^k 路)

2026-12-02。全局通道号:softmax_s0_cal 里是 {ch_grp, 拍内路号},ch_grp 是 16 − log2 T 位,所以就是 (g × T + 路号) mod 2^16。
  (同一天改的 RTL:原来 ch_grp 固定 12 位,Tout 8 时通道组号过了 4096 会绕回、通道号到 32768 为止 ——
  这一版模型先按旧 RTL 写成 g % 4096,对拍集合 4 在 Tout 8 上逐位对上,证实了绕回;改 RTL 之后模型跟着改成下面这样。) -/

def argTreeAux : Nat → (Nat → Nat × Nat) → Nat × Nat
  | 0, ys => ys 0
  | k + 1, ys => argTreeAux k (fun j => cmpIdx (ys (2 ^ k + j)) (ys j))

/-- 2^k 路的比较树连同索引。 -/
def argTreeN (k : Nat) (xs : Nat → Nat) : Nat × Nat := argTreeAux k (fun j => (xs j, j))

theorem argTreeN_4 (xs : Nat → Nat) : argTreeN 4 xs = argTree16 xs := rfl

def smRowArgT (T : Nat) (xm : Nat → Nat → Nat) : Nat → Nat × Nat
  | 0 => (64511, 0)
  | g + 1 =>
    ((cmpOut (smRowArgT T xm g).1 (argTreeN (Nat.log2 T) (xm g)).1),
     if g = 0 ∨ fpKey (smRowArgT T xm g).1 < fpKey (argTreeN (Nat.log2 T) (xm g)).1
     then (g * T + (argTreeN (Nat.log2 T) (xm g)).2) % 65536
     else (smRowArgT T xm g).2)

def smAmxPackT (T G : Nat) (xm : Nat → Nat → Nat) : Nat := (smRowArgT T xm G).1 * 65536 + (smRowArgT T xm G).2 % 65536

theorem smRowArgT_16 (xm : Nat → Nat → Nat) (g : Nat) :
    (smRowArgT 16 xm g).1 = (smRowArg xm g).1 ∧ (smRowArgT 16 xm g).2 % 65536 = (smRowArg xm g).2 % 65536 := by
  have h : Nat.log2 16 = 4 := by decide
  induction g with
  | zero => exact ⟨rfl, rfl⟩
  | succ g ih =>
    obtain ⟨h1, h2⟩ := ih
    simp only [smRowArgT, smRowArg, h, argTreeN_4, h1, true_and]
    split
    · omega
    · exact h2

theorem smAmxPackT_16 (G : Nat) (xm : Nat → Nat → Nat) : smAmxPackT 16 G xm = smAmxPack G xm := by
  obtain ⟨h1, h2⟩ := smRowArgT_16 xm G
  simp only [smAmxPackT, smAmxPack, h1, h2]

/-- ★旁路带出来的行最大值就是第九轮的 smRowMax。 -/
theorem smRowArg_fst (xm : Nat → Nat → Nat) (G : Nat) : (smRowArg xm G).1 = smRowMax G xm := by
  unfold smRowMax
  induction G with
  | zero => rfl
  | succ G ih => simp only [smRowArg, accum, ih, argTree16_fst]

/-- 每个通道组的拍内最大值的键。 -/
def smGrpKey (xm : Nat → Nat → Nat) (g : Nat) : Nat := fpKey (cmpTree16 (xm g))

theorem cmpTree16_lt (xs : Nat → Nat) (h : ∀ i, i < 16 → xs i < 65536) : cmpTree16 xs < 65536 := by
  have ok := argTree16_ok xs
  rw [← argTree16_fst, ok.1]
  exact h _ ok.2

theorem smRowArg_lt (xm : Nat → Nat → Nat) (h : ∀ g i, i < 16 → xm g i < 65536) (G : Nat) :
    (smRowArg xm G).1 < 65536 := by
  induction G with
  | zero => simp [smRowArg]
  | succ G ih =>
    simp only [smRowArg]
    have h2 : (argTree16 (xm G)).1 < 65536 := by rw [argTree16_fst]; exact cmpTree16_lt _ (h G)
    rcases cmpOut_mem (smRowArg xm G).1 (argTree16 (xm G)).1 with e | e <;> rw [e] <;> assumption

/-- ★整行:只要第一个通道组的拍内最大值不比 0xFBFF 小(没有「负的、指数域全 1」那种位型当最大值),读出来的通道号
    = 某个通道组 g0 的「16 × g0 + 拍内第几路」,这个通道组的键是全行最大的,而且它前面的通道组的键都严格小 —— 最早的那个赢。 -/
theorem sm_arg_first_group (xm : Nat → Nat → Nat) (h : ∀ g i, i < 16 → xm g i < 65536)
    (h0 : fpKey 64511 ≤ smGrpKey xm 0) (G : Nat) (hG : 1 ≤ G) :
    ∃ g0, g0 < G ∧ (smRowArg xm G).2 = g0 * 16 + (argTree16 (xm g0)).2 ∧
      smGrpKey xm g0 = fpKey (smRowArg xm G).1 ∧
      (∀ g, g < G → smGrpKey xm g ≤ smGrpKey xm g0) ∧ (∀ g, g < g0 → smGrpKey xm g < smGrpKey xm g0) := by
  induction G with
  | zero => omega
  | succ G ih =>
    have hv := smRowArg_lt xm h G
    have ht : (argTree16 (xm G)).1 < 65536 := by rw [argTree16_fst]; exact cmpTree16_lt _ (h G)
    have hk := fpKey_cmpOut (smRowArg xm G).1 (argTree16 (xm G)).1 hv ht
    have ek : fpKey (argTree16 (xm G)).1 = smGrpKey xm G := by rw [argTree16_fst]; rfl
    by_cases hz : G = 0
    · subst hz
      refine ⟨0, by omega, ?_, ?_, ?_, ?_⟩
      · simp [smRowArg]
      · simp only [smRowArg] at hk ⊢
        rw [hk, ek]
        have : fpKey 64511 ≤ smGrpKey xm 0 := h0
        omega
      · intro g hg; have : g = 0 := by omega
        subst this; exact Nat.le_refl _
      · intro g hg; omega
    · obtain ⟨g0, hg0, e1, e2, e3, e4⟩ := ih (by omega)
      by_cases hw : fpKey (smRowArg xm G).1 < fpKey (argTree16 (xm G)).1
      · refine ⟨G, by omega, ?_, ?_, ?_, ?_⟩
        · simp [smRowArg, hz, hw]
        · simp only [smRowArg]; rw [hk, ek]; rw [ek] at hw; omega
        · intro g hg
          by_cases hgG : g = G
          · subst hgG; exact Nat.le_refl _
          · have := e3 g (by omega); rw [ek] at hw; omega
        · intro g hg
          have := e3 g hg; rw [ek] at hw; omega
      · refine ⟨g0, by omega, ?_, ?_, ?_, e4⟩
        · simp [smRowArg, hz, hw, e1]
        · simp only [smRowArg]; rw [hk, e2]; rw [ek] at hw ⊢; omega
        · intro g hg
          by_cases hgG : g = G
          · subst hgG; rw [ek] at hw; omega
          · exact e3 g (by omega)

/-! ## 通道组里面的并列 -/

/-- 改之前的比较树(只用改之前的比较器,别的都一样),留着给反例用。 -/
def argTree16Old (xs : Nat → Nat) : Nat × Nat :=
  let l0 : Nat → Nat × Nat := fun j => cmpIdxOld (xs (8 + j), 8 + j) (xs j, j)
  let l1 : Nat → Nat × Nat := fun j => cmpIdxOld (l0 (4 + j)) (l0 j)
  let l2 : Nat → Nat × Nat := fun j => cmpIdxOld (l1 (2 + j)) (l1 j)
  cmpIdxOld (l2 1) (l2 0)

/-- 改之前(formal 第三十一轮查出):并列时比较树按「先分奇偶路、再一级一级往上」的次序定胜负,和位置无关 ——
    ① 16 路全是 2.0 → 第 0 路;② 全是 −2.0 → 第 15 路;③ 只有第 1、2 路是 2.0、其余是 0 → **第 2 路**(CPU 版给第 1 路);
    ④ 只有第 1、2 路是 −1.0、其余是 −2.0 → 第 1 路。 -/
theorem arg_tie_examples_old :
    (argTree16Old (fun _ => 0x4000)).2 = 0 ∧ (argTree16Old (fun _ => 0xC000)).2 = 15 ∧
    (argTree16Old (fun i => if i = 1 ∨ i = 2 then 0x4000 else 0)).2 = 2 ∧
    (argTree16Old (fun i => if i = 1 ∨ i = 2 then 0xBC00 else 0xC000)).2 = 1 := by decide

/-- ★改之后(2026-12-01):同样四种并列,都给出最小的那一路 —— 和 CPU 从头扫、严格大于才换的结果一样。
    另加两种:第 5、9、14 路并列最大(非负)→ 第 5 路;第 3、12 路并列最大(负数)→ 第 3 路。 -/
theorem arg_tie_examples :
    (argTree16 (fun _ => 0x4000)).2 = 0 ∧ (argTree16 (fun _ => 0xC000)).2 = 0 ∧
    (argTree16 (fun i => if i = 1 ∨ i = 2 then 0x4000 else 0)).2 = 1 ∧
    (argTree16 (fun i => if i = 1 ∨ i = 2 then 0xBC00 else 0xC000)).2 = 1 ∧
    (argTree16 (fun i => if i = 5 ∨ i = 9 ∨ i = 14 then 0x3C00 else 0x3800)).2 = 5 ∧
    (argTree16 (fun i => if i = 3 ∨ i = 12 then 0xB800 else 0xBC00)).2 = 3 := by decide

end Aivado
