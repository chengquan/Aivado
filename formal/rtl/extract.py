#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""extract.py —— 用 yosys 把 RTL 翻成网表(BTOR2),再用 btor2lean.py 翻成 Lean;一个参数组合一个文件。

    python formal/rtl/extract.py            # 重新抽取:网表写进 formal/AivadoFormal/Rtl/Gen/,证明(按模板)写进 Rtl/Proof/
    python formal/rtl/extract.py --out DIR  # 写到别处(check_rtl_lean_equiv.py 用:抽到临时目录再和入库的比、再证)
    python formal/rtl/extract.py --list     # 只列出参数组合
    python formal/rtl/extract.py --rtl-root DIR --out DIR2 -k Split4kS_DW128
                                            # 从别处的 RTL 副本抽(反例对照:改坏的 RTL 副本抽出来、证明应当过不去)

两个模块。

一、src/soc/axi_rd_4kb_split.v(加速器读口的 4 KB 拆分器),两个分支 × 数据位宽 DW:
  · 单笔在途分支(不定义 SPLIT_MULTI_OUTSTANDING;CNN 的 bit 用这一支);
  · 多笔在途分支(定义 SPLIT_MULTI_OUTSTANDING;LLM 的 bit 用这一支,带一个 4 深的 common_misc_hs_fifo);
另外 src/soc/axi_rd_4kb_split_mo.v(卷积权重宽读口用的多笔在途拷贝,换了模块名、不用宏)也照样抽、用多笔分支的模板证。
DW 取 8 ~ 1024 的每一个 2 的幂(SoC 例化时 DW = DRAM_DW,交付的 bit 里是 128 / 256,导出工程里 32 / 64 也有);IDW 只取 4
(仓库里每一处例化都是 4)。证明按 templates/Split4k{S,M}.lean.in 生成,收在 Rtl/Split4kEquiv.lean。

二、src/operator/common/core/common_core_mac_int8.v(INT8 卷积的点积核:TIN 个乘法 + clog2(TIN) 级加法树),
按唯一的例化点 ops/conv/core/conv_core_col_pair.v 传的参数:A_SLOT = 8、MAC_DW = 8、B_SLOT = B_DW = 8(INT8 权重)
或 4(INT4 权重档 W4A8)、TARGET_DELAY = 6 + clog2(TIN);TIN 取生成器的全部四档 8 / 16 / 32 / 64(CONV_defines.vh 的
TIN_T8 / 默认 / TIN_T32 / TIN_T64)。寄存器个数随 TIN 变,证明由 mac_proof.py 按 TIN 写出,收在 Rtl/MacEquiv.lean。

yosys 必须给定具体参数,所以证明是逐个参数组合做的(每个组合一个生成文件、一条定理)。

yosys 的流程(只做「把过程块变成电路」和「展平」这类不改意思的变换,不做 opt 化简):
  read_verilog → chparam → hierarchy → proc → flatten → memory(FIFO 的存储阵列变成寄存器)→ opt_clean(删没用的线)
  → async2sync(异步复位变成「复位时取复位值」的同步写法;证明只管复位撤掉以后,两种写法一样)→ dffunmap → write_btor。
yosys:先找 PATH 上的 `yosys`,没有就用 Python 包 yowasp-yosys(pip install yowasp-yosys;本仓库在 0.71 上生成)。
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
import btor2lean  # noqa: E402
import mac_proof  # noqa: E402

RTL_DIR = os.path.join(ROOT, "formal", "AivadoFormal", "Rtl")
GEN_DIR = os.path.join(RTL_DIR, "Gen")
PROOF_DIR = os.path.join(RTL_DIR, "Proof")
TPL_DIR = os.path.join(HERE, "templates")
DWS = [8, 16, 32, 64, 128, 256, 512, 1024]

#   (Lean 模块名, RTL 文件(相对仓库根), 顶层模块, 参数, 宏, 一句话)
INSTANCES = []
for _dw in DWS:
    INSTANCES.append(("Split4kS_DW%d" % _dw, ["src/soc/axi_rd_4kb_split.v"], "axi_rd_4kb_split",
                      {"DW": _dw, "IDW": 4}, [], "单笔在途分支"))
for _dw in DWS:
    INSTANCES.append(("Split4kM_DW%d" % _dw,
                      ["src/soc/axi_rd_4kb_split.v", "src/operator/common/misc/common_misc_hs_fifo.v"],
                      "axi_rd_4kb_split", {"DW": _dw, "IDW": 4}, ["SPLIT_MULTI_OUTSTANDING"],
                      "多笔在途分支(SPLIT_MULTI_OUTSTANDING)"))
#   卷积权重宽读口用的拷贝 axi_rd_4kb_split_mo.v(多笔在途那一支换了模块名,不用宏):同一份证明模板
for _dw in DWS:
    INSTANCES.append(("Split4kMo_DW%d" % _dw,
                      ["src/soc/axi_rd_4kb_split_mo.v", "src/operator/common/misc/common_misc_hs_fifo.v"],
                      "axi_rd_4kb_split_mo", {"DW": _dw, "IDW": 4}, [],
                      "卷积权重宽读口用的多笔在途拷贝 axi_rd_4kb_split_mo"))
#   INT8 点积核:TIN 四档 × 权重 INT8 / INT4,参数照 conv_core_col_pair 的例化
MAC_V = "src/operator/common/core/common_core_mac_int8.v"
for _tin in (8, 16, 32, 64):
    for _wb in (8, 4):
        INSTANCES.append(("Mac8_T%d_W%d" % (_tin, _wb), [MAC_V], "common_core_mac_int8",
                          {"A_SLOT": 8, "B_SLOT": _wb, "B_DW": _wb, "MAC_DW": 8, "TIN": _tin,
                           "TARGET_DELAY": 6 + _tin.bit_length() - 1}, [],
                          "INT8 卷积的点积核(%s)" % ("INT8 权重" if _wb == 8 else "INT4 权重档 W4A8")))
#   组合名前缀 → 证明模板(templates/<模板>.lean.in);"Mac8" 不用模板,由 mac_proof.py 生成
TEMPLATE_OF = {"Split4kS": "Split4kS", "Split4kM": "Split4kM", "Split4kMo": "Split4kM"}
#   收证明的根文件 → 哪些组合名前缀(AivadoFormal.lean 引这几个根文件)
ROOTS = {"Split4kEquiv": ("Split4kS", "Split4kM", "Split4kMo"), "MacEquiv": ("Mac8",)}
ROOT_DESC = {"Split4kEquiv": "4 KB 读拆分器", "MacEquiv": "INT8 卷积点积核"}


def yosys_cmd():
    y = shutil.which("yosys")
    if y:
        return [y]
    try:
        import yowasp_yosys  # noqa: F401
    except ImportError:
        return None
    return [sys.executable, "-c", "import sys, yowasp_yosys; sys.exit(yowasp_yosys.run_yosys(sys.argv[1:]))"]


def yosys_script(files, top, params, defines, btor):
    d = " ".join("-D%s" % m for m in defines)
    lines = ["read_verilog -sv %s %s" % (d, " ".join(files)),
             "chparam %s %s" % (" ".join("-set %s %d" % kv for kv in params.items()), top),
             "hierarchy -check -top %s" % top,
             "proc", "flatten", "memory", "opt_clean", "async2sync", "dffunmap", "opt_clean",
             "check -assert",
             "write_btor %s" % btor]
    return "\n".join(lines) + "\n"


def proof_text(inst, gen_text=None):
    """证明文件。拆分器:模板 templates/<前缀>.lean.in 换上模块名、每拍字节数 B、q = 4096 / B;
    点积核:mac_proof.py 按 TIN 写(部分和位宽从生成的网表 gen_text 里读,没给就按 16 + clog2(TIN))。没有证明的组合返回 None。"""
    name, _, _, params, _, desc = inst
    if name.startswith("Mac8_"):
        ow = None
        if gen_text is not None:
            m = re.search(r"^  tree_out : BitVec (\d+)$", gen_text, re.M)
            ow = int(m.group(1)) if m else None
        return mac_proof.mac_proof_text(name, params["TIN"], params["B_DW"], params["B_SLOT"], desc, ow)
    t = TEMPLATE_OF.get(name.split("_")[0])
    tpl = os.path.join(TPL_DIR, (t or "") + ".lean.in")
    if t is None or not os.path.exists(tpl):
        return None
    b = params["DW"] // 8
    with open(tpl, encoding="utf-8") as f:
        return (f.read().replace("@MOD@", name).replace("@DESC@", desc).replace("@B@", str(b))
                .replace("@Q@", str(4096 // b)))


def root_of(name):
    """组合名 → 收它的根文件名。"""
    pre = name.split("_")[0]
    return next(r for r, pres in ROOTS.items() if pre in pres)


def root_text(root, insts):
    lines = ["/-", "Rtl/%s.lean —— 由 formal/rtl/extract.py 生成:%s的证明,每个参数组合一份,收在一起(AivadoFormal.lean 引它)。"
             % (root, ROOT_DESC[root]),
             "每个组合的主定理是 Aivado.Rtl.Gen.<组合>.refines 和 .window,见 Rtl/Proof/ 下各文件的文件头。", "-/"]
    lines += ["import AivadoFormal.Rtl.Proof.%s" % x[0] for x in insts
              if root_of(x[0]) == root and proof_text(x) is not None]
    return "\n".join(lines) + "\n"


def extract_one(inst, out_dir, ycmd, tmp, rtl_root=ROOT):
    name, files, top, params, defines, desc = inst
    btor = os.path.join(tmp, name + ".btor").replace("\\", "/")
    ys = os.path.join(tmp, name + ".ys")
    with open(ys, "w", encoding="utf-8", newline="\n") as f:
        f.write(yosys_script(files, top, params, defines, btor))
    r = subprocess.run(ycmd + ["-q", ys.replace("\\", "/")], cwd=rtl_root, capture_output=True, text=True,
                       encoding="utf-8", errors="replace")
    if r.returncode != 0 or not os.path.exists(btor):
        sys.stderr.write(r.stdout + r.stderr)
        raise SystemExit("extract.py: yosys 失败(%s)" % name)
    header = ("由 formal/rtl/extract.py 生成,不要手改。\n"
              "RTL:%s,顶层 %s,%s;参数 %s;宏 %s。\n"
              "yosys:proc; flatten; memory; opt_clean; async2sync; dffunmap; opt_clean; write_btor;"
              "再由 formal/rtl/btor2lean.py 逐行翻译。"
              % (" + ".join(files), top, desc, ", ".join("%s=%d" % kv for kv in params.items()),
                 ", ".join(defines) or "无"))
    with open(btor, encoding="utf-8") as f:
        text = btor2lean.translate(f.read(), "Aivado.Rtl.Gen.%s" % name, header)
    with open(os.path.join(out_dir, "Gen", name + ".lean"), "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    pt = proof_text(inst, text)
    if pt is not None:
        with open(os.path.join(out_dir, "Proof", name + ".lean"), "w", encoding="utf-8", newline="\n") as f:
            f.write(pt)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=RTL_DIR, help="写到 <out>/Gen、<out>/Proof 和各个根文件 <out>/<根>.lean")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("-k", default="", help="只抽名字里含这个串的")
    ap.add_argument("--rtl-root", default=ROOT, help="RTL 文件相对这个目录找(默认仓库根)")
    a = ap.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    todo = [x for x in INSTANCES if a.k in x[0]]
    if a.list:
        for x in todo:
            print(x[0], x[2], x[3], x[4])
        return 0
    ycmd = yosys_cmd()
    if ycmd is None:
        print("SKIP: 没有 yosys(PATH 上没有,也没有 Python 包 yowasp-yosys:pip install yowasp-yosys)")
        return 2
    os.makedirs(os.path.join(a.out, "Gen"), exist_ok=True)
    os.makedirs(os.path.join(a.out, "Proof"), exist_ok=True)
    tmp = tempfile.mkdtemp(prefix="rtl_extract_")
    try:
        for inst in todo:
            extract_one(inst, a.out, ycmd, tmp, a.rtl_root)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    for root in ROOTS:
        with open(os.path.join(a.out, root + ".lean"), "w", encoding="utf-8", newline="\n") as f:
            f.write(root_text(root, INSTANCES))
    print("extract.py: %d 个参数组合 → %s" % (len(todo), a.out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
