/-
Rtl/BtorSem.lean —— BTOR2 字级算子在 Lean 里的语义(信任基的一部分)。

formal/rtl/btor2lean.py 把 yosys `write_btor` 的网表逐行翻成 Lean;每一个 BTOR2 算子翻成这里的一个函数。
这里每个函数一行,直接用 Lean 核心的 `BitVec`(没有 Mathlib)。信任的是:这一行 = BTOR2 标准里那个算子的意思。
  · 1 位的量(比较的结果、ite 的条件)也是 `BitVec 1`,和 BTOR2 一样不区分 Bool;
  · ite 的条件「非 0 即真」;
  · slice / concat / uext 的结果位宽由翻译器按 BTOR2 的 sort 显式给出(`setWidth w`),翻译器另查 w 和操作数位宽对得上;
  · 移位量是同位宽的位向量,按无符号数取值,移出全部位得 0(Lean 的 `<<<` / `>>>` 对 ≥ 位宽的移位量也给 0)。
这一份只有定义,没有定理;关于它们的引理(toNat 怎么算)在 Rtl/BtorLemmas.lean,那些是证出来的,不在信任基里。
-/
import Lean.Meta.Tactic.Simp.RegisterCommand

-- 生成的网表定义都带这个属性,证明里 `simp only [rtl_simp]` 一次展开(只是展开定义,不改变意思)。
register_simp_attr rtl_simp

namespace Aivado.Btor

/-- 常量:位宽 w、按二进制串解析后的数值 v(翻译器把 BTOR2 的 const / constd / consth / zero / one / ones 都换成十进制数)。 -/
def const (w v : Nat) : BitVec w := BitVec.ofNat w v

def bnot {w} (a : BitVec w) : BitVec w := ~~~a
def band {w} (a b : BitVec w) : BitVec w := a &&& b
def bor {w} (a b : BitVec w) : BitVec w := a ||| b
def bxor {w} (a b : BitVec w) : BitVec w := a ^^^ b
def bnand {w} (a b : BitVec w) : BitVec w := ~~~(a &&& b)
def bnor {w} (a b : BitVec w) : BitVec w := ~~~(a ||| b)
def bxnor {w} (a b : BitVec w) : BitVec w := ~~~(a ^^^ b)
def implies (a b : BitVec 1) : BitVec 1 := ~~~a ||| b
def iff (a b : BitVec 1) : BitVec 1 := BitVec.ofBool (a == b)

def add {w} (a b : BitVec w) : BitVec w := a + b
def sub {w} (a b : BitVec w) : BitVec w := a - b
def mul {w} (a b : BitVec w) : BitVec w := a * b
def neg {w} (a : BitVec w) : BitVec w := -a
def inc {w} (a : BitVec w) : BitVec w := a + 1
def dec {w} (a : BitVec w) : BitVec w := a - 1

def eq {w} (a b : BitVec w) : BitVec 1 := BitVec.ofBool (a == b)
def neq {w} (a b : BitVec w) : BitVec 1 := BitVec.ofBool (a != b)
def ult {w} (a b : BitVec w) : BitVec 1 := BitVec.ofBool (a.toNat < b.toNat)
def ulte {w} (a b : BitVec w) : BitVec 1 := BitVec.ofBool (a.toNat ≤ b.toNat)
def ugt {w} (a b : BitVec w) : BitVec 1 := BitVec.ofBool (b.toNat < a.toNat)
def ugte {w} (a b : BitVec w) : BitVec 1 := BitVec.ofBool (b.toNat ≤ a.toNat)

def redor {w} (a : BitVec w) : BitVec 1 := BitVec.ofBool (a != 0)
def redand {w} (a : BitVec w) : BitVec 1 := BitVec.ofBool (a == BitVec.allOnes w)
def redxor {w} (a : BitVec w) : BitVec 1 := BitVec.ofBool ((List.range w).foldl (fun p k => p ^^ a.getLsbD k) false)

/-- ite c a b:c 非 0 取 a。 -/
def ite {w} (c : BitVec 1) (a b : BitVec w) : BitVec w := if c = 1#1 then a else b

/-- slice:取 x 的第 lo..hi 位(含两端),结果 w = hi − lo + 1 位。 -/
def slice {n} (w _hi lo : Nat) (x : BitVec n) : BitVec w := (x >>> lo).setWidth w
/-- concat:a 在高位、b 在低位,结果 w = |a| + |b| 位。 -/
def concat {n m} (w : Nat) (a : BitVec n) (b : BitVec m) : BitVec w := (a ++ b).setWidth w
/-- uext:高位补 0 到 w 位。 -/
def uext {n} (w : Nat) (x : BitVec n) : BitVec w := x.setWidth w
/-- sext:符号扩展到 w 位。 -/
def sext {n} (w : Nat) (x : BitVec n) : BitVec w := x.signExtend w

def sll {w} (a b : BitVec w) : BitVec w := a <<< b.toNat
def srl {w} (a b : BitVec w) : BitVec w := a >>> b.toNat

end Aivado.Btor
