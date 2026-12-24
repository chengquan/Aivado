/-
Elementwise.lean —— 逐元素运算(src/operator/ops/elem):out = A op B,一拍 16 路,每路一个 FP16。

硬件的做法:读命令 A、B 交替发,同一个突发先收完 A 的 L 拍(整段压进一个深 128 的 FIFO),再收 B 的 L 拍;
B 的每一拍握手时弹出 FIFO 的队头和它配对,送进每路各一个的加法器和乘法器(都是 1 拍),结果进一个深 3 的 FIFO 等写回。
B 一侧有信用(3 个 = 结果 FIFO 的深度),A 一侧不反压。

这一轮几乎没有新的证明要写:
  · 每路的运算就是第六轮的 add16 / mul16(ewLane);减法 = 把 B 的符号位取反再加(ew_sub);
    不开 ELEM_VLA 时 mode 只看两位:第 1 位选乘还是加,只有 mode 恰好等于 1 才取反(ew_mode_table);
  · 配对:FIFO 在突发开头是空的、A 和 B 的拍数相等时,B 的第 k 拍配的是 A 的第 k 拍,突发结束时 FIFO 又是空的(ew_burst / ew_bursts);
    FIFO 里要是留着上一次没取走的拍,后面的配对全部错开(ew_leftover_example)—— start 不清这个 FIFO,所以上一次中途卡住过就会这样;
  · 信用是标准写法(信用数 = FIFO 深度 = 3,从不重装),直接是第二轮 Credit.lean 的定理,没有新写。

没有证的:五层计数器(突发内拍 → A/B 相位 → 行内突发 → 行 → 通道片)和读写地址;mode 3 的查表垫片(elem_silu_shim)没有模型也没有对拍;
ELEM_VLA 的 mode 4 / 5 / 7 没有碰。与 RTL 的对拍见 formal/cosim/run_elem.sh。
-/
import AivadoFormal.Filter

namespace Aivado

/-- 把 FP16 位型的符号位取反。 -/
def neg16 (b : Nat) : Nat := if b / 32768 % 2 = 1 then b % 32768 else 32768 + b % 32768

/-- 一路的输出(不开 ELEM_GELU / ELEM_VLA 的电路):mode 的第 1 位为 1 取乘法器,否则取加法器;
    mode 恰好等于 1 时加法器的 B 先把符号位取反。 -/
def ewLane (mode a b : Nat) : Nat :=
  if mode / 2 % 2 = 1 then (mul16 a b).out else (add16 a (if mode = 1 then neg16 b else b)).out

theorem ew_add (a b : Nat) : ewLane 0 a b = (add16 a b).out := rfl
theorem ew_sub (a b : Nat) : ewLane 1 a b = (add16 a (neg16 b)).out := rfl
theorem ew_mul (a b : Nat) : ewLane 2 a b = (mul16 a b).out := rfl

/-- 3 位 mode 的 8 个取值各算什么(不开 ELEM_VLA):0 加、1 减、2 和 3 乘、4 和 5 加(不是减)、6 和 7 乘。 -/
theorem ew_mode_table (a b : Nat) :
    ewLane 3 a b = (mul16 a b).out ∧ ewLane 4 a b = (add16 a b).out ∧ ewLane 5 a b = (add16 a b).out ∧
    ewLane 6 a b = (mul16 a b).out ∧ ewLane 7 a b = (mul16 a b).out :=
  ⟨rfl, rfl, rfl, rfl, rfl⟩

/-! ## A 突发 FIFO 的配对 -/

/-- 一个突发:q = 开始时 FIFO 里已有的拍;先压进 A 的各拍 as,然后 B 的每一拍 bs 弹出队头配对。
    返回(配出来的对,结束时 FIFO 里剩下的)。 -/
def ewBurst (q as bs : List Nat) : List (Nat × Nat) × List Nat :=
  ((q ++ as).zip bs, (q ++ as).drop bs.length)

/-- FIFO 开头是空的、A 和 B 拍数相等:第 k 拍 B 配第 k 拍 A,结束时 FIFO 又是空的。 -/
theorem ew_burst (as bs : List Nat) (h : as.length = bs.length) :
    ewBurst [] as bs = (as.zip bs, []) := by
  simp only [ewBurst, List.nil_append]
  rw [← h, List.drop_length]

/-- 一次运算 = 若干个突发连着跑。 -/
def ewBursts : List Nat → List (List Nat × List Nat) → List (Nat × Nat) × List Nat
  | q, [] => ([], q)
  | q, (as, bs) :: rest =>
    ((ewBurst q as bs).1 ++ (ewBursts (ewBurst q as bs).2 rest).1, (ewBursts (ewBurst q as bs).2 rest).2)

/-- 每个突发 A、B 拍数相等时,整次运算每个突发都各配各的,结束时 FIFO 是空的。 -/
theorem ew_bursts (l : List (List Nat × List Nat)) (h : ∀ p ∈ l, p.1.length = p.2.length) :
    ewBursts [] l = (l.flatMap (fun p => p.1.zip p.2), []) := by
  induction l with
  | nil => rfl
  | cons p l ih =>
    obtain ⟨as, bs⟩ := p
    have h1 : as.length = bs.length := h (as, bs) (by simp)
    have h2 : ∀ p ∈ l, p.1.length = p.2.length := fun p hp => h p (by simp [hp])
    simp only [ewBursts, ew_burst as bs h1, ih h2, List.flatMap_cons]

/-- 反例:FIFO 里留着一拍旧的(99),这个突发的 B 就全部和「前一拍」配上了,最后一拍 A 又留给下一个突发。 -/
theorem ew_leftover_example :
    ewBurst [99] [10, 11, 12] [20, 21, 22] = ([(99, 20), (10, 21), (11, 22)], [12]) := by
  decide

/-! ## mode 3:A 路先过查表垫片;通道片数字段的位宽(第三十二轮) -/

/-- 整条路的输出:mode = 3 时 A 的每一路先以自己的 16 位为地址查一张 64K × 16 的表(elem_silu_shim;交付的 LLM bit 里烤的是
    fpga/zcu102_psddr/silu_lut.hex,即 SiLU),再和 B 相乘。表的内容是数据,这里当参数;别的 mode 不经过表。
    固件:acc_qwen.c 的 hw_elem_silu_mul(-DHW_SILU,build_qwen.sh 默认带)—— SwiGLU 里的 silu(gate) × up 一次 op。 -/
def ewOut (lut : Nat → Nat) (mode a b : Nat) : Nat := ewLane mode (if mode = 3 then lut (a % 65536) else a) b

theorem ew_silu_mul (lut : Nat → Nat) (a b : Nat) : ewOut lut 3 a b = (mul16 (lut (a % 65536)) b).out := rfl

theorem ew_out_other (lut : Nat → Nat) (mode a b : Nat) (h : mode ≠ 3) : ewOut lut mode a b = ewLane mode a b := by
  simp [ewOut, h]

/-- 硬件实际用的通道片数:CHin_div_Tout 这根线只有 log2_Matrix_ch − LOG2_TOUT = 12 位(Tout = 16),CSR 的 ch_div_tout(B4 之前的 reg9)的高位被丢掉。
    读地址发生器数到「通道片号 = 这个数 − 1」为止;这个数是 0 时那个等号永远不成立。 -/
def ewSlices (chDivTout : Nat) : Nat := chDivTout % 4096

/-- ★固件注释里记的那个「大通道数的硬件问题」(acc_qwen.c 的 hw_elem_add_big:151936 个通道、「从第 1304 组起错」)就是这个截断:
    9496 个通道片被当成 1304 个,算完前 1304 片就报完成;正好 4096 片被当成 0 片(op 不结束);上限是 4095 片 = 65520 个通道。 -/
theorem ew_slices_examples :
    ewSlices 9496 = 1304 ∧ ewSlices 4096 = 0 ∧ ewSlices 4095 = 4095 ∧ ewSlices 4097 = 1 ∧ ewSlices 1024 = 1024 := by decide

theorem ew_slices_ok (chDivTout : Nat) (h : chDivTout < 4096) : ewSlices chDivTout = chDivTout := Nat.mod_eq_of_lt h

/-! ## 开 ELEM_VLA / ELEM_GELU 的电路(第三十八轮)

两个编译宏,交付的 bit 和固件都不带。ELEM_VLA 给 mode 4 … 7 各一个新的含义(s、t 是 mode 组里的两个 FP16 标量(B4 之前的 reg15),广播到所有通道):
  4  a × (1 + s) + t      5  a + b × s      6  ReLU(a)      7  a × (1 + b)
mode 0 … 3 不变。ELEM_GELU 把 mode 3 的表换成 GELU,而且输出就是查表的结果,不再乘 b。
RTL 里 4 / 5 / 7 是「一个寄存的运算接另一个寄存的运算」,握手后 2 拍出结果;这里的模型只说数值。 -/

/-- ReLU:符号位是 1 就出 +0(−0 也变成 +0)。 -/
def relu16 (a : Nat) : Nat := if a / 32768 % 2 = 1 then 0 else a

/-- 开 ELEM_VLA 时一路的输出。加法器 / 乘法器两个输入口的次序照 RTL(u_1ps、u_cmul、u_cadd、u_1psv、u_m7 的 .A / .B)。 -/
def ewLaneVla (mode a b s t : Nat) : Nat :=
  if mode = 4 then (add16 (mul16 a (add16 0x3C00 s).out).out t).out
  else if mode = 5 then (add16 (mul16 b s).out a).out
  else if mode = 6 then relu16 a
  else if mode = 7 then (mul16 a (add16 0x3C00 b).out).out
  else ewLane mode a b

/-- 整条路(带 mode 3 的查表)。vla / gelu = 两个编译宏开没开。 -/
def ewOutX (lut : Nat → Nat) (vla gelu : Bool) (mode a b s t : Nat) : Nat :=
  if mode = 3 then (if gelu then lut (a % 65536) else ewLane 3 (lut (a % 65536)) b)
  else if vla then ewLaneVla mode a b s t
  else ewLane mode a b

/-- 两个宏都不开时就是原来的 ewOut。 -/
theorem ewOutX_plain (lut : Nat → Nat) (mode a b s t : Nat) : ewOutX lut false false mode a b s t = ewOut lut mode a b := by
  unfold ewOutX ewOut
  by_cases h : mode = 3 <;> simp [h]

/-- 开 ELEM_VLA 不改变 mode 0 … 2(mode 3 也不变,见 ewOutX 的定义)。 -/
theorem ewLaneVla_low (mode a b s t : Nat) (h : mode < 4) : ewLaneVla mode a b s t = ewLane mode a b := by
  unfold ewLaneVla
  have h4 : mode ≠ 4 := by omega
  have h5 : mode ≠ 5 := by omega
  have h6 : mode ≠ 6 := by omega
  have h7 : mode ≠ 7 := by omega
  simp [h4, h5, h6, h7]

theorem ew_vla_table (a b s t : Nat) :
    ewLaneVla 4 a b s t = (add16 (mul16 a (add16 0x3C00 s).out).out t).out ∧
    ewLaneVla 5 a b s t = (add16 (mul16 b s).out a).out ∧
    ewLaneVla 6 a b s t = relu16 a ∧
    ewLaneVla 7 a b s t = (mul16 a (add16 0x3C00 b).out).out :=
  ⟨rfl, rfl, rfl, rfl⟩

/-- ReLU 的输出符号位是 0;已经不是负数的不变;做两次和做一次一样。 -/
theorem relu16_nonneg (a : Nat) : relu16 a / 32768 % 2 = 0 := by
  unfold relu16
  split <;> omega

theorem relu16_idem (a : Nat) : relu16 (relu16 a) = relu16 a := by
  unfold relu16
  by_cases h : a / 32768 % 2 = 1 <;> simp [h]

end Aivado
