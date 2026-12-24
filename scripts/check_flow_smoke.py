#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_flow_smoke.py —— 冒烟:论文流程(import-hf → dse → generate)在【干净 clone】里能跑通。

    python scripts/check_flow_smoke.py

为什么有这个:`aivado import-hf` 的输入是 HF 的 config.json,而真实检查点按仓库政策不入库
  —— 没有替代输入的话,克隆下来的人没法执行流程第一步,它坏了也没人知道。
  `models/hf_configs/` 放了**每个受支持家族一份**(共 10 份)手写的最小架构配置
  (只有架构字段,不含权重;见踩坑总账 §9.48),本脚本用它们:
    1) 每份都跑一遍 hf2net,生成的层表必须非空、类型齐全;
    2) 对生成的层表跑 dse.layer_cost(交付档),每层都要算得出正数拍数;
    3) 再真跑一次 `aivado generate`(能力③),核对**导出树里的算子目录 == DSE 选的算子**
       以及**导出工程的 build_stage2.tcl 与 run_sim.sh 用的是这个模型
       自己的 DSE 档位** —— 原样拷贝一份档位写死(`DRAM_WIDE POOL_T8`)的 tcl 时,
       照它建出来的 bit 不是 DSE 为这个模型挑的硬件(§9.68)。
       —— 不是数文件个数,也不是"跟上次一样多"(那只证明没变、不证明对)。
       负对照:让导出悄悄丢掉 pool(DSE 仍要 pool)→ 报「缺 pool」并 exit=1。
  这三步都不需要板子/Verilator/Vivado,几秒。
    4) 导出的工程**真的拿去仿真**(_check_exported_sims;28 核机器上三个台并行约 3 分钟,要 Verilator ≥5.0,
       Windows 上在 WSL 里跑):resnet20 和 vgg16 的自包含卷积台(逐位对 golden,并核对台测的档位 == DSE 选的),
       外加一张 DSE 配了 512 位 GEMM 权重读通路(ACC_GEMM_WT_RD512)的 transformer 层表的整颗 SoC(mvm,日志里要有
       512 位读口真的成交过的那一行)。前三步只证明「生成出来了」;2026-12-18 之前 DSE 配了 512 位读通路的 transformer
       工程一个都编不过、vgg16 的卷积台 1124/1152 错,前三步全绿。
       没有 Verilator 时本脚本返回 2 = SKIP(不当成通过);`--no-sim` 只跑前三步,同样返回 2。

它证明什么、不证明什么:证明"这条链路没断"、导出的工程里上面三个台能编能过;**不**证明估算准(那要板级实测,
  见 models/verify_calib.py)、不证明生成的 RTL 能综合(那要 Vivado)、也不是全部算子台 / 全部层表都仿了
  (那是 tb/regress_all.sh 与各导出树的 `bash run_sim.sh all`)。
"""
import glob
import io
import json
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "models"))

EXPECT_TYPES = {"ln", "proj", "mvm", "softmax", "elementwise"}


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    os.chdir(ROOT)
    import dse

    cfgs = sorted(glob.glob(os.path.join("models", "hf_configs", "*.json")))
    if not cfgs:
        print("找不到 models/hf_configs/*.json")
        return 1
    bad = 0
    tmp = tempfile.mkdtemp(prefix="aivado_flow_")
    for c in cfgs:
        name = os.path.basename(c)[:-5]
        out = os.path.join(tmp, name + ".net.json")
        r = subprocess.run([sys.executable, os.path.join("models", "hf2net.py"), c, "-o", out],
                           capture_output=True, text=True, encoding="utf-8", errors="replace")
        if r.returncode != 0 or not os.path.exists(out):
            print("  %-16s import-hf 失败:%s" % (name, (r.stderr or r.stdout).strip()[:120]))
            bad += 1
            continue
        spec = json.load(io.open(out, encoding="utf-8"))
        layers = spec.get("layers", [])
        types = {l["type"] for l in layers}
        #   交付档:transformer 一族按 Tout16 / DRAM_DW=256 估
        tot, neg = 0, 0
        for l in layers:
            try:
                v = dse.layer_cost(l, 16, 16, 1 << 14, 256, (False, False))["latency"]
            except Exception as e:
                print("  %-16s dse 在 %s 层上抛异常:%s" % (name, l.get("type"), e))
                neg += 1
                break
            if v <= 0:
                neg += 1
            tot += v
        ok = layers and (types & EXPECT_TYPES) and neg == 0
        bad += 0 if ok else 1
        print("  %-16s %3d 层 %-42s dse 合计 %12s 拍  %s"
              % (name, len(layers), "/".join(sorted(types)), f"{tot:,}", "ok" if ok else "★异常"))
    bad += _check_all_nets(dse)
    #   DSE 的精度维度 / MX 算子 / 目标函数(容许损失的边界、解码与档位无关、CNN 不变、GPT-2 / Gemma / DeiT / ViT 按各自的精度数据选)
    import test_dse_precision
    bad += 1 if test_dse_precision.main() else 0
    #   第三步可能返回 2 = SKIP(第四步的仿真缺 Verilator,或者带了 --no-sim)。SKIP 不是失败,
    #     也不是通过 —— 别把它加进 bad,否则会打出 FAIL。
    g = _check_generate(tmp)
    skipped = (g == 2)
    bad += 0 if g in (0, 2) else g
    bad += _check_bad_inputs_and_shell(tmp)
    #   导出工程每个上百 MB(第四步有三个):过了 / 跳过了就把整个临时目录删掉;有失败时留着 —— 第四步里没过的那个工程
    #     (日志和编译输出都在里面)印出路径,过了的那几个照删。
    import shutil
    for d in _SIM_DESTS:
        if d in _SIM_KEEP:
            print("  (没过的导出工程留着:%s)" % d)
        else:
            shutil.rmtree(d, ignore_errors=True)
    if bad:
        print("FAIL")
        return 1
    shutil.rmtree(tmp, ignore_errors=True)
    if skipped:
        print("SKIP:前面几步都过了,但第四步(导出工程的仿真)没有跑 —— 见上面那一行的原因")
        return 2
    print("PASS")
    return 0


def _check_bad_inputs_and_shell(tmp):
    """两件事(新用户试用时最先碰到的两类问题):
      ① 坏输入要被一两行说明拒绝,不能是 traceback,也不能照样「成功」—— 空层表、缺字段、字符串当数、顶层是数组、带 BOM 的合法文件;
      ② 交互式命令行(aivado.py shell)一条流程走得通:读模型 → DSE → 报告,输错命令和缺前置条件时会话不死。
    返回失败条数。"""
    bad = 0
    env = dict(os.environ, AIVADO_LANG="zh", PYTHONIOENCODING="utf-8")

    def run(args, stdin=None):
        r = subprocess.run([sys.executable, "aivado.py"] + args, capture_output=True, text=True, encoding="utf-8",
                           errors="replace", env=env, input=stdin)
        return r.returncode, (r.stdout or "") + (r.stderr or "")

    good = io.open(os.path.join("models", "nets", "resnet20.json"), encoding="utf-8").read()
    cases = [
        ("empty",   '{"name":"x","layers":[]}',                                                     1, "[S3]"),
        ("list",    "[1,2]",                                                                        1, "[S1]"),
        ("missing", '{"name":"x","layers":[{"name":"c","type":"conv","cin":3,"cout":8}]}',          1, "[S6]"),
        ("strnum",  '{"name":"x","layers":[{"name":"c","type":"conv","cin":"3","cout":8,"h":8,"w":8}]}', 1, "[S5]"),
        ("negative", '{"name":"x","layers":[{"name":"c","type":"conv","cin":-3,"cout":8,"h":8,"w":8}]}', 1, "[L1]"),
        ("bom",     "﻿" + good,                                                                0, "结论"),
    ]
    for name, text, want_rc, want_txt in cases:
        p = os.path.join(tmp, "bad_%s.json" % name)
        io.open(p, "w", encoding="utf-8").write(text)
        for cmd in (["dse", p, "--brief"], ["generate", p, os.path.join(tmp, "gen_" + name)]):
            if cmd[0] == "generate" and want_rc == 0:
                continue                              # 合法的那份不在这里再导出一遍(_check_generate 已经做了)
            rc, out = run(cmd)
            ok = rc == want_rc and want_txt in out and "Traceback" not in out
            if cmd[0] == "generate" and os.path.isdir(cmd[2]):
                ok = False                            # 被拒绝的输入不该留下导出目录
            if not ok:
                bad += 1
                print("  ★坏输入 %-8s `%s`:退出码 %d(要 %d),输出里%s %r%s"
                      % (name, cmd[0], rc, want_rc, "有" if want_txt in out else "没有", want_txt,
                         ",而且有 Traceback" if "Traceback" in out else ""))
    print("  坏输入:%d 种 × dse / generate %s" % (len(cases), "都被说明着拒绝(带 BOM 的合法文件照常出报告)" if not bad else "★有不对的,见上"))

    #   非交互的 shell(-x / 管道)遇错即停、有命令失败时退出码 1;-k 接着跑。三件事各看一遍:
    #     ① -k:输错命令、缺前置条件、读不到文件之后会话都还在,后面的命令照常出结果(退出码 1,因为确实有失败的);
    #     ② 全对的一串:退出码 0;③ 不加 -k:第一条失败之后不再往下跑。
    script = "run_dse; read_model nosuch_model; read_model resnet20; run_dsee; run_dse; report_latency; report_design; current_design"
    rc, out = run(["shell", "-k", "-x", script])
    #   ResNet-20 的 report_design 印统一最优的阵列:2026-12-09 卷积 512 缺省可选起是 64×32(交付 bit 是 32×32 + 512,只差 0.1%)
    want = ["还没有当前设计", "找不到层表", "是不是 run_dse", "阵列 Tin×Tout = 64×32", "选定硬件", "层数  21", "DSE     已跑"]
    miss = [w for w in want if w not in out]
    rc2, out2 = run(["shell", "-x", "read_model resnet20; run_dse; report_latency"])
    rc3, out3 = run(["shell", "-x", "read_model nosuch_model; echo MARK_AFTER_FAILURE"])
    why = []
    if rc != 1 or miss or "Traceback" in out:
        why.append("-k 那一串:退出码 %d(要 1),缺 %s%s" % (rc, miss, ",有 Traceback" if "Traceback" in out else ""))
    if rc2 != 0 or "选定硬件" not in out2:
        why.append("全对的一串:退出码 %d(要 0)" % rc2)
    if rc3 != 1 or "MARK_AFTER_FAILURE" in out3:
        why.append("遇错即停:退出码 %d(要 1),失败之后%s往下跑" % (rc3, "还在" if "MARK_AFTER_FAILURE" in out3 else "没有"))
    if why:
        bad += 1
        print("  ★shell:" + ";".join(why))
    else:
        print("  shell:读模型 → DSE → 报告走通(退出码 0);-k 时输错命令、缺前置条件、读不到文件之后会话都还在;不加 -k 遇错即停(退出码 1)")
    return bad


def _check_all_nets(dse):
    """第二步半:仓库里**每一份** `models/nets/*.json` 的每一层都要算得出正数拍数。

    ★为什么单独一步:上面那两步只走 `models/hf_configs/` 那几份 transformer 配置,
      而仓库真正交付的是 `models/nets/` 下的 10 份规格(含 CNN、含 depthwise、含玩具 mvm 路径)。
      「某个算子形状让成本模型抛异常 / 返回 0」这种事,只有把 10 份都过一遍才看得见
      (例:只有 depthwise 层才走到的分支,DSE-逐算子标定 §4)。
    ★判据是"算得出正数",**不是"算得准"**(准不准看 models/verify_calib.py 的板级对照)。
    """
    print("--- 第二步半:10 份交付规格逐层算得出来(不是算得准)")
    bad = 0
    for f in sorted(glob.glob(os.path.join("models", "nets", "*.json"))):
        name = os.path.basename(f)[:-5]
        spec = json.load(io.open(f, encoding="utf-8"))
        prec = dse.model_precision(spec)
        tout = 32 if prec == "int8" else 16      # 交付档
        tot, issues = 0, []
        for i, l in enumerate(spec.get("layers", [])):
            try:
                #   only = 只在某种固件下才有的层(例如 Qwen MX 解码的 bias 加):整网合计里默认是 0,形状照样要算得出来
                r = dse.layer_cost(dict(l, only=None) if l.get("only") else l, tout, tout, 1 << 17, 256, (False, False))
            except Exception as e:
                issues.append("层%d(%s) 抛 %s" % (i, l.get("type"), type(e).__name__))
                continue
            if r["latency"] <= 0:
                issues.append("层%d(%s) latency=%s" % (i, l.get("type"), r["latency"]))
            if r["compute"] <= 0:
                issues.append("层%d(%s) compute=0 —— 这个形状大概没被建模到" % (i, l.get("type")))
            #   最要紧的一条:类型没被建模过时,dse 会掉进通用式兜底、算出一个看着挺像的数字。
            #     没有 `modeled` 标志时,本检查的负对照(塞一个 type:"nosuchop")**照样 PASS**。
            if not r.get("modeled", True):
                issues.append("层%d 类型 %r 未建模 —— dse 套了 conv 通用式，"
                              "数字不可信" % (i, l.get("type")))
            tot += 0 if l.get("only") else r["latency"]
        bad += 1 if issues else 0
        print("  %-18s %3d 层 %5s 合计 %14s 拍  %s"
              % (name, len(spec.get("layers", [])), prec, f"{tot:,}",
                 "★ " + ";".join(issues[:2]) if issues else "ok"))
    return bad


def _check_stage2_defines(dest, spec):
    """判据:导出树里 **ZCU102** 的 build_stage2.tcl,其 `-verilog_define` 要是这个模型
    自己的 DSE 档位;run_sim.sh 要带上其中**加速器侧**那部分。

    为什么有这条(踩坑总账 §9.68):
      若导出器把板目录里档位写死(`DRAM_WIDE POOL_T8`)的 `build_stage2.tcl` 原样拷过去,
      一棵导出树里就有两套真相:
        · RTL / run_sim.sh / gui_hier  —— 按 DSE 选的来(resnet20: TOUT_T32/POOL_T32/...)
        · build_stage2.tcl             —— 写死 POOL_T8、没有阵列档、没有 DISABLE_*
      照它建出来的 bit **不是 DSE 为这个模型挑的那套硬件**。
      交付的那几颗 bit 走仓库里手写的 recipe,**不经过这条路**,所以交付面上看不出这个问题,
        只有"拿自己模型来跑的人"会碰到,而他没有参照物 —— 因此要由这条判据盯着。

    三条:
      ① DSE 给的每个宏都在 synth_design 行里(时钟档允许被**按板翻译** —— 那块板没有
         这一档时导出器会摘掉并落回本板默认,见 export_project._probe_soc_clk_tiers);
      ② 同一个旋钮族不能有两个档(`POOL_T8` 和 `POOL_T32` 同时在 = 谁赢看 ifdef 顺序);
      ③ run_sim.sh 要带上 DSE 的**加速器侧**宏(`export_project._sim_defines` 的那套):
         漏了的典型后果是 `CI8_NARROW_ACC` —— 它在 soc.v 里决定加速器 AXI 宽度,
         不传就是**仿真 512bit / bit 256bit**,仿真过了也不代表烧的那套验过。
    """
    import re as _re
    sys.path.insert(0, os.path.join(ROOT, "gui"))
    import export_project as _E
    import dse_to_build as _d2b
    want = [d for d in (_d2b.build_config(spec) or {}).get("defines", []) if d]
    tcl = os.path.join(dest, "fpga", "zcu102", "scripts", "build_stage2.tcl")
    if not want or not os.path.isfile(tcl):
        print("  ★判据失效:DSE 没给 defines,或导出树里没有 ZCU102 的 build_stage2.tcl")
        return 1
    src = io.open(tcl, encoding="utf-8", errors="replace").read()
    m = _re.search(r"^synth_design\b.*?-include_dirs", src, _re.S | _re.M)
    got = _re.findall(r"-verilog_define\s+(\S+)", m.group(0)) if m else []
    bad = []
    #   ① 少了哪个(时钟档例外:允许按板翻译)
    miss = [d for d in want if d not in got
            and not _re.fullmatch(r"SOC_\d+MHZ|UART_BIT_DIV=\d+", d.split("=")[0] +
                                  ("=" + d.split("=")[1] if "=" in d else ""))]
    if miss:
        bad.append("build_stage2.tcl 少了 DSE 的档位:%s —— 照它建出来的不是本模型的硬件"
                   % " ".join(miss))
    #   ② 同族两档
    fam = {}
    for d in got:
        fam.setdefault(_E._stage2_family(d), []).append(d)
    for f, ds in sorted(fam.items()):
        if len(set(ds)) > 1:
            bad.append("同一个旋钮族有两个档:%s —— 谁生效取决于 RTL 里 ifdef 的先后" % ds)
    #   ④ 启动 ROM 的 hex 打包宽度必须等于设计里的 DW(踩坑总账 §9.72)
    #     zcu102_top_psonly.v: `ifdef TS_WIDE -> DW=256,否则 128(TS_DW64 → 64);axi4_bram 用 .DATA_WIDTH(DW)。
    #     宽度不符**不会报错**:$readmemh 把窄值零扩展进宽条目 -> 每隔 DW/2 字节一片 0
    #     -> CPU 取到 0 -> illegal instruction -> trap 到 mtvec=0 -> 板子一个字都不出。
    #     ☆「按模型生成工程」时出过这个回归:defines 写死、没有 TS_WIDE 时,
    #       DW=128 与写死的 128 位打包刚好对上;带上 TS_WIDE 之后 DW 变 256 而打包没跟。
    #       **两处必须一致、而只有一处是推导出来的** —— 所以这里机械对账。
    sh = os.path.join(dest, "fpga", "zcu102", "scripts", "run_stage2.sh")
    if os.path.isfile(sh) and m:
        _ts = ("TS_WIDE" in got)
        _want = 256 if _ts else 128
        _s = io.open(sh, encoding="utf-8", errors="replace").read()
        #   允许两种写法:写死宽度,或从 build_stage2.tcl 推导(推导视为永远正确)
        _derived = ("TS_WIDE" in _s and "BOOTW" in _s)
        #   逐行找,别在正则里写换行(本仓库的 heredoc 会把它吃掉)
        _hard = []
        for _ln in _s.splitlines():
            if "hex32wide.py" in _ln and "BOOTW" not in _ln:
                _mm = _re.search(r"(\d{2,3})\s*$", _ln)
                if _mm:
                    _hard.append(_mm.group(1))
        if not _derived:
            if not _hard:
                bad.append("run_stage2.sh 里认不出启动 ROM 的打包宽度 —— 无法对账")
            elif int(_hard[-1]) != _want:
                bad.append("启动 ROM 打包 %s bit,而 defines %s TS_WIDE ⇒ 设计里 DW=%d —— "
                           "宽度不符时 $readmemh 零扩展, 每隔 DW/2 字节一片 0, "
                           "CPU 取到 0 就 illegal instruction(§9.72 实测)"
                           % (_hard[-1], "含" if _ts else "不含", _want))
        print("  启动 ROM 宽度:%s(defines %s TS_WIDE ⇒ 应 %d bit)"
              % ("从 build_stage2.tcl 推导" if _derived else (_hard[-1] + " bit" if _hard else "?"),
                 "含" if _ts else "不含", _want))

    #   ⑤ ZCU102 的纯 PS 平台(PL DDR4 平台 2026-12-09 删了,build_stage2.tcl 本身就是纯 PS 版;板级顶层 zcu102_top_psonly):
    #     program_ps.tcl / ps/fsbl.elf 是导出器生成或拷进去的(仓库里没有这几个路径,check_portable_paths 的
    #     GENERATED_IN_EXPORT 靠这里兜底)。判据:这几件都在,纯 PS 顶层 / 路由 / 约束也拷进来了;build_stage2.tcl 的顶层是
    #     zcu102_top_psonly、HP 口占位行已经换掉;run_stage2.sh 读 build_stage2.tcl、出 zcu102_ps.bit、没有 MEM。
    zdir = os.path.join(dest, "fpga", "zcu102")
    ps_miss = ["/".join(f) for f in (("scripts", "program_ps.tcl"), ("ps", "fsbl.elf"),
                                     ("psonly", "zcu102_top_psonly.v"), ("psonly", "axi_router_psonly.v"),
                                     ("constrs", "zcu102_psonly.xdc"))
               if not os.path.isfile(os.path.join(zdir, *f))]
    if ps_miss:
        bad.append("导出树里缺 ZCU102 纯 PS 平台的 %s —— run_stage2.sh 要用" % " ".join(ps_miss))
    else:
        psrc = io.open(tcl, encoding="utf-8", errors="replace").read()
        if not m or "-top zcu102_top_psonly" not in m.group(0):
            bad.append("build_stage2.tcl 的 synth_design 顶层不是 zcu102_top_psonly(纯 PS 平台)")
        if "# @HP_PORTS@" in psrc:
            bad.append("build_stage2.tcl 里 HP 口占位行还在 —— 导出器没按宏集开 HP 口")
        if os.path.isfile(sh):
            _s2 = io.open(sh, encoding="utf-8", errors="replace").read()
            if "BUILD_TCL=build_stage2.tcl" not in _s2 or "BIT=zcu102_ps.bit" not in _s2 or 'MEM="${MEM:-' in _s2:
                bad.append("run_stage2.sh 没有走纯 PS 平台(BUILD_TCL=build_stage2.tcl、BIT=zcu102_ps.bit、没有 MEM)")
    print("  ZCU102 纯 PS 平台:%s" % ("缺 " + " ".join(ps_miss) if ps_miss else
                                     "program_ps.tcl / fsbl.elf / 纯 PS 顶层都在,build_stage2.tcl 顶层 zcu102_top_psonly、HP 口已按宏集开"))

    #   ③ 仿真侧带上加速器那部分
    sim = os.path.join(dest, "run_sim.sh")
    sim_want = _E._sim_defines(want)
    sim_miss = []
    if os.path.isfile(sim):
        ssim = io.open(sim, encoding="utf-8", errors="replace").read()
        sim_miss = [d for d in sim_want if ("+define+" + d) not in ssim]
    if sim_miss:
        bad.append("run_sim.sh 少了加速器侧的 %s —— 仿的和烧的不是同一套配置"
                   % " ".join(sim_miss))
    print("  本模型档位:build_stage2.tcl %d 个(DSE 要 %d)、run_sim.sh 加速器侧 %d 个  %s"
          % (len(got), len(want), len(sim_want) - len(sim_miss), "ok" if not bad else "★"))
    for b in bad:
        print("    ★" + b)
    return 1 if bad else 0


def _check_generate(tmp):
    """第三步:`aivado generate` 真跑一遍,并核对【生成的算子目录 == DSE 选的算子】。

    ★判据不是"文件数 > 0",也不是"跟上次一样多"(后者只证明没变,不证明对)。
      判据 = **DSE 给这个模型选了哪几个算子,导出树里就得正好有那几个 op_<key>/ 目录**。
      这条抓的失败模式:算子键没注册/被静默丢掉时,画布和导出工程会缺算子而
      一句警告都不打(例:depthwise,见 gui/acc_nodes.py)。
    ★通过之后接第四步:让**导出树自己**的台跑起来、拿 golden 比(见 _check_exported_sims;`--no-sim` 不跑)。
    """
    import dse_to_build
    net = os.path.join("models", "nets", "resnet20.json")
    dest = os.path.join(tmp, "gen_smoke")
    print("--- 第三步:aivado generate(能力③)")
    r = subprocess.run([sys.executable, "aivado.py", "generate", net, dest],
                       capture_output=True, text=True, encoding="utf-8", errors="replace")
    if r.returncode != 0:
        print("  generate 失败:%s" % ((r.stderr or r.stdout).strip()[-300:]))
        return 1
    spec = json.load(io.open(net, encoding="utf-8"))
    want = set(dse_to_build.build_config(spec).get("keys", []))
    got = {d[3:] for d in os.listdir(os.path.join(dest, "rtl"))
           if d.startswith("op_") and os.path.isdir(os.path.join(dest, "rtl", d))} \
        if os.path.isdir(os.path.join(dest, "rtl")) else set()
    n_rtl = 0
    rtlf = os.path.join(dest, "rtl.f")
    if os.path.exists(rtlf):
        n_rtl = sum(1 for ln in io.open(rtlf, encoding="utf-8") if ln.strip())
    have_sim = os.path.exists(os.path.join(dest, "run_sim.sh"))
    hier_ok, hier_why = _check_gui_hier(dest, want)
    ok = bool(want) and want == got and n_rtl > 0 and have_sim and hier_ok
    print("  DSE 选的算子 %-22s 导出树里的 %-22s rtl.f %d 个  run_sim.sh %s  %s"
          % (",".join(sorted(want)) or "(空)", ",".join(sorted(got)) or "(空)",
             n_rtl, "有" if have_sim else "无", "ok" if ok else "★不一致"))
    print("  GUI↔RTL 层次:%s" % hier_why)
    if not ok and want != got:
        print("    ★缺 %s / 多 %s —— 算子键没注册或被静默丢掉时就是这个样子"
              % (",".join(sorted(want - got)) or "-", ",".join(sorted(got - want)) or "-"))
    #   导出树那份判据文件也验一遍(它是"跑通没跑通"的唯一裁判)
    bad_v = (_check_verdict_sh(dest) + _check_no_dup_modules(dest)
             + _check_no_dup_modules_src())
    #   再核「导出工程的 Vivado 脚本/仿真用的是本模型自己的档位」(§9.68)
    bad_v += _check_stage2_defines(dest, spec)
    if ok and not bad_v:
        return _check_exported_sims(tmp, dest, dse_to_build)
    return (0 if ok else 1) or bad_v


#   ---- 判据表:每一种措辞都是从 tb/*/*.v 里 grep 出来的真实字符串 ----
#     通过一族 / 不通过一族 / 判不了。"判不了"必须返回 2(当失败),不能当通过。
VERDICT_CASES = [
    # (名字, 日志内容, 期望返回码)
    ("小误差通过", "small error! dat_out_hardware[head 0][H 0][W 1][CH 2]=0.01\n"
                   "=============================\n\t  result small error\n=====", 0),
    ("conv自包含通过", "===== INT8 CONV 端到端 PASS (1152/1152 全对) =====", 0),
    ("convSoC通过", "\t  INT8 CONV PASS (bit-exact)", 0),
    ("pool通过", "\t  POOL INT8 PASS (bit-exact)", 0),
    ("isa28通过", "tb_isa28 PASS: 28 向量全部与 Python 模型逐位一致", 0),
    ("不符", "\t  result mismatch   ", 1),
    ("conv自包含失败", "##### INT8 CONV FAIL: 1152/1152 错 #####", 1),
    ("convSoC失败", "\t  INT8 CONV MISMATCH", 1),
    ("pool失败", "\t  POOL INT8 MISMATCH", 1),
    ("isa28失败", "tb_isa28 FAIL: 3/28 不一致", 1),
    ("大误差", "large error! dat_out_hardware[head 0][H 0][W 1][CH 2]=9.9", 1),
    ("逐元素不符", "MISMATCH! out[co=0 h=0 w=0] hw=5 gold=7", 1),
    ("跑到上限没判据", "[tb_soc] 启动\n到达 MAX_CYCLES,强制结束", 2),
    ("空日志", "", 2),
]


def _check_verdict_sh(dest):
    """导出树 `sim/verdict.sh` 的判据表。返回 0=好 / 1=坏。

    ★它是三个 run_*.sh 共用的唯一裁判,而那些 tb **判不符时也是 `$finish`(退出码 0)**
      —— 所以判据只能靠解析 tb 印的那行字。正则改坏 = 所有导出工程一起变绿。
    ★bash 找不到时**如实跳过**(不当通过)。
    """
    import shutil
    import tempfile
    v = os.path.join(dest, "sim", "verdict.sh")
    print("--- 第三步半:导出树的判据文件 sim/verdict.sh")
    if not os.path.exists(v):
        print("  ★没有 sim/verdict.sh —— 三个 run_*.sh 都 source 它,缺了就没有判据")
        return 1
    bash = shutil.which("bash")
    if not bash:
        print("  跳过:本机没有 bash(判据文件是 shell)。**不当成通过**")
        return 0
    #   交给 bash 的路径一律用【相对路径】,并把工作目录设到临时目录。
    #     传 `C:/Users/...` 这样的绝对路径不行:Git Bash 认,但 Windows 上 PATH 里排第一的
    #     `bash` 常常是 WSL 的启动器(WindowsApps\bash.exe),它那边的盘符是 /mnt/c/...,
    #     `C:/...` 打不开 → 14 条判据全部读不到返回码 → 报成「14 种措辞全错」,看着像判据文件
    #     被改坏了,其实是一条都没跑。相对路径 + cwd 两种 bash 都认(WSL 启动器会自己换算 cwd)。
    d = tempfile.mkdtemp(prefix="aivado_verdict_")
    shutil.copyfile(v, os.path.join(d, "verdict.sh"))
    lines = ['. ./verdict.sh || exit 9']
    for i, (_n, body, _want) in enumerate(VERDICT_CASES):
        f = "log%d.txt" % i
        io.open(os.path.join(d, f), "w", encoding="utf-8", newline="\n").write(body + "\n")
        lines.append('aivado_verdict t%d "%s" 0 tb >/dev/null 2>&1; echo "%d $?"' % (i, f, i))
    io.open(os.path.join(d, "t.sh"), "w", encoding="utf-8", newline="\n").write("\n".join(lines) + "\n")
    r = subprocess.run([bash, "t.sh"], capture_output=True, text=True,
                       encoding="utf-8", errors="replace", cwd=d)
    got = {}
    for ln in (r.stdout or "").splitlines():
        p = ln.split()
        if len(p) == 2 and p[0].isdigit():
            got[int(p[0])] = int(p[1])
    if not got:
        #   一条返回码都没读到 = bash 根本没把脚本跑起来。这跟「判据错了」是两回事,分开说;
        #   但照样判失败 —— 判不了不能当通过。
        shutil.rmtree(d, ignore_errors=True)
        err = ((r.stderr or "").strip().splitlines() or ["(没有任何输出)"])[0]
        print("  ★判据表一条都没跑起来(bash=%s, rc=%s):%s" % (bash, r.returncode, err[:140]))
        print("    这不是判据文件的问题,是这台机器上的 bash 没能执行测试脚本。")
        return 1
    bad = []
    for i, (n, _b, want) in enumerate(VERDICT_CASES):
        if got.get(i) != want:
            bad.append("%s(期望 %d 得 %s)" % (n, want, got.get(i)))
    shutil.rmtree(d, ignore_errors=True)
    print("  判据表 %d 种措辞(都从 tb/*/*.v grep 来的):%s"
          % (len(VERDICT_CASES), "全对" if not bad else "★" + "；".join(bad)))
    if bad:
        print("    ★这份文件是三个 run_*.sh 唯一的判据(tb 判不符时也是 $finish → rc=0),")
        print("      正则改坏就等于所有导出工程一起变绿。")
        return 1
    return 0


RE_MODULE = re.compile(r"^\s*module\s+([A-Za-z_]\w*)", re.M)


def _check_no_dup_modules(dest):
    """导出树的每个 `sim/<tb>/` 里,两个文件不许声明同一个 module。返回 0=好 / 1=坏。

    ★为什么要守:例如 `tb/tb_soc_mvmtrp/tb_soc_iv.v` 是**旧 iverilog 版**,
      里面写的也是 `module tb_soc_mvmtrp;`,但**没有** MVMTRP_COSIM 自测块。
      源码树的 build.sh 用**显式文件列表**,永远编不到它;导出树把整个 tb 目录拷过去、
      `run_sim.sh` 再 `find "$SIMDIR" -name '*.v'` 全收 → 两个同名 module →
      verilator 只吐一条 `%Warning-MODDUP`(被 `-Wno-fatal` 淹掉),**保留先出现的那个**
      (`_iv` 按名字排前)、丢掉真 tb。
      后果:`run_sim.sh mvmtrp` 跑的是另一个台,tb 永不发 input-ready,驱动停在
      "waiting for tb to load feature + weights",而 MAX_CYCLES 默认 2e9 = 等于永远。
      对照:源码树几秒 PASS,导出树一直等下去。**症状是挂住,不是报错。**
    ⚠ 只查**同一个 sim/<tb>/ 目录内**的冲突 —— 那正是 run_sim.sh 的 `find` 范围。
      跨目录同名是正常的(每个 tb 目录都有一份 axi4_ram_wide.v 副本,各自独立编译)。
    """
    simd = os.path.join(dest, "sim")
    print("--- 第三步之三:导出树 sim/<tb>/ 内不许有同名 module")
    if not os.path.isdir(simd):
        print("  没有 sim/ —— 跳过")
        return 0
    bad = []
    n_dir = n_file = 0
    for tb in sorted(os.listdir(simd)):
        d = os.path.join(simd, tb)
        if not os.path.isdir(d):
            continue
        n_dir += 1
        owner = {}
        for f in sorted(os.listdir(d)):
            if not f.endswith((".v", ".sv")):
                continue
            n_file += 1
            try:
                txt = io.open(os.path.join(d, f), encoding="utf-8", errors="replace").read()
            except OSError:
                continue
            for m in set(RE_MODULE.findall(txt)):
                if m in owner:
                    bad.append("sim/%s/: %s 与 %s 都声明了 module %s" % (tb, owner[m], f, m))
                else:
                    owner[m] = f
    print("  %d 个 tb 目录 / %d 个 .v:%s"
          % (n_dir, n_file, "无同名" if not bad else "★" + "；".join(bad)))
    if bad:
        print("    ★verilator 只会吐一条 %Warning-MODDUP(被 -Wno-fatal 淹掉)然后**保留先出现的那个**,")
        print("      于是跑的可能是另一个测试台 —— 症状是挂住,不是报错。")
        return 1
    return 0


#   导出时跳过的文件(与 gui/export_project.py 里那条规则一致):`*_iv.v` 是旧 iverilog 版,
#     同名 module 会把真 tb 顶掉。这里必须**套用同一条规则**,否则扫出来的是导出树里不存在的冲突。
def _export_skips(fname):
    return fname.endswith("_iv.v")


def _check_no_dup_modules_src():
    """源码树 `tb/<dir>/` 里也不许有同名 module(按导出时的过滤规则)。返回 0=好 / 1=坏。

    ★为什么不能只扫导出树:flow-smoke 生成的是 **resnet20(CNN)**,不带 `tb_soc_mvmtrp` ——
      而真出过的那个 bug 就在 `tb_soc_mvmtrp/`。只扫导出树的话,这条守卫**报不出
      那个问题**(§9.29 的判据)。扫源码树 = 对所有 tb 都有效,一次覆盖。
    """
    tbroot = os.path.join(ROOT, "tb")
    print("--- 第三步之四:源码树 tb/<dir>/ 内不许有同名 module(按导出的过滤规则)")
    if not os.path.isdir(tbroot):
        print("  没有 tb/ —— 跳过")
        return 0
    bad = []
    n_dir = n_file = n_skip = 0
    for tb in sorted(os.listdir(tbroot)):
        d = os.path.join(tbroot, tb)
        if not os.path.isdir(d):
            continue
        n_dir += 1
        owner = {}
        for f in sorted(os.listdir(d)):
            if not f.endswith((".v", ".sv")):
                continue
            if _export_skips(f):
                n_skip += 1
                continue
            n_file += 1
            try:
                txt = io.open(os.path.join(d, f), encoding="utf-8", errors="replace").read()
            except OSError:
                continue
            for m in set(RE_MODULE.findall(txt)):
                if m in owner:
                    bad.append("tb/%s/: %s 与 %s 都声明了 module %s" % (tb, owner[m], f, m))
                else:
                    owner[m] = f
    print("  %d 个 tb 目录 / %d 个 .v(按导出规则跳过 %d 个 *_iv.v):%s"
          % (n_dir, n_file, n_skip, "无同名" if not bad else "★" + "；".join(bad)))
    if bad:
        print("    ★导出树会把同目录的 .v 全拷过去,run_sim.sh 再 `find *.v` 全收 →")
        print("      verilator 只吐一条 %Warning-MODDUP 然后保留先出现的那个 → 可能跑的是另一个台。")
        return 1
    return 0


def _check_gui_hier(dest, want):
    """GUI↔RTL 层次对应:`gui_hier/biriscv_soc.v` 在,且 DSE 选的每个算子都在里面有实例。

    ★为什么要有这条:`docs/Aivado-论文对齐.md` 把「导出 gui_hier 的顶层实例与
      画布节点 1:1」当成一条成立的能力,本条是它的判据。已知失败模式:`-m` 改加速器顶层名
      会让 `gui_hier` **整个生成不出来**(soc.v 例化的是字面名 `aivado_acc_flat`)——
      这不是"非致命":那意味着这个工程上 GUI↔RTL 的对应关系根本不存在。
    ★判据不数"实例总数"(那会把 `axi_width_resizer` 之类的胶水也算进去,一改就误报),
      而是问:**DSE 选的每个算子键,在 gui_hier 里都有一个实例吗**。
      这与第三步的算子集判据同一口径,能抓住"算子被静默丢掉"这个真实失败模式。
    """
    import re
    f = os.path.join(dest, "gui_hier", "biriscv_soc.v")
    if not os.path.exists(f):
        return False, "★gui_hier/biriscv_soc.v 没生成 —— 这个工程上 GUI↔RTL 的对应关系不存在"
    txt = io.open(f, encoding="utf-8", errors="replace").read()
    miss = [k for k in sorted(want) if not re.search(r"u_operator__u_%s\b" % re.escape(k), txt)]
    if miss:
        return False, "★gui_hier 里缺算子实例:%s" % ",".join(miss)
    return True, "gui_hier/biriscv_soc.v 在,%d 个算子实例都在(%s)" % (
        len(want), ",".join(sorted(want)))


#   ---- 第四步:导出的工程真的拿去仿真 ----
#   按这个顺序找第一张 DSE 配了 512 位 GEMM 权重读通路的 transformer 层表(都没有 → 判失败,见 _check_exported_sims)
SIM_RD512_NETS = ("gpt2_small", "tinystories", "qwen05b", "gemma3_270m")
#   src/operator/common/acc_rd512.vh:这三条任一条 → 平台宏 ACC_RD512 → soc.v 去接加速器顶层的 dmax_* 口
RD512_MACROS = ("ACC_GEMM_WT_RD512", "ACC_MX_RD512", "ACC_CONV_WT_RD512")
SIM_TIMEOUT_S = 1500
_SIM_DESTS, _SIM_KEEP = [], set()      # 第四步用过的导出目录 / 其中没过、要留下的(main 末尾按这两张表清)


def _wsl_path(p):
    r"""Windows 路径 -> WSL 路径(C:\dir -> /mnt/c/dir)。别调 `wsl wslpath`:传参时反斜杠会被吃掉(同 quickstart.py)。"""
    p = os.path.abspath(p)
    drive, rest = os.path.splitdrive(p)
    if not drive:
        return p.replace("\\", "/")
    return "/mnt/" + drive[0].lower() + rest.replace("\\", "/")


def _run_exported(dest, script, arg=""):
    """在导出树里跑它自己的脚本,返回 (退出码, 输出)。超时返回 (None, 已有输出)。
    Windows 上 Verilator 是 Linux 程序,只能进 WSL 跑(和 quickstart.py 同一种调法);别处直接 bash,相对路径 + cwd。"""
    if os.name == "nt":
        cmd = ["wsl", "--", "bash", "-lc", "cd '%s' && bash %s %s" % (_wsl_path(dest), script, arg)]
        cwd = None
    else:
        cmd = ["bash", script] + ([arg] if arg else [])
        cwd = dest
    try:
        r = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                           encoding="utf-8", errors="replace", timeout=SIM_TIMEOUT_S)
    except subprocess.TimeoutExpired as e:
        out = e.stdout or ""
        return None, out if isinstance(out, str) else out.decode("utf-8", "replace")
    except OSError as e:
        return 127, str(e)
    return r.returncode, r.stdout or ""


def _export_static_problems(dest, cfg):
    """导出树的静态核对(不要 Verilator),返回问题列表。三条都是 2026-12-18 真出过的:
      ① run_*.sh 过不了 bash -n(宏值里的单引号 16'h0001 没加引号,整份脚本语法错);
      ② DSE 的宏开了平台 512 位读口(soc.v 就去接 dmax_*),生成的加速器顶层却没有这组口 → Verilator PINNOTFOUND;
      ③ DSE 选的 Tin / Tout 档没传到自包含卷积台的编译命令里(少了 TIN_T64,台按 Tin = 16 编,输出全 0)。"""
    import shutil
    probs = []
    runs = sorted(f for f in os.listdir(dest) if f.startswith("run_") and f.endswith(".sh"))
    if not runs:
        probs.append("导出树里一份 run_*.sh 都没有")
    bash = shutil.which("bash")
    for f in runs if bash else []:
        #   相对路径 + cwd:PATH 里的 bash 是 WSL 启动器还是 Git Bash 都认(见 _check_verdict_sh 的说明)
        r = subprocess.run([bash, "-n", f], cwd=dest, capture_output=True, text=True, encoding="utf-8", errors="replace")
        if r.returncode != 0:
            probs.append("%s 过不了 bash -n:%s" % (f, ((r.stderr or r.stdout).strip().splitlines() or ["?"])[0][:140]))
    names = {d.split("=", 1)[0] for d in cfg.get("defines", [])}
    top = os.path.join(dest, "rtl", "interconnect", "aivado_acc_flat.v")
    top_txt = io.open(top, encoding="utf-8", errors="replace").read() if os.path.exists(top) else ""
    need = sorted(names & set(RD512_MACROS))
    if need and "dmax_arid_o" not in top_txt:
        probs.append("DSE 的宏里有 %s(平台 512 位读口 ACC_RD512 → soc.v 接 dmax_*),生成的顶层 rtl/interconnect/aivado_acc_flat.v "
                     "却没有 dmax_* 口" % " / ".join(need))
    sc = os.path.join(dest, "run_convint8.sh")
    if os.path.exists(sc):
        sc_txt = io.open(sc, encoding="utf-8", errors="replace").read()
        for d in ("TOUT_T%s" % cfg.get("tout"), "TIN_T%s" % cfg.get("tin")):
            if d in names and ("+define+" + d) not in sc_txt:
                probs.append("DSE 选了 %s,run_convint8.sh 的编译命令里却没有 +define+%s(台会按默认档编)" % (d, d))
    return probs


def _sim_conv_selfcontained(dest, cfg):
    """自包含卷积台:退出码 0 + tb 的逐位全对那一行 + tb 自己报的被测档位 == DSE 选的。返回 (状态, 一句话, 输出)。"""
    rc, out = _run_exported(dest, "run_convint8.sh")
    ok_line = [l.strip() for l in out.splitlines() if "INT8 CONV 端到端 PASS" in l]
    if rc != 0 or not ok_line:
        return "fail", "退出码 %s,没有「INT8 CONV 端到端 PASS」" % ("超时" if rc is None else rc), out
    #   台自己印的:[tb] 被测档位:Tin x Tout = 64 x 32,权重格式 INT4(…) —— 过了但测的不是 DSE 那一档,不算数。
    #     这一行在仿真日志里(脚本的屏幕输出只有进度和结论,VERBOSE=1 才把日志印出来),所以读日志文件。
    logs = glob.glob(os.path.join(dest, "sim", "*", "*", "run_convint8.log"))
    m = re.search(r"被测档位[::]\s*Tin x Tout = (\d+) x (\d+)[,,]\s*权重格式 (INT\d)",
                  "\n".join(io.open(f, encoding="utf-8", errors="replace").read() for f in logs))
    want = (int(cfg["tin"]), int(cfg["tout"]), "INT4" if cfg.get("conv_wt_format") == "int4w" else "INT8")
    got = (int(m.group(1)), int(m.group(2)), m.group(3)) if m else None
    if got != want:
        return "fail", "台过了,但它测的档位 %s 不是 DSE 选的 %s(Tin, Tout, 权重格式)" % (got, want), out
    return "pass", "%s;被测档位 %dx%d %s == DSE" % ((ok_line[0],) + want), out


def _sim_soc_mvm_rd512(dest, cfg):
    """整颗 SoC 的 mvm:退出码 0 + tb 的通过行 + 512 位读口真的成交过(tb/common/acc_rd512_slave.vh 印的那一行)。"""
    rc, out = _run_exported(dest, "run_sim.sh", "mvm")
    if rc != 0 or "result small error" not in out:
        return "fail", "退出码 %s,没有通过行「result small error」" % ("超时" if rc is None else rc), out
    logs = glob.glob(os.path.join(dest, "sim", "*", "*", "run_mvm.log"))
    hit = [l.strip() for f in logs for l in io.open(f, encoding="utf-8", errors="replace") if "512 位读口" in l and "第一笔" in l]
    if not hit:
        return "fail", "mvm 过了,但仿真日志里没有 512 位读口成交的那一行 —— 这次仿真没走到 ACC_GEMM_WT_RD512 的宽装载", out
    return "pass", "result small error;%s" % hit[0][:90], out


def _check_exported_sims(tmp, dest_resnet20, dse_to_build):
    """第四步:**导出的工程自己**把台跑起来对 golden(默认就跑;`--no-sim` 不跑,返回 2 = SKIP)。

    ★为什么需要这一步:前三步验的都是"生成出来的东西**看着**对"——层表算得出正数拍数、
      算子目录 == DSE 选的算子、rtl.f 非空、run_sim.sh 在。**没有一条判据说"它能跑"。**
      2026-12-18 查出来的两个缺陷都是这样漏过去的:DSE 给 transformer 配了 512 位 GEMM 权重读通路(ACC_GEMM_WT_RD512)
      之后,导出的顶层没有 dmax_* 口,五张 transformer 层表的工程 Verilator 都编不过;vgg16(64x32、INT4 权重)的
      自包含卷积台少传了 TIN_T64,1124/1152 错。
    ★跑哪三个(并行;28 核机器上合计约 3 分钟,主要是 Verilator 编译):
        resnet20  run_convint8.sh   自包含卷积台,32x32 / INT8,1152 个输出逐位对离线 golden
        vgg16     run_convint8.sh   同一个台,64x32 / INT4 权重 —— 还要核对台自己报的被测档位 == DSE 选的
        SIM_RD512_NETS 里第一张 DSE 配了 ACC_GEMM_WT_RD512 的层表   run_sim.sh mvm   整颗 SoC,tb 接了 512 位读口的从机,
                  日志里要有那条读口成交的行(没有 = 没走到宽装载,不算通过)
      仿真之前先做静态核对(_export_static_problems,不要 Verilator):没装 Verilator 的机器上也能抓到上面两个缺陷的成因。
    ★判据独立于被测物:golden 是 tb 自己按定点 / 浮点语义算的,不是上一版的输出。
    ★缺 Verilator 时返回 2(SKIP),不当成通过;静态核对不过照样是失败。
    """
    print("--- 第四步:导出的工程自己仿真(resnet20 / vgg16 的自包含卷积台 + 一张 512 位读通路 transformer 层表的整颗 SoC)")
    if "--no-sim" in sys.argv:
        print("  SKIP:带了 --no-sim,第四步没跑")
        return 2
    jobs = [("resnet20", dest_resnet20, dse_to_build.build_config(
        json.load(io.open(os.path.join("models", "nets", "resnet20.json"), encoding="utf-8"))), _sim_conv_selfcontained)]
    todo = [("vgg16", _sim_conv_selfcontained)]
    for n in SIM_RD512_NETS:
        f = os.path.join("models", "nets", n + ".json")
        if os.path.exists(f) and "ACC_GEMM_WT_RD512" in dse_to_build.build_config(
                json.load(io.open(f, encoding="utf-8"))).get("defines", []):
            todo.append((n, _sim_soc_mvm_rd512))
            break
    else:
        #   不是「没东西可测就算过」:这一步存在的理由就是那条读通路,DSE 不再选它时要有人来看一眼、换一张表
        print("  ★%s 里没有一张层表被 DSE 配成 ACC_GEMM_WT_RD512 —— 这一步要验的 512 位读通路没有对象了,"
              "换一张配了它的层表(改 SIM_RD512_NETS)" % " / ".join(SIM_RD512_NETS))
        return 1
    for name, fn in todo:
        net = os.path.join("models", "nets", name + ".json")
        dest = os.path.join(tmp, "gen_sim_" + name)
        _SIM_DESTS.append(dest)
        r = subprocess.run([sys.executable, "aivado.py", "generate", net, dest],
                           capture_output=True, text=True, encoding="utf-8", errors="replace")
        if r.returncode != 0:
            print("  ★%s:generate 失败:%s" % (name, (r.stderr or r.stdout).strip()[-300:]))
            return 1
        jobs.append((name, dest, dse_to_build.build_config(json.load(io.open(net, encoding="utf-8"))), fn))
    _SIM_DESTS.append(dest_resnet20)

    bad = 0
    for name, dest, cfg, _fn in jobs:
        probs = _export_static_problems(dest, cfg)
        for p in probs:
            print("  ★%s(静态):%s" % (name, p))
        if probs:
            bad += 1
            _SIM_KEEP.add(dest)
    if bad:
        return 1
    print("  静态核对 ok:run_*.sh 过 bash -n;开了 512 位读口的顶层有 dmax_*;卷积台的编译命令带着 DSE 的 Tin / Tout 档")

    #   Verilator 在不在,用 doctor 的那一份探法(环境变量 → PATH → nix store;Windows 上进 WSL 探)—— 别另写一份会漂移的
    sys.path.insert(0, os.path.join(ROOT, "scripts"))
    import doctor
    vl_ok, vl_what, _ = doctor.probe_verilator()
    if not vl_ok:
        print("  SKIP:%s —— 仿真没跑(Windows 上 Verilator 要装在 WSL 里;`python aivado.py doctor` 会探)" % vl_what)
        return 2

    import concurrent.futures
    import time
    t0 = time.time()
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(jobs)) as ex:
        futs = [(name, dest, ex.submit(fn, dest, cfg)) for name, dest, cfg, fn in jobs]
        for name, dest, fu in futs:
            st, why, out = fu.result()
            print("  %-12s %s  %s" % (name, "ok" if st == "pass" else "★FAIL", why))
            if st != "pass":
                bad += 1
                _SIM_KEEP.add(dest)
                for l in [l for l in out.strip().splitlines() if l.strip()][-12:]:
                    print("      " + l[:200])
    print("  (%s,三个台并行共 %.0f 秒)" % (vl_what, time.time() - t0))
    return 1 if bad else 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
