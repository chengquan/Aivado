#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""csr_legacy.py —— 把 Lean 向量文件里「B4 之前的寄存器号」翻成 B4 的「窗口 + 字节偏移 + CTRL 起跑字」。

    python3 formal/cosim/csr_legacy.py <族> <输入> <输出>

为什么要它:formal/Main.lean 的向量生成器按 B4 之前的寄存器号写每个 op 的配置(矩阵部件 reg2 … reg17、
浮点卷积 reg2 … reg33、池化 / 深度可分卷积是「寄存器号 值」对)。B4 的布局是每个算子一个窗口、一份生成的
寄存器文件(scripts/csr/specs/<名>.json → <名>_csr.v),旧编号在 RTL 里已经不存在。这里按规格里每个字段的
`legacy`(旧寄存器号 + 旧起始位)把旧值拆成新字段、再拼成新寄存器 —— 和固件迁移用的是同一份对照表,
旧位置在 docs/csr/<名>_csr.md 末尾的「B4 之前的位置」里。窗口号取 models/gen_addr_map.py 的交付默认值
(= aivado_acc_flat.v 里写死的那一份)。

族(决定旧文件格式和「是哪个算子」):
  matrix  每个 op:<模式> <reg2 … reg17>;算子看 reg17 的旧启动值:0x01 gemm F2W / 0x02 gemm TRP /
          0x08 softmax / 0x20 ln / 0x40 chpool
  elem    同上;reg17:0x01 elem(子功能 = reg2)/ 0x02 / 0x04 / 0x08 filter S0 / S1 / S2
  conv    每个 op:<模式> <reg2 … reg33>;浮点卷积,reg33(旧启动掩码)= mode.launch,另起 CTRL
  pool    每个 op:<个数> 然后 <寄存器号 值> 对;子功能 = reg2(method)
  dw      同 pool 的格式;深度可分卷积

输出格式(tb_mvm_lean.v / tb_pool_lean.v 读):
  matrix / elem / conv: <op 个数>,每个 op:<模式> <窗口> <诊断值> <写的个数> (<偏移> <值>)… <CTRL 字>,
                        后面「写 DRAM」「期望输出」两段原样照抄。诊断值 = 旧 reg13(矩阵乘的 Feature_Win,
                        只用在不一致的打印里),没有就是 0。
  pool / dw:            <op 个数>,每个 op:<写的个数> (<偏移> <值>)… <CTRL 字>,后两段原样照抄
                        (池化台直接挂在算子壳上,没有窗口)。
特殊字段:gemm 的 INT4 权重是旧 reg15 第 26 位,B4 是 FMT 的权重格式 —— gemm 每个 op 都写 FMT;
旧寄存器里有非 0 值、而新规格里没有对应字段的(B4 删掉的、RTL 本来就不读的),打印到 stderr 备查。
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
sys.path.insert(0, os.path.join(ROOT, "models"))
import gen_csr        # noqa: E402
import gen_addr_map   # noqa: E402

M_START = {0x01: ("gemm", 0), 0x02: ("gemm", 1), 0x08: ("softmax", 0), 0x20: ("ln", 0), 0x40: ("chpool", 0)}
E_START = {0x02: ("filter", 0), 0x04: ("filter", 1), 0x08: ("filter", 2)}
FMT_CODE = {n: i for i, n in enumerate(gen_csr.FMT_BITS)}
FMT_OFF = 4 * [i for i, name, _rw, _f in gen_csr.FIXED if name == "fmt"][0]   # 0x10

_spec_cache = {}


def spec(op):
    if op not in _spec_cache:
        _spec_cache[op] = gen_csr.load_spec(os.path.join(gen_csr.SPEC_DIR, op + ".json"))
    return _spec_cache[op]


def _legacy_src(lg, sf_name):
    """一个字段的旧位置 -> (旧寄存器号, 旧起始位, 旧位宽或 None, 倍数);没有返回 None。
    legacy 可以带(CSR v2):
      scale       新值 = 旧值 × scale(例:旧的「通道组数」-> 新的「通道数」,scale = 16);
      width       旧字段的位宽(缺省 = 新字段的位宽);
      clamp       新值放不下时取新字段的最大值(例:旧的 4096 个通道组 = 65536 个通道,新的 16 位 n 写 65535,组数一样);
      by_subfunc  {子功能名: {reg, lsb, width, scale}}:不同子功能取不同的旧寄存器(gemm 的 k / n:旧的 ch / weight_win 随模式对调)。"""
    if not lg:
        return None
    if "by_subfunc" in lg:
        lg = lg["by_subfunc"].get(sf_name)
        if not lg:
            return None
    if "reg" not in lg:
        return None
    sc = lg.get("scale", 1)
    if str(lg.get("name", "")).endswith("_div_Tout"):
        #   旧的「通道组数」(每组 Tout 个通道)-> 新的「通道数」:倍数是**被测电路的** Tout,不是写死的 16。
        #   Lean 向量按 2·Tout 字节一个像素排、组数按那一档算;按 16 换算时,Tout 8 的电路算 ⌈16g/8⌉ = 2g 组
        #   (多读多写一倍,期望区内的数照样对,只有写区守卫看得出来),Tout 32 只算一半。改进清单第 33 项查出。
        sc = int(os.environ.get("CSR_LEGACY_TOUT") or os.environ.get("TOUT") or 16)
    return lg["reg"], lg.get("lsb", 0), lg.get("width"), sc, lg.get("clamp", False)


def legacy_regs(op, sf_name=None):
    """[(偏移, [(新起始位, 位宽, 旧寄存器号, 旧起始位, 旧位宽, 倍数, 是否截到最大值)])]:新规格里每个带旧位置的配置寄存器。"""
    out = []
    for _g, _n, off, r in gen_csr.group_regs(spec(op)):
        fl = []
        for f in gen_csr.fields_of(r):
            src = _legacy_src(f.get("legacy"), sf_name)
            if src:
                lr, llsb, lw, sc, cl = src
                fl.append((f["lsb"], f["width"], lr, llsb, lw if lw else f["width"], sc, cl))
        if fl:
            out.append((off, fl))
    return out


def subfunc_name(op, sf):
    for x in spec(op).get("subfuncs", []):
        if x["code"] == sf:
            return x["name"]
    return None


def window(op):
    return gen_addr_map.csr_windows(gen_addr_map.DEFAULT_MAP["windows"])[op]


def translate(op, sf, regs, what):
    """regs = {旧寄存器号: 值} -> ([(偏移, 值)], CTRL 字)。"""
    writes, used = [], set()
    for off, fl in legacy_regs(op, subfunc_name(op, sf)):
        if not any(lr in regs for _l, _w, lr, _ll, _lw, _sc, _cl in fl):
            continue
        v = 0
        for lsb, w, lr, llsb, lw, sc, cl in fl:
            used.add(lr)
            fv = ((regs.get(lr, 0) >> llsb) & ((1 << lw) - 1)) * sc
            if fv >= (1 << w) and cl:
                fv = (1 << w) - 1
            if fv >= (1 << w):
                raise SystemExit("csr_legacy: %s: 旧 reg%d 的值 %#x × %d 放不进新字段(%d 位)" % (op, lr, fv // sc, sc, w))
            v |= fv << lsb
        writes.append((off, v))
    if op == "gemm":   # INT4 权重:旧 reg15 第 26 位 -> FMT 的权重格式
        wt = "INT4" if (regs.get(15, 0) >> 26) & 1 else "FP16"
        writes.append((FMT_OFF, FMT_CODE["FP16"] | (FMT_CODE[wt] << 4) | (FMT_CODE["FP16"] << 8)))
        used.add(15)
    skip = {0, 1, 17} if what in ("matrix", "elem") else ({0, 1, 33} if what == "conv" else {0, 1, 2})
    if what == "elem" and op == "elem":
        skip.add(2)
    lost = {k: v for k, v in regs.items() if k not in used and k not in skip and v != 0}
    if lost:
        sys.stderr.write("csr_legacy: %s: 旧寄存器在 B4 规格里没有对应字段(RTL 不读),丢弃:%s\n"
                         % (op, " ".join("reg%d=%#x" % kv for kv in sorted(lost.items()))))
    return sorted(writes), 1 | (sf << 4)


def classify(what, regs):
    if what == "matrix":
        st = regs.get(17, 0)
        if st not in M_START:
            raise SystemExit("csr_legacy: 矩阵部件的旧启动值 %#x 不认识" % st)
        return M_START[st]
    if what == "elem":
        st = regs.get(17, 0)
        if st == 0x01:
            return ("elem", regs.get(2, 0))
        if st not in E_START:
            raise SystemExit("csr_legacy: 逐元素部件的旧启动值 %#x 不认识" % st)
        return E_START[st]
    if what == "conv":
        return ("convfp", 0)
    if what == "pool":
        return ("pool", regs.get(2, 0))
    if what == "dw":
        return ("dw", 0)
    raise SystemExit("csr_legacy: 不认识的族 %r" % what)


def main():
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    what, src, dst = sys.argv[1:]
    tok = open(src).read().split()
    pos = [0]

    def nxt():
        t = tok[pos[0]]
        pos[0] += 1
        return t

    out = []
    nops = int(nxt(), 16)
    out.append("%x" % nops)
    nreg = {"matrix": 16, "elem": 16, "conv": 32}.get(what)
    for _ in range(nops):
        if nreg:
            mode = nxt()
            regs = {2 + i: int(nxt(), 16) for i in range(nreg)}
        else:
            n = int(nxt(), 16)
            regs = {}
            for _i in range(n):
                k = int(nxt(), 16)
                regs[k] = int(nxt(), 16)
        op, sf = classify(what, regs)
        writes, ctrl = translate(op, sf, regs, what)
        body = " ".join("%x %x" % wv for wv in writes)
        if nreg:
            out.append("%s %x %x %x %s %x" % (mode, window(op), regs.get(13, 0), len(writes), body, ctrl))
        else:
            out.append("%x %s %x" % (len(writes), body, ctrl))
        for _sec in range(2):              # 写 DRAM、期望输出:原样照抄
            n = nxt()
            items = [nxt() for _i in range(2 * int(n, 16))]
            out.append(n + ("\n" + " ".join(items) if items else ""))
    if pos[0] != len(tok):
        raise SystemExit("csr_legacy: %s 末尾多出 %d 个数 —— 格式不对" % (src, len(tok) - pos[0]))
    with open(dst, "w") as f:
        f.write("\n".join(out) + "\n")


if __name__ == "__main__":
    main()
