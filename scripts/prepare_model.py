#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""prepare_model.py —— 上板之前,一个模型还差什么:bit、固件、权重各在不在,不在的话用哪条命令生成、大约多久。

    python aivado.py prepare <model>          一个模型的清单逐项核对,缺的给出生成命令
    python aivado.py prepare --all            全部清单各一行
    python aivado.py prepare <model> --json   机器可读(--all --json 也可以)

它只核对、只打印命令,不替你执行:bit 要建一两个小时,权重要原始模型,都不该被一条「准备」命令悄悄触发。

一个模型(prepare <model>)的结论有三种,对应退出码(--all 是列清单:只要清单都读得出来就是 0,有清单坏了才是 2):
    0  文件都在盘上。板上烧好这颗 bit 就可以 deploy。
    1  还差东西。每一样都列出:缺了它能不能照样 deploy(有的有条件可以)、用哪条命令补、大约多久。
    2  清单本身有问题(不是 JSON、不是部署清单、缺必需的字段),或者命令用法不对。

bit 和权重的两个「有条件」:
    bit      deploy 不烧 bit。盘上没有这个文件时,只有板上已经烧着这一颗才能跑;否则先建(或从别处取来)再烧。
    大权重   清单里标了 skippable 的权重灌进板上的 DDR 之后一直在。盘上没有这个文件时,只有板上已经灌过才能跑
             (deploy 加 --skip-weights);否则要先生成、灌一次。
"""
#   部署清单 models/deploy/<model>.json 记着 bit 是哪颗、怎么建(bit_build)、怎么烧(bit_program)、固件怎么编
#   (firmware_build)和它的 md5、权重怎么打包(blob_build)、第一次怎么灌(first_time);这里把它们一次核对完。
#   清单先过格式检查(缺必需字段、其实是一张层表,都是退出码 2);结论按上面三种;`doctor` 第 ⑤ 项用这里的
#   summary(),和 `prepare --all` 同一个判据;`deploy --check` 的 --prog / --cap 也在这里核对
#   (aivado.py 的 deploy() 调 report() 时把它们传进来)。
import hashlib
import io
import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEPLOY = os.path.join(ROOT, "models", "deploy")
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from aivado_i18n import T  # noqa: E402  中英输出(默认中文;AIVADO_LANG=en 出英文)

_HELP_EN = """prepare_model.py -- before running a model on the board: are its bit, firmware and weights there,
and if not, which command generates each of them and roughly how long that takes.

    python aivado.py prepare <model>          check one model's manifest item by item, with the command for anything missing
    python aivado.py prepare --all            one line per manifest
    python aivado.py prepare <model> --json   machine-readable (--all --json works too)

It only checks and prints commands; it runs nothing: a bitstream takes an hour or two to build and weights need the
original model, so neither should be triggered silently by a "prepare" command.

Three outcomes for one model (prepare <model>), and their exit codes (--all is a listing: 0 as long as every
manifest can be read, 2 if one is broken):
    0  every file is on disk. Program this bit on the board and deploy.
    1  something is missing. Each item says whether deploy can still run without it (some can, conditionally),
       which command produces it, and roughly how long that takes.
    2  the manifest itself is wrong (not JSON, not a deployment manifest, a required field is missing), or a usage error.

The two conditional cases:
    bit            deploy does not program the bit. Without the file on disk it only works if the board already runs
                   this very bit; otherwise build it (or fetch it) and program it first.
    large weights  weights marked skippable stay in the board's DDR once loaded. Without the file on disk it only works
                   if the board already holds them (deploy --skip-weights); otherwise generate them and load them once.
"""

#   出一颗 bit 要多久:全仓库只留这一种说法(README、doctor、quickstart、docs/从自己的模型到板上.md 都引这一句)。
#   依据:开发机实测(Vivado 2025.2,28 核 / 64 GB),不带 depthwise 的 CNN bit 64 分钟,LLM / DeiT 的 87 ~ 104 分钟,
#   带 depthwise 的约 2 小时 20 分钟;纯 PS 平台的四颗 CNN bit(build_cnn_pso_*.tcl,两颗并行跑):p32f 82、p32 92、pdw 85、
#   p64(64×32 + 1 MB)125 分钟,都在这个区间里。「4 ~ 8 小时」是别的机器上的记录。
BIT_TIME = T("一颗 bit 约 1 ~ 2.5 小时(开发机实测:Vivado 2025.2,28 核);换机器可能到 4 ~ 8 小时",
             "about 1-2.5 h per bitstream (measured on the developers' machine: Vivado 2025.2, 28 cores); may take 4-8 h elsewhere")
FW_TIME = T("几秒到十几秒(WSL 里的裸机工具链)", "a few seconds (bare-metal toolchain in WSL)")
#   出 bit 的两条路各管什么(同上,只留这一种说法)。
BIT_ROUTES = T(
    "出 bit 有两条路:`python aivado.py build <模型>` 用仓库里的构建脚本(fpga/zcu102_*/build_*.tcl)建仓库里某个模型的 bit,"
    "部署清单认的是这一颗;导出工程里的 `bash fpga/zcu102/scripts/run_stage2.sh` 建的是那个导出工程自己的 bit"
    "(你裁剪 / 改过的 SoC),它没有现成的部署清单。",
    "There are two ways to get a bitstream: `python aivado.py build <model>` uses the repo's build scripts "
    "(fpga/zcu102_*/build_*.tcl) to build the bit of a model in this repo -- the one the deployment manifests expect; "
    "`bash fpga/zcu102/scripts/run_stage2.sh` inside an exported project builds that project's own bit "
    "(the SoC you tailored), which has no ready-made deployment manifest.")

#   一份部署清单至少要有这些字段:runcap.ps1 没有它们就跑不了(prog / go / until / port / baud),bit 是「板上该是哪一颗」。
REQUIRED = ("bit", "prog", "go", "until", "port", "baud")


class ManifestError(SystemExit):
    """清单本身有问题。继承 SystemExit:aivado.py 的 deploy 直接调 check() / report(),那里不接异常,
    让它带着一两行说明、以退出码 2 结束,而不是一屏 traceback。"""

    def __init__(self, msg):
        SystemExit.__init__(self, 2)
        self.msg = msg


def _fail(man_path, why):
    rel = man_path
    try:
        rel = os.path.relpath(man_path, ROOT).replace("\\", "/")
        if rel.startswith(".."):
            rel = man_path
    except ValueError:
        pass
    msg = T("清单有问题:%s\n  %s\n  部署清单的样子见 models/deploy/ 下任何一份(例如 models/deploy/resnet20.json);"
            "必须有的字段:%s。",
            "manifest problem: %s\n  %s\n  see any file under models/deploy/ for what a deployment manifest looks like "
            "(e.g. models/deploy/resnet20.json); required fields: %s.") % (rel, why, ", ".join(REQUIRED))
    print(msg, file=sys.stderr)
    raise ManifestError(msg)


def load_manifest(man_path):
    """读一份部署清单并做格式检查;有问题就印一两行说明并以退出码 2 结束(ManifestError)。"""
    #   读文件走各子命令共用的入口(scripts/aivado_io.py:不存在 / 是目录 / 空文件 / 写坏的 JSON / BOM / UTF-16 / 最外层不是对象,
    #   每种一两句话)。这里只负责把它包成「清单有问题」、退出码 2。
    import aivado_io
    try:
        m = aivado_io.read_json(man_path, T("部署清单", "deployment manifest"))
    except aivado_io.UserError as e:
        _fail(man_path, e.message.replace("\n", "\n  "))
    if isinstance(m.get("layers"), list) and "prog" not in m:
        if "family" in m:
            _fail(man_path, T("这是一份固件规格(models/fw_specs/ 的格式),不是部署清单。从规格生成清单:python aivado.py new cnn <规格> --weights <npz> --name <名字>",
                              "this is a firmware spec (the models/fw_specs/ format), not a deployment manifest. "
                              "To make a manifest from a spec: python aivado.py new cnn <spec> --weights <npz> --name <name>"))
        _fail(man_path, T("这是一张层表(models/nets/ 的格式),不是部署清单。层表给 dse / generate / build 用;"
                          "上板要的清单在 models/deploy/,自己的模型用 python aivado.py new 生成",
                          "this is a layer table (the models/nets/ format), not a deployment manifest. Layer tables are for "
                          "dse / generate / build; the board needs a manifest from models/deploy/, and python aivado.py new "
                          "makes one for your own model"))
    lack = [k for k in REQUIRED if m.get(k) in (None, "")]
    if lack:
        _fail(man_path, T("缺必需的字段:%s", "required field(s) missing: %s") % ", ".join(lack))
    loads = m.get("loads", [])
    if not isinstance(loads, list) or any(not isinstance(ld, dict) or not ld.get("file") or ld.get("addr") in (None, "")
                                          for ld in loads):
        _fail(man_path, T("loads 应当是一个列表,每一项至少有 file 和 addr", "loads must be a list whose entries have at least file and addr"))
    for k in ("bit", "prog"):
        if not isinstance(m[k], str):
            _fail(man_path, T("%s 应当是一个路径字符串", "%s must be a path string") % k)
    return m


def manifests():
    return sorted(f[:-5] for f in os.listdir(DEPLOY) if f.endswith(".json"))


def find_manifest(arg):
    """模型名或清单路径 -> 清单的绝对路径;找不到返回 None。"""
    if os.path.isfile(arg):
        return os.path.abspath(arg)
    p = os.path.join(DEPLOY, arg + ".json")
    return p if os.path.isfile(p) else None


def _abs(rel):
    return rel if os.path.isabs(rel) else os.path.join(ROOT, *rel.replace("\\", "/").split("/"))


def _size(p):
    n = os.path.getsize(p)
    return "%.1f MB" % (n / 1048576.0) if n >= 1048576 else "%.0f KB" % (n / 1024.0)


#   1 Mbaud 串口装载器的实测速率:28,254,848 字节 326 s(VGG-16 blob)≈ 86.7 KB/s
SERIAL_LOAD_BPS = 86700


def unskippable_loads(man_path):
    """清单里没标 "skippable": true 的装载项 —— `deploy --skip-weights` 对它们不起作用,照样经串口灌。
    返回 [{tag, size, secs}];文件不在盘上的不列(那种情况 blockers() 会另外报)。"""
    m = load_manifest(man_path)
    out = []
    for ld in m.get("loads") or []:
        if ld.get("skippable"):
            continue
        p = _abs(ld.get("file") or "")
        if not (ld.get("file") and os.path.isfile(p)):
            continue
        n = os.path.getsize(p)
        out.append({"tag": ld.get("tag", "?"), "size": _size(p), "secs": max(1, int(round(n / float(SERIAL_LOAD_BPS))))})
    return out


def check(man_path, prog_override=None):
    """核对一份清单。返回 (清单 dict, 条目列表);每个条目是一个 dict:
       kind  = bit / firmware / load
       path  = 清单里写的相对路径(固件被 --prog 覆盖时是覆盖的那个)
       state = ok / missing / md5(固件在、但 md5 和清单记的交付版不同)
       need  = 这一项不在盘上时能不能照样 deploy:'required'(不能)/ 'bit'(板上已经烧着这一颗才能)/
               'skippable'(权重已经灌在板上的 DDR 里才能,deploy 加 --skip-weights)
       how   = 清单里记的生成办法(原文;没记就是 None)
       override = True 表示这一项来自命令行的 --prog,不是清单
    清单格式有问题时印说明并以退出码 2 结束(load_manifest)。"""
    m = load_manifest(man_path)
    items = []
    bit = m.get("bit")
    if bit:
        ok = os.path.isfile(_abs(bit))
        items.append({"kind": "bit", "path": bit, "state": "ok" if ok else "missing", "need": "bit",
                      "detail": _size(_abs(bit)) if ok else "", "how": m.get("bit_build")})
    prog = prog_override or m.get("prog")
    if prog:
        pp = _abs(prog)
        if not os.path.isfile(pp):
            st, det = "missing", ""
        else:
            got = hashlib.md5(io.open(pp, "rb").read()).hexdigest()
            want = m.get("firmware_md5")
            if want and got != want and not prog_override:
                st, det = "md5", T("盘上 %s,清单记的交付版 %s", "on disk %s, the manifest's shipped build %s") % (got[:8], want[:8])
            else:
                st, det = "ok", _size(pp) + (T(",md5 与清单相同", ", md5 matches the manifest") if want and got == want else "")
        it = {"kind": "firmware", "path": prog, "state": st, "need": "required", "detail": det,
              "how": None if prog_override else m.get("firmware_build")}
        if prog_override:
            it["override"] = True
        items.append(it)
    for ld in m.get("loads", []):
        f = ld.get("file")
        ok = bool(f) and os.path.isfile(_abs(f))
        items.append({"kind": "load", "tag": ld.get("tag", "?"), "path": f, "state": "ok" if ok else "missing",
                      "need": "skippable" if ld.get("skippable") else "required",
                      "detail": _size(_abs(f)) if ok else "", "how": m.get("blob_build") or m.get("first_time"),
                      "first": m.get("first_time") if m.get("blob_build") else None})
    return m, items


def blockers(items, skip_weights=False):
    """`deploy` 开串口之前凭这个决定跑不跑:哪些条目缺了一定跑不下去。
    bit 不算(deploy 不烧 bit,板上是不是这一颗它看不见);可跳过的权重不算(runcap.ps1 对缺了的可跳过项只是跳过,
    权重可能已经在板上的 DDR 里)。这是「deploy 会不会一上来就失败」,不是「是不是都准备好了」—— 后者看 summary()。"""
    out = []
    for it in items:
        if it["state"] == "ok" or it["need"] == "bit":
            continue
        if it["state"] == "md5":
            continue                      # 能跑,只是不是交付版;deploy 自己会提示
        if it["need"] == "skippable":
            continue
        out.append(it)
    return out


def summary(items):
    """一份清单的结论,`prepare`、`prepare --all`、`deploy --check`、`doctor` 第 ⑤ 项都用这一个判据。
       ready       文件全在盘上(固件不是交付版也算在,另有 md5 一项提醒)
       hard        不在盘上、而且没有它一定跑不了的条目(固件、不可跳过的数据)
       conditional 不在盘上、只有板上已经有它才能跑的条目(bit;标了 skippable 的大权重)
       data_ready  固件和全部数据文件都在盘上(不看 bit)—— 「这个模型的权重和固件齐了」"""
    hard = [it for it in items if it["state"] == "missing" and it["need"] == "required"]
    cond = [it for it in items if it["state"] == "missing" and it["need"] in ("bit", "skippable")]
    md5 = [it for it in items if it["state"] == "md5"]
    return {"ready": not hard and not cond, "hard": hard, "conditional": cond, "md5": md5,
            "data_ready": not any(it["state"] == "missing" for it in items if it["kind"] != "bit")}


LABEL = {"bit": "bit", "firmware": T("固件", "firmware"), "load": T("数据", "data")}


def report(name, man_path, prog_override=None, cap=None):
    """prog_override / cap:`deploy <模型> --check --prog x.bin --cap N` 传进来的那两个值(aivado.py 的 deploy() 显式给)。"""
    m, items = check(man_path, prog_override)
    print("=" * 74)
    print(T("aivado prepare —— %s(清单 %s)", "aivado prepare -- %s (manifest %s)")
          % (name, os.path.relpath(man_path, ROOT).replace("\\", "/")))
    print("=" * 74)
    bad_arg = 0
    if cap is not None:
        try:
            ok_cap = int(cap) > 0
        except ValueError:
            ok_cap = False
        if not ok_cap:
            bad_arg += 1
            print(T("  !!  --cap %s:应当是正整数(串口最多抓多少秒;清单里写的是 %s)",
                    "  !!  --cap %s: must be a positive integer (how many seconds to capture the UART at most; the manifest says %s)")
                  % (cap, m.get("cap_sec", "?")))
    for it in items:
        lab = LABEL[it["kind"]] + ((" " + it["tag"]) if it["kind"] == "load" else "")
        src = T("(来自 --prog,不是清单里的 %s)", " (from --prog, not the manifest's %s)") % m.get("prog") if it.get("override") else ""
        if it["state"] == "ok":
            print("  OK  %-12s %s  (%s)%s" % (lab, it["path"], it["detail"], src))
            continue
        if it["state"] == "md5":
            print(T("  !!  %-12s %s  —— 在,但不是清单记的交付版(%s)",
                    "  !!  %-12s %s  -- present, but not the shipped build the manifest records (%s)") % (lab, it["path"], it["detail"]))
            print(T("        能跑,板上的金标准要照交付版才算。重编交付版(%s):",
                    "        it runs, but the on-board golden check only counts for the shipped build. Rebuild the shipped one (%s):") % FW_TIME)
        else:
            print(T("  缺  %-12s %s%s", "  --  %-12s %s  (missing)%s") % (lab, it["path"], src))
            if it.get("override"):
                print(T("        --prog 指的这个文件不存在;deploy 会在灌完权重之后才失败。检查路径,或去掉 --prog 用清单里的固件。",
                        "        the file given with --prog does not exist; deploy would only fail after loading the weights. "
                        "Check the path, or drop --prog to use the manifest's firmware."))
                continue
            if it["kind"] == "bit":
                print(T("        deploy 不烧 bit:只有板上已经烧着这一颗才能跑;否则先建(或从别处取来放到这个路径)再烧。",
                        "        deploy does not program the bit: it only works if the board already runs this very bit; "
                        "otherwise build it (or fetch it to this path) and program it first."))
                print(T("        建它的命令(时长见下面「上板的步骤」):", "        command to build it (duration: see the steps below):"))
            elif it["need"] == "skippable":
                print(T("        大权重灌进板上的 DDR 之后一直在:只有板上已经灌过才能跑(deploy 加 --skip-weights);否则先生成、灌一次:",
                        "        large weights stay in the board's DDR once loaded: it only works if the board already holds them "
                        "(deploy --skip-weights); otherwise generate them and load them once:"))
            elif it["kind"] == "firmware":
                print(T("        没有它跑不了。编(%s):", "        deploy cannot run without it. Build (%s):") % FW_TIME)
            else:
                print(T("        没有它跑不了。生成:", "        deploy cannot run without it. Generate with:"))
        print("          %s" % (it["how"] or T("(清单里没有记生成办法)", "(the manifest does not record how to generate it)")))
        if it["kind"] == "load" and it["state"] == "missing" and it.get("first"):
            print(T("          第一次怎么灌:%s", "          loading it the first time: %s") % it["first"])
        if it["kind"] == "load" and it["state"] == "missing" and _originals(name):
            print(T("          生成脚本读的原始模型先取到位:python models/fetch_originals.py %s   (取 %s;地址和校验值见 docs/original-models.md)",
                    "          fetch the original model the script reads first: python models/fetch_originals.py %s   "
                    "(fetches %s; sources and checksums: docs/original-models.md)") % (name, ", ".join(_originals(name))))
        if it["kind"] == "bit" and it["state"] == "missing":
            print(T("          或者:python aivado.py build %s --for-deploy   (先加 --dry-run 看它要跑什么;"
                    "IP 还没生成时它会先替你跑 gen_ips*.tcl,直接用上面那条 vivado 命令的话要自己先跑)",
                    "          or: python aivado.py build %s --for-deploy   (add --dry-run first to see what it would run; "
                    "it runs gen_ips*.tcl for you when the IPs are not generated yet -- with the raw vivado line above "
                    "you must run that yourself first)") % name)
    print("-" * 74)
    s = summary(items)
    bit_missing = any(it["kind"] == "bit" for it in s["conditional"])
    wt_missing = [it for it in s["conditional"] if it["kind"] == "load"]
    if s["ready"] and not bad_arg:
        print(T("文件都在盘上。板上烧好这颗 bit 就可以 deploy。", "Every file is on disk. Program this bit on the board and deploy."))
        if s["md5"]:
            print(T("(固件不是清单记的交付版,见上面那一项。)", "(The firmware is not the shipped build the manifest records; see that item above.)"))
    elif s["hard"]:
        print(T("还不能 deploy:缺 %s。", "Cannot deploy yet: missing %s.") % T("、", ", ").join(it["path"] for it in s["hard"]))
        if s["conditional"]:
            print(T("另有 %d 项不在盘上、只有板上已经有它才能不补(见上面各项):%s",
                    "%d more item(s) are not on disk and can only be skipped if the board already has them (see above): %s")
                  % (len(s["conditional"]), T("、", ", ").join(it["path"] for it in s["conditional"])))
    elif s["conditional"]:
        print(T("还差 %d 项不在盘上:%s。", "%d item(s) are not on disk: %s.")
              % (len(s["conditional"]), T("、", ", ").join(it["path"] for it in s["conditional"])))
        if bit_missing and wt_missing:
            print(T("只有板上已经烧着这颗 bit、并且 DDR 里已经灌过这些权重,才能直接 deploy --skip-weights;否则先按上面的命令补。",
                    "deploy --skip-weights works right away only if the board already runs this bit and already holds these weights "
                    "in DDR; otherwise produce them with the commands above first."))
        elif bit_missing:
            print(T("只有板上已经烧着这颗 bit 才能直接 deploy;否则先建、再烧。",
                    "deploy works right away only if the board already runs this bit; otherwise build and program it first."))
        else:
            print(T("只有板上的 DDR 里已经灌过这些权重才能直接 deploy --skip-weights;否则先生成、灌一次。",
                    "deploy --skip-weights works right away only if the board's DDR already holds these weights; otherwise "
                    "generate them and load them once."))
    if bad_arg:
        print(T("命令行参数有 %d 处不对(见上面 !! 的行)。", "%d command-line argument(s) are wrong (see the !! lines above).") % bad_arg)
    print(T("上板的步骤:", "Steps on the board:"))
    n = 1
    if bit_missing:
        print(T("  %d) 建 bit    %s", "  %d) build the bit     %s") % (n, m.get("bit_build") or T("(清单里没有记)", "(not recorded in the manifest)")))
        print(T("                %s。板上已经烧着这一颗的话,这一步和下一步都不用做。",
                "                        %s. Skip this step and the next if the board already runs this bit.") % BIT_TIME)
        n += 1
    if m.get("bit_program"):
        print(T("  %d) 烧 bit    %s", "  %d) program the bit   %s") % (n, m["bit_program"]))
    else:
        print(T("  %d) 烧 bit    (清单里没有记烧录命令;bit 是 %s)",
                "  %d) program the bit   (the manifest records no programming command; the bit is %s)") % (n, m.get("bit", "?")))
    n += 1
    skippable = any(it["need"] == "skippable" for it in items)
    print(T("  %d) 跑        python aivado.py deploy %s%s", "  %d) run               python aivado.py deploy %s%s")
          % (n, name, T("   (权重已经在板上时加 --skip-weights)", "   (add --skip-weights when the weights are already on the board)") if skippable else ""))
    print(T("     先不碰板子、只核对一遍(含串口):python aivado.py deploy %s --check",
            "     check everything first without touching the board (serial port included): python aivado.py deploy %s --check") % name)
    return 0 if (s["ready"] and not bad_arg) else 1


def collect_all():
    """全部清单各一条:(名字, 清单 dict 或 None, 条目列表, summary 或 None, 出错说明)。坏清单不让整张表中断。"""
    out = []
    for name in manifests():
        p = os.path.join(DEPLOY, name + ".json")
        try:
            _err, sys.stderr = sys.stderr, io.StringIO()      # load_manifest 的说明这里不直接印,表里写一句
            try:
                m, items = check(p)
            finally:
                sys.stderr = _err
            out.append((name, m, items, summary(items), None))
        except ManifestError as e:
            out.append((name, None, [], None, e.msg.splitlines()[1].strip() if len(e.msg.splitlines()) > 1 else e.msg))
    return out


def overall(rows=None):
    """全部清单的一句话摘要,`prepare --all` 和 `doctor` 第 ⑤ 项都印它:两处共用这一个函数,
    口径(算不算 bit)才一致,不会同一时刻一个说 8 / 13、一个说 0 / 13(独立试用复验 round2b)。返回 (这句话, 固件和数据齐了的名字, 没齐的名字, 连 bit 也在盘上的名字, 清单有问题的名字)。"""
    rows = collect_all() if rows is None else rows
    have = [n for n, _m, _it, s, err in rows if not err and s["data_ready"]]
    miss = [n for n, _m, _it, s, err in rows if not err and not s["data_ready"]]
    full = [n for n, _m, _it, s, err in rows if not err and s["ready"]]
    bad = [n for n, _m, _it, _s, err in rows if err]
    total = len(rows)
    line = T("%d 份清单:固件和权重(数据)都在盘上的 %d 份%s;其中连 bit 文件也在盘上的 %d 份。"
             "bit 不入库 —— 板上已经烧着那一颗就不需要它在盘上,否则先建。",
             "%d manifests: firmware and weights (data) on disk for %d%s; of these, %d also have the bit file on disk. "
             "Bitstreams are not checked in -- the file is not needed if the board already runs that bit; otherwise build it first.") % (
        total, len(have), (T("(没齐的:", " (not complete: ") + ", ".join(miss) + T(")", ")")) if miss else "", len(full))
    if bad:
        line += T(" 清单本身有问题的:%s。", " Broken manifests: %s.") % ", ".join(bad)
    return line, have, miss, full, bad


#   论文表 V 的七个工作负载各自的交付清单(和 README「论文的七个工作负载」一表同序)
PAPER_MANIFESTS = ("resnet20", "vgg16", "resnet50", "vit_small", "deit_small", "gpt2_small", "qwen05b_mx")


def report_all():
    rows = collect_all()
    print(T("%-14s %-6s %-8s %-18s %-10s %s", "%-16s %-8s %-12s %-16s %-10s %s")
          % (T("模型", "model"), "bit", T("固件", "firmware"), T("数据(在 / 共)", "data (have/all)"), T("结论", "verdict"),
             T("不在盘上的", "not on disk")))
    print("-" * 110)
    rc = 0
    nready = 0
    #   先列论文表 V 的七个工作负载(README 部署一节第一张表的那七份清单),再列其余的:
    #     四十多份清单里大多数是实验配置、早先的 bit 和自检,排在一起分不出哪几份是「主要的」。
    order = {n: i for i, n in enumerate(PAPER_MANIFESTS)}
    rows = sorted(rows, key=lambda r: (order.get(r[0], len(order)), r[0]))
    npaper = sum(1 for r in rows if r[0] in order)
    for i, (name, m, items, s, err) in enumerate(rows):
        if i == 0 and npaper:
            print(T("[论文表 V 的七个工作负载]", "[the paper's seven workloads (Table V)]"))
        if i == npaper and npaper:
            print(T("[其余:别的模型、实验配置、早先的 bit、自检]", "[everything else: other models, experiment configurations, earlier bits, self-tests]"))
        if err:
            rc = max(rc, 2)
            print(T("%-16s 清单有问题:%s", "%-16s manifest problem: %s") % (name, err))
            continue
        st = {k: [it for it in items if it["kind"] == k] for k in ("bit", "firmware", "load")}
        bit = T("在", "ok") if st["bit"] and st["bit"][0]["state"] == "ok" else T("缺", "missing")
        fw = {"ok": T("在", "ok"), "md5": T("非交付版", "not shipped"), "missing": T("缺", "missing")}[st["firmware"][0]["state"]] \
            if st["firmware"] else "—"
        loads = "%d / %d" % (sum(1 for it in st["load"] if it["state"] == "ok"), len(st["load"])) if st["load"] \
            else T("不需要", "none needed")
        if s["ready"]:
            verdict = T("齐了", "ready")
            nready += 1
        elif s["hard"]:
            verdict = T("不能跑", "cannot run")
        else:
            verdict = T("有条件", "conditional")
        miss = [os.path.basename(it["path"]) for it in s["hard"] + s["conditional"]]
        print(T("%-16s %-6s %-9s %-20s %-10s %s", "%-16s %-8s %-12s %-16s %-10s %s")
              % (name, bit, fw, loads, verdict, T("、", ", ").join(miss) or "—"))
    print("-" * 110)
    print(overall(rows)[0])
    print(T("结论一栏:齐了 = 文件都在盘上;有条件 = 缺的是 bit 或可跳过的大权重,只有板上已经有它才能直接 deploy;"
            "不能跑 = 缺固件或每次都要灌的数据。",
            "verdict: ready = every file is on disk; conditional = what is missing is the bit or skippable large weights, so deploy "
            "works right away only if the board already has them; cannot run = the firmware or data that is loaded every run is missing."))
    print(T("逐项的生成命令和时长:python aivado.py prepare <模型>。%s", "Per-item commands and durations: python aivado.py prepare <model>. %s") % BIT_TIME)
    print(T("生成权重的脚本读的原始模型(公开的模型文件和数据集)一条命令取齐:python models/fetch_originals.py --all(约 3.7 GB,见 docs/original-models.md)。",
            "The original models the weight scripts read (public model files and datasets) come with one command: "
            "python models/fetch_originals.py --all (about 3.7 GB, see docs/original-models.md)."))
    return rc


def _originals(name):
    """这份清单的权重要从哪几项原始模型生成(models/fetch_originals.py 的项名);不需要或者不认识就是空。"""
    mdir = os.path.join(ROOT, "models")
    sys.path.insert(0, mdir)
    try:
        import fetch_originals
        return fetch_originals.items_of_model(name) or []
    except ImportError:
        return []
    finally:
        sys.path.remove(mdir)


def main(argv):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    args = [a for a in argv if not a.startswith("-")]
    flags = [a for a in argv if a.startswith("-")]
    if "-h" in flags or "--help" in flags:
        print(T(__doc__, _HELP_EN).replace("prepare_model.py", "python aivado.py prepare", 1))
        return 0
    bad = [f for f in flags if f not in ("--json", "--all")]
    if bad:
        print(T("prepare: 不认识的选项 %s(可用:--all --json)", "prepare: unknown option %s (available: --all --json)") % " ".join(bad),
              file=sys.stderr)
        return 2
    if "--all" in flags:
        if args:
            print(T("prepare: --all 不带模型名", "prepare: --all takes no model name"), file=sys.stderr)
            return 2
        if "--json" in flags:
            rows = collect_all()
            out = []
            for name, m, items, s, err in rows:
                if err:
                    out.append({"model": name, "error": err})
                else:
                    out.append({"model": name, "ready": s["ready"], "items": items,
                                "hard": [it["path"] for it in s["hard"]], "conditional": [it["path"] for it in s["conditional"]]})
            print(json.dumps(out, ensure_ascii=False, indent=1))
            return 2 if any("error" in o for o in out) else 0      # --all 是列清单:读得出来就是 0(每个模型的 ready 在 JSON 里)
        return report_all()
    if len(args) != 1:
        print("usage: python aivado.py prepare <model|manifest.json> [--json]   |   python aivado.py prepare --all [--json]")
        print("models: " + " ".join(manifests()))
        return 2
    man = find_manifest(args[0])
    if not man:
        print(T("prepare: 没有这份清单 %r(找过 models/deploy/%s.json)",
                "prepare: no such manifest %r (looked for models/deploy/%s.json)") % (args[0], args[0]), file=sys.stderr)
        print("models: " + " ".join(manifests()), file=sys.stderr)
        return 2
    name = os.path.splitext(os.path.basename(man))[0]
    if "--json" in flags:
        m, items = check(man)
        s = summary(items)
        print(json.dumps({"model": name, "ready": s["ready"], "items": items,
                          "blockers": [it["path"] for it in blockers(items)],
                          "hard": [it["path"] for it in s["hard"]], "conditional": [it["path"] for it in s["conditional"]],
                          "bit_program": m.get("bit_program")}, ensure_ascii=False, indent=1))
        return 0 if s["ready"] else 1
    return report(name, man)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
