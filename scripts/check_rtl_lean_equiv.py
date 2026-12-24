#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_rtl_lean_equiv.py [--no-negctl] —— RTL 和 Lean 模型之间机器检查过的对应(formal/rtl/)现在还成立吗。

    python scripts/check_rtl_lean_equiv.py              # check_all 用:下面四步全做(约 3 分钟)
    python scripts/check_rtl_lean_equiv.py --no-negctl  # 跳过第 4 步

  1. 重新抽取:yosys 把两个模块翻成 BTOR2 —— src/soc/axi_rd_4kb_split.v(两个分支)和 axi_rd_4kb_split_mo.v
     (卷积权重口的拷贝)× DW 8..1024;src/operator/common/core/common_core_mac_int8.v(INT8 卷积的点积核)
     × TIN 8 / 16 / 32 / 64 × 权重 INT8 / INT4 —— formal/rtl/btor2lean.py 翻成 Lean,证明按 formal/rtl/templates/
     (拆分器)和 formal/rtl/mac_proof.py(点积核)生成 —— 写到临时目录,和入库的
     formal/AivadoFormal/Rtl/{Gen,Proof,Split4kEquiv.lean,MacEquiv.lean} 逐字节比。
     改了 RTL / 模板 / 翻译器却没重新生成(python formal/rtl/extract.py)→ FAIL。
  2. WSL 里 lake build AivadoFormal.Rtl.Split4kEquiv AivadoFormal.Rtl.MacEquiv(32 个参数组合的证明);
     有 error / sorry → FAIL。改 RTL 改出了和模型不一样的行为,就红在这一步。
  3. #print axioms 每个组合的 refines / window:只许 propext、Classical.choice、Quot.sound(没有 sorryAx,
     没有 Lean.ofReduceBool —— 也就是没用 native_decide / bv_decide 那类信编译器的捷径)。
  4. 反例对照:临时目录里搭一个最小的 Lean 工程,对 RTL 的副本做改动再抽、再证。
     拆分器(三种改动,各抽两个组合:单笔 / 多笔分支,DW=128):
       NC1 不拆:do_split 恒 0 —— 285abbae 修掉的那个病(跨 4 KB 页的读突发原样发下去,板上 MNIST 恒 0)→ 必须证不过;
       NC2 到 4 KB 边界的拍数只用地址 [10:0] 算 —— 台账 283 行(MX 读口只看地址 [11:5])那一类 → 必须证不过;
       EQ  `left > bound` 写成 `left >= bound` —— 意思不变的改写(相等时两边选出的块一样长)→ 必须照样证过;
     另外不改的副本也在同一个最小工程里证一遍(必须过),说明证不过是改动造成的。
     「证不过」本身不等于「是错的」(也可能是证明脚本不够用),所以每个组合再跑一条具体的反例,由 Lean 内核算出来
     (decide +kernel,不引入新公理):第 0 拍复位,第 1 拍上游给一笔 INCR 读(0x800 起 256 拍,每拍 B=16 字节),
     第 2 拍看网表的下游 AR —— 原样的 RTL 发 0x800 起 128 拍(到 0x1000 页界为止);NC1 / NC2 发 0x800 起 256 拍,
     跨过 0x1000 的 4 KB 页界,也就和 window 定理的结论(每一块不跨页)直接矛盾。
     点积核(MAC_MUTANTS):
       M-NC1 部分和位宽写死 20 —— I8_PSUM_DW 当年写死 20、Tin=64 时静默丢高位的那个病
             (docs/CNN-64x32-array-exploration.md §1)→ TIN=64 必须证不过;TIN=16 时 16 + 4 恰好是 20,必须照样证过;
       M-NC2 INT4 权重零扩展(当无符号数)→ INT4 权重档必须证不过;
       M-EQ  加法树寄存器的复位值 0 改成 1 —— 在定理前提之外(window 从任意状态起都成立)→ 必须照样证过。
     具体反例同样由内核算:第 0 拍送全是同一个数的激活和权重,TARGET_DELAY 拍后看 out_o 的有符号值 ——
     TIN=64 全 −128:原样 1048576 = 模型的点积,M-NC1 是 0;INT4 档激活全 1、权重全 −1:原样 −16,M-NC2 是 240。

工具:yosys 先找 PATH,没有就用 Python 包 yowasp-yosys;Lean 在 WSL 里(~/.elan)。缺哪个 → 退出 2(SKIP)。
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FORMAL = os.path.join(ROOT, "formal")
RTL_LEAN = os.path.join(FORMAL, "AivadoFormal", "Rtl")
EXTRACT = os.path.join(FORMAL, "rtl", "extract.py")
sys.path.insert(0, os.path.join(FORMAL, "rtl"))
import extract  # noqa: E402

ALLOWED_AXIOMS = {"propext", "Classical.choice", "Quot.sound"}
SPLIT_V = "src/soc/axi_rd_4kb_split.v"
#   (名字, 说明, 原文, 改成, 期望:True = 必须证过,False = 必须证不过)
MUTANTS = [
    #   NC1 写成「和一个 9 位数到不了的界比」:意思上恒不拆,网表的形状(线名)不变,证明是在算式上过不去,不是找不到名字
    ("NC1", "不拆(do_split 恒 0,285abbae 修掉的病)",
     "wire        do_split    = (burst_q == 2'b01) && ({4'd0, left_q} > bound_beats);",
     "wire        do_split    = (burst_q == 2'b01) && ({4'd0, left_q} > 13'h1fff);", False),
    ("NC2", "到 4 KB 边界的拍数只用地址 [10:0] 算(台账 283 行那一类)",
     "wire [12:0] bound_bytes = 13'h1000 - {1'b0, addr_q[11:0]};",
     "wire [12:0] bound_bytes = 13'h1000 - {2'b0, addr_q[10:0]};", False),
    ("EQ", "`>` 写成 `>=`(意思不变)",
     "({4'd0, left_q} > bound_beats)", "({4'd0, left_q} >= bound_beats)", True),
]
#   具体反例里第 2 拍下游 AR 的拍数 - 1(ARLEN):原样 / EQ 是 127(0x800 到 0x1000 的 128 拍),NC1 / NC2 是 255
CEX_ARLEN = {"原样": 127, "NC1": 255, "NC2": 255, "EQ": 127}
NEG_INSTANCES = ["Split4kS_DW128", "Split4kM_DW128"]

MAC_V = "src/operator/common/core/common_core_mac_int8.v"
#   点积核的反例对照:(名字, 说明, 原文, 改成, 原文应出现几次, {组合: 期望 True = 证过 / False = 证不过})
MAC_MUTANTS = [
    ("原样", "不改", None, None, 0, {"Mac8_T64_W8": True, "Mac8_T16_W4": True}),
    #   历史上的病(docs/CNN-64x32-array-exploration.md §1):部分和位宽 I8_PSUM_DW 写死 20,Tin=64 时静默丢高位。
    #   当年写死的是接收端的槽宽;这里把核自己的 OUT_DW 写死 20 重现同一件事。TIN=16 时 16 + 4 恰好 = 20,所以它一直没露
    ("M-NC1", "部分和位宽写死 20(I8_PSUM_DW 写死 20 那个病)",
     "parameter OUT_DW  = MUL_DW + TREE_LV,  // 部分和位宽",
     "parameter OUT_DW  = 20,                // 部分和位宽", 1, {"Mac8_T64_W8": False, "Mac8_T16_W8": True}),
    #   INT4 权重档:4 位权重乘之前要符号扩展(Int4Weight.lean 证的就是这一步不改值);写成零扩展,-1 就成了 15
    ("M-NC2", "INT4 权重零扩展(当无符号数)",
     "wire signed [MAC_DW-1:0] bv = bw; ",
     "wire signed [MAC_DW-1:0] bv = $unsigned(bw); ", 1, {"Mac8_T16_W4": False}),
    #   不在定理前提里的改动:加法树寄存器的复位值。window 从任意状态起都成立,所以必须照样证过
    ("M-EQ", "加法树寄存器的复位值 0 改成 1(在定理的前提之外)",
     "if (~rst_n) node[idx] <= 0;", "if (~rst_n) node[idx] <= 1;", 2, {"Mac8_T64_W8": True}),
]
#   点积核的具体反例:第 0 拍送 (激活, 权重) 全是同一个数,TARGET_DELAY 拍之后看 out_o 的有符号值。
#   组合 → (激活每个通道的值, 权重每个通道的值, 说明, 模型的点积)
MAC_CEX_IN = {"Mac8_T64_W8": (0x80, 0x80, "激活、权重全 −128", 64 * 16384),
              "Mac8_T16_W8": (0x80, 0x80, "激活、权重全 −128", 16 * 16384),
              "Mac8_T16_W4": (0x01, 0xF, "激活全 1、INT4 权重全 −1", -16)}
#   (改动, 组合) → 网表算出来的 out_o(没列的 = 模型的点积)
MAC_CEX_OUT = {("M-NC1", "Mac8_T64_W8"): 0, ("M-NC2", "Mac8_T16_W4"): 16 * 15}


def _posix(p):
    """Windows 路径 → WSL 路径(C:\\dir -> /mnt/c/dir);别用 `wsl wslpath`,它会吃掉反斜杠(doctor.py 同一条)。"""
    if os.name != "nt":
        return p
    p = os.path.abspath(p)
    return "/mnt/" + p[0].lower() + p[2:].replace("\\", "/")


def _bash(script, timeout=1800):
    run = (["wsl", "-e", "bash", "-lc", script] if os.name == "nt" else ["bash", "-lc", script])
    r = subprocess.run(run, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=timeout)
    return r.returncode, (r.stdout or "") + (r.stderr or "")


def _lake(proj, args, timeout=1800):
    return _bash("source ~/.elan/env 2>/dev/null; cd '%s' || exit 1; command -v lake >/dev/null || exit 42; %s"
                 % (_posix(proj), args), timeout)


def _extract(out_dir, k="", rtl_root=None):
    cmd = [sys.executable, EXTRACT, "--out", out_dir] + (["-k", k] if k else []) + \
          (["--rtl-root", rtl_root] if rtl_root else [])
    r = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    return r.returncode, (r.stdout or "") + (r.stderr or "")


def _errors(out):
    return [ln for ln in out.splitlines() if re.match(r"^error: .*\.lean:\d+:\d+", ln)
            or re.match(r"^warning: .*declaration uses 'sorry'", ln) or "declaration uses `sorry`" in ln]


def _failing_decls(out, lean_file):
    """lake 的报错行号 → 报错落在哪条 theorem / def 里。"""
    try:
        with open(lean_file, encoding="utf-8") as f:
            lines = f.read().splitlines()
    except OSError:
        return []
    names = []
    for m in re.finditer(r"^error: [^\n]*?%s\.lean:(\d+):\d+: ([^\n]*)" % re.escape(os.path.basename(lean_file)[:-5]),
                         out, re.M):
        ln = int(m.group(1))
        name = "?"
        for j in range(min(ln, len(lines)) - 1, -1, -1):
            d = re.match(r"^(?:theorem|def|lemma)\s+(\S+)", lines[j])
            if d:
                name = d.group(1)
                break
        msg = m.group(2).strip()
        item = "%s(%s)" % (name, msg[:60])
        if item not in names:
            names.append(item)
    return names


def step_compare(tmp):
    out = os.path.join(tmp, "regen")
    rc, log = _extract(out)
    if rc == 2:
        print(log.strip())
        return None
    if rc != 0:
        print(log.strip())
        print("FAIL: 重新抽取失败")
        return False
    bad = []
    pairs = [(r + ".lean",) for r in extract.ROOTS] + [("Gen", x[0] + ".lean") for x in extract.INSTANCES] + \
            [("Proof", x[0] + ".lean") for x in extract.INSTANCES if extract.proof_text(x) is not None]
    for parts in pairs:
        a, b = os.path.join(out, *parts), os.path.join(RTL_LEAN, *parts)
        if not os.path.exists(b):
            bad.append("/".join(parts) + "(仓库里没有)")
            continue
        with open(a, "rb") as fa, open(b, "rb") as fb:
            if fa.read() != fb.read():
                bad.append("/".join(parts))
    for sub in ("Gen", "Proof"):
        extra = set(os.listdir(os.path.join(RTL_LEAN, sub))) - set(os.listdir(os.path.join(out, sub)))
        bad += ["%s/%s(多出来的)" % (sub, x) for x in sorted(extra)]
    if bad:
        print("FAIL: 入库的生成文件和重新抽取的不一样(%d 个):%s" % (len(bad), ", ".join(bad[:8])))
        print("      改了 RTL / 模板 / btor2lean.py 之后要重新生成:python formal/rtl/extract.py")
        return False
    print("1. 重新抽取:%d 个参数组合,生成文件和入库的逐字节相同" % len(extract.INSTANCES))
    return True


def step_build():
    targets = " ".join("AivadoFormal.Rtl." + r for r in extract.ROOTS)
    rc, out = _lake(FORMAL, "lake build %s 2>&1" % targets)
    if rc == 42:
        return None
    errs = _errors(out)
    if rc != 0 or errs:
        print("\n".join(errs[:20]) or out[-3000:])
        print("FAIL: 证明过不去 —— RTL 的行为和 Lean 模型不一样了,或者模板 / 翻译器坏了")
        return False
    print("2. lake build %s:%d 个组合的证明全过,没有 sorry"
          % (targets, sum(1 for x in extract.INSTANCES if extract.proof_text(x) is not None)))
    return True


def step_axioms(tmp):
    names = ["Aivado.Rtl.Gen.%s.%s" % (x[0], t) for x in extract.INSTANCES if extract.proof_text(x) is not None
             for t in ("refines", "window")]
    f = os.path.join(tmp, "Axioms.lean")
    with open(f, "w", encoding="utf-8", newline="\n") as fh:
        fh.write("".join("import AivadoFormal.Rtl.%s\n" % r for r in extract.ROOTS) + "".join("#print axioms %s\n" % n for n in names))
    rc, out = _lake(FORMAL, "lake env lean '%s' 2>&1" % _posix(f))
    seen, bad = 0, []
    for m in re.finditer(r"'([^']+)' depends on axioms: \[([^\]]*)\]", out):
        seen += 1
        ax = {a.strip() for a in m.group(2).split(",") if a.strip()}
        if not ax <= ALLOWED_AXIOMS:
            bad.append("%s: %s" % (m.group(1), ", ".join(sorted(ax - ALLOWED_AXIOMS))))
    seen += len(re.findall(r"does not depend on any axioms", out))
    if rc != 0 or seen != len(names) or bad:
        print(out[-2000:])
        print("FAIL: 公理检查:%d / %d 条有结果;多出来的公理:%s" % (seen, len(names), "; ".join(bad) or "无"))
        return False
    print("3. #print axioms:%d 条主定理(refines / window × %d 个组合)只用 propext、Classical.choice、Quot.sound"
          % (len(names), len(names) // 2))
    return True


def _fields(gen_text, struct):
    m = re.search(r"^structure %s where\n((?:  \w+ : BitVec \d+\n)+)" % struct, gen_text, re.M)
    return re.findall(r"  (\w+) : BitVec \d+", m.group(1))


def cex_text(inst, gen_file, arlen):
    """具体反例的 Lean 文件:第 0 拍复位、第 1 拍收一笔 0x800 起 256 拍的 INCR 读,第 2 拍看下游 AR。"""
    with open(gen_file, encoding="utf-8") as f:
        g = f.read()
    ins, st = _fields(g, "In"), _fields(g, "St")

    def lit(vals):
        return "{ " + ", ".join("%s := %d" % (x, vals.get(x, 0)) for x in ins) + " }"
    burst = {"s_arvalid_i": 1, "s_araddr_i": 0x800, "s_arlen_i": 255, "s_arburst_i": 1}
    o = "(out (runN step cexS0 cexIn 2) (cexIn 2))"
    return "\n".join([
        "import AivadoFormal.Rtl.Gen.%s" % inst, "import AivadoFormal.Rtl.Split4kSpec",
        "open Aivado.Rtl.Gen.%s Aivado.Rtl.Split4k" % inst, "",
        "def cexIn (t : Nat) : In :=",
        "  if t = 0 then %s" % lit({"rst_i": 1}),
        "  else if t = 1 then %s" % lit(burst),
        "  else %s" % lit({}), "",
        "def cexS0 : St := { " + ", ".join("%s := 0" % x for x in st) + " }", "",
        "theorem cex : %s.m_arvalid_o = 1#1 ∧ %s.m_araddr_o.toNat = 2048 ∧ %s.m_arlen_o.toNat = %d := by"
        % (o, o, o, arlen),
        "  decide +kernel", ""])


def mac_cex_text(inst, gen_file, value):
    """点积核的具体反例:第 0 拍送进全是同一个数的激活和权重,之后 TARGET_DELAY 拍复位都撤掉,看 out_o 的有符号值。"""
    with open(gen_file, encoding="utf-8") as f:
        g = f.read()
    ins, st = _fields(g, "In"), _fields(g, "St")
    params = next(x[3] for x in extract.INSTANCES if x[0] == inst)
    tin, slot = params["TIN"], params["B_SLOT"]
    av, bv = MAC_CEX_IN[inst][:2]
    a = sum(av << (8 * k) for k in range(tin))
    b = sum(bv << (slot * k) for k in range(tin))
    d = params["TARGET_DELAY"]

    def lit(vals):
        return "{ " + ", ".join("%s := %d" % (x, vals.get(x, 0)) for x in ins) + " }"
    return "\n".join([
        "import AivadoFormal.Rtl.Gen.%s" % inst, "import AivadoFormal.Rtl.Split4kSpec",
        "open Aivado.Rtl.Gen.%s Aivado.Rtl.Split4k" % inst, "",
        "def cexIn (t : Nat) : In :=",
        "  if t = 0 then %s" % lit({"rst_n": 1, "a_i": a, "b_i": b}),
        "  else %s" % lit({"rst_n": 1}), "",
        "def cexS0 : St := { " + ", ".join("%s := 0" % x for x in st) + " }", "",
        "theorem cex : (out (runN step cexS0 cexIn %d) (cexIn %d)).out_o.toInt = %d := by" % (d, d, value),
        "  decide +kernel", ""])


def _mini_project(tmp):
    proj = os.path.join(tmp, "mini")
    os.makedirs(os.path.join(proj, "AivadoFormal", "Rtl"))
    for rel in ("lakefile.toml", "lean-toolchain", "AivadoFormal/Split4k.lean", "AivadoFormal/Sum.lean",
                "AivadoFormal/Int8Mac.lean", "AivadoFormal/Int4Weight.lean", "AivadoFormal/Rtl/BtorSem.lean",
                "AivadoFormal/Rtl/BtorLemmas.lean", "AivadoFormal/Rtl/Split4kSpec.lean", "AivadoFormal/Rtl/MacSpec.lean"):
        shutil.copy(os.path.join(FORMAL, *rel.split("/")), os.path.join(proj, *rel.split("/")))
    return proj


def _copy_rtl(tmp, tag, files):
    rtl = os.path.join(tmp, "rtl_" + tag)
    for rel in files:
        os.makedirs(os.path.dirname(os.path.join(rtl, rel)), exist_ok=True)
        shutil.copy(os.path.join(ROOT, rel), os.path.join(rtl, rel))
    return rtl


def _prove_in_mini(proj, inst, rtl):
    """在最小工程里从 RTL 副本 rtl 抽一个组合再证。返回 (抽取成功?, 证过?, 报错落在哪些定理里)。"""
    rc, log = _extract(os.path.join(proj, "AivadoFormal", "Rtl"), inst, rtl)
    if rc != 0:
        print(log.strip())
        return False, False, []
    rc, out = _lake(proj, "lake build AivadoFormal.Rtl.Proof.%s 2>&1" % inst)
    passed = rc == 0 and not _errors(out)
    return True, passed, _failing_decls(out, os.path.join(proj, "AivadoFormal", "Rtl", "Proof", inst + ".lean"))


def _run_cex(proj, text):
    cf = os.path.join(proj, "Cex.lean")
    with open(cf, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    rc2, out2 = _lake(proj, "lake env lean Cex.lean 2>&1")
    return rc2 == 0 and not _errors(out2) and "error" not in out2, out2


def step_negctl_mac(tmp, proj):
    files = sorted({f for x in extract.INSTANCES if x[0].startswith("Mac8_") for f in x[1]})
    with open(os.path.join(ROOT, MAC_V), encoding="utf-8") as f:
        orig = f.read()
    print("   INT8 点积核 common_core_mac_int8(RTL 副本;TIN = 64 / 16,INT8 / INT4 权重):")
    ok = True
    for tag, desc, old, new, times, expects in MAC_MUTANTS:
        rtl = _copy_rtl(tmp, "mac_" + tag, files)
        if old is not None:
            n = orig.count(old)
            if n != times:
                print("FAIL: %s 的改动在 %s 里找到 %d 处(应当 %d 处)—— RTL 改了,反例要跟着改" % (tag, MAC_V, n, times))
                return False
            with open(os.path.join(rtl, MAC_V), "w", encoding="utf-8", newline="\n") as f:
                f.write(orig.replace(old, new))
        for inst, expect in expects.items():
            got, passed, where = _prove_in_mini(proj, inst, rtl)
            if not got:
                print("FAIL: %s 抽取失败" % tag)
                return False
            model = MAC_CEX_IN[inst][3]
            value = MAC_CEX_OUT.get((tag, inst), model)
            cex_ok, out2 = _run_cex(proj, mac_cex_text(inst, os.path.join(proj, "AivadoFormal", "Rtl", "Gen",
                                                                          inst + ".lean"), value))
            good = passed == expect and cex_ok
            ok = ok and good
            print("   %-6s %-12s %s:%s%s" % (tag, inst, desc, "证过" if passed else "证不过",
                                           "" if passed else ";报错落在 " + ", ".join(where[:4]) +
                                           (" 等 %d 处" % len(where) if len(where) > 4 else "")))
            print("          具体反例(内核算):%s,%d 拍后 out_o = %d(模型的点积 %d)%s%s"
                  % (MAC_CEX_IN[inst][2], next(x[3] for x in extract.INSTANCES if x[0] == inst)["TARGET_DELAY"],
                     value, model, "" if value == model else ",不一样",
                     "" if cex_ok else " —— 没算出来:" + out2.strip()[-400:]))
            if not good:
                print("FAIL: %s / %s 应当%s,输出应当是 %d" % (tag, inst, "证过" if expect else "证不过", value))
    return ok


def step_negctl(tmp):
    proj = _mini_project(tmp)
    files = sorted({f for x in extract.INSTANCES if x[0].startswith("Split4k") for f in x[1]})
    with open(os.path.join(ROOT, SPLIT_V), encoding="utf-8") as f:
        orig = f.read()
    print("4. 反例对照(临时的最小 Lean 工程,RTL 副本):")
    print("   4 KB 读拆分器(DW=128 的单笔 / 多笔两个组合):")
    ok = True
    for tag, desc, old, new, expect in [("原样", "不改", None, None, True)] + MUTANTS:
        rtl = _copy_rtl(tmp, tag, files)
        if old is not None:
            n = orig.count(old)
            if n != 2:
                print("FAIL: %s 的改动在 %s 里找到 %d 处(应当两个分支各一处)—— RTL 改了,反例要跟着改" % (tag, SPLIT_V, n))
                return False
            with open(os.path.join(rtl, SPLIT_V), "w", encoding="utf-8", newline="\n") as f:
                f.write(orig.replace(old, new))
        for inst in NEG_INSTANCES:
            got, passed, where = _prove_in_mini(proj, inst, rtl)
            if not got:
                print("FAIL: %s 抽取失败" % tag)
                return False
            cex_ok, out2 = _run_cex(proj, cex_text(inst, os.path.join(proj, "AivadoFormal", "Rtl", "Gen", inst + ".lean"),
                                                   CEX_ARLEN[tag]))
            good = passed == expect and cex_ok
            ok = ok and good
            print("   %-6s %-15s %s:%s%s" % (tag, inst, desc, "证过" if passed else "证不过",
                                            "" if passed else ";报错落在 " + ", ".join(where[:4]) +
                                            (" 等 %d 处" % len(where) if len(where) > 4 else "")))
            print("          具体反例(内核算):第 2 拍下游 AR = 0x800 起 %d 拍%s%s"
                  % (CEX_ARLEN[tag] + 1, ",跨过 0x1000 的 4 KB 页界" if CEX_ARLEN[tag] == 255 else ",到页界为止",
                     "" if cex_ok else " —— 没算出来:" + out2.strip()[-400:]))
            if not good:
                print("FAIL: %s 应当%s,反例那拍应当是 ARLEN=%d" % (tag, "证过" if expect else "证不过", CEX_ARLEN[tag]))
    ok_mac = step_negctl_mac(tmp, proj)
    return ok and ok_mac


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    negctl = "--no-negctl" not in sys.argv[1:]
    if extract.yosys_cmd() is None:
        print("SKIP: 没有 yosys(PATH 上没有,也没有 Python 包 yowasp-yosys:pip install yowasp-yosys)")
        return 2
    if os.name == "nt" and not shutil.which("wsl"):
        print("SKIP: 没有 WSL —— Lean 工具链装在 WSL 里(formal/README.md 第 8 节)。")
        return 2
    tmp = tempfile.mkdtemp(prefix="rtl_lean_equiv_")
    try:
        r = step_compare(tmp)
        if r is None:
            print("SKIP: 没有 yosys")
            return 2
        if not r:
            return 1
        r = step_build()
        if r is None:
            print("SKIP: 找不到 lake(Lean 4 工具链),装法见 formal/README.md 第 8 节")
            return 2
        if not r or not step_axioms(tmp):
            return 1
        if negctl and not step_negctl(tmp):
            return 1
        print("PASS")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
