#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_op_tb_coverage.py —— 算子注册表登记的 tb,导出工程里必须真的拿得到。

为什么有这个守卫(踩坑总账 §9.66):
  防的问题:导出工程的 `bash run_sim.sh all` **全绿**,却没验到模型的主算子
  (例:MobileNetV2 的 `convdw`,它几乎承担这个模型的全部算力)。机理:
    · 算子注册表(`gui/ops_builtin.json` → `export_project.TB_OF_OP`)登记了 tb 名
      (如 `convdw -> tb_convdw_fuse`、`depthwise -> tb_dw_acc`);
    · 导出器是在**仓库的 `tb/` 目录下遍历**、`if tb not in want_tb: continue`;
    · 台若**不在 `tb/` 下**(如 `src/operator/ops/convdw/tb/tb_convdw_fuse.v`、
      `src/operator/ops/dw/tb/tb_dw_acc.v` 这种单个 .v 文件);
    · ⇒ 那个循环只能过滤**存在的**,**看不见"想要却不存在的"** —— 于是无声少带。
  后果属于"**绿灯不代表验过**"那一族(和假探针、永远 SKIP 的死条目同类):
  用户看到 `run_sim.sh all` 全 PASS,会以为主算子验过了。

判据:`TB_OF_OP` 里登记的每个 tb 名,都必须在 `tb/<name>/` 真的存在 ——
  否则必须在下面 `KNOWN_NOT_EXPORTED` 里**写明理由**。不写就 FAIL。
  ☆这条也顺带防注册表打错字:写错一个台名,后果同样是"无声少带"。

为什么是"登记+理由"而不是直接放过:死条目 = 永绿灯(§9.40)——
  所以登记表里每一条都要有理由,而**新增的未登记缺失会红**。
"""
import io
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "gui"))
sys.path.insert(0, os.path.join(ROOT, "src", "operator", "top"))
sys.path.insert(0, os.path.join(ROOT, "models"))

#   ---- 已登记的"登记了但 tb/ 下没有" ----
#   每条都要写明:台在哪、为什么没搬到 tb/ 下、现在靠什么覆盖。
KNOWN_NOT_EXPORTED = {
    "tb_convdw_fuse":
        "台在 src/operator/ops/convdw/tb/tb_convdw_fuse.v(算子本地,单个 .v,不是 tb/<name>/ 目录)。"
        "它的 runner(run_convdw_e2e.sh / run_convdw_fuse.sh)**假设主仓库布局** —— "
        "`cd ../../..`、按相对路径引 operator/04_CONV_INT8、输出写 /tmp —— 按原样搬进导出树跑不起来。"
        "现在靠主仓库的 `bash tb/regress_more.sh`(convdw / convdw_e2e / dw_mac / dw_engine / dw_acc)覆盖。"
        "⚠ 未解决的后果:导出工程**验不了 convdw**,而 mobilenetv2 的算力几乎全在它上面。",
    "tb_dw_acc":
        "台在 src/operator/ops/dw/tb/tb_dw_acc.v,情况同 tb_convdw_fuse。"
        "今天没有模型的 DSE 结果会选中 depthwise(mobilenetv2 选的是 convdw),所以暂时不触发;"
        "⚠ 一旦有模型选 depthwise,导出工程同样验不了它。",
}


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    import export_project as E

    tbroot = os.path.join(ROOT, "tb")
    missing, ok_n = [], 0
    print("---- 算子注册表登记的 tb vs tb/ 下真的有 ----")
    for k in sorted(E.TB_OF_OP):
        for t in sorted(E.TB_OF_OP[k]):
            have = os.path.isdir(os.path.join(tbroot, t))
            if have:
                ok_n += 1
            else:
                missing.append((k, t))
            print("  %-10s %-22s %s" % (k, t, "在" if have else "★不在 tb/ 下"))
    for t in sorted(E.TB_COMMON):
        if not os.path.isdir(os.path.join(tbroot, t)):
            missing.append(("(公共)", t))
    print("  共 %d 个登记项,%d 个在位" % (ok_n + len(missing), ok_n))

    #   哪些模型会因此受影响(DSE 真的选到那个算子才算受影响)
    import json
    import glob
    import dse_to_build as d2b
    hit = []
    for f in sorted(glob.glob(os.path.join(ROOT, "models", "nets", "*.json"))):
        cfg = d2b.build_config(json.load(io.open(f, encoding="utf-8")))
        for k, t in missing:
            if cfg and k in (cfg.get("keys") or []):
                hit.append((os.path.basename(f)[:-5], k, t))
    if hit:
        print("\n---- 受影响的模型(DSE 选了它,而导出工程拿不到那个台)----")
        for m, k, t in hit:
            print("  %-16s key=%-10s 缺台 %s" % (m, k, t))

    bad = [(k, t) for k, t in missing if t not in KNOWN_NOT_EXPORTED]
    if missing:
        print("\n---- 登记在案的缺失 ----")
        for k, t in missing:
            why = KNOWN_NOT_EXPORTED.get(t)
            print("  %s %-22s %s" % ("OK  " if why else "★未登记", t, (why or "")[:300]))
    if bad:
        print("\n[FAIL] %d 个台**登记了但 tb/ 下没有,而且没有写理由**:" % len(bad))
        for k, t in bad:
            print("  - 算子 %s 的 %s" % (k, t))
        print("  ⇒ 后果是**无声少带**:导出器只过滤存在的,看不见想要却不存在的,")
        print("     于是 run_sim.sh all 全绿但那个算子根本没验(踩坑总账 §9.66)。")
        print("  ⇒ 要么把台搬成 tb/<name>/ 目录,要么在 KNOWN_NOT_EXPORTED 里写明理由。")
        return 1
    print("\n[PASS] 登记的 tb 要么在位,要么缺失已登记并写了理由")
    return 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
