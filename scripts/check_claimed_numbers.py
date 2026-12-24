#!/usr/bin/env python3
# -*- coding: utf-8 -*-
r"""check_claimed_numbers.py —— 文档/代码里引用的【标定误差数字】必须等于校验脚本现在真的印出来的值。

    python scripts/check_claimed_numbers.py          # 全查
    python scripts/check_claimed_numbers.py -v       # 连每个引用点一起列出来

为什么要有这个:校验脚本加了模型或改了标定后,它印的聚合误差会变(例如整模型平均误差
  3.6% -> 3.8%),而 `docs/Aivado-论文对齐.md`、`models/dse.py` 文件头、DSE 报告里写死的数字
  不会跟着变,也没有别的东西会报。数字一旦写进散文就没人回头核,本脚本把两边对起来。

判据(与仓库其他守卫一致,见 docs/踩坑总账-开发教训汇总.md §9.29):把漂移原样放回去,
  它必须报。三个负对照:
    ① 把某处文档里的 3.8% 改成 3.6% -> FAIL,指到那处引用,exit=1;
    ② 把 `CAL_CONV_BW` 19.1 改成 17.0(脚本印的误差变成 13.9%/4.6%)-> 20 处引用里 17 处报错,exit=1;
    ③ 把一条锚点的措辞改写掉 -> 报「这条锚点一次都没命中」,exit=1
       (**这一条最要紧**:否则改写措辞就能把守卫变成永绿灯,那比没有守卫更坏)。
  正常态 exit=0,**27 处**引用全对上。
  ⚠ 写完锚点要看**命中数**对不对:EN 锚点用 `% ?[,/] ?` 而不是 `%[,/] ?`,才能匹配
    「max 7.3% / mean 3.7%」(斜杠两边都有空格)这种写法。**"没报错"可能只是没看见。**

**它看不见什么**(守卫的盲区要写在守卫里,不然下一个人会高估它):
  - 只查下面 CLAIMS 里【登记过的锚点措辞】。改写措辞会让锚点找不到 -> 也报 FAIL(并提示是改写
    还是漂移),但**新写一句没登记的**它管不着;
  - 只查"聚合数字"(逐算子/整模型的 最大/平均,硬件成本的 平均/最大),**不查逐颗 bit 的 ±x%**
    那些散在散文里的值;
  - **不查** `docs/踩坑总账-开发教训汇总.md` 和 `docs/交接-*.md`:那是历史记录,写下时是对的就该
    保持原样,用现值去覆盖历史恰恰是这个仓库不允许的事;
  - 它只保证"文档 == 脚本",不保证"脚本 == 硅片"。后者靠 verify_calib / verify_hwcost 自己内嵌的
    板级实测数字,以及 `--check` 与报告文件的交叉核对。
"""
import argparse
import io
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PY = sys.executable

#   ---- 真相源:跑脚本,从它的输出里取聚合数字 ----
#   (指标名 -> 说明),值由下面 SOURCES 里的正则抓
METRICS = {
    "OP_MAX":      "逐算子 |误差| 最大",
    "OP_MEAN":     "逐算子 |误差| 平均",
    "NET_MAX":     "整模型 |误差| 最大",
    "NET_MEAN":    "整模型 |误差| 平均",
    "HW_OLD_MEAN": "硬件成本-现行式子 平均",
    "HW_OLD_MAX":  "硬件成本-现行式子 最大",
    "HW_NEW_MEAN": "硬件成本-分解模型 平均",
    "HW_NEW_MAX":  "硬件成本-分解模型 最大",
    #   项数也纳进来。它不是"标定误差",但漂移机理一模一样 ——
    #     写进散文(REPRODUCE.md、docs/README.md)就没人回头核。
    "N_CHECKS":    "离线自检项数",
    #   范围(§9.36:按"这个数字有没有真相源"划范围,别按"数字的种类"):
    #     下面这几个计数都有真相源、都散在文档里。台数分两份:regress_all.sh 的算子台
    #     和 regress_more.sh 的其余台,各自以脚本里的表为准。
    "N_OP_TB":     "regress_all.sh 里的算子台数",
    "N_MORE_TB":   "regress_more.sh 里的台数",
    "N_MANIFESTS": "部署清单份数",
    "N_MODELS":    "不同模型数(vgg16 两档算一个)",
    #   「recipe 和交付 bit 对上了几个模型」不等于清单份数:纯 PS 平台的 *_pso 清单没有自己的 net 规格,
    #     check_recipe_vs_deploy 跳过它们。这个数的真相源是那个脚本自己的汇总行。
    "N_RECIPE":    "check_recipe_vs_deploy 比对过的模型数",
    "N_OPS":       "gui/ops_builtin.json 注册的算子数",
    #   这个点数真相源里本来就在同一行打(`(%d 个算子×模型点)`),
    #     quickstart 与 dse.py 的文档字符串都在引它。
    "N_OP_POINTS": "逐算子标定的 算子×模型 点数",
    #   README / models/README 里的实测数:同一个数在几处出现时写法要一致(如 ResNet-20 的 ms/img 要等于工具印的值),
    #     qwen05b 的拍数要跟着当前模型走。两个都有真相源,纳进来。
    "QWEN_CYC":    "dse 对 qwen05b 层表(--objective table --ppl-tol 0.5,FP16)印的「一次推理」拍数",
    "MX_CAL_MAX":  "MX 算子权重流模型在 Qwen MXINT8 三段上的标定 |误差| 最大",
    "MX_HOLDOUT":  "MX 算子权重流模型对 MXFP4 gate/up 那次上板的留出误差",
    "R20_MS":      "ResNet-20 的板上实测(dse.MEASURED_LATENCY,ms/img)",
    "VGG_MS":      "VGG-16 64×32 INT4 的板上实测(dse.MEASURED_LATENCY,ms/img)",
}

SOURCES = [
    #   不要传 `--both`:那会先印一遍【未标定】的表(最大 423.2%),同样的汇总措辞出现两次,
    #     正则会抓到头一个。默认输出只有「逐算子标定后」那一张,锚点唯一。
    (["models/verify_calib.py"], [
        (r"== 逐算子标定后 ==.*?逐算子 \|误差\|:\s+最大 ([\d.]+)%\s+平均 ([\d.]+)%"
         r"\s+\((\d+) 个算子×模型点\)",
         ["OP_MAX", "OP_MEAN", "N_OP_POINTS"]),
        #   汇总行的措辞(整模型那张表拆成「已建模算子之和」+「整 token」两张,
        #     并且低覆盖率的模型不计入 —— 见 verify_calib 里 COV_MIN 的说明)。锚点跟着改。
        (r"== 逐算子标定后 ==.*?覆盖率>=\d+% 的 (\d+) 个模型:\|误差\| 最大 ([\d.]+)%\s+平均 ([\d.]+)%",
         ["NET_N", "NET_MAX", "NET_MEAN"]),
        (r"== 逐算子标定后 ==.*?已建模算子之和.*?-> \|误差\| 最大 ([\d.]+)%\s+平均 ([\d.]+)%",
         ["COV_MAX", "COV_MEAN"]),
        (r"MX 标定 \|误差\| 最大 ([\d.]+)%;留出\(MXFP4 gate/up\)([+-][\d.]+)%", ["MX_CAL_MAX", "MX_HOLDOUT"]),
    ]),
    #   ⚠ 这三条的真相源都是"脚本自己那张表",所以都加了 --list 专门把数打出来 ——
    #     守卫不该自己去 parse 别人的 shell 变量(那就是抄第二份)。
    (["scripts/check_operator_guards.py"], [
        (r"算子注册表:注册 (\d+) 个算子", ["N_OPS"]),
    ]),
    #   qwen05b 的层表带 objective = request(默认按一次请求选精度,会选 MXINT8);这个数是 FP16 整段过一遍,所以显式 --objective table,
    #     再把困惑度容许收到 0.5%(MXINT8 是 +0.74%,只剩 FP16;MX 有 8 行阵列,整段过一遍也是 MX 更快)。
    (["models/dse.py", "models/nets/qwen05b.json", "--brief", "--objective", "table", "--ppl-tol", "0.5"], [
        (r"一次推理\s+([\d,]+) 拍", ["QWEN_CYC"]),
    ]),
    (["models/dse.py", "models/nets/resnet20.json", "--brief"], [
        (r"板上实测\s+([\d.]+) ms/img", ["R20_MS"]),
    ]),
    (["models/dse.py", "models/nets/vgg16.json", "--brief"], [
        (r"板上实测\s+([\d.]+) ms/img", ["VGG_MS"]),
    ]),
    (["scripts/check_recipe_vs_deploy.py"], [
        (r"比了 (\d+) 个模型", ["N_RECIPE"]),
    ]),
    (["models/deploy/check_manifests.py"], [
        (r"(\d+) manifests / (\d+) distinct models", ["N_MANIFESTS", "N_MODELS"]),
    ]),
    (["scripts/check_all.py", "--list"], [
        (r"共 (\d+) 项", ["N_CHECKS"]),
    ]),
    (["models/verify_hwcost.py"], [
        (r"现行式子\s+\|误差\| 平均 ([\d.]+)%,最大 ([\d.]+)%", ["HW_OLD_MEAN", "HW_OLD_MAX"]),
        (r"分解模型\s+\|误差\| 平均 ([\d.]+)%,最大 ([\d.]+)%", ["HW_NEW_MEAN", "HW_NEW_MAX"]),
    ]),
]

#   两个回归入口是 shell 脚本,真相源用 `bash <脚本> --list` 的末行。
SOURCES_SH = [
    (["tb/regress_all.sh", "--list"], [(r"共 (\d+) 个算子台", ["N_OP_TB"])]),
    (["tb/regress_more.sh", "--list"], [(r"共 (\d+) 个台", ["N_MORE_TB"])]),
]

#   ---- 引用点:在这些文件里,凡是匹配到锚点的地方,捕获的数字必须等于真相源 ----
FILES = [
    "models/dse.py",
    "docs/DSE-逐算子标定.md",
    "docs/Aivado-论文对齐.md",
    "docs/TODO.md",
    "README.md",
    "models/README.md",
    "docs/README.md",
    "REPRODUCE.md",
    "scripts/README.md",
    #   FILES 不只是 .md —— 用户第一眼看到的是 CLI 的帮助和 quickstart 的结语,
    #     那两处照样在引数字(如 `aivado.py` 里的自检项数)。没有引用点的文件零命中即可,不报错。
    "aivado.py",
    "scripts/quickstart.py",
    "models/dse.py",
    "tb/README.md",
    "tb/regress_all.sh",
    "tb/regress_more.sh",
    "scripts/check_all.py",
]

#   (锚点正则, 该锚点按顺序捕获的指标, 这条锚点至少要在全仓库命中几次)
#   正文会跨行/带注释前缀(`#` `>` `|`),所以扫的是**规整过**的文本(见 normalize)。
CLAIMS = [
    (r"逐算子(?:误差)? 最大 ([\d.]+)% ?/ ?平均 ([\d.]+)%", ["OP_MAX", "OP_MEAN"], 1),
    (r"整模型 最大 ([\d.]+)% ?/ ?平均 ([\d.]+)%",           ["NET_MAX", "NET_MEAN"], 1),
    (r"逐算子 最大 ([\d.]+)%/平均 ([\d.]+)%",               ["OP_MAX", "OP_MEAN"], 1),
    (r"整模型 最大 ([\d.]+)%/平均 ([\d.]+)%",               ["NET_MAX", "NET_MEAN"], 1),
    (r"逐算子≤([\d.]+)%/均([\d.]+)%",                       ["OP_MAX", "OP_MEAN"], 1),
    (r"整模型≤([\d.]+)%/均([\d.]+)%",                       ["NET_MAX", "NET_MEAN"], 1),
    (r"per-operator (?:\|error\| )?max ([\d.]+)% ?[,/] ?mean ([\d.]+)%", ["OP_MAX", "OP_MEAN"], 1),
    (r"whole-model (?:\|error\| )?max ([\d.]+)% ?[,/] ?mean ([\d.]+)%", ["NET_MAX", "NET_MEAN"], 1),
    #   硬件成本:同一行里两套数字并排,只能靠"总计(12 颗 bit)"这种行首锚点区分
    (r"总计\(12 颗 bit\)\*\* \| 平均 ([\d.]+)% / 最大 ([\d.]+)% \| \*\*平均 ([\d.]+)% / 最大 ([\d.]+)%",
     ["HW_OLD_MEAN", "HW_OLD_MAX", "HW_NEW_MEAN", "HW_NEW_MAX"], 1),
    (r"mean ([\d.]+)% / max ([\d.]+)% over 12 bitstreams", ["HW_NEW_MEAN", "HW_NEW_MAX"], 1),
    #   计数类(锚点必须够独特:`(\d+) 个模型` 之类**不能用** —— 论文对齐里还有
    #   「5 个模型」(标定过的)和「7 个模型」(某个里程碑),那是**不同的事实**;
    #   同理「跑全部 8 个模型规格」的真相源是 models/nets/(10 份里跑 8 个),不是清单数。
    (r"(\d+) operator testbenches",                          ["N_OP_TB"], 1),
    (r"(\d+) 个算子台全跑",                                  ["N_OP_TB"], 1),
    (r"(\d+) benches, ~[\d.]+ (?:s|min)",                    ["N_MORE_TB"], 1),
    (r"另外 (\d+) 个台",                                     ["N_MORE_TB"], 1),
    (r"别处那 (\d+) 个台",                                   ["N_MORE_TB"], 1),
    (r"还有 (\d+) 个台在别处",                               ["N_MORE_TB"], 1),
    (r"另有 (\d+) 个台在别处",                               ["N_MORE_TB"], 2),
    (r"\((\d+) models, board-verified\)",                    ["N_MODELS"], 1),
    (r"Deployment — (\d+) models on real silicon",           ["N_MODELS"], 1),
    (r"(\d+) 个模型现已全部对上",                            ["N_RECIPE"], 1),
    (r"(\d+) 个部署清单",                                    ["N_MANIFESTS"], 1),
    #   2026-12-18:四条锚点随旧稿的论文对照(docs/archive/Aivado-论文对齐-旧稿-2026-09.md,不再扫)一起撤掉:
    #     「12 颗 bit 平均 … / 最大 …」「all N operator co-verification testbenches pass」「N models board-verified on ZCU102」「注册 N 个算子」。
    #     这四个量在别的文件里各自还有锚点(HW_NEW_* 的总计行、N_OP_TB 的 operator testbenches、N_MODELS 的 README 两处);N_OPS 现在没有引用点。
    #   自检项数:两处文档各一次
    (r"(\d+) checks: doc links",                            ["N_CHECKS"], 1),
    (r"(\d+) 项离线自检",                                   ["N_CHECKS"], 1),
    #   FILES 含 aivado.py / scripts/quickstart.py;锚点措辞要和这两个文件对得上,
    #     否则扫了也是零命中。「扩面 ≠ 生效」:扩完必须确认真的有命中,否则又是一个永绿灯。
    (r"(\d+) 个算子×模型点",                                ["N_OP_POINTS"], 2),
    (r"逐算子误差 最大 ([\d.]+)% / 平均 ([\d.]+)%",         ["OP_MAX", "OP_MEAN"], 1),
    (r"\|误差\| 最大 ([\d.]+)% / 平均 ([\d.]+)%,细节",    ["OP_MAX", "OP_MEAN"], 1),
    #   见 METRICS 里 QWEN_CYC / R20_MS 的说明
    (r"qwen05b\.json --objective table --ppl-tol 0\.5` prints ([\d,]+) cycles", ["QWEN_CYC"], 1),
    (r"MX 标定误差最大 ([\d.]+)%,MXFP4 留出 ([+-][\d.]+)%", ["MX_CAL_MAX", "MX_HOLDOUT"], 1),
    (r"MX calibration max ([\d.]+)%, MXFP4 holdout ([+-][\d.]+)%", ["MX_CAL_MAX", "MX_HOLDOUT"], 1),
    #   README 的「论文的七个工作负载」表(中英各一张)里这两行,要等于 dse 印的板上实测。`0?` 吃掉表里补的尾零(3.90 对 %g 的 3.9)。
    #     更早配置的那张表(1.08 / 8.38 等)是历史数字,不再跟工具对。
    (r"ResNet-20 \(CIFAR-100\) \| `resnet20` \| 32×32, INT8 per tensor \| ([\d.]+?)0? ms / image", ["R20_MS"], 1),
    (r"ResNet-20\(CIFAR-100\) \| `resnet20` \| 32×32,逐张量 INT8 \| ([\d.]+?)0? ms / 张", ["R20_MS"], 1),
    (r"VGG-16 \(CIFAR-100\) \| `vgg16` \| 64×32, INT4 \| ([\d.]+?)0? ms / image", ["VGG_MS"], 1),
    (r"VGG-16\(CIFAR-100\) \| `vgg16` \| 64×32,INT4 \| ([\d.]+?)0? ms / 张", ["VGG_MS"], 1),
]


def normalize(text):
    """把多行正文规整成一行,好让跨行/带前缀的引用也能被同一条锚点抓到。
    只去掉行首的注释/引用符号和换行,不动数字本身。"""
    out = []
    for line in text.split("\n"):
        out.append(re.sub(r"^\s*(?:#+|>+|//)\s*", "", line))
    return re.sub(r"[ \t]+", " ", " ".join(out))


def truth():
    """跑真相源脚本,取出聚合数字。返回 {指标: 字符串值}。"""
    got = {}
    for cmd, pats in [(["__py__"] + c, p) for c, p in SOURCES] + \
                     [(["__sh__"] + c, p) for c, p in SOURCES_SH]:
        how, cmd = cmd[0], cmd[1:]
        argv = ([PY] + cmd) if how == "__py__" else (["bash"] + cmd)
        #   AIVADO_LANG=zh:锚点是中文措辞(比如 check_all --list 的「共 N 项」),用户环境里设了英文也照样按中文取
        r = subprocess.run(argv, cwd=ROOT, capture_output=True, text=True,
                           encoding="utf-8", errors="replace", env=dict(os.environ, AIVADO_LANG="zh"))
        #   公开发行版(有 docs/NOT-IN-RELEASE.txt)不带实验数据:真相源自己报 SKIP(退出码 2)时,这一项也只能 SKIP。
        if r.returncode == 2 and os.path.isfile(os.path.join(ROOT, "docs", "NOT-IN-RELEASE.txt")):
            print("  SKIP: %s needs experiment data that is not part of this release" % " ".join(cmd))
            return "skip"
        if r.returncode != 0:
            print("  ★真相源跑不起来: %s\n%s" % (" ".join(cmd), (r.stderr or "")[-600:]))
            return None
        for pat, keys in pats:
            m = re.search(pat, r.stdout, re.S)
            if not m:
                print("  ★在 %s 的输出里找不到锚点 %r" % (" ".join(cmd), pat))
                print("    -> 脚本的汇总行改了措辞?把本文件 SOURCES 里的正则一起改。")
                return None
            for k, v in zip(keys, m.groups()):
                got[k] = v
    return got


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="文档引用的标定数字 == 脚本现在印的值")
    ap.add_argument("-v", "--verbose", action="store_true", help="把每个引用点都列出来")
    a = ap.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

    print("=== 真相源(跑脚本取值)===")
    ref = truth()
    if ref == "skip":
        return 2
    if ref is None:
        return 1
    for k in METRICS:
        #   计数类不是百分比(N_*),别在汇总表里也给它加 %
        print("  %-12s %-22s %s%s" % (k, METRICS[k], ref[k],
                                      "" if k.startswith("N_") else "%"))

    bad = []
    hits = {c[0]: 0 for c in CLAIMS}
    n_cite = 0
    print("\n=== 引用点 ===")
    for rel in FILES:
        p = os.path.join(ROOT, rel)
        if not os.path.exists(p):
            continue
        norm = normalize(io.open(p, encoding="utf-8", errors="replace").read())
        for pat, keys, _least in CLAIMS:
            for m in re.finditer(pat, norm):
                n_cite += 1
                hits[pat] += 1
                okv = [ref[k] for k in keys]
                gotv = list(m.groups())
                ok = okv == gotv
                if not ok:
                    bad.append((rel, m.group(0), keys, gotv, okv))
                if a.verbose or not ok:
                    print("  %-4s %-26s %s" % ("OK" if ok else "★错", rel, m.group(0)[:110]))
    print("  共 %d 处引用,%d 处对不上" % (n_cite, len(bad)))

    #   锚点一条都没命中 = 措辞被改写了(或那句话被删了),守卫就成了永绿灯 -> 也算失败
    dead = [pat for pat, keys, least in CLAIMS if hits[pat] < least]
    #   公开发行版(有 docs/NOT-IN-RELEASE.txt,见 scripts/public_release/)不带开发记录:只写在那些记录里的句子
    #   在发行版里自然一次都命中不了。这种树上只列出来,不算失败;内部仓库没有那个文件,判据不变。
    if dead and os.path.isfile(os.path.join(ROOT, "docs", "NOT-IN-RELEASE.txt")):
        print("\n这棵树是公开发行版:下面 %d 条锚点所在的句子写在没带出来的开发记录里,不算失败:" % len(dead))
        for pat in dead:
            print("    %r" % pat)
        dead = []
    if dead:
        print("\n★下面这些锚点在全仓库一次都没命中(引用被改写/删掉了?):")
        for pat in dead:
            print("    %r" % pat)
        print("  -> 若是**有意改写措辞**,把本文件 CLAIMS 里的正则跟着改;")
        print("     若是**那句话被删了**,把这条锚点从 CLAIMS 里删掉。不改的话这条锚点就是个空转的灯。")

    if bad:
        print("\n★对不上的引用(文档写的 vs 脚本现在印的):")
        for rel, snip, keys, gotv, okv in bad:
            print("    %s" % rel)
            print("      文档: %s" % snip[:140])
            #   计数类(N_* 那几个)不是百分比,别给它加 % —— 提示本身也不能误导人
            print("      应为: %s" % ", ".join(
                "%s=%s%s" % (k, v, "" if k.startswith("N_") else "%")
                for k, v in zip(keys, okv)))
        print("  -> 脚本才是真相源。改文档,别改脚本去迁就文档。")

    if bad or dead:
        print("\nFAIL")
        return 1
    print("\nPASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
