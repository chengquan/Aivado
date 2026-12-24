#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""test_premise_check.py —— 定理前提登记表的检查器(models/premise_check.py)在每条生成路径上的测试。

    python models/test_premise_check.py        # scripts/check_premises.py(check_all 的 premises 一项)会调它

  1. 交付的配置都过:DSE 对 models/nets/*.json 的每个选择(和 `aivado generate` 导出的那套参数一样)、Qwen 的 MX 配置;
  2. 每一条有静态谓词的前提都有反例配置,而且在每条路径上都被拒绝:
       a. premise_check.check_export(直接调)
       b. gui/export_project.export():抛 PremiseError,目标目录一个文件都没写
       c. export_project.py 命令行(`aivado generate` 起的就是它):退出码 1、没有异常栈、报错里有前提 id 和定理名
       d. models/dse_to_build.generate_project(有模型的那几项):FixedHwError
       e. GUI 的 _export_params 钩子(acc_win_export._premise_errors_of,PySide6 不在时只查源码里真的调了它)
       f. DSE 的输出钩子(dse._premise_report)
  3. 起跑检查管的那几项(call:*):谓词在拒绝集合的参数上为假、在交付的参数上为真(和 formal/cosim 的拒绝集合是同一组数);
  4. 自定义算子:没有 formal 块也没写 no_formal_guarantee 的,登记(custom_ops.validate)和导出都拒绝,报错里列出要补的;
     写了的能导出,README 里标出「没有形式化保证」;formal 块不完整的拒绝。
"""
import glob
import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(ROOT, "gui"))
import premise_check as pc  # noqa: E402

FAILS = []
N = [0]


def ok(cond, what):
    N[0] += 1
    if not cond:
        FAILS.append(what)
        print("  FAIL " + what)


def violated(res):
    return sorted({pr["id"] for pr, _, _ in res.violations})


# ------------------------------------------------------------------ 反例:(前提 id, 导出参数, 模型或 None)

def conv_model(layers):
    return {"name": "neg_conv", "layers": layers}


NEG = [
    ("conv.tin_range", dict(keys=["convint8", "pool"], tout_tier=8, op_tout={"convint8": 16}, op_tin={"convint8": 64},
                            dram_dw=256), None),
    ("mx.kmax", dict(keys=["matrix", "elem", "mx"], tout_tier=16, dram_dw=256, defines=["MX_KMAX=12288"]), None),
    ("mx.e5m2_kmax", dict(keys=["matrix", "elem", "mx"], tout_tier=16, dram_dw=256,
                          defines=["MX_KMAX=16384", "MX_WT_FMT_SET=16'h0280"]), None),
    ("mx.rows", dict(keys=["matrix", "elem", "mx"], tout_tier=16, dram_dw=256, op_buf={"mx": {"mx_rows": 0}}), None),
    #   2026-12-09 起 array.read_half 是「降宽比 R = 算子口 / DRAM_DW 整除 256」(位宽转换器拆突发,Resizer.lean rzd_split_*):
    #     导出器能给的 DRAM 宽(32 … 256)、阵列档(≤ 32)下 R ≤ 16,都满足;反例只能用导出器下拉里没有的宽度(1 位:FP16 Tout 32 的
    #     512 位口,R = 512 > 256,一个宽拍就超过一笔突发)。以前的反例(Tout 8 / 16 降到 32 位,R = 4)现在合法,见 test_read_split。
    ("array.read_half", dict(keys=["matrix", "elem"], tout_tier=32, dram_dw=1), None),
    #   2026-12-10:Tin 只能是 Tout 或 2·Tout(conv_post_pack 只做比 1 和 2);Tout 16、Tin 24 过 conv.tin_range、不过这一条
    ("conv.tin_ratio", dict(keys=["convint8", "pool"], tout_tier=8, op_tout={"convint8": 16}, op_tin={"convint8": 24},
                            dram_dw=256), None),
]
#   有模型的(层表那几项);硬件参数取 32×32 的 CNN 那套(和交付的 ResNet-20 一样)
CNN_KW = dict(keys=["convint8", "pool"], tout_tier=32, dram_dw=256, defines=["TIN_T32", "CI8_TIN_T32"])
DW_KW = dict(keys=["convdw", "pool"], tout_tier=32, dram_dw=256, defines=["TIN_T32", "CI8_TIN_T32"])
MX_KW = dict(keys=["matrix", "elem", "mx"], tout_tier=16, dram_dw=256, defines=["ACC_MX_OP"])
NEG_MODEL = [
    ("conv.acc32", CNN_KW, conv_model([{"name": "big", "type": "conv", "cin": 16384, "cout": 32, "h": 4, "w": 4,
                                        "ky": 3, "kx": 3}])),
    ("conv.acc32", CNN_KW, conv_model([{"name": "zero", "type": "conv", "cin": 0, "cout": 32, "h": 4, "w": 4,
                                        "ky": 3, "kx": 3}])),
    ("conv.wt_group", dict(CNN_KW, defines=CNN_KW["defines"] + ["WT_BUF_LOG2_OVR=19"]),
     conv_model([{"name": "vgg512", "type": "conv", "cin": 512, "cout": 512, "h": 4, "w": 4, "ky": 3, "kx": 3}])),
    ("dw.kernel", DW_KW, conv_model([{"name": "dw5", "type": "conv", "depthwise": True, "cin": 32, "cout": 32,
                                      "h": 16, "w": 16, "ky": 5, "kx": 5}])),
    #   2026-12-10:depthwise 引擎只有一个核尺寸,非方核(3×1,只有 3 项)也被拒
    ("dw.kernel", DW_KW, conv_model([{"name": "dw31", "type": "conv", "depthwise": True, "cin": 32, "cout": 32,
                                      "h": 16, "w": 16, "ky": 3, "kx": 1}])),
    ("mx.shape", MX_KW, {"name": "neg_mx", "weight_format": "mxint8",
                         "layers": [{"name": "p", "type": "proj", "token": 8, "cin": 100, "cout": 64}]}),
    ("mx.shape", MX_KW, {"name": "neg_mx", "weight_format": "mxint8",
                         "layers": [{"name": "p", "type": "proj", "token": 8, "cin": 40000, "cout": 64}]}),
]


def test_registry():
    reg = pc.load_registry()
    ok(not pc.self_check(), "self_check: %s" % pc.self_check())
    static = {p["id"] for p in reg["premises"] if p.get("pred") is not None and not p["scope"].startswith("call:")}
    covered = {i for i, _, _ in NEG + NEG_MODEL}
    ok(static <= covered, "每一条静态前提都有反例配置:缺 %s" % sorted(static - covered))


def test_delivered():
    import dse_to_build
    for f in sorted(glob.glob(os.path.join(HERE, "nets", "*.json"))):
        m = json.load(open(f, encoding="utf-8"))
        res = pc.check_model(m)
        ok(res.ok, "交付的 %s 过:%s" % (os.path.basename(f), res.message()))
        ok(len(res.checked) > 0, "交付的 %s 至少查了一项" % os.path.basename(f))
    #   Qwen 的 MX 配置(交付的 qwen05b_mx 那颗;scripts/check_recipe_vs_deploy.py 用同样的办法加 weight_format)
    q = json.load(open(os.path.join(HERE, "nets", "qwen05b.json"), encoding="utf-8"))
    q["weight_format"] = "mxint8"
    kw = dse_to_build.export_kwargs(q)
    ok("mx" in kw["keys"], "qwen05b + mxint8 选到 MX 算子")
    res = pc.check_export(model=q, **kw)
    ok(res.ok and any(i == "mx.shape" for i, _ in res.checked), "qwen05b MX 过、查了 mx.shape:%s" % res.message())


def test_neg_direct():
    for pid, kw, model in NEG + NEG_MODEL:
        res = pc.check_export(model=model, **kw)
        ok(pid in violated(res), "%s:直接调用被拒(得到 %s)" % (pid, violated(res)))
        msg = res.message()
        ok(pid in msg and "formal/AivadoFormal" in msg, "%s:报错里有前提 id 和定理" % pid)


def test_neg_export_api():
    import export_project
    for pid, kw, model in NEG:
        d = tempfile.mkdtemp(prefix="prem_neg_")
        dest = os.path.join(d, "out")
        try:
            try:
                export_project.export(kw["keys"], dest, **{k: v for k, v in kw.items() if k != "keys"})
                ok(False, "%s:export() 没拒绝" % pid)
            except pc.PremiseError as e:
                ok(pid in str(e), "%s:export() 的 PremiseError 里有 id" % pid)
            ok(not os.path.exists(dest), "%s:被拒时一个文件都没写" % pid)
        finally:
            shutil.rmtree(d, ignore_errors=True)


def test_neg_export_cli():
    #   命令行能表达的反例:没有 defines / op_buf,DRAM 宽在 --dram-dw 的下拉里(32 / 64 / 128 / 256)
    for pid, kw, model in [e for e in NEG if not e[1].get("defines") and not e[1].get("op_buf")
                           and e[1]["dram_dw"] in (32, 64, 128, 256)]:
        d = tempfile.mkdtemp(prefix="prem_cli_")
        try:
            cmd = [sys.executable, os.path.join(ROOT, "gui", "export_project.py"), "--keys", ",".join(kw["keys"]),
                   "--tout-tier", str(kw["tout_tier"]), "--dram-dw", str(kw["dram_dw"]), "--dest", os.path.join(d, "o")]
            if kw.get("op_tout"):
                cmd += ["--tout", json.dumps(kw["op_tout"])]
            if kw.get("op_tin"):
                cmd += ["--tin", json.dumps(kw["op_tin"])]
            r = subprocess.run(cmd, capture_output=True, encoding="utf-8", errors="replace",
                               env=dict(os.environ, PYTHONIOENCODING="utf-8"))
            out = r.stdout + r.stderr
            ok(r.returncode == 1 and "Traceback" not in out and pid in out and "Aivado." in out,
               "%s:export_project.py 命令行退出码 1、没有异常栈(rc=%d)%s" % (pid, r.returncode, out[-400:]))
        finally:
            shutil.rmtree(d, ignore_errors=True)


def test_neg_generate():
    import dse_to_build
    for pid, kw, model in NEG_MODEL:
        m = dict(model)
        #   generate_project 自己从 DSE 选硬件。层表那几项多数不依赖选法(选到哪一档都违反);
        #     一组权重装不下缓存的那项 DSE 会换大缓存躲开,所以钉一个 64 KB 的缓存(--fixed-hw buf=65536)
        fixed = {"buf": 65536} if pid == "conv.wt_group" else None
        try:
            dse_to_build.generate_project(m, os.path.join(tempfile.gettempdir(), "prem_never_written"), fixed)
            ok(False, "%s:generate_project 没拒绝" % pid)
        except dse_to_build.FixedHwError as e:
            ok(pid in str(e) or "缓存" in str(e) or "buffer" in str(e), "%s:generate_project 拒绝(%s)" % (pid, str(e)[:120]))
        except (ValueError, SystemExit) as e:
            #   DSE 自己就拒绝的层表(例如 mx 的 KMAX 上限、check_config 的 S 规则)也算被拒
            ok(True, pid)


def test_gui_hook():
    src = open(os.path.join(ROOT, "gui", "acc_win_export.py"), encoding="utf-8").read()
    ok(src.count("_premise_errors_of(") >= 3, "GUI 的 _export_params 在 DSE 和手工画布两条路上都调 _premise_errors_of")
    try:
        import acc_win_export
    except Exception:          # noqa: BLE001  没有 PySide6:只查源码
        return
    for pid, kw, _ in NEG:
        errs = acc_win_export._premise_errors_of(kw["keys"], kw)
        ok(errs and pid in errs[0][1], "%s:GUI 拦截导出" % pid)
    ok(acc_win_export._premise_errors_of(["convint8", "pool"], dict(CNN_KW)) == [], "GUI:交付的 CNN 配置不拦")


def test_dse_hook():
    import dse
    src = open(os.path.join(HERE, "dse.py"), encoding="utf-8").read()
    ok("_premise_report(model, fixed)" in src, "dse.main 在报告之后调 _premise_report")
    import io
    import contextlib
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        dse._premise_report(json.load(open(os.path.join(HERE, "nets", "resnet20.json"), encoding="utf-8")), None)
    ok("conv.acc32" in buf.getvalue(), "DSE 输出钩子印出查过的前提:%s" % buf.getvalue()[:200])
    #   DSE 选到不满足前提的配置时退出码 1:用一个 DSE 选不出合法 Tin 的钉法模拟(premise_check.check_model 被替换成返回违反)
    real = pc.check_model
    try:
        pc.check_model = lambda model, fixed=None: pc.check_export(model=None, **NEG[0][1])
        try:
            with contextlib.redirect_stderr(io.StringIO()):
                dse._premise_report({"layers": []}, None)
            ok(False, "DSE 输出钩子遇到违反时退出")
        except SystemExit as e:
            ok(e.code == 1, "DSE 输出钩子退出码 1")
    finally:
        pc.check_model = real


def test_fuse_no_wide_wt():
    """生成器规则 fuse.no_wide_wt(2026-12-10 冻结回归 D9):融合算子 convdw 没有单独的权重读口,卷积 512 位装载只能接在 convint8 上。"""
    for defs in (["ACC_CONV_WT_RD512"], ["ACC_RD512", "CONV_WT_RD_DW=512"]):
        res = pc.check_export(**dict(DW_KW, defines=DW_KW["defines"] + defs, rd_bits=512))
        ok(not res.ok and [r for r, _ in res.struct] == ["fuse.no_wide_wt"] and "fuse.no_wide_wt" in res.message(),
           "fuse.no_wide_wt: convdw + %s 应当拒绝" % " ".join(defs))
        try:
            pc.require_export(**dict(DW_KW, defines=DW_KW["defines"] + defs, rd_bits=512))
            ok(False, "fuse.no_wide_wt: require_export 应当抛 PremiseError")
        except pc.PremiseError:
            ok(True, "")
    res = pc.check_export(**dict(DW_KW, op_buf={"convdw": {"conv_wt_rd_dw": 512}}))
    ok(not res.ok, "fuse.no_wide_wt: 画布上 convdw 的 conv_wt_rd_dw = 512 应当拒绝")
    #   不加宽、或者同时有 convint8(宽口归 convint8)、或者只有 convint8:不拦
    ok(pc.check_export(**DW_KW).struct == [], "fuse.no_wide_wt: convdw 256 位不该拦")
    ok(pc.check_export(**dict(DW_KW, keys=["convint8", "convdw", "pool"], defines=DW_KW["defines"] + ["ACC_CONV_WT_RD512"],
                              rd_bits=512)).struct == [], "fuse.no_wide_wt: 有 convint8 时不该拦")
    ok(pc.check_export(**dict(CNN_KW, defines=CNN_KW["defines"] + ["ACC_CONV_WT_RD512"], rd_bits=512)).struct == [],
       "fuse.no_wide_wt: 只有 convint8 时不该拦")


def test_read_split():
    """array.read_half 换成拆突发的谓词以后(2026-12-09):以前被拒的窄读口现在合法(RTL 拆突发),最窄的默认宽度仍按「不用拆」挑。"""
    #   GPT-2 钉 {Tout 16, 读通路 64}:FP16 口 256 位,R = 4(整合记录 2026-12-09-integration.md 的待办,Lean readSplit_gpt2_t16_64)
    res = pc.check_export(["matrix", "elem"], tout_tier=16, dram_dw=64, custom_specs={})
    ok("array.read_half" not in violated(res), "GPT-2 {Tout 16, DRAM 64}:array.read_half 过(%s)" % violated(res))
    res = pc.check_export(["convint8", "pool"], tout_tier=8, op_tout={"convint8": 16}, dram_dw=32, custom_specs={})
    ok("array.read_half" not in violated(res), "INT8 Tout 16 降到 32 位(R = 4):过(以前的反例)")
    ok(pc.min_dram_dw(["matrix", "elem"], tout_tier=16) == 128 and pc.min_dram_dw(["convint8", "pool"], tout_tier=8) == 32,
       "min_dram_dw(GUI 铺画布的默认宽度)仍取不用拆突发的最窄一档(pw·Tout ≤ DRAM_DW)")


def test_call_scopes():
    reg = {p["id"]: p for p in pc.load_registry()["premises"]}
    gw, ga, nz, al = (reg[i]["pred"] for i in ("gemm.wt_capacity", "gemm.act_capacity", "nest.nonzero", "mx.align"))
    #   交付的 GEMM 配置:TOUT 16、权重缓存 512 行、激活缓存 4096 行
    ok(pc.eval_pred(gw, {"n": 16, "k": 512, "t": 16, "wt_rows": 512}), "GEMM 一批 16×512 的 B 装得下")
    ok(not pc.eval_pred(gw, {"n": 32, "k": 512, "t": 16, "wt_rows": 512}), "MVMSET=46 那种 B(2 组 × 512 行)装不下")
    #   run_refuse.sh gemm_datbuf:集合 37 的 k = 512,m 改成 512 → 32 × 512 > 4096
    ok(not pc.eval_pred(ga, {"k": 512, "t": 16, "apw": 1, "m": 512, "act_rows": 4096}), "gemm_datbuf 被拒")
    ok(pc.eval_pred(ga, {"k": 512, "t": 16, "apw": 1, "m": 64, "act_rows": 4096}), "交付的 m = 64 过")
    ok(not pc.eval_pred(nz, {"cnt_min": 0}) and pc.eval_pred(nz, {"cnt_min": 1}), "nest.nonzero:0 次被拒")
    ok(not pc.eval_pred(al, {"addr_or": 0x1010, "wt_base": 0, "rd512": 0}), "mx.align:低 5 位不为 0 被拒")
    ok(not pc.eval_pred(al, {"addr_or": 0x1020, "wt_base": 0x1020, "rd512": 1}), "mx.align:512 位读口权重基址只 32 字节对齐被拒")
    ok(pc.eval_pred(al, {"addr_or": 0x1040, "wt_base": 0x1040, "rd512": 1}), "mx.align:64 字节对齐过")
    gs = reg["gemm.shape_nonzero"]["pred"]
    base = {"t": 16, "m": 64, "apw": 1, "k": 512, "n": 16}
    ok(pc.eval_pred(gs, base), "gemm.shape_nonzero:交付的形状过")
    for z in ("m", "k", "n"):
        ok(not pc.eval_pred(gs, dict(base, **{z: 0})), "gemm.shape_nonzero:%s = 0 被拒(run_refuse.sh gemm_m0 / start_guard)" % z)
    ds = reg["dw.line_stride"]["pred"]
    ok(pc.eval_pred(ds, {"line_stride": 112 * 32, "win": 112, "lane_bytes": 32}), "dw.line_stride:固件写的 Win·DW_LANES 过")
    ok(not pc.eval_pred(ds, {"line_stride": 128 * 32, "win": 112, "lane_bytes": 32}), "dw.line_stride:步长按 128 对齐被拒(merged_read_wrong)")


def test_eval_semantics():
    """和 Lean 的 E.eval / P.eval 一样:⌈a/0⌉ = 0、a mod 0 = a。"""
    e = {"op": "cdiv", "args": [{"var": "a"}, {"lit": 0}]}
    ok(pc.eval_expr(e, {"a": 7}) == 0, "cdiv by 0 = 0")
    ok(pc.eval_expr({"op": "mod", "args": [{"lit": 7}, {"lit": 0}]}, {}) == 7, "mod 0 = a")
    ok(pc.eval_expr({"op": "cdiv", "args": [{"lit": 0}, {"lit": 4}]}, {}) == 0, "cdiv 0 4 = 0")
    ok(pc.eval_expr({"op": "cdiv", "args": [{"lit": 9}, {"lit": 4}]}, {}) == 3, "cdiv 9 4 = 3")


def test_custom_ops():
    import custom_ops
    dummy = json.load(open(os.path.join(ROOT, "gui", "examples", "dummy_op.json"), encoding="utf-8"))["dummy"]
    dummy = custom_ops.resolve_import_paths(dummy, os.path.join(ROOT, "gui", "examples"))
    bare = {k: v for k, v in dummy.items() if k != "no_formal_guarantee"}
    errs = custom_ops.validate("dummy", custom_ops._expand_params(bare), {})
    ok(any("no_formal_guarantee" in e for e in errs), "登记:没有 formal 也没有 no_formal_guarantee 被拒(%s)" % errs)
    ok(not custom_ops.validate("dummy", custom_ops._expand_params(dummy), {}), "登记:写了 no_formal_guarantee 的样例能登记")
    half = dict(bare, formal={"lean_module": "formal/AivadoFormal/NoSuch.lean", "theorems": ["x"], "vectors": "nope"})
    st, msg = pc.custom_formal_status("dummy", half)
    ok(st == "refused" and "NoSuch" in msg, "formal 块不完整被拒")
    good = dict(bare, formal={"lean_module": "formal/AivadoFormal/Depthwise.lean", "theorems": ["dw_acc_fits32"],
                              "vectors": "formal/cosim/run_dw.sh"})
    ok(pc.custom_formal_status("dummy", good)[0] == "formal", "formal 块完整的算子算有保证")

    #   导出路径:顶层生成器在子进程里读 gui/custom_ops.json,所以真写这个文件(原来有的先备份,结束时原样放回)
    import export_project
    reg_path = custom_ops.REGISTRY_PATH
    backup = open(reg_path, "rb").read() if os.path.exists(reg_path) else None
    d = tempfile.mkdtemp(prefix="prem_custom_")
    try:
        custom_ops.save({"dummy": bare})
        try:
            export_project.export(["dummy"], os.path.join(d, "a"), dram_dw=256)
            ok(False, "导出:没有声明的自定义算子没被拒")
        except pc.PremiseError as e:
            ok("no_formal_guarantee" in str(e) and not os.path.exists(os.path.join(d, "a")), "导出:没有声明的自定义算子被拒、没写文件")
        custom_ops.save({"dummy": dummy})
        txt = export_project.export(["dummy"], os.path.join(d, "b"), dram_dw=256)
        readme = open(os.path.join(d, "b", "README.md"), encoding="utf-8").read()
        ok("没有形式化保证" in readme or "WITHOUT a formal guarantee" in readme, "导出:README 标出没有形式化保证")
        ok("no_formal_guarantee" in txt, "导出:报告(CLI / GUI 报告区)里有提示")
        cj = json.load(open(os.path.join(d, "b", "assurance_contract.json"), encoding="utf-8"))
        ok(cj["design"]["custom_operators"] == [{"operator": "dummy", "status": "unverified"}],
           "导出:保证合同标出没有形式化保证的自定义算子(%s)" % cj["design"]["custom_operators"])
    finally:
        if backup is None:
            if os.path.exists(reg_path):
                os.remove(reg_path)
        else:
            with open(reg_path, "wb") as f:
                f.write(backup)
        shutil.rmtree(d, ignore_errors=True)


def test_cover():
    """假设完备性报告(models/premise_cover.json,Lean 印的):登记表每个定理都在、每条假设都有类、带谓词的项都有连接引理。"""
    ok(not pc.cover_self_check(), "cover_self_check: %s" % pc.cover_self_check())
    cov = pc.load_cover()
    by = cov["summary"]["by_class"]
    ok(sum(by.values()) == cov["summary"]["hypotheses"] and "unclassified" not in by, "完备性:每条假设都归了类(%s)" % by)
    doc = " ".join(pc.render_cover_doc())
    ok("假设完备性" in doc and "gemm.act_capacity" in doc, "登记表文档里有完备性一节")


def test_contract():
    """保证合同(models/assurance_contract.py):分类只从保证人种类推;每条生成路径都写;有模型的那份等于入库的。"""
    import assurance_contract as ac
    import dse_to_build
    import export_project
    #   GEMM + MX(Qwen MX 那套):静态的进 proven_static,起跑检查的进 enforced_runtime,监视器 tested_only,berr reported_only
    q = json.load(open(os.path.join(HERE, "nets", "qwen05b.json"), encoding="utf-8"))
    q["weight_format"] = "mxint8"
    c = ac.contract_for_model(q)
    cls = {it["id"]: k for k in ac.CLASSES for it in c["classes"][k]}
    for pid, want in (("mx.shape", "proven_static"), ("mx.kmax", "proven_static"), ("array.read_half", "proven_static"),
                      ("gemm.wt_capacity", "enforced_runtime"), ("gemm.act_capacity", "enforced_runtime"),
                      ("mx.align", "enforced_runtime"), ("nest.nonzero", "enforced_runtime"),
                      ("xbar.no_lost", "tested_only"), ("mcif.credit", "tested_only"), ("bus.berr", "reported_only"),
                      ("trust:lean_rtl", "assumed"), ("trust:py_params", "assumed")):
        ok(cls.get(pid) == want, "合同(Qwen MX):%s 是 %s(得到 %s)" % (pid, want, cls.get(pid)))
    ok("conv.acc32" in c["not_applicable"] and "dw.kernel" in c["not_applicable"], "合同:没有卷积 / depthwise 时那几项不适用")
    ok(ac.to_json(c) == ac.to_json(ac.contract_for_model(q)), "合同:两次生成逐字相同")
    #   换掉保证人种类,类跟着变(不是按 id 写死的)
    pr = {"pred": {"op": "true"}, "guards": [{"kind": "start_check", "ref": "x"}]}
    ok(ac.classify(pr, False) == "enforced_runtime" and ac.classify(dict(pr, guards=[{"kind": "static", "ref": "x"}]), True)
       == "proven_static" and ac.classify(dict(pr, guards=[{"kind": "firmware", "ref": "x"}]), False) == "tested_only",
       "合同:类由保证人种类推出")
    #   违反前提的配置不出合同(和导出一样拒绝)
    try:
        ac.contract_for_model({"name": "neg", "layers": [{"name": "big", "type": "conv", "cin": 16384, "cout": 32, "h": 4,
                                                          "w": 4, "ky": 3, "kx": 3}]})
        ok(False, "合同:违反 conv.acc32 的模型没被拒")
    except (pc.PremiseError, dse_to_build.FixedHwError, ValueError, SystemExit):
        ok(True, "合同:违反前提的模型被拒")
    d = tempfile.mkdtemp(prefix="prem_contract_")
    try:
        #   导出器(GUI 导出 / 手工画布 / generate 都走它):没有模型时层表那几项归 assumed,写明原因
        export_project.export(["convint8", "pool"], os.path.join(d, "hw"), tout_tier=32, dram_dw=256,
                              defines=["TIN_T32", "CI8_TIN_T32"])
        hj = json.load(open(os.path.join(d, "hw", "assurance_contract.json"), encoding="utf-8"))
        ok(os.path.isfile(os.path.join(d, "hw", "assurance_contract.md")), "导出:写了 assurance_contract.md")
        cls = {it["id"]: k for k in ac.CLASSES for it in hj["classes"][k]}
        wg = [it for it in hj["classes"]["assumed"] if it["id"] == "conv.wt_group"]
        ok(wg and "model" in wg[0].get("not_evaluated", ""), "导出(没有模型):conv.wt_group 归 assumed,写明要有模型才查")
        ok(cls.get("conv.acc32") == "enforced_runtime", "导出(没有模型):conv.acc32 退到它的起跑检查(convi8 start_guard)")
        ok(hj["design"]["model"] is None and hj["design"]["operators"] == ["convint8", "pool"], "导出:合同的设计段")
        #   有模型的生成路径(aivado generate / shell write_project 之后的 write_model_record):按层表重写,等于入库的那份
        m = json.load(open(os.path.join(HERE, "nets", "resnet20.json"), encoding="utf-8"))
        os.makedirs(os.path.join(d, "gen"))
        dse_to_build.write_model_record(m, "models/nets/resnet20.json", os.path.join(d, "gen"))
        got = open(os.path.join(d, "gen", "assurance_contract.json"), encoding="utf-8").read()
        want = open(os.path.join(HERE, "contracts", "resnet20.json"), encoding="utf-8").read()
        ok(got == want, "generate:resnet20 的合同等于入库的 models/contracts/resnet20.json")
        gj = json.loads(got)
        ok(any(it["id"] == "conv.acc32" for it in gj["classes"]["proven_static"]), "generate:有模型时 conv.acc32 是 proven_static")
        #   proven_static 的每一项带 Admissible.* 定理名和「在参数提取成立的前提下」的说明;合同带三份 Lean 输出的哈希
        ps = gj["classes"]["proven_static"]
        ok(all(it["admissible_theorems"] and "parameter extraction" in it["proof_condition"] for it in ps),
           "合同:proven_static 每项都有 Admissible 定理名和 proof_condition")
        ok(sorted(gj["provenance"]) == sorted(list(ac.PROVENANCE_FILES) + ["aggregate_theorem"]), "合同:provenance 三份哈希")
        ok(gj["admissibility"]["envs"] and all(len(e) == 3 for e in gj["admissibility"]["envs"]), "合同:求值过的环境表")
        #   check_contracts.py --verify:从工程自己的参数重算,逐字相同;篡改合同 / 层表 / 构建脚本都抓得到
        sys.path.insert(0, os.path.join(os.path.dirname(HERE), "scripts"))
        import check_contracts
        ok(check_contracts.verify(os.path.join(d, "gen")) == [], "verify:generate 的工程(有层表)复核通过")
        ok(check_contracts.verify(os.path.join(d, "hw")) == [], "verify:导出的工程(没有层表,有 build_stage2.tcl)复核通过")
        cpath = os.path.join(d, "gen", "assurance_contract.json")
        open(cpath, "w", encoding="utf-8", newline="\n").write(got.replace('"tested_only": 3', '"tested_only": 2', 1))
        ok(any(p.startswith("④") for p in check_contracts.verify(os.path.join(d, "gen"))), "verify:改了合同的计数 → ④")
        open(cpath, "w", encoding="utf-8", newline="\n").write(got)
        npath = os.path.join(d, "gen", "model", "net.json")
        nj = json.load(open(npath, encoding="utf-8"))
        nj["layers"][1]["cin"] = int(nj["layers"][1].get("cin", 0)) + 1
        open(npath, "w", encoding="utf-8").write(json.dumps(nj, ensure_ascii=False, indent=1) + "\n")
        ok(any(p.startswith("②") for p in check_contracts.verify(os.path.join(d, "gen"))), "verify:换了层表 → ②")
        tpath = os.path.join(d, "hw", "fpga", "zcu102", "scripts", "build_stage2.tcl")
        t = open(tpath, encoding="utf-8").read()
        open(tpath, "w", encoding="utf-8", newline="\n").write(t.replace("-verilog_define CI8_TIN_T32", "-verilog_define CI8_TIN_T16"))
        ok(any(p.startswith("③") for p in check_contracts.verify(os.path.join(d, "hw"))), "verify:构建脚本的 defines 和合同不符 → ③")
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_lean_gate():
    """生成门禁的第二步(premise_check.lean_recheck):Lean 编出来的求值器 premeval 把每一项再算一遍。
    求值器没编 / 没有 WSL 时只测退回的那几条(印一行说明,不算失败)。"""
    usable, why = pc.premeval_state()
    #   不依赖求值器的:模式开关、求值器不在时的行为
    res = pc.lean_recheck(pc.check_export(**CNN_KW), mode="python")
    ok(res.evaluator["kind"] == "python" and res.ok, "mode=python:不调 Lean,结论照旧")
    saved = pc.PREMEVAL_BIN
    try:
        pc.PREMEVAL_BIN = saved + ".missing"
        res = pc.lean_recheck(pc.check_export(**CNN_KW), mode="auto")
        ok(res.evaluator["kind"] == "python" and res.evaluator["why"] and res.ok, "auto + 求值器不在:退回 Python 并写明原因")
        ok("Python" in pc.evaluator_line(res), "auto + 求值器不在:报告那一行写的是只有 Python")
        try:
            pc.lean_recheck(pc.check_export(**CNN_KW), mode="lean")
            ok(False, "mode=lean + 求值器不在:应当抛 PremiseError")
        except pc.PremiseError:
            ok(True, "")
    finally:
        pc.PREMEVAL_BIN = saved
    if not usable:
        print("  (Lean 求值器不能用:%s —— 下面依赖它的几条没测)" % why)
        return
    #   ① 合法配置:Lean 逐项同意
    res = pc.lean_recheck(pc.check_export(**CNN_KW), mode="lean")
    ok(res.ok and res.evaluator["kind"] == "lean" and res.evaluator["items"] > 0 and not res.eval_disagree,
       "合法配置:Lean 求值器逐项同意(%s)" % res.evaluator)
    #   ② 每个反例:Lean 判的违反集合 = Python 的,没有不一致;require_export 抛
    for pid, kw, model in NEG + NEG_MODEL:
        py = pc.check_export(model=model, **kw)
        want = violated(py)
        res = pc.lean_recheck(py, mode="lean")
        ok(violated(res) == want and pid in want and not res.eval_disagree,
           "%s:Lean 的违反集合 %s = Python 的 %s,不一致 %d 项" % (pid, violated(res), want, len(res.eval_disagree)))
    #   ③ 往 Python 求值里注入错(只 monkeypatch):Lean 必须拦住
    real = pc.eval_pred
    pid, kw, model = NEG[0]
    try:
        pc.eval_pred = lambda p, env: True            # Python 什么都放行
        py = pc.check_export(model=model, **kw)
        ok(py.ok, "注入「恒真」后只用 Python 会放行反例 %s(这正是要拦的)" % pid)
        res = pc.lean_recheck(py, mode="lean")
        ok(not res.ok and pid in violated(res) and res.eval_disagree, "注入「恒真」:Lean 拦住 %s 并报不一致" % pid)
        try:
            pc.require_export(**kw)
            ok(False, "注入「恒真」:require_export 应当抛 PremiseError")
        except pc.PremiseError as e:
            ok(pid in str(e), "注入「恒真」:报错里有 %s" % pid)
        pc.eval_pred = lambda p, env: False           # Python 什么都拒:合法配置上两边不一致,也不放行
        res = pc.lean_recheck(pc.check_export(**CNN_KW), mode="lean")
        ok(not res.ok and res.eval_disagree and not [1 for _pr, _w, _e, _py, ln in res.eval_disagree if ln != "1"],
           "注入「恒假」:Lean 都判成立,记为不一致,不放行")
    finally:
        pc.eval_pred = real


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    for t in (test_registry, test_eval_semantics, test_delivered, test_neg_direct, test_neg_export_api,
              test_neg_export_cli, test_neg_generate, test_gui_hook, test_dse_hook, test_fuse_no_wide_wt, test_read_split, test_call_scopes,
              test_custom_ops, test_cover, test_contract, test_lean_gate):
        print("[%s]" % t.__name__)
        t()
    print("premise_check tests: %d checks, %d failed" % (N[0], len(FAILS)))
    return 1 if FAILS else 0


if __name__ == "__main__":
    import os as _os, sys as _sys
    _sys.path.insert(0, _os.path.join(_os.path.dirname(_os.path.dirname(_os.path.abspath(__file__))), "scripts"))
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
