#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_cosim_coverage.py —— 交付清单的每个算子实例,它的档 / 模式在冻结提交上协同仿真过没有(改进清单第 67 条)。

    python scripts/check_cosim_coverage.py        # check_all 的 cosim-coverage

① models/cosim_coverage.json 能从冻结回归记录(docs/rtl-cleanup/2026-12-10-frozen-regression-2.csv)和 tag frozen-1210 上的
   scripts/frozen_regress.py、外加补缺口的记录(...-frozen-regression-2-gaps.csv,本仓库作业表的 gap / gap_elem 两条线,
   也在 frozen-1210 的树上跑)逐字重新生成(models/cosim_coverage.py);
② 28 份交付清单(scripts/check_contracts.manifests(),入库的保证合同 models/contracts/<清单>.json 的 cosim 一节,
   check_contracts 已经保证它能从清单重现):逐份印出每个实例的状态;没协同仿真过的实例**全部列出**。
   KNOWN 里登记过的(带原因、最近的组合)照列不算失败;新出现的、或者登记了却已经仿真过的(登记过时)算失败 ——
   这样一个新的 DSE 档或新的交付清单落到没仿真过的组合上,这一项就红,要么补仿真,要么在这里登记、写进文档。
③ 反向对照:把 ResNet-50 的权重缓存从 1 MB 改成 256 KB、把 Qwen 的 MX 格式掩码改成 MXFP8(0x1180),都必须报 NOT co-simulated;
   表里去掉补缺口的记录(只用 498 个作业),第 67 条补上的 4 个组合必须重新报 NOT co-simulated、并且正好是那 4 个
   (2026-12-10 cosim-gaps:原来的「1 MB → 512 KB」现在已经仿真过 —— vgg16 的 64×32 INT4 512 KB 补上了 —— 改成 256 KB)。
"""
import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "models"))
sys.path.insert(0, os.path.join(ROOT, "scripts"))

#   已知的、照实登记的例外:实例标签 → 原因(docs/rtl-cleanup/2026-12-10-assure-tiers.md §6)。清单名按 check_contracts 的名字。
KNOWN = {}
#   2026-12-10(cosim-gaps,改进清单第 67 条):原来登记的 4 个组合 —— resnet20 的 32×32 INT8 rd512 64 KB、vgg16 / vgg16_t32 的
#   64×32 INT4 rd512 512 KB、GPT-2 / Gemma-3 的 elem gelu_new、mx_selftest_f6 的 MX 8 行 512 两路 0x1880 —— 都补了作业
#   (scripts/frozen_regress.py 的 gap / gap_elem 两条线,在 frozen-1210 的树上跑,全过),登记撤掉。
#   GAP_CLOSED:这 4 个组合(③ 的反向对照:去掉补缺口的记录,它们必须重新报出来,而且只报它们)。
GAP_CLOSED = {
    "convint8 tin=32 tout=32 wt_fmt=int8 wt_port=512 wt_buf_bytes=65536": "resnet20, resnet20_pc",   # resnet20_pc(12-15)的合同按 resnet20 的规格走 generate
    "convint8 tin=64 tout=32 wt_fmt=int4 wt_port=512 wt_buf_bytes=524288": "vgg16, vgg16_t32",
    "elem.elem tout=16 lut=gelu_new vla=0": "gemma3_270m, gemma3_270m_mx, gpt2_small, gpt2_small_mx",
    "mx rows=8 rd_dw=512 rd_path=2path fmt_set=0x1880 kmax=8192": "mx_selftest_f6",
}


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    import check_contracts as cc
    import cosim_coverage as cv
    bad = []
    #   这张表是照冻结提交(tag)上的作业清单重算的。没有那个 tag 的树(公开发行版不带历史;浅 clone)算不了:
    #   报 SKIP(退出码 2),不算通过也不算失败。
    import subprocess
    if subprocess.run(["git", "-C", ROOT, "rev-parse", "-q", "--verify", cv.FROZEN_TAG + "^{commit}"],
                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode != 0:
        print("SKIP:这棵树里没有 tag %s(冻结提交 %s),覆盖表没法重算;入库的那份 %s 没有动"
              % (cv.FROZEN_TAG, cv.FROZEN_COMMIT[:8], cv.TABLE_REL))
        return 2
    #   ①
    new = cv.to_json(cv.build_table())
    old = open(os.path.join(ROOT, cv.TABLE_REL), encoding="utf-8").read().replace("\r\n", "\n")
    t = json.loads(new)
    print("① %s:%d 个(算子实例, 档 / 模式)组合,来自 %d 个作业的记录(%s,冻结提交 %s);重新生成%s" % (
        cv.TABLE_REL, len(t["combos"]), t["source"]["jobs_in_record"], t["source"]["record"], t["frozen"]["commit"][:8],
        "逐字相同" if new == old else "不一样"))
    g = t.get("gap_record") or {}
    print("   补缺口的记录 %s:%d 个作业(%s)" % (g.get("record", "-"), g.get("jobs_in_record", 0), g.get("job_list", "-")))
    if new != old:
        bad.append("models/cosim_coverage.json 和重新生成的不一样:python models/cosim_coverage.py --write")
    #   ②
    seen = {}
    n = ninst = 0
    print("② 交付清单")
    for name, spec, _why in cc.manifests():
        if spec is None:
            continue
        n += 1
        c = json.load(open(os.path.join(cc.OUT, name + ".json"), encoding="utf-8"))
        cs = c["cosim"]
        ninst += len(cs["instances"])
        ok = sum(1 for it in cs["instances"] if it["status"] == "co-simulated")
        print("   %-20s %d/%d 个实例协同仿真过%s" % (name, ok, len(cs["instances"]),
                                             "" if cs["all_cosimulated"] else ";没有:" + "; ".join(cs["not_cosimulated"])))
        for lab in cs["not_cosimulated"]:
            seen.setdefault(lab, []).append(name)
    print("   %d 份清单、%d 个算子实例;没协同仿真过的组合 %d 个(%d 份清单):" % (
        n, ninst, len(seen), len({m for v in seen.values() for m in v})))
    for lab, ms in sorted(seen.items()):
        k = KNOWN.get(lab)
        print("   %s %s\n      清单:%s\n      %s" % ("已登记" if k else "★未登记", lab, ", ".join(ms),
                                                 k[1] if k else "新的例外:补协同仿真,或者在 KNOWN 里登记原因并写进文档"))
        if not k:
            bad.append("没协同仿真过、也没登记:%s(%s)" % (lab, ", ".join(ms)))
        elif k[0] != ", ".join(ms):
            bad.append("登记的清单和现在的不一样:%s 登记 %s,现在 %s" % (lab, k[0], ", ".join(ms)))
    for lab in sorted(set(KNOWN) - set(seen)):
        bad.append("登记过时(已经协同仿真过,或者没有清单再用它):%s" % lab)
    #   ③
    r50 = json.load(open(os.path.join(cc.OUT, "resnet50.json"), encoding="utf-8"))
    d = json.loads(json.dumps(r50["design"]))
    d["conv_wt_buf_bytes"] = {"convint8": 262144}
    s1 = cv.status(d, r50["inputs"]["defines"])
    qw = json.load(open(os.path.join(cc.OUT, "qwen05b_mx.json"), encoding="utf-8"))
    s2 = cv.status(qw["design"], [x for x in qw["inputs"]["defines"] if not x.startswith("MX_WT_FMT_SET")] +
                   ["MX_WT_FMT_SET=16'h1180"])
    #   去掉补缺口的记录:每份清单按只有 498 个作业的表重算,没仿真过的组合必须正好是 GAP_CLOSED(清单也对得上)
    t0 = cv.build_table(include_gaps=False)
    back = {}
    for name, spec, _why in cc.manifests():
        if spec is None:
            continue
        c = json.load(open(os.path.join(cc.OUT, name + ".json"), encoding="utf-8"))
        for lab in cv.status(c["design"], c["inputs"]["defines"], table=t0)["not_cosimulated"]:
            back.setdefault(lab, []).append(name)
    back = {k: ", ".join(v) for k, v in back.items()}
    neg = [(r50["cosim"]["all_cosimulated"] and not s1["all_cosimulated"], "ResNet-50 权重缓存 1 MB → 256 KB"),
           (qw["cosim"]["all_cosimulated"] and not s2["all_cosimulated"], "Qwen MX 掩码 0x1080 → 0x1180(MXFP8)"),
           (back == GAP_CLOSED, "去掉补缺口的记录(%d 个组合重新报出:%s)" % (len(back), "; ".join(sorted(back)) or "-"))]
    for caught, what in neg:
        print("③ 反向对照 %s:%s" % (what, "报 NOT co-simulated" if caught else "没报"))
        if not caught:
            bad.append("反向对照没报:" + what)
    for b in bad:
        print("  ★" + b)
    print("FAIL (%d)" % len(bad) if bad else
          "PASS:%d 份清单、%d 个实例;没协同仿真过的 %d 个组合%s" % (n, ninst, len(seen),
                                                         "都登记了原因(上面照列)" if seen else ",0 个例外"))
    return 1 if bad else 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
