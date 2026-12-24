#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""build_bit.py —— 把 DSE 的结果真正变成一颗 bitstream(`aivado build <model>`)。

为什么有它:没有它时这条链上缺一环 ——

    import-hf  ->  dse  ->  generate  ->  ???  ->  deploy
                                          ^^^
    DSE **已经把该给的都算出来了**(`models/dse_to_build.py: build_config()`):
      array 16x16 / tout 16 / precision fp16 / keys ['matrix','elem']
      defines  ['DRAM_WIDE','TS_WIDE','TOUT_T16',... 17 项 ...]
      recipe   fpga/zcu102_psddr/build_llm_pso.tcl
    但要出 bit,得人**自己 cd 过去、自己记得带 `GELU_PIPE7=1`** ——
    而漏那个环境变量会**静默建出另一颗没上板验证过的 bit**(踩坑总账 §9.60 六)。

这个脚本把那一环补上,并且**在烧掉几小时机时之前先把能查的都查掉**:
  ① DSE 选的 recipe 文件在不在;
  ② recipe **不缺** DSE 要求的任何 `-verilog_define`(缺 = 架构不是 DSE 选的那个,停下);
     recipe **多**出 DSE 不建模的构建侧开关是正常的,只提示 —— 判据故意**不对称**
     (要求集合相等会拦下 resnet20,而仓库自己的守卫对它是 PASS;判据与现有守卫一致,不另设更严的规则)。
     复用 `check_recipe_vs_deploy.tcl_defines()`,不另写一份解析;
  ③ recipe 自己要求的环境变量**自动带上**(扫它的 `env(X)` + `exit 1`),
     这样"必须带的环境变量"再也不靠人记;
  ④ Vivado 自动定位(复用 `doctor.probe_vivado()`,不写死路径)。
跑完再**按验收标准报结论**:post-route WNS、setup/hold 失败端点、bit 在哪。

⚠ 诚实的范围:本脚本**不会**为任意 DSE 结果**生成**一份新的 build tcl ——
  它驱动的是「DSE 选中的那份**已存在**的 recipe」。若 DSE 选出的配置没有对应 recipe,
  它会**明确报错并停下**,而不是拿一份不匹配的去建(那正是 §9.60 六 那类事故)。
  "为任意配置生成 build tcl"是另一件事,没做,别把这个脚本当成那个。

用法:
    python scripts/build_bit.py gpt2_small                # 建 DSE 为它选的那颗
    python scripts/build_bit.py models/nets/qwen05b.json  # 也认路径
    python scripts/build_bit.py gpt2_small --dry-run      # 只打印它会做什么,不跑 Vivado
    python scripts/build_bit.py gpt2_small --synth-only   # 只综合(几十分钟,验配置用)
"""
import argparse
import io
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
sys.path.insert(0, os.path.join(ROOT, "models"))
from aivado_i18n import T  # noqa: E402  中英输出(默认中文;AIVADO_LANG=en 出英文)

#   recipe 自己「缺这个环境变量就退出」的形状 —— 与 check_build_cmd_envvars.py 同一条正则
RE_REQ_ENV = re.compile(
    r"!\[info exists env\((\w+)\)\][^\n]*\n(?:[^\n]*\n){0,6}?[^\n]*exit 1", re.M)


def _bit_time():
    """出一颗 bit 要多久:全仓库只留 scripts/prepare_model.py 里那一种说法。"""
    from prepare_model import BIT_TIME
    return BIT_TIME


def _ips_missing(wd):
    """recipe 目录下还没生成的 IP,和生成它们的 tcl。

    ip_repo/ 是生成物,不进 git:干净克隆里没有它,recipe 的 read_ip 几分钟后才报找不到。
    要哪几个 IP 看 recipe 公共部分里的 `set IPS {...}`(fpga/zcu102_psddr/build_ps_common.tcl);没有这一行的 recipe 目录
    按老办法:ip_repo/<ip>/ 下有 .xci 没有 .dcp 的算缺。
    返回 (缺的 IP 名列表, 生成它们的 tcl 文件名或 None)。
    """
    repo = os.path.join(wd, "ip_repo")
    gens = sorted(f for f in os.listdir(wd) if f.startswith("gen_ips") and f.endswith(".tcl"))
    need = []
    for f in sorted(os.listdir(wd)):
        if f.startswith("build_") and f.endswith("common.tcl"):
            with open(os.path.join(wd, f), encoding="utf-8", errors="replace") as fh:
                m = re.search(r"^\s*set\s+IPS\s+\{([^}]*)\}", fh.read(), re.M)
            if m:
                need += m.group(1).split()
    if not need and os.path.isdir(repo):
        need = [d for d in sorted(os.listdir(repo)) if os.path.isfile(os.path.join(repo, d, d + ".xci"))]
    miss = [d for d in need if not os.path.isfile(os.path.join(repo, d, d + ".dcp"))]
    return miss, (gens[0] if gens else None)


def die(msg, *rest):
    #   先 flush stdout:die 走 stderr、正文走 stdout,两者被重定向到同一个管道时,不 flush 错误会印在表头之前。
    sys.stdout.flush()
    print("ERROR: %s" % msg, file=sys.stderr)
    for r in rest:
        print("       %s" % r, file=sys.stderr)
    sys.exit(1)


def _read(path, what):
    """读 JSON;空文件 / 坏 JSON / BOM / UTF-16 / 最外层不是对象都是一两句话(scripts/aivado_io.py),不是异常栈。"""
    import aivado_io
    try:
        return aivado_io.read_json(path, what, expect=None)
    except aivado_io.UserError as e:
        lines = e.message.split("\n")
        die(lines[0], *[ln.strip() for ln in lines[1:]])


def _checked_net(path):
    """读层表并做和 `aivado dse` 相同的检查(不查的话,cin 写成字符串时会是 TypeError 的异常栈)。"""
    import check_config
    m = _read(path, T("层表", "layer table"))
    what = T("层表 %s", "layer table %s") % path
    if not check_config.report(check_config.check_net(m), what):
        sys.exit(1)
    check_config.report_warnings(check_config.check_net_warnings(m), what)
    return m


def load_spec(arg):
    """<name> 或 <path> -> (名字, 规格 dict, 钉住的硬件或 None)。
    钉住的硬件只有按**部署清单名**进来、且 check_recipe_vs_deploy.SPEC_FIXED 里登记了时才有(研究清单:DSE 在钉住平台位宽等条件下的选择)。"""
    cands = [arg, os.path.join(ROOT, arg),
             os.path.join(ROOT, "models", "nets", arg),
             os.path.join(ROOT, "models", "nets", arg + ".json")]
    for p in cands:
        if os.path.isfile(p):
            return os.path.splitext(os.path.basename(p))[0], _checked_net(p), None
    if os.path.isdir(arg):
        _read(arg, T("层表", "layer table"))                 # 给了目录:公共入口会说清
    #   也认**部署清单名**:有的清单名没有同名 net spec(`vgg16_t32` 的 spec 叫 `vgg16`,
    #     靠 check_recipe_vs_deploy.SPEC_ALIAS 对应)。不认的话 `aivado build vgg16_t32`
    #     会报「找不到模型规格」,而那是个**合法的交付目标**。
    if os.path.isfile(os.path.join(ROOT, "models", "deploy", arg + ".json")):
        import check_recipe_vs_deploy as _g
        alias = getattr(_g, "SPEC_ALIAS", {}).get(arg, arg)
        p = os.path.join(ROOT, "models", "nets", alias + ".json")
        if os.path.isfile(p):
            print(T("[提示] %s 没有同名 net spec,按 SPEC_ALIAS 用 %s 的规格",
                    "[note] %s has no net spec of the same name; using the spec of %s (SPEC_ALIAS)") % (arg, alias))
            #   清单相对规格多出来的东西也要一起带上(权重格式、钉住的硬件),和 check_recipe_vs_deploy 比的时候用的是同一组表;
            #     只带 SPEC_ALIAS 的话,`build qwen05b_mx` 问到的是 FP16 的 Qwen,recipe 和清单对不上,还会误报「没有登记理由」。
            spec = _checked_net(p)
            extra = getattr(_g, "SPEC_EXTRA", {}).get(arg) or {}
            fixed = getattr(_g, "SPEC_FIXED", {}).get(arg)
            spec.update(extra)
            if extra or fixed:
                print(T("[提示] 这份清单另外钉了:%s", "[note] this manifest additionally pins: %s")
                      % ", ".join("%s=%s" % kv for kv in sorted(list(extra.items()) + list((fixed or {}).items()), key=lambda kv: kv[0])))
            return arg, spec, fixed
    d = os.path.join(ROOT, "models", "nets")
    have = sorted(f[:-5] for f in os.listdir(d) if f.endswith(".json")) \
        if os.path.isdir(d) else []
    die(T("找不到模型规格 %r", "model spec not found: %r") % arg, T("现成的:", "available: ") + "  ".join(have))


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    try:
        sys.stderr.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(
        prog="python aivado.py build",
        description=T("把 DSE 的结果建成一颗 bitstream(要 Vivado;%s)。先用 --dry-run 看它会做什么。",
                      "build the DSE result into a bitstream (needs Vivado; %s). Use --dry-run first to see what it would do.") % _bit_time())
    ap.add_argument("model", help=T("模型名(models/nets/<name>.json)或规格文件路径",
                                    "model name (models/nets/<name>.json) or path to a spec file"))
    ap.add_argument("--dry-run", action="store_true", help=T("只打印会做什么,不跑 Vivado", "only print what would be done, do not run Vivado"))
    ap.add_argument("--synth-only", action="store_true", help=T("只综合(recipe 支持 SYNTH_ONLY=1)",
                                                                "synthesis only (the recipe honours SYNTH_ONLY=1)"))
    ap.add_argument("--ignore-capacity", action="store_true",
                    help=T("权重放不进 1GiB 窗口也照建(建的是硬件,模型另说)",
                           "build even if the weights do not fit the 1 GiB window (this builds hardware; the model is another matter)"))
    ap.add_argument("--for-deploy", action="store_true",
                    help=T("建 `aivado deploy <model>` 要烧的那一颗:recipe 取自部署清单的 bit_build,不问 DSE"
                           "(model 是清单名,见 models/deploy/)",
                           "build the bit that `aivado deploy <model>` programs: the recipe comes from the manifest's "
                           "bit_build, not from DSE (model is a manifest name, see models/deploy/)"))
    a = ap.parse_args()

    import check_recipe_vs_deploy as grd
    import doctor
    if a.for_deploy:
        return build_for_deploy(a, grd, doctor)

    name, spec, fixed = load_spec(a.model)
    import dse_to_build as d2b

    cfg = d2b.build_config(spec, fixed)
    if not cfg:
        die(T("DSE 没为 %s 给出 build 配置", "DSE gave no build configuration for %s") % name)
    recipe = cfg.get("recipe")
    want = set(cfg.get("defines") or [])

    print("=" * 74)
    print(T("模型      %s", "model     %s") % name)
    print(T("DSE 选的  %s %s,算子 %s", "DSE chose %s %s, operators %s") % (cfg.get("precision"), cfg.get("array"),
                                                                           ",".join(cfg.get("keys") or [])))
    print("recipe    %s" % (recipe if (recipe or "").endswith(".tcl") or not recipe else T("(没有)", "(none)")))
    print("=" * 74)

    #   ---- ① recipe 在不在 ----
    if not recipe:
        die(T("DSE 为这个配置给的 recipe 是空的 —— 说明这套 (precision, Tout) 还没有对应的 build 脚本。",
              "DSE gave an empty recipe for this configuration -- there is no build script for this (precision, Tout) yet."),
            T("本脚本只驱动**已存在**的 recipe,不会凭空生成一份(见文件头的范围说明)。",
              "This script only drives recipes that **already exist**; it does not generate one (see the scope note in its header)."))
    if recipe == getattr(d2b, "GEMM_RD512_NO_ENTRY", None) or not recipe.endswith(".tcl"):
        #   dse_to_build 给的不是路径而是一句说明:DSE 选的这一档没有构建脚本(现在只有一种:DeiT 一族的 FP16 + GEMM 一拍两行)。
        has_man = os.path.isfile(os.path.join(ROOT, "models", "deploy", name + ".json"))
        die(T("DSE 给 %s 选的这一档,仓库里没有构建脚本(这一档没有建过 bit),所以不建。",
              "the repository has no build script for the tier DSE chose for %s (no bitstream of this tier has been built), so nothing is built.") % name,
            T("这一档是:DeiT 一族的 bit(矩阵 + 逐元素,FP16)加上 512 位的 GEMM 权重读口。",
              "the tier is: the DeiT-family bit (matrix + element-wise, FP16) with the 512-bit GEMM weight read port."),
            T("能走的两条路:", "two ways forward:"),
            (T("  要 `aivado deploy %s` 烧的那一颗(交付配置):python aivado.py build %s --for-deploy",
               "  the bit `aivado deploy %s` programs (the shipped configuration): python aivado.py build %s --for-deploy") % (name, name))
            if has_man else T("  (这个模型没有部署清单,--for-deploy 用不了)", "  (this model has no deployment manifest, so --for-deploy does not apply)"),
            T("  要 DSE 选的这一档:python aivado.py generate <层表> <目录>,在导出目录里出 bit(那里的构建脚本是按这一档生成的)",
              "  the tier DSE chose: python aivado.py generate <net> <dir>, then build inside the exported project "
              "(its build script is generated for this tier)"))
    rp = os.path.join(ROOT, recipe)
    if not os.path.isfile(rp):
        die(T("recipe 文件不在:%s", "recipe file not found: %s") % recipe)

    #   ---- ② define 集合必须一致(烧机时之前就查) ----
    got = grd.tcl_defines(recipe)
    if got is None:
        die(T("读不出 recipe 的 -verilog_define:%s", "cannot read the recipe's -verilog_define list: %s") % recipe)
    #   判据是不对称的:DSE 的宏是架构选择的摘要,构建脚本里还会有 DSE 不建模的构建侧开关
    #     (三个 I8_PC_* / I8_DAT_ADDR、POOL_AVG_FLOOR 之类)。
    #       · 构建脚本缺 DSE 要的宏  -> 架构就不是 DSE 选的那个,停;
    #       · 构建脚本多出 DSE 不管的 -> 正常,只提示。
    missing, extra = sorted(want - got), sorted(got - want)
    if missing:
        #   缺宏的实际意思是:DSE 选的这一档,仓库里没有现成的构建脚本。说清这一点和两条能走的路。
        has_man = os.path.isfile(os.path.join(ROOT, "models", "deploy", name + ".json"))
        die(T("DSE 给 %(n)s 选的是 %(p)s %(a)s(算子 %(k)s),仓库里没有建这一档的脚本。",
              "DSE chose %(p)s %(a)s (operators %(k)s) for %(n)s; the repository has no build script for that tier.")
            % {"n": name, "p": cfg.get("precision"), "a": cfg.get("array"), "k": ",".join(cfg.get("keys") or [])},
            T("最接近的 recipe 是 %s,它少这 %d 个宏:%s —— 照它建出来的不是 DSE 选的那套硬件,所以不建。",
              "the closest recipe is %s, which lacks these %d macros: %s -- building it would not give the hardware DSE chose, so nothing is built.")
            % (recipe, len(missing), ", ".join(missing)),
            T("能走的两条路:", "two ways forward:"),
            (T("  要 `aivado deploy %s` 烧的那一颗(交付配置):python aivado.py build %s --for-deploy",
               "  the bit `aivado deploy %s` programs (the shipped configuration): python aivado.py build %s --for-deploy") % (name, name))
            if has_man else T("  (这个模型没有部署清单,--for-deploy 用不了)", "  (this model has no deployment manifest, so --for-deploy does not apply)"),
            T("  要 DSE 选的这一档:python aivado.py generate <层表> <目录>,在导出目录里出 bit(那里的构建脚本是按这一档生成的)",
              "  the tier DSE chose: python aivado.py generate <net> <dir>, then build inside the exported project "
              "(its build script is generated for this tier)"))
    print(T("[ok] DSE 要的 %d 个 define,recipe 全都有", "[ok] the recipe has all %d defines DSE requires") % len(want))
    if extra:
        print(T("[提示] recipe 另有 %d 个 DSE 不建模的构建侧开关(正常):%s",
                "[note] the recipe has %d more build-side switches that DSE does not model (normal): %s")
              % (len(extra), ", ".join(extra)))

    #   ---- ①之二 DSE 已经算出"权重放不下"的,别再烧几小时机时 ----
    #   dse 已经算出权重放不进 SoC 的窗口(例如 Mistral-7B:下界 13,562 MiB / 窗口 1024 MiB)时,
    #     不建:建出来的 bit 跑不了这个模型,白花几个小时。
    #   数字全部复用 dse 自己的(不自己再数一遍):
    import dse as _dse
    if not _dse.weights_fit_zcu102(spec):
        tot, head = _dse.weight_bytes_lower(spec)
        MB = 1 << 20
        msgs = [
            T("权重下界 %s MiB,而 SoC 能寻到的权重区只有 %s MiB(超 %.1fx)。",
              "weights need at least %s MiB, but the SoC can address only %s MiB of weight space (%.1fx over).")
            % ("{:,.0f}".format(tot / MB), "{:,.0f}".format(_dse.WT_WINDOW_BYTES / MB),
               tot / float(_dse.WT_WINDOW_BYTES)),
            T("原因:权重放在 rv32 的 0xC0000000..0xFFFFFFFF 窗口,恰好 1 GiB"
              "(板上插着 4GB PS-DDR 也没用),见 fpga/zcu102_psddr/fpga_rtl_psonly/axi_router_psonly.v。",
              "reason: weights live in the rv32 window 0xC0000000..0xFFFFFFFF, which is exactly 1 GiB "
              "(the 4 GB PS-DDR on the board does not help), see fpga/zcu102_psddr/fpga_rtl_psonly/axi_router_psonly.v."),
            T("(其中词表/头那部分 %s MiB —— 裁词表能减这一块,见 models/prune_vocab_pack.py)",
              "(of which the vocabulary / head part is %s MiB -- pruning the vocabulary shrinks it, see models/prune_vocab_pack.py)")
            % "{:,.0f}".format(head / MB),
            T("⇒ 这颗 bit 建出来是**合法硬件**,但**这个模型跑不了**。",
              "⇒ the bit would be **valid hardware**, but **this model cannot run on it**."),
            T("   真要建(比如拿它跑同族的小模型):加 --ignore-capacity。",
              "   to build it anyway (e.g. for a smaller model of the same family): add --ignore-capacity."),
        ]
        if not a.ignore_capacity:
            die(T("DSE 已经判定这个模型的权重**放不进那 1 GiB 窗口** —— 先别烧机时。",
                  "DSE already found that this model's weights **do not fit the 1 GiB window** -- don't spend hours of build time."), *msgs)
        print(T("[警告] 权重放不下,但 --ignore-capacity 已给,继续:",
                "[warning] the weights do not fit, but --ignore-capacity was given; continuing:"))
        for m in msgs:
            print("        " + m)

    #   ---- ②之二 build 产出的 bit,deploy 会不会烧它 ----
    #   有几个模型 DSE 推荐的那颗和部署清单烧的不是同一颗(理由登记在 check_recipe_vs_deploy.KNOWN_OK)。
    #     登记过的:警告并照登记的理由说清,继续(建 DSE 推荐的那颗是合法的);
    #     没登记的:停 —— 说明 check_recipe_vs_deploy 本来就该是红的,先去看它。
    will_build = grd.tcl_writes_bit(recipe) if hasattr(grd, "tcl_writes_bit") else None
    mpath = os.path.join(ROOT, "models", "deploy", name + ".json")
    if will_build and os.path.isfile(mpath):
        dep = (_read(mpath, T("部署清单", "deployment manifest")) or {}).get("bit", "")
        if os.path.basename(will_build) != os.path.basename(dep):
            why = getattr(grd, "KNOWN_OK", {}).get(name)
            print("")
            print("!" * 74)
            print(T("!! build 产出的 bit 与 `aivado deploy %s` 要烧的**不是同一颗**:",
                    "!! the bit this build produces is **not the one** `aivado deploy %s` programs:") % name)
            print("!!   build  -> %s" % os.path.basename(will_build))
            print("!!   deploy -> %s" % os.path.basename(dep))
            if why:
                print(T("!! 这是**已登记的有意分歧**,理由(check_recipe_vs_deploy.KNOWN_OK):",
                        "!! this is a **registered, intentional difference**; the reason (check_recipe_vs_deploy.KNOWN_OK):"))
                #   不手工折行:按固定字数切会把 `**` 这类标记和中文词切断(切出「那是*/*固件侧」这种),交给终端折。
                print("!!   " + why)
                print(T("!! ⇒ 继续建没问题(这是「DSE 推荐的那颗」),但**别指望 deploy 会用它** ——",
                        "!! ⇒ building it is fine (it is the one DSE recommends), but **deploy will not use it** --"))
                print(T("!!   要烧它得自己指:AIVADO_BIT_OVERRIDE=<路径> xsct .../load_sd_any.tcl <model>",
                        "!!   to program it, point to it yourself: AIVADO_BIT_OVERRIDE=<path> xsct .../load_sd_any.tcl <model>"))
                print(T("!! ⇒ 要建 deploy 烧的那一颗:python aivado.py build %s --for-deploy",
                        "!! ⇒ to build the one deploy programs: python aivado.py build %s --for-deploy") % name)
            print("!" * 74)
            print("")
            if not why:
                die(T("两边不是同一颗,而且**没有登记理由**。", "they differ, and **no reason is registered**."),
                    T("先跑 python scripts/check_recipe_vs_deploy.py —— 它应该是红的。",
                      "run python scripts/check_recipe_vs_deploy.py first -- it should be failing."),
                    T("在那里登记清楚(或把 recipe/清单改一致)之后再来建,别先烧几小时机时。",
                      "register the reason there (or make the recipe and manifest agree) before building; don't spend hours of build time first."))

    return run_recipe(name, recipe, rp, a, grd, doctor)


def build_for_deploy(a, grd, doctor):
    """--for-deploy:建部署清单指的那一颗 bit。recipe、工作目录都从清单的 bit_build 里取
    (形如 `cd fpga/zcu102_psddr && [X=1 ]vivado -mode batch -source build_xxx_pso.tcl`,或 `powershell -File fpga/zcu102_psddr/run_cnn_ps.ps1 -Cfg <cfg>`);
    recipe 自己要求的环境变量照样自动带。不经过 DSE:清单名不一定有同名的模型规格(vgg16_t32、mx_selftest)。"""
    name = os.path.splitext(os.path.basename(a.model))[0]
    mpath = a.model if os.path.isfile(a.model) else os.path.join(ROOT, "models", "deploy", name + ".json")
    have = sorted(f[:-5] for f in os.listdir(os.path.join(ROOT, "models", "deploy")) if f.endswith(".json"))
    if not os.path.isfile(mpath):
        die(T("没有这份部署清单:models/deploy/%s.json", "no such deployment manifest: models/deploy/%s.json") % name,
            T("--for-deploy 建的是清单里记的那一颗 bit,所以要先有清单。现成的清单:", "--for-deploy builds the bit recorded in a manifest, "
              "so a manifest must exist. Available manifests: ") + " ".join(have),
            T("自己的模型:去掉 --for-deploy(建 DSE 选的那颗),或先写清单(Qwen2 / cnn_classifier 用 python aivado.py new;别的照 models/deploy/ 里的写)。",
              "for your own model: drop --for-deploy (build what DSE chooses), or write a manifest first (python aivado.py new for "
              "Qwen2 / cnn_classifier; otherwise copy one from models/deploy/)."))
    man = _read(mpath, T("部署清单", "deployment manifest"))
    if not isinstance(man, dict) or ("layers" in man and "bit_build" not in man):
        #   层表配上 --for-deploy:说清是没有这个模型的部署清单。
        die(T("%s 是一张层表,不是部署清单;--for-deploy 要的是清单(名字或路径)。", "%s is a layer table, not a deployment manifest; "
              "--for-deploy takes a manifest (name or path).") % a.model,
            T("这个模型没有部署清单时 --for-deploy 用不了:去掉它(建 DSE 选的那颗),或先写清单(python aivado.py new,或照 models/deploy/ 里的写)。",
              "without a manifest for this model --for-deploy does not apply: drop it (build what DSE chooses), or write a manifest first "
              "(python aivado.py new, or copy one from models/deploy/)."),
            T("现成的清单:", "available manifests: ") + " ".join(have))
    bb = man.get("bit_build") or ""
    m = re.search(r"cd\s+(\S+)\s*&&.*?-source\s+(\S+\.tcl)", bb)
    if not m:
        die(T("清单的 bit_build 读不出 recipe(要形如 `cd <目录> && vivado -mode batch -source <x>.tcl`):",
              "cannot get a recipe from the manifest's bit_build (expected `cd <dir> && vivado -mode batch -source <x>.tcl`):"),
            bb or T("(空)", "(empty)"))
    recipe = m.group(1).rstrip("/") + "/" + m.group(2)
    rp = os.path.join(ROOT, *recipe.split("/"))
    print("=" * 74)
    print(T("模型      %s(--for-deploy:建部署清单指的那一颗)", "model     %s (--for-deploy: build the bit the manifest names)") % name)
    print(T("清单的 bit %s", "manifest bit %s") % man.get("bit", "?"))
    print("recipe    %s" % recipe)
    print("=" * 74)
    if not os.path.isfile(rp):
        die(T("recipe 文件不在:%s", "recipe file not found: %s") % recipe)
    will = grd.tcl_writes_bit(recipe) if hasattr(grd, "tcl_writes_bit") else None
    if will and os.path.basename(will) != os.path.basename(man.get("bit", "")):
        die(T("清单自己对不上:bit_build 的 recipe 写出的是 %s,清单的 bit 是 %s。",
              "the manifest contradicts itself: the bit_build recipe writes %s, the manifest's bit is %s.")
            % (os.path.basename(will), os.path.basename(man.get("bit", "?"))),
            T("先把清单改一致(python models/deploy/check_manifests.py)。",
              "make the manifest consistent first (python models/deploy/check_manifests.py)."))
    if will:
        print(T("[ok] 这个 recipe 写出的就是清单的 bit:%s", "[ok] this recipe writes exactly the manifest's bit: %s") % os.path.basename(will))
    return run_recipe(name, recipe, rp, a, grd, doctor)


def run_recipe(name, recipe, rp, a, grd, doctor):
    """带上 recipe 要求的环境变量 → 找 Vivado → 跑 → 按验收标准报结论。"""
    #   ---- ③ recipe 自己要求的环境变量,自动带上 ----
    tcl = io.open(rp, encoding="utf-8", errors="replace").read()
    req = sorted(set(RE_REQ_ENV.findall(tcl)))
    env = dict(os.environ)
    for v in req:
        env[v] = "1"
        print(T("[ok] 自动带上 recipe 要求的环境变量 %s=1 "
                "(漏了它,脚本照样跑完,但建出来的是另一颗没有上板验证过的 bit;见 docs/踩坑总账-开发教训汇总.md §9.60)",
                "[ok] setting the env var the recipe requires: %s=1 "
                "(without it the script still finishes, but builds a different bit that was never verified on the board; "
                "see docs/踩坑总账-开发教训汇总.md (Chinese) §9.60, the pitfall log)") % v)
    if a.synth_only:
        env["SYNTH_ONLY"] = "1"
        print(T("[ok] SYNTH_ONLY=1(只综合)", "[ok] SYNTH_ONLY=1 (synthesis only)"))

    #   ---- ④ Vivado 自动定位 ----
    ok, ver, vpath = doctor.probe_vivado()
    if not ok and a.dry_run:
        #   --dry-run 只打印要跑什么:没装 Vivado 的机器上也要能看(2026-12-24,全新克隆实测时查出:
        #   原来这里直接报错退出,没有 Vivado 的机器上连命令长什么样都看不到)。
        vpath = "vivado"
        print(T("[!!] 这台机器上没找到 Vivado;下面的命令按 PATH 里的 vivado 写,只供查看。",
                "[!!] Vivado was not found on this machine; the commands below name `vivado` from PATH and are for reading only."))
    elif not ok:
        die(T("没找到 Vivado。", "Vivado not found."),
            T("先跑 python aivado.py doctor 看这台机器缺什么。", "run python aivado.py doctor to see what this machine lacks."))
    else:
        print("[ok] %s  %s" % (ver, vpath))

    wd = os.path.dirname(rp)
    base = os.path.splitext(os.path.basename(recipe))[0]
    log, jou, run = base + ".log", base + ".jou", base + "_run.txt"
    cmd = [vpath, "-mode", "batch", "-source", os.path.basename(recipe),
           "-log", log, "-journal", jou]
    envs = req + (["SYNTH_ONLY"] if a.synth_only else [])

    #   ---- ⑤ IP 的生成物在不在(不进 git;干净克隆里第一次建 bit 之前要先生成一遍)----
    ip_miss, ip_gen = _ips_missing(wd)
    if ip_miss:
        if not ip_gen:
            die(T("%s 下的 IP 还没生成(%s),也没找到生成它们的 gen_ips*.tcl。",
                  "the IPs under %s are not generated yet (%s), and no gen_ips*.tcl was found to generate them.")
                % (os.path.relpath(wd, ROOT).replace("\\", "/"), ", ".join(ip_miss)))
        gbase = os.path.splitext(ip_gen)[0]
        gcmd = [vpath, "-mode", "batch", "-source", ip_gen, "-log", gbase + ".log", "-journal", gbase + ".jou"]
        print(T("[!!] IP 还没生成:%s(生成物不进 git,干净克隆里第一次建 bit 之前要先跑一遍 %s,约 3 ~ 5 分钟)。",
                "[!!] IPs not generated yet: %s (generated files are not in git; a fresh clone must run %s once "
                "before its first bitstream, about 3-5 min).") % (", ".join(ip_miss), ip_gen))
        if a.dry_run:
            print(T("     真跑时本命令会先替你跑这一步:", "     a real run of this command does this step for you first:"))
            print("       cd \"%s\" && \"%s\" %s > %s_run.txt 2>&1" % (wd.replace("\\", "/"), vpath.replace("\\", "/"),
                                                                    " ".join(gcmd[1:]), gbase))
        else:
            print(T("     先跑 %s(输出在 %s_run.txt)……", "     running %s first (output in %s_run.txt) ...") % (ip_gen, gbase))
            sys.stdout.flush()
            with io.open(os.path.join(wd, gbase + "_run.txt"), "w", encoding="utf-8", errors="replace") as fh:
                grc = subprocess.run(gcmd, cwd=wd, env=env, stdout=fh, stderr=subprocess.STDOUT).returncode
            still, _ = _ips_missing(wd)
            if grc != 0 or still:
                die(T("生成 IP 失败(%s 退出码 %d,还缺:%s)。", "IP generation failed (%s exit code %d, still missing: %s).")
                    % (ip_gen, grc, ", ".join(still) or "-"),
                    T("看 %s 里的 ERROR 行。", "look at the ERROR lines in %s.")
                    % (os.path.relpath(os.path.join(wd, gbase + "_run.txt"), ROOT).replace("\\", "/")))
            print(T("[ok] IP 已生成:%s", "[ok] IPs generated: %s") % ", ".join(ip_miss))

    print(T("\n将在 %s 下执行(下面这一行可以直接复制到 bash / Git Bash 里跑):", "\nwill run in %s (the line below can be pasted into bash / Git Bash):")
          % os.path.relpath(wd, ROOT).replace("\\", "/"))
    print("  cd \"%s\" && %s\"%s\" %s > %s 2>&1" % (wd.replace("\\", "/"), "".join("%s=1 " % v for v in envs), vpath.replace("\\", "/"),
                                                  " ".join(cmd[1:]), run))
    if envs:
        print(T("  (PowerShell 里环境变量要先单独设:%s)", "  (in PowerShell set the environment variables first: %s)")
              % "; ".join('$env:%s = "1"' % v for v in envs))
    print(T("  ⏱ %s(--synth-only 约 40 ~ 60 分钟);place / physopt / route 各阶段会打 WNS,中途就能看出走向。",
            "  ⏱ %s (--synth-only ~40-60 min); place / physopt / route each print WNS, so you can see where it is heading midway.")
          % _bit_time())
    if a.dry_run:
        print(T("\n[dry-run] 到此为止,没有跑 Vivado。", "\n[dry-run] stopping here; Vivado was not run."))
        return 0

    with io.open(os.path.join(wd, run), "w", encoding="utf-8", errors="replace") as fh:
        rc = subprocess.run(cmd, cwd=wd, env=env, stdout=fh,
                            stderr=subprocess.STDOUT).returncode
    print("\nVIVADO_RC=%d" % rc)

    #   ---- 跑完按验收标准报结论 ----
    txt = io.open(os.path.join(wd, run), encoding="utf-8", errors="replace").read()
    errs = [l for l in txt.split("\n") if l.startswith("ERROR")]
    print(T("ERROR 行数 = %d", "ERROR lines = %d") % len(errs))
    for l in errs[:5]:
        print("  " + l[:160])

    bitname = grd.tcl_writes_bit(recipe) if hasattr(grd, "tcl_writes_bit") else None
    verdict = []
    m = re.findall(r"post-route WNS = (-?[\d.]+)", txt)
    if m:
        wns = float(m[-1])
        verdict.append(("post-route WNS = %+.3f ns" % wns, wns > 0))
    trpt = [f for f in os.listdir(wd) if f.startswith("post_route_timing_") and f.endswith(".rpt")]
    trpt.sort(key=lambda f: os.path.getmtime(os.path.join(wd, f)))
    if trpt:
        t = io.open(os.path.join(wd, trpt[-1]), encoding="utf-8", errors="replace").read()
        verdict.append((T("时序报告 %s 里有 `All user specified timing constraints are met.`",
                          "timing report %s contains `All user specified timing constraints are met.`") % trpt[-1],
                        "All user specified timing constraints are met." in t))
    if bitname:
        bp = os.path.join(wd, os.path.basename(bitname))
        verdict.append((T("bit 产出 %s", "bit written: %s") % os.path.basename(bitname), os.path.isfile(bp)))

    print(T("\n---- 验收 ----", "\n---- acceptance ----"))
    allok = True
    for what, good in verdict:
        print("  %-4s %s" % ("OK" if good else T("★不合格", "★FAIL"), what))
        allok = allok and good
    if not verdict:
        print(T("  (没抓到可判的输出 —— 看 %s)", "  (no output to judge -- look at %s)") % run)
        allok = False
    print(T("\n下一步(功能验收,时序合格也必须跑):", "\nnext (functional acceptance, required even when timing passes):"))
    #   烧 bit / 灌权重的命令各模型不一样(CNN 用 boot_ps_program.tcl、权重走串口;LLM 用 load_sd_any.tcl),
    #     这里不再写死一种,交给 prepare 按清单列。
    print(T("  python aivado.py prepare %s     # 列出这个模型烧 bit、灌权重、deploy 的命令",
            "  python aivado.py prepare %s     # lists this model's commands to program the bit, load weights and deploy") % name)
    print(T("  ☆时序与功能**两条都要过** —— 一颗 bit 可以「时序违例但板上逐位 golden」"
            "(见 docs/踩坑总账-开发教训汇总.md §9.55);只看一边的验收会放它过去。",
            "  ☆timing and function **must both pass** -- a bit can violate timing yet match the golden "
            "reference bit for bit on the board (see docs/踩坑总账-开发教训汇总.md (Chinese) §9.55, the pitfall log); "
            "checking only one side lets it through."))
    return 0 if (rc == 0 and allok) else 1


if __name__ == "__main__":
    sys.exit(main())
