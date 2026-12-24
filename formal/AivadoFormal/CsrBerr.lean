/-
CsrBerr.lean —— 生成的 <op>_csr.v 里的 STATUS.berr(总线出错位,scripts/gen_csr.py),和矩阵组 / 逐元素组里
  把访存口的出错只送给「最近一次起跑的算子」的那一段(group/*/<组>_group.v 的 berr_owner)。

「硬件」:CSR 每拍输入 start(写 CTRL 的 start 位)和 berr_i(算子主口这一拍读数据的 RRESP 或写响应的 BRESP 是
  SLVERR / DECERR)。寄存器 berr 在时钟沿上:start 那拍先清 0,berr_i 为 1 就置 1(写在后面,同拍时它赢)。
  不看 busy:有的算子最后一笔写数据发出就给 done,写响应晚几拍才回来,那时已不 busy,也要记到这一次。
  组:berr_owner 是独热的「最近一次起跑的成员」,某个成员的 berr_i = 组的出错 ∧ berr_owner[这个成员]。

证明的是:
  run_exact        两次 start 之间:berr = 起点的值 ∨ 这一段里有没有哪一拍 berr_i(于是 done 之后才到的出错照样记上);
  after_start      start 之后的一段:berr = 这一段(含 start 那拍)里有没有 berr_i —— 上一次的出错不会带进这一次;
  stays_set        没有新的 start,berr 置上就一直是 1;
  owner_*          组里:出错只算到最近一次起跑的成员,别的成员的 berr 不受影响;
  old_never_reports 反向对照:没有这一位的旧 CSR 什么都报不出来。
-/
namespace CsrBerr

structure In where
  start : Bool
  berr  : Bool

/-- 一拍:和 gen_csr.py 生成的 always 块同一个次序(start 清在前,berr_i 置在后)。 -/
def step (b : Bool) (i : In) : Bool :=
  let b1 := if i.start then false else b
  if i.berr then true else b1

def run (b : Bool) : List In → Bool
  | [] => b
  | i :: is => run (step b i) is

def anyErr : List In → Bool
  | [] => false
  | i :: is => i.berr || anyErr is

def noStart : List In → Prop
  | [] => True
  | i :: is => i.start = false ∧ noStart is

theorem run_exact (b : Bool) (is : List In) (hn : noStart is) : run b is = (b || anyErr is) := by
  induction is generalizing b with
  | nil => simp [run, anyErr]
  | cons i is ih =>
    simp [noStart] at hn
    rw [run, ih (step b i) hn.2]
    cases b <;> cases he : i.berr <;> simp [step, hn.1, he, anyErr]

theorem stays_set (is : List In) (hn : noStart is) : run true is = true := by
  rw [run_exact true is hn]; simp

/-- start 那一拍(s)和之后没有 start 的一段:结束时的 berr 只看这一次 —— 和起跑之前的值无关。 -/
theorem after_start (b : Bool) (s : In) (is : List In) (hs : s.start = true) (hn : noStart is) :
    run b (s :: is) = (s.berr || anyErr is) := by
  rw [run, run_exact _ is hn]
  cases he : s.berr <;> simp [step, hs, he]

theorem noStart_append (xs ys : List In) (hx : noStart xs) (hy : noStart ys) : noStart (xs ++ ys) := by
  induction xs with
  | nil => simpa using hy
  | cons x xs ih => exact ⟨hx.1, ih hx.2⟩

theorem anyErr_append (xs ys : List In) : anyErr (xs ++ ys) = (anyErr xs || anyErr ys) := by
  induction xs with
  | nil => simp [anyErr]
  | cons x xs ih => simp [anyErr, ih, Bool.or_assoc]

/-- 写响应在 done 之后才回来:只要还没有下一次 start,照样记上。 -/
theorem late_resp_counts (b : Bool) (pre post : List In) (i : In) (hn1 : noStart pre) (hi : i.start = false)
    (he : i.berr = true) (hn2 : noStart post) : run b (pre ++ i :: post) = true := by
  rw [run_exact b _ (noStart_append pre (i :: post) hn1 ⟨hi, hn2⟩), anyErr_append]
  simp [anyErr, he]

/-! ### 组:出错只送给最近一次起跑的成员 -/

/-- 组里一拍:各成员的起跑(至多一个)和访存口的出错。owner = 最近一次起跑的成员号。 -/
structure GIn where
  startOf : Option Nat      -- 这一拍起跑的成员号(没有就是 none)
  err     : Bool

def ownerStep (o : Option Nat) (g : GIn) : Option Nat :=
  match g.startOf with
  | some k => some k
  | none => o

/-- 成员 m 这一拍看到的输入:berr_i = 组出错 ∧ (更新之前的 owner = m)(RTL 里 berr_owner 是寄存器,用的是旧值)。 -/
def memberIn (m : Nat) (o : Option Nat) (g : GIn) : In :=
  ⟨g.startOf == some m, g.err && (o == some m)⟩

def memberRun (m : Nat) (o : Option Nat) (b : Bool) : List GIn → Bool
  | [] => b
  | g :: gs => memberRun m (ownerStep o g) (step b (memberIn m o g)) gs

/-- 成员 m 不是 owner、这一段里也没人起跑:组的出错不会让 m 的 berr 变化。 -/
theorem owner_other_unaffected (m : Nat) (o : Option Nat) (b : Bool) (gs : List GIn)
    (ho : o ≠ some m) (hq : ∀ g ∈ gs, g.startOf = none) : memberRun m o b gs = b := by
  induction gs generalizing b with
  | nil => rfl
  | cons g gs ih =>
    have hg : g.startOf = none := hq g (by simp)
    have hrest : ∀ g' ∈ gs, g'.startOf = none := fun g' h => hq g' (List.mem_cons_of_mem _ h)
    simp only [memberRun, ownerStep, hg]
    have : step b (memberIn m o g) = b := by
      have hne : (o == some m) = false := by simpa using ho
      cases b <;> simp [step, memberIn, hg, hne]
    rw [this]; exact ih b hrest

/-- 成员 m 是 owner、没人再起跑:组的出错一定记到 m 上。 -/
theorem owner_gets_error (m : Nat) (b : Bool) (g : GIn) (gs : List GIn)
    (hg : g.startOf = none) (he : g.err = true) (hq : ∀ g' ∈ gs, g'.startOf = none) :
    memberRun m (some m) b (g :: gs) = true := by
  simp only [memberRun, ownerStep, hg]
  have h1 : step b (memberIn m (some m) g) = true := by simp [step, memberIn, hg, he]
  rw [h1]
  clear h1 hg he
  induction gs with
  | nil => rfl
  | cons g' gs ih =>
    have hg' : g'.startOf = none := hq g' (by simp)
    simp only [memberRun, ownerStep, hg']
    have : step true (memberIn m (some m) g') = true := by
      cases h : g'.err <;> simp [step, memberIn, hg', h]
    rw [this]; exact ih (fun g'' h => hq g'' (List.mem_cons_of_mem _ h))

/-- 反向对照:旧的 CSR 没有这一位(恒 0),同样的输入下报不出来。 -/
def stepOld (_ : Bool) (_ : In) : Bool := false

theorem old_never_reports (b : Bool) (i : In) : stepOld b i = false := rfl

end CsrBerr
