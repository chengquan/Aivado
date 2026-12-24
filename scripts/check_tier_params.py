#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_tier_params.py —— 算子树里,档位(Tout / Tin / 各组的 *_TOUT、*_AXI_DAT_WIDTH 等)只能从顶层往下用参数传。

为什么有这个守卫(改进清单 E6 / §22 第 5 条):
  档位有两种来源:全局宏(`Tout、`base_Tin、`MATRIX_TOUT … 由各组的 *_defines.vh 按构建宏定义)和实例参数。
  每个模块的参数默认值写的是宏(parameter TOUT = `Tout),父模块例化时**没传**这个参数,子模块就悄悄拿宏的值 ——
  而同一个宏在不同组的头文件里定义得不一样,谁后编译谁生效。父模块的参数说 32、子模块按宏跑 16,编译不报错。

判据:src/operator 下(tb 和 src/operator/top/ 除外)的每一处例化,被例化的模块只要有「档位参数」,例化时就必须显式传
  (.NAME(...)),值从父模块自己的参数来。档位参数有两种:
    ① 默认值里带档位宏的参数(parameter MATRIX_TOUT = `Tout);
    ② 名字本身就是档位名的参数(TOUT、TIN、*_TOUT、*_TIN、*_TOUT_FOR_AXI),不管默认值写的是什么 ——
       默认值是字面量(parameter TOUT = 16)时,漏传的后果一样:父模块说 32、子模块悄悄按 16 跑。
       例外:默认值由同一模块的另一个参数算出来的(LOG2_TOUT = $clog2(TOUT)、S_TIN = TOUT),跟着那个参数走,不用单独传。
  顶层(src/operator/top/,含 gen_acc_top.py 生成的平铺顶层)是构建层,宏在那里定值,允许用默认。
  参数默认值本身不算违规 —— 只要没人依赖它,它就不起作用。

  ②是 2026-12-21 加的:算子树重构后各模块的 TOUT / TIN 默认值从宏改成了字面量,只有①的话这些参数全都不在检查范围里
  (当时只剩 5 个模块在查),下面这条负对照也就不成立了。见 docs/性能优化与问题定位-台账.md 第 2 节 2026-12-21。

负对照(每次运行都在内存里做一遍,不成立就 FAIL):把 gemm_shell 例化 gemm_ctrl_top 时的 .TOUT(TOUT) 删掉 -> 必须点名报出;
  真实文件不动。

退出码:0 = 没有依赖宏默认值的例化;1 = 有。
"""
import glob
import io
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OP = os.path.join(ROOT, "src", "operator")
# 档位宏:全局的 Tout / Tin 一族,以及各组从它们派生的 *_TOUT* / *_TIN* / *AXI_DAT_WIDTH*
TIER = re.compile(r"`(Tout|Tin|base_Tin|log2_Tout|log2_Tin|\w*TOUT\w*|\w*TIN\w*|\w*AXI_DAT_WIDTH\w*)\b")


def _files():
    for f in glob.glob(os.path.join(OP, "**", "*.v"), recursive=True):
        rel = os.path.relpath(f, ROOT).replace(os.sep, "/")
        if "/tb/" in rel or os.path.basename(rel).startswith("tb_"):
            continue
        yield rel, re.sub(r"//[^\n]*", "", io.open(f, encoding="utf-8", errors="replace").read())


# ② 名字本身是档位名的参数
TIER_NAME = re.compile(r"^(?:\w+_)?(?:TOUT|TIN)(?:_FOR_AXI)?$")
_PARAM = re.compile(r"(\w+)\s*=\s*([^,]*)")


def tier_params(header):
    """一个模块参数表里的档位参数:默认值带档位宏的,和名字是档位名、默认值又不是从同模块别的参数算出来的。"""
    decl = [(pm.group(1), pm.group(2)) for pm in _PARAM.finditer(header)]
    names = [n for n, _ in decl]
    out = []
    for n, d in decl:
        if TIER.search(d):
            out.append(n)
        elif TIER_NAME.match(n) and not any(re.search(r"\b" + re.escape(o) + r"\b", d) for o in names if o != n):
            out.append(n)
    return out


def scan(src):
    """src = {相对路径: 去掉行注释的源码}。返回 (有档位参数的模块 {名字: [参数]}, 违规 [(文件, 模块, 实例名, [漏传的参数])])。"""
    mods = {}
    for rel, s in src.items():
        for m in re.finditer(r"\bmodule\s+(\w+)\s*#\s*\((.*?)\)\s*\(", s, re.S):
            ps = tier_params(m.group(2))
            if ps:
                mods[m.group(1)] = ps
    bad = []
    for rel, s in src.items():
        if rel.startswith("src/operator/top/"):
            continue
        for mod, ps in mods.items():
            # 模块名后面必须到词尾:否则 pool_wdma 会把信号 pool_wdma_done( 当成一处例化
            for m in re.finditer(r"\b" + mod + r"\b\s*(#\s*\((.*?)\))?\s*(\w+)\s*\(", s, re.S):
                if s[max(0, m.start() - 8):m.start()].strip().endswith("module"):
                    continue
                over = m.group(2) or ""
                if over and "." not in over:      # 按位置传:不查(本仓库没有这种写法)
                    continue
                miss = [p for p in ps if not re.search(r"\." + p + r"\s*\(", over)]
                if miss:
                    bad.append((rel, mod, m.group(3), miss))
    return mods, bad


NEG_FILE = "src/operator/ops/gemm/gemm_shell.v"
NEG_RE = re.compile(r"(gemm_ctrl_top\s*#\s*\()\s*\.TOUT\s*\(\s*TOUT\s*\)\s*,\s*")


def negative_control(src, bad):
    """在内存里删掉 gemm_shell 里 gemm_ctrl_top 的 .TOUT(TOUT),检查必须把这一处报出来。返回 (成立?, 说明)。
    bad = 真实的树扫出来的违规:这一处在真实的树里已经漏传时(那就是一条违规,已经报了),负对照无从再做,算成立。"""
    is_hit = lambda b: b[0] == NEG_FILE and b[1] == "gemm_ctrl_top" and "TOUT" in b[3]
    what = "删掉 gemm_shell 里 gemm_ctrl_top 的 .TOUT(TOUT)"
    if NEG_FILE not in src:
        return False, "找不到 %s" % NEG_FILE
    mutated, n = NEG_RE.subn(r"\1", src[NEG_FILE], count=1)
    if n != 1:
        if any(is_hit(b) for b in bad):
            return True, what + ";这棵树里这一处本来就没传,上面已经报了"
        return False, "%s 里找不到 gemm_ctrl_top #(.TOUT(TOUT), ...)(例化的写法变了,负对照要跟着改)" % NEG_FILE
    trial = dict(src)
    trial[NEG_FILE] = mutated
    return any(is_hit(b) for b in scan(trial)[1]), what


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    src = dict(_files())
    mods, bad = scan(src)
    n_inst = sum(len(ps) for ps in mods.values())
    print("有档位参数的模块 %d 个(档位参数共 %d 个);算子树里漏传档位参数的例化 %d 处" % (len(mods), n_inst, len(bad)))
    for rel, mod, inst, miss in bad:
        print("  ★%s: %s %s 没传 %s(会拿默认值)" % (rel, mod, inst, ", ".join(miss)))
    ok, what = negative_control(src, bad)
    print("负对照(%s):%s" % (what, "报出来了" if ok else "★没有报出来"))
    if bad or not ok:
        print("FAIL")
        return 1
    print("PASS")
    return 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
